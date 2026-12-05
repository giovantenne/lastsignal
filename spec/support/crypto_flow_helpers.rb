# frozen_string_literal: true

# Drives the three pages that do client-side cryptography the way people use
# them: the recipient's invite page (key derivation), the author's message
# form (encryption) and the recipient's delivery page (decryption). The
# server only ever sees what the browser sends, so assertions are made on
# what the page shows or on what got stored.
#
# The helpers know nothing about the envelope format: whatever the pages
# produce for a recipient is what gets stored and delivered, and fixtures of
# stored data carry their own algorithm and version fields.
module CryptoFlowHelpers
  # Argon2id with the server's parameters (AppConfig.kdf_params) over a fixed
  # passphrase and salt, then crypto_box_seed_keypair. Produced through the
  # invite page with libsodium.js 0.7.13 and cross-checked with native
  # libsodium 1.0.22. Never change it: every registered recipient's key was
  # derived this way.
  KDF_VECTOR = {
    passphrase: "correct horse battery staple 1",
    kdf_salt_b64u: "AAECAwQFBgcICQoLDA0ODw", # bytes 0x00..0x0f
    public_key_b64u: "9_4umAlUyeFWrXruzWcYBZWkbqQ1Er4NwwNS-thPRXk"
  }.freeze

  STORED_DATA_DIR = "crypto"

  # --- Author ---------------------------------------------------------------

  # Signs in with a magic link, past the one-time recovery code screen.
  def sign_in_through_browser(user)
    user.mark_recovery_code_viewed!
    _token, raw_token = MagicLinkToken.generate_for(user)
    visit verify_magic_link_path(token: raw_token)
    expect(page).to have_current_path(dashboard_path)
  end

  # Returns the recipient and the raw invite token, as the invite email
  # would carry it.
  def invite_recipient(user, email:)
    recipient = user.recipients.create!(email: email)
    [ recipient, recipient.generate_invite_token! ]
  end

  # Fills in and submits the message form; returns the stored Message.
  def write_message(plaintext:, recipients:, label: nil)
    visit new_message_path
    fill_in "label", with: label if label
    fill_in "plaintext", with: plaintext
    recipients.each do |recipient|
      find("input.recipient-checkbox[value='#{recipient.id}']").check
    end

    previous_id = Message.maximum(:id).to_i
    click_on "Encrypt & Save"
    expect(page).to have_current_path(messages_path)
    expect_no_csp_violations

    Message.where("id > ?", previous_id).sole
  end

  # Takes the author through the last step of the check-in state machine
  # (cooldown, then delivered, as ProcessCheckinsJob does) and runs the real
  # delivery job. Returns the raw delivery token from each recipient's
  # email, keyed by recipient email.
  def deliver_messages(user)
    user.update!(state: :cooldown)
    user.mark_delivered!
    ActionMailer::Base.deliveries.clear
    perform_enqueued_jobs { DeliverMessagesJob.perform_now(user.id) }

    ActionMailer::Base.deliveries.to_h do |mail|
      [ mail.to.first, mail.text_part.decoded[%r{/delivery/([A-Za-z0-9_-]+)}, 1] ]
    end
  end

  # --- Recipient ------------------------------------------------------------

  # Registers the recipient's key through the invite page; returns the
  # stored RecipientKey.
  def accept_invite(recipient, raw_token, passphrase:)
    visit accept_invite_path(token: raw_token)
    fill_in "passphrase", with: passphrase
    fill_in "passphrase-confirm", with: passphrase
    click_on "Generate Encryption Key"

    expect(page).to have_text("You're all set!")
    expect_no_csp_violations

    recipient.reload.recipient_key
  end

  def open_delivery(raw_token)
    visit delivery_path(token: raw_token)
    expect(page).to have_button("Decrypt Messages")
  end

  # Types the passphrase on the delivery page already open. Follow with
  # expect_decrypted_messages or expect_decryption_refused, which wait.
  def decrypt_delivery(passphrase:)
    fill_in "passphrase", with: passphrase
    click_on "Decrypt Messages"
  end

  def expect_decrypted_messages(*plaintexts)
    expect(page).to have_text("Messages decrypted successfully")
    within("#messages-list") do
      shown = all("pre").map { |pre| pre.evaluate_script("this.textContent") }
      expect(shown).to match_array(plaintexts)
    end
    expect_no_csp_violations
  end

  # A wrong passphrase must leave the page usable for another attempt.
  def expect_decryption_refused
    expect(page).to have_css("#error-message", text: "Could not decrypt any messages. Please check your passphrase.")
    expect(page).to have_no_css("#messages-container")
    expect(page).to have_button("Decrypt Messages", disabled: false)
    expect_no_csp_violations
  end

  # --- Stored data ----------------------------------------------------------

  # Names of the stored-data fixtures, one per format ever written to the
  # database. Each one gets its own example.
  def self.stored_data_fixtures
    Rails.root.join("spec/fixtures/files", STORED_DATA_DIR).glob("*.json").map { |path| path.basename(".json").to_s }.sort
  end

  # Loads a recipient key and a message exactly as they sit in the database
  # of a running instance, from spec/fixtures/files/crypto/<name>.json. The
  # rows skip model validations: they stand for data stored in the past,
  # which must stay readable whatever the rules for registering new keys and
  # messages become. Returns the fixture, the author and the recipient.
  def load_stored_message(name)
    data = JSON.parse(file_fixture("#{STORED_DATA_DIR}/#{name}.json").read)

    user = create(:user)
    recipient = user.recipients.create!(email: "stored-#{name.dasherize}@example.com")
    recipient.update_columns(state: "accepted", accepted_at: 1.year.ago, invite_token_digest: nil)

    key = data.fetch("recipient_key")
    RecipientKey.new(
      recipient: recipient,
      public_key_b64u: key.fetch("public_key_b64u"),
      kdf_salt_b64u: key.fetch("kdf_salt_b64u"),
      kdf_params: key.fetch("kdf_params"),
      key_version: key.fetch("key_version")
    ).save!(validate: false)

    stored = data.fetch("message")
    message = Message.new(
      user: user,
      label: stored.fetch("label"),
      ciphertext_b64u: stored.fetch("ciphertext_b64u"),
      nonce_b64u: stored.fetch("nonce_b64u"),
      aead_algo: stored.fetch("aead_algo"),
      payload_version: stored.fetch("payload_version")
    )
    message.save!(validate: false)

    envelope = data.fetch("envelope")
    MessageRecipient.new(
      message: message,
      recipient: recipient,
      encrypted_msg_key_b64u: envelope.fetch("encrypted_msg_key_b64u"),
      envelope_algo: envelope.fetch("envelope_algo"),
      envelope_version: envelope.fetch("envelope_version"),
      delivery_delay_hours: 0
    ).save!(validate: false)

    [ data, user, recipient.reload ]
  end
end

RSpec.configure do |config|
  config.include CryptoFlowHelpers, type: :system
  config.include ActiveJob::TestHelper, type: :system
end
