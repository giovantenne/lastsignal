# frozen_string_literal: true

require "rails_helper"

# A recipient who accepted before version 2 keys moves to one on the key
# update page: their browser derives both keys from the passphrase, proves
# the old one to the server to get the envelopes, opens every version 1
# envelope and seals its message key again for the version 2 key. These run the page in headless Chrome with the vendored libsodium.js,
# the production content security policy and the production Argon2id
# parameters, and check what got stored and that it still decrypts.
RSpec.describe "Recipient key update", type: :system do
  let(:author) { create(:user) }

  def envelope_sizes(recipient)
    recipient.message_recipients.order(:id).map { |mr| Base64.urlsafe_decode64(mr.encrypted_msg_key_b64u).bytesize }
  end

  def expect_version2_only(recipient, envelopes:)
    key = recipient.reload.recipient_key
    expect(key.key_version).to eq(2)
    expect(Base64.urlsafe_decode64(key.public_key_b64u).bytesize).to eq(1216)
    rows = recipient.message_recipients
    expect(rows.size).to eq(envelopes)
    expect(rows.map { |mr| [ mr.envelope_algo, mr.envelope_version ] }).to all(eq([ "xwing_xchacha20poly1305", 2 ]))
    expect(envelope_sizes(recipient)).to all(eq(1192))
    expect(recipient.key_update_token_digest).to be_present
    expect(recipient.key_update_valid?).to be(false)
  end

  describe "a stored version 1 message" do
    # The message real users have: the author asks, the recipient follows the
    # link in the email, and the message still opens after delivery.
    it "survives the whole path, from the author's request to delivery" do
      data, stored_author, carla = load_stored_message("v1_crypto_box_seal")
      envelope = carla.message_recipients.sole
      key_id = carla.recipient_key.id

      sign_in_through_browser(stored_author)
      expect(page).to have_text("1 recipient uses an older encryption key")
      click_on "Review recipients"
      within("ul.divide-y > li", text: carla.email) { expect(page).to have_text("Older key") }
      raw_token = ask_for_key_update(carla)

      using_session(:recipient) do
        open_key_update(raw_token)
        expect(page).to have_text(stored_author.email)
        submit_key_update(passphrase: data.fetch("passphrase"))
        expect_key_updated
      end

      expect_version2_only(carla, envelopes: 1)
      expect(carla.recipient_key).to have_attributes(
        id: key_id,
        kdf_salt_b64u: data.dig("recipient_key", "kdf_salt_b64u"),
        kdf_params: data.dig("recipient_key", "kdf_params")
      )
      expect(carla.recipient_key.public_key_b64u).not_to eq(data.dig("recipient_key", "public_key_b64u"))
      expect(carla.message_recipients.sole).to have_attributes(id: envelope.id, message_id: envelope.message_id)
      expect(carla.message_recipients.sole.encrypted_msg_key_b64u).not_to eq(data.dig("envelope", "encrypted_msg_key_b64u"))
      expect(carla.messages.sole.ciphertext_b64u).to eq(data.dig("message", "ciphertext_b64u"))
      expect(AuditLog.for_action("recipient_key_updated").sole.user_id).to eq(stored_author.id)

      # The author's pages show the recipient as up to date.
      visit dashboard_path
      expect(page).to have_no_text("uses an older encryption key")
      visit recipient_path(carla)
      expect(page).to have_no_text("Older key")
      expect(page).to have_no_button("Ask to update key")

      open_delivery(deliver_messages(stored_author).fetch(carla.email))
      decrypt_delivery(passphrase: data.fetch("passphrase"))
      expect_decrypted_messages(data.fetch("plaintext"))
    end
  end

  # The page has nothing to compare the passphrase with: the server answers
  # the proof made with it, and the page gets no envelope.
  it "refuses a wrong passphrase on the server's answer, sending only the proof, then accepts the right one" do
    data, _stored_author, carla = load_stored_message("v1_crypto_box_seal")
    before = stored_key_and_envelopes(carla)

    open_key_update(carla.generate_key_update_token!)
    submit_key_update(passphrase: "not the passphrase, but long")
    expect_key_update_refused("That passphrase does not match your key. Check it and try again: this link allows 4 more tries.")

    unlock = key_update_unlocks.sole
    expect(JSON.parse(unlock.request.body).keys).to eq([ "proof_b64u" ])
    expect(unlock.request.body).not_to include("not the passphrase")
    expect(unlock.response.status).to eq(422)
    expect(key_update_submissions).to be_empty
    expect(stored_key_and_envelopes(carla)).to eq(before)
    expect(carla.key_update_failed_attempts).to eq(1)
    expect(carla.key_update_valid?).to be(true)

    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated
    expect(page).to have_field("passphrase", with: "", visible: :all)
    expect(key_update_unlocks.size).to eq(2)
    expect(key_update_submissions.size).to eq(1)
    expect_version2_only(carla, envelopes: 1)
  end

  # Five wrong passphrases on one link, wherever they come from, and the
  # link no longer works: the author has to send a new one.
  it "locks the link after too many wrong passphrases, until the author sends a new one" do
    data, stored_author, carla = load_stored_message("v1_crypto_box_seal")
    before = stored_key_and_envelopes(carla)
    raw_token = carla.generate_key_update_token!

    open_key_update(raw_token)
    [ "4 more tries", "3 more tries", "2 more tries", "one more try" ].each_with_index do |left, n|
      submit_key_update(passphrase: "wrong passphrase number #{n}")
      expect_key_update_refused("That passphrase does not match your key. Check it and try again: this link allows #{left}.")
    end

    submit_key_update(passphrase: "wrong passphrase number 4")
    expect(page).to have_css(
      "#error-message",
      text: "That passphrase does not match your key, and this link allows no more tries, so it no longer works. " \
            "Nothing was changed. Ask #{stored_author.email} to send you a new link."
    )
    expect(page).to have_no_button("Update My Key")
    expect(page).to have_field("passphrase", disabled: true, with: "")
    expect_no_csp_violations

    expect(key_update_unlocks.size).to eq(5)
    expect(key_update_submissions).to be_empty
    expect(stored_key_and_envelopes(carla)).to eq(before)
    expect(AuditLog.for_action("key_update_link_locked").sole.user_id).to eq(stored_author.id)

    # Opened again, even with the right passphrase at hand.
    visit key_update_path(token: raw_token)
    expect(page).to have_text("This link no longer works because a wrong passphrase was entered too many times. " \
                              "Ask the sender to send you a new one.")
    expect(page).to have_no_button("Update My Key")

    # The author sees it and asks again (past the wait between two links).
    carla.update_columns(key_update_sent_at: 1.hour.ago)
    sign_in_through_browser(stored_author)
    visit recipients_path
    expect(page).to have_text("It stopped working after too many wrong passphrases; asking again sends a new one.")
    new_token = ask_for_key_update(carla)

    open_key_update(new_token)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated
    expect_version2_only(carla, envelopes: 1)
  end

  # Several messages: one shared with another version 1 recipient, whose
  # envelope must not change, and one with a delivery delay, which it keeps.
  it "moves every message of the recipient and nobody else's" do
    data, carla = load_stored_recipient("v1_crypto_box_seal", user: author)
    bruno = create_version1_recipient(author, email: "bruno@example.com", passphrase: "bruno's passphrase, long enough")

    sign_in_through_browser(author)
    alone = write_message(plaintext: "For Carla alone.", recipients: [ carla ], label: "Alone")
    shared = write_message(plaintext: "For both of you.", recipients: [ carla, bruno ], label: "Shared")
    delayed = write_message(plaintext: "For Carla, later.", recipients: [ carla ], label: "Delayed")
    delayed.message_recipients.sole.update!(delivery_delay_hours: 48)

    expect(carla.message_recipients.pluck(:envelope_version)).to eq([ 1, 1, 1 ])
    bruno_before = bruno.message_recipients.sole.attributes
    carla_rows = carla.message_recipients.order(:id).map { |mr| mr.slice(:id, :message_id, :delivery_delay_hours, :created_at) }
    messages_before = [ alone, shared, delayed ].map { |message| message.reload.attributes }

    open_key_update(carla.generate_key_update_token!)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated

    expect_version2_only(carla, envelopes: 3)
    expect(carla.message_recipients.order(:id).map { |mr| mr.slice(:id, :message_id, :delivery_delay_hours, :created_at) })
      .to eq(carla_rows)
    expect(bruno.message_recipients.sole.reload.attributes).to eq(bruno_before)
    expect(bruno.recipient_key.reload.key_version).to eq(1)
    expect([ alone, shared, delayed ].map { |message| message.reload.attributes }).to eq(messages_before)

    delivery_tokens = deliver_messages(author)

    open_delivery(delivery_tokens.fetch(carla.email))
    expect(page).to have_text("Messages available later")
    decrypt_delivery(passphrase: data.fetch("passphrase"))
    expect_decrypted_messages("For Carla alone.", "For both of you.")

    open_delivery(delivery_tokens.fetch("bruno@example.com"))
    decrypt_delivery(passphrase: "bruno's passphrase, long enough")
    expect_decrypted_messages("For both of you.")

    travel 49.hours do
      open_delivery(delivery_tokens.fetch(carla.email))
      decrypt_delivery(passphrase: data.fetch("passphrase"))
      expect_decrypted_messages("For Carla alone.", "For both of you.", "For Carla, later.")
    end
  end

  it "moves the key of a recipient who has no messages yet" do
    data, carla = load_stored_recipient("v1_crypto_box_seal", user: author)

    open_key_update(carla.generate_key_update_token!)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated
    expect_version2_only(carla, envelopes: 0)

    # The message form now seals to the new key.
    sign_in_through_browser(author)
    message = write_message(plaintext: "Written after the update.", recipients: [ carla ])
    expect(message.message_recipients.sole).to have_attributes(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2)

    open_delivery(deliver_messages(author).fetch(carla.email))
    decrypt_delivery(passphrase: data.fetch("passphrase"))
    expect_decrypted_messages("Written after the update.")
  end

  it "seals new and edited messages to the new key afterwards" do
    data, stored_author, carla = load_stored_message("v1_crypto_box_seal")
    old_message = carla.messages.sole

    open_key_update(carla.generate_key_update_token!)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated

    sign_in_through_browser(stored_author)
    edit_message(old_message, plaintext: "The old message, edited.")
    new_message = write_message(plaintext: "A new message.", recipients: [ carla.reload ])
    [ old_message, new_message ].each do |message|
      expect(message.message_recipients.sole).to have_attributes(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2)
    end

    open_delivery(deliver_messages(stored_author).fetch(carla.email))
    decrypt_delivery(passphrase: data.fetch("passphrase"))
    expect_decrypted_messages("The old message, edited.", "A new message.")
  end

  # The page gets the envelopes when the passphrase is proven, so a message
  # saved before that is re-wrapped as it is stored then.
  it "moves a message the author saved after the page was opened" do
    data, stored_author, carla = load_stored_message("v1_crypto_box_seal")
    message = carla.messages.sole

    open_key_update(carla.generate_key_update_token!)

    using_session(:author) do
      sign_in_through_browser(stored_author)
      edit_message(message, plaintext: "Edited while the page was open.")
    end
    expect(stored_key_and_envelopes(carla)[:envelopes].sole["envelope_version"]).to eq(1)

    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated
    expect_version2_only(carla, envelopes: 1)

    open_delivery(deliver_messages(stored_author).fetch(carla.email))
    decrypt_delivery(passphrase: data.fetch("passphrase"))
    expect_decrypted_messages("Edited while the page was open.")
  end

  # The author saves a message to the recipient between the unlock and the
  # update: the page re-wraps what it was given, which is no longer what is
  # stored.
  it "refuses envelopes the author replaced after the unlock, and works after a reload" do
    data, stored_author, carla = load_stored_message("v1_crypto_box_seal")
    message = carla.messages.sole
    raw_token = carla.generate_key_update_token!

    open_key_update(raw_token)
    hold_key_update_submission
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect(page).to have_text("Saving your new key...")
    expect(key_update_unlocks.sole.response.status).to eq(200)

    using_session(:author) do
      sign_in_through_browser(stored_author)
      edit_message(message, plaintext: "Edited while the page was open.")
    end
    edited = stored_key_and_envelopes(carla)
    expect(edited[:envelopes].sole["envelope_version"]).to eq(1)

    release_key_update_submission
    expect_key_update_refused("Your messages changed while this page was open. Please reload the page and enter your passphrase again.")
    expect(stored_key_and_envelopes(carla)).to eq(edited)
    expect(carla.key_update_valid?).to be(true)

    open_key_update(raw_token)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated
    expect_version2_only(carla, envelopes: 1)

    open_delivery(deliver_messages(stored_author).fetch(carla.email))
    decrypt_delivery(passphrase: data.fetch("passphrase"))
    expect_decrypted_messages("Edited while the page was open.")
  end

  it "takes one link at a time, once, until it expires" do
    data, _stored_author, carla = load_stored_message("v1_crypto_box_seal")
    first_link = carla.generate_key_update_token!
    before = stored_key_and_envelopes(carla)

    # Replaced while its page is open.
    open_key_update(first_link)
    second_link = carla.generate_key_update_token!
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_update_refused("This key update link is not valid. It may have been used already or replaced by a newer one.")
    expect(stored_key_and_envelopes(carla)).to eq(before)

    visit key_update_path(token: first_link)
    expect(page).to have_text("This key update link is not valid.")
    expect(page).to have_no_button("Update My Key")

    # Expired.
    carla.update_columns(key_update_expires_at: 1.minute.ago)
    visit key_update_path(token: second_link)
    expect(page).to have_text("This link has expired. Ask the sender for a new one.")
    expect(page).to have_no_button("Update My Key")

    carla.update_columns(key_update_expires_at: 1.day.from_now)
    open_key_update(second_link)
    carla.update_columns(key_update_expires_at: 1.minute.ago)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_update_refused("This link has expired or was already used. Ask the sender for a new one.")
    expect(stored_key_and_envelopes(carla)).to eq(before)

    # Used, with the page also open in a second tab.
    carla.update_columns(key_update_expires_at: 1.day.from_now)
    using_session(:second_tab) { open_key_update(second_link) }
    open_key_update(second_link)
    submit_key_update(passphrase: data.fetch("passphrase"))
    expect_key_updated
    after = stored_key_and_envelopes(carla)

    # The second tab, still holding the version 1 envelopes, is told the key
    # is updated, and changes nothing.
    using_session(:second_tab) do
      submit_key_update(passphrase: data.fetch("passphrase"))
      expect_key_updated
    end
    expect(stored_key_and_envelopes(carla)).to eq(after)

    # Coming back to the link later.
    visit key_update_path(token: second_link)
    expect(page).to have_text("Your key is already up to date.")
    expect(page).to have_no_button("Update My Key")
    expect(stored_key_and_envelopes(carla)).to eq(after)
  end
end
