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
      expect(message.message_recipients.pluck(:envelope_algo, :envelope_version)).to eq([ [ "crypto_box_seal", 1 ] ] * 2)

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

  # Anchors for every change to the client-side cryptography: what the
  # browser computes from a passphrase, and data already in the database,
  # must not change meaning. Never regenerate these values.
  describe "compatibility with stored keys and messages" do
    it "derives the same public key from a passphrase and salt" do
      allow_any_instance_of(InvitesController).to receive(:generate_kdf_salt)
        .and_return(CryptoFlowHelpers::KDF_VECTOR[:kdf_salt_b64u])
      recipient, invite_token = invite_recipient(author, email: "vector@example.com")

      key = accept_invite(recipient, invite_token, passphrase: CryptoFlowHelpers::KDF_VECTOR[:passphrase])

      expect(key).to have_attributes(
        public_key_b64u: CryptoFlowHelpers::KDF_VECTOR[:public_key_b64u],
        kdf_salt_b64u: CryptoFlowHelpers::KDF_VECTOR[:kdf_salt_b64u],
        kdf_params: { "opslimit" => 3, "memlimit" => 268_435_456, "algo" => "argon2id13" }
      )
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
