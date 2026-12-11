# frozen_string_literal: true

require "rails_helper"

# The browser does all of the cryptography: key derivation on the invite
# page, encryption on the message form, decryption on the delivery page.
# These examples run those pages in headless Chrome with the vendored
# libsodium.js and the production content security policy, with the
# production Argon2id parameters.
RSpec.describe "Client-side cryptography", type: :system do
  let(:author) { create(:user) }

  describe "from invite to delivery" do
    let(:plaintext) { "Line one.\nLine two, with <html> & “quotes”." }

    it "refuses a message over the size limit before encrypting it" do
      recipient, invite_token = invite_recipient(author, email: "limit@example.com")
      accept_invite(recipient, invite_token, passphrase: "a passphrase that is long enough")
      sign_in_through_browser(author)

      visit new_message_path
      page.execute_script("document.getElementById('plaintext').value = 'é'.repeat(#{AppConfig.message_max_bytes / 2} + 1)")
      find("input.recipient-checkbox[value='#{recipient.id}']").check
      click_on "Encrypt & Save"

      # The server says "Validation failed: ..."; this text, alone, is the page's.
      expect(page).to have_css("#error-message", exact_text: "The message is too long: at most 64 KB of text.")
      expect(page).to have_current_path(new_message_path)
      expect(Message.count).to eq(0)
    end

    it "runs under the production content security policy" do
      _recipient, invite_token = invite_recipient(author, email: "csp@example.com")
      visit accept_invite_path(token: invite_token)

      script_src = page.response_headers["Content-Security-Policy"].split(";").map(&:strip).grep(/\Ascript-src /).sole
      expect(script_src).to match(/\Ascript-src 'self' 'wasm-unsafe-eval' 'strict-dynamic' 'nonce-[^']+'\z/)
      expect(page).to have_button("Generate Encryption Key")
    end

    it "lets each recipient read the message with their passphrase" do
      anna, anna_invite = invite_recipient(author, email: "anna@example.com")
      bruno, bruno_invite = invite_recipient(author, email: "bruno@example.com")

      anna_key = accept_invite(anna, anna_invite, passphrase: "anna's passphrase, long enough")
      accept_invite(bruno, bruno_invite, passphrase: "bruno's passphrase, long enough")
      expect(anna_key.kdf_params).to eq(AppConfig.kdf_params.stringify_keys)

      sign_in_through_browser(author)
      message = write_message(plaintext: plaintext, recipients: [ anna.reload, bruno.reload ], label: "For both")
      expect(message.ciphertext_b64u).not_to include("Line")
      expect(anna_key.key_version).to eq(2)
      expect(message.message_recipients.pluck(:envelope_algo, :envelope_version)).to eq([ [ "xwing_xchacha20poly1305", 2 ] ] * 2)

      delivery_tokens = deliver_messages(author)

      open_delivery(delivery_tokens.fetch("anna@example.com"))
      decrypt_delivery(passphrase: "anna's passphrase, long enough")
      expect_decrypted_messages(plaintext)

      open_delivery(delivery_tokens.fetch("bruno@example.com"))
      decrypt_delivery(passphrase: "bruno's passphrase, long enough")
      expect_decrypted_messages(plaintext)
    end

    it "refuses a wrong passphrase and still accepts the right one" do
      anna, anna_invite = invite_recipient(author, email: "anna@example.com")
      accept_invite(anna, anna_invite, passphrase: "anna's passphrase, long enough")
      sign_in_through_browser(author)
      write_message(plaintext: plaintext, recipients: [ anna.reload ])
      delivery_tokens = deliver_messages(author)

      open_delivery(delivery_tokens.fetch("anna@example.com"))
      decrypt_delivery(passphrase: "bruno's passphrase, long enough")
      expect_decryption_refused
      expect(page).to have_no_text("Line one")

      decrypt_delivery(passphrase: "anna's passphrase, long enough")
      expect_decrypted_messages(plaintext)
    end
  end

  # Recipients who registered before version 2 keep their version 1 key, and
  # messages to them keep using sealed boxes, next to version 2 recipients of
  # the same message.
  describe "recipients with version 1 and version 2 keys" do
    let(:plaintext) { "For an old and a new key.\nSame message, two envelopes." }

    it "seals one message to each in their own format and both read it" do
      v1_data, carla = load_stored_recipient("v1_crypto_box_seal", user: author)
      dario, dario_invite = invite_recipient(author, email: "dario@example.com")
      accept_invite(dario, dario_invite, passphrase: "dario's passphrase, long enough")
      expect(carla.recipient_key.key_version).to eq(1)

      sign_in_through_browser(author)
      message = write_message(plaintext: plaintext, recipients: [ carla, dario.reload ])

      envelopes = message.message_recipients.to_h { |mr| [ mr.recipient_id, mr ] }
      expect(envelopes.fetch(carla.id)).to have_attributes(envelope_algo: "crypto_box_seal", envelope_version: 1)
      expect(Base64.urlsafe_decode64(envelopes.fetch(carla.id).encrypted_msg_key_b64u).bytesize).to eq(80)
      expect(envelopes.fetch(dario.id)).to have_attributes(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2)
      expect(Base64.urlsafe_decode64(envelopes.fetch(dario.id).encrypted_msg_key_b64u).bytesize).to eq(1192)

      delivery_tokens = deliver_messages(author)

      open_delivery(delivery_tokens.fetch(carla.email))
      decrypt_delivery(passphrase: v1_data.fetch("passphrase"))
      expect_decrypted_messages(plaintext)

      open_delivery(delivery_tokens.fetch("dario@example.com"))
      decrypt_delivery(passphrase: "dario's passphrase, long enough")
      expect_decrypted_messages(plaintext)
    end

    # Editing rebuilds every envelope of a stored message from what the edit
    # form knows about each recipient's key.
    it "keeps each recipient's format when the message is edited" do
      v1_data, carla = load_stored_recipient("v1_crypto_box_seal", user: author)
      dario, dario_invite = invite_recipient(author, email: "dario@example.com")
      accept_invite(dario, dario_invite, passphrase: "dario's passphrase, long enough")

      sign_in_through_browser(author)
      message = write_message(plaintext: plaintext, recipients: [ carla, dario.reload ])
      first_envelopes = message.message_recipients.pluck(:encrypted_msg_key_b64u)

      edit_message(message, plaintext: "Rewritten.")

      envelopes = message.message_recipients.to_h { |mr| [ mr.recipient_id, mr ] }
      expect(envelopes.fetch(carla.id)).to have_attributes(envelope_algo: "crypto_box_seal", envelope_version: 1)
      expect(envelopes.fetch(dario.id)).to have_attributes(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2)
      expect(envelopes.values.map(&:encrypted_msg_key_b64u)).not_to include(*first_envelopes)

      delivery_tokens = deliver_messages(author)

      open_delivery(delivery_tokens.fetch(carla.email))
      decrypt_delivery(passphrase: v1_data.fetch("passphrase"))
      expect_decrypted_messages("Rewritten.")

      open_delivery(delivery_tokens.fetch("dario@example.com"))
      decrypt_delivery(passphrase: "dario's passphrase, long enough")
      expect_decrypted_messages("Rewritten.")
    end
  end

  # A damaged envelope must fail on its own: the other messages of the same
  # delivery still open, and the page says which one could not be decrypted.
  describe "a damaged version 2 envelope" do
    it "fails for that message only" do
      erin, erin_invite = invite_recipient(author, email: "erin@example.com")
      accept_invite(erin, erin_invite, passphrase: "erin's passphrase, long enough")
      sign_in_through_browser(author)
      intact = write_message(plaintext: "Intact.", recipients: [ erin.reload ], label: "Intact")
      flipped = write_message(plaintext: "Bit flipped.", recipients: [ erin ], label: "Flipped")
      truncated = write_message(plaintext: "Truncated.", recipients: [ erin ], label: "Truncated")

      # Change the stored rows behind the model's back, as a damaged or
      # tampered database would.
      damage = lambda do |message, &change|
        mr = message.message_recipients.sole
        bytes = Base64.urlsafe_decode64(mr.encrypted_msg_key_b64u)
        mr.update_columns(encrypted_msg_key_b64u: Base64.urlsafe_encode64(change.call(bytes), padding: false))
      end
      # One bit in the X-Wing ciphertext: decapsulation gives another secret.
      damage.call(flipped) { |bytes| bytes.dup.tap { |b| b.setbyte(100, b.getbyte(100) ^ 0x01) } }
      damage.call(truncated) { |bytes| bytes.byteslice(0, bytes.bytesize - 1) }
      expect(intact.message_recipients.sole.envelope_version).to eq(2)

      open_delivery(deliver_messages(author).fetch("erin@example.com"))
      decrypt_delivery(passphrase: "erin's passphrase, long enough")

      expect_decrypted_messages("Intact.")
      expect(all("#messages-list > div", text: "Failed to decrypt").map { |card| card.find("h3").text })
        .to match_array([ "Flipped", "Truncated" ])
    end
  end

  # Anchors for every change to the client-side cryptography: what the
  # browser computes from a passphrase, and data already in the database,
  # must not change meaning. Never regenerate these values.
  describe "compatibility with stored keys and messages" do
    # The invite page registers version 2 keys now; version 1 keys are still
    # derived, by the same module, to open the envelopes sealed to them.
    it "derives the same version 1 public key from a passphrase and salt" do
      public_key_b64u = derive_public_key_in_browser(
        passphrase: CryptoFlowHelpers::KDF_VECTOR[:passphrase],
        kdf_salt_b64u: CryptoFlowHelpers::KDF_VECTOR[:kdf_salt_b64u],
        kdf_params: { "opslimit" => 3, "memlimit" => 268_435_456, "algo" => "argon2id13" },
        key_version: 1
      )

      expect(public_key_b64u).to eq(CryptoFlowHelpers::KDF_VECTOR[:public_key_b64u])
    end

    it "derives and registers the same version 2 public key from a passphrase and salt" do
      allow_any_instance_of(InvitesController).to receive(:generate_kdf_salt)
        .and_return(CryptoFlowHelpers::KDF_VECTOR_V2[:kdf_salt_b64u])
      recipient, invite_token = invite_recipient(author, email: "vector@example.com")

      key = accept_invite(recipient, invite_token, passphrase: CryptoFlowHelpers::KDF_VECTOR_V2[:passphrase])

      expect(key).to have_attributes(
        key_version: 2,
        kdf_salt_b64u: CryptoFlowHelpers::KDF_VECTOR_V2[:kdf_salt_b64u],
        kdf_params: { "opslimit" => 3, "memlimit" => 268_435_456, "algo" => "argon2id13" }
      )
      public_key = Base64.urlsafe_decode64(key.public_key_b64u)
      expect(public_key.bytesize).to eq(CryptoFlowHelpers::KDF_VECTOR_V2[:public_key_bytes])
      expect(Digest::SHA256.hexdigest(public_key)).to eq(CryptoFlowHelpers::KDF_VECTOR_V2[:public_key_sha256])
    end

    CryptoFlowHelpers.stored_data_fixtures.each do |fixture|
      it "decrypts the stored message #{fixture}" do
        data, stored_author, recipient = load_stored_message(fixture)
        delivery_tokens = deliver_messages(stored_author)

        open_delivery(delivery_tokens.fetch(recipient.email))
        decrypt_delivery(passphrase: data.fetch("passphrase"))
        expect_decrypted_messages(data.fetch("plaintext"))
      end
    end
  end
end
