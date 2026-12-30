# frozen_string_literal: true

# Drives the three pages that do client-side cryptography the way people use
# them: the recipient's invite page (key derivation), the author's message
# form (encryption) and the recipient's delivery page (decryption). The
# server only ever sees what the browser sends, so assertions are made on
# what the page shows or on what got stored.
#
# The helpers know nothing about the envelope format: whatever the pages
# produce for a recipient is what gets stored and delivered, and fixtures of
# stored data carry their own algorithm and version fields. The pages share
# their cryptography through app/javascript/lastsignal/crypto.js.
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

  # The version 2 key for the same passphrase and salt: the same Argon2id
  # seed, then crypto_kdf_derive_from_key(32, 2, "LSRCPKEY", seed) and
  # crypto_kem_xwing_seed_keypair. SHA-256 of the 1216-byte X-Wing public
  # key. Produced through the invite page with libsodium.js 0.8.4 and
  # cross-checked with native libsodium 1.0.22 and with an X-Wing built from
  # OpenSSL Argon2id, BLAKE2b and pyca/cryptography ML-KEM-768 and X25519.
  # Never change it: every version 2 key is derived this way.
  KDF_VECTOR_V2 = {
    passphrase: KDF_VECTOR[:passphrase],
    kdf_salt_b64u: KDF_VECTOR[:kdf_salt_b64u],
    public_key_bytes: 1216,
    public_key_sha256: "9de3f2d52822b14a14eca5e7d61016d3a463ed8f9f7e128a84a5a01425d9e152"
  }.freeze

  STORED_DATA_DIR = "crypto"

  # --- Author ---------------------------------------------------------------

  # Signs in with a magic link, past the one-time recovery code screen.
  def sign_in_through_browser(user)
    user.mark_recovery_code_viewed!
    _token, raw_token = MagicLinkToken.generate_for(user)
    visit verify_magic_link_path(token: raw_token)
    click_button "Sign in"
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

  # Replaces the content of a stored message through the edit form, keeping
  # the recipients it already has. Every save encrypts under a new key and
  # replaces all of the message's envelopes.
  def edit_message(message, plaintext:)
    visit edit_message_path(message)
    fill_in "plaintext", with: plaintext
    click_on "Encrypt & Save"
    expect(page).to have_current_path(message_path(message))
    expect_no_csp_violations

    message.reload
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

  # Asks a recipient with an older key to update it, from the recipients
  # page, confirming the warning. Returns the raw token from the email the
  # recipient gets.
  def ask_for_key_update(recipient)
    visit recipients_path
    within("ul.divide-y > li", text: recipient.email) do
      accept_confirm { click_on "Ask to update key" }
    end
    expect(page).to have_text("We emailed #{recipient.email} a link to update their key.")
    expect_no_csp_violations

    ActionMailer::Base.deliveries.clear
    perform_enqueued_jobs
    mail = ActionMailer::Base.deliveries.sole
    expect(mail.to).to eq([ recipient.email ])
    mail.text_part.decoded[%r{/key_update/([A-Za-z0-9_-]+)}, 1]
  end

  # --- Recipient ------------------------------------------------------------

  # Derives a recipient public key with the shared module
  # (app/javascript/lastsignal/crypto.js) in the invite page's browser
  # context, for key versions the invite page no longer registers. The page
  # has already loaded the module under its content security policy, so the
  # import resolves to the same module instance. Returns it base64url.
  def derive_public_key_in_browser(passphrase:, kdf_salt_b64u:, kdf_params:, key_version:)
    _recipient, invite_token = invite_recipient(create(:user), email: "derive-v#{key_version}@example.com")
    visit accept_invite_path(token: invite_token)
    expect(page).to have_button("Generate Encryption Key")

    result = page.evaluate_async_script(<<~JS, passphrase, kdf_salt_b64u, kdf_params, key_version)
      const [passphrase, kdfSaltB64u, kdfParams, keyVersion, done] = arguments;
      import("lastsignal/crypto")
        .then(async (crypto) => {
          const seed = await crypto.deriveSeed(passphrase, kdfSaltB64u, kdfParams);
          const keypair = await crypto.deriveRecipientKeypair(seed, keyVersion);
          done({ publicKeyB64u: await crypto.toBase64Url(keypair.publicKey) });
        })
        .catch((error) => done({ error: String(error) }));
    JS
    expect_no_csp_violations

    result.fetch("publicKeyB64u") { raise "derivation failed in the browser: #{result['error']}" }
  end

  # Registers the recipient's key through the invite page; returns the
  # stored RecipientKey.
  def accept_invite(recipient, raw_token, passphrase:)
    visit accept_invite_path(token: raw_token)
    fill_in "passphrase", with: passphrase
    fill_in "passphrase-confirm", with: passphrase
    click_on "Generate Encryption Key"

    expect(page).to have_text("You're all set!")
    expect_passphrase_fields_cleared("passphrase", "passphrase-confirm")
    expect_no_csp_violations

    recipient.reload.recipient_key
  end

  # A recipient who accepted before version 2 keys existed: derives their
  # version 1 key from the passphrase in the browser, as the invite page
  # did then, and stores it the way it sits in the database. Returns the
  # recipient.
  def create_version1_recipient(user, email:, passphrase:)
    kdf_salt_b64u = Base64.urlsafe_encode64(SecureRandom.random_bytes(16), padding: false)
    kdf_params = AppConfig.kdf_params.stringify_keys
    public_key_b64u = derive_public_key_in_browser(
      passphrase: passphrase, kdf_salt_b64u: kdf_salt_b64u, kdf_params: kdf_params, key_version: 1
    )

    recipient = user.recipients.create!(email: email)
    recipient.update_columns(state: "accepted", accepted_at: 1.year.ago, invite_token_digest: nil)
    RecipientKey.new(
      recipient: recipient, public_key_b64u: public_key_b64u, kdf_salt_b64u: kdf_salt_b64u,
      kdf_params: kdf_params, key_version: 1
    ).save!(validate: false)

    recipient.reload
  end

  # The key update page, opened from the link in the email.
  def open_key_update(raw_token)
    page.driver.browser.network.clear_traffic
    visit key_update_path(token: raw_token)
    expect(page).to have_button("Update My Key")
  end

  # Types the passphrase on the key update page already open. Follow with
  # expect_key_updated or expect_key_update_refused, which wait.
  def submit_key_update(passphrase:)
    fill_in "passphrase", with: passphrase
    click_on "Update My Key"
  end

  def expect_key_updated
    expect(page).to have_text("Your key is updated")
    expect_passphrase_fields_cleared("passphrase")
    expect_no_csp_violations
  end

  # A page that is done with the passphrase must not keep it in the form it
  # has just hidden, where it stays readable for as long as the tab is open.
  def expect_passphrase_fields_cleared(*ids)
    ids.each do |id|
      expect(page.evaluate_script("document.getElementById(#{id.to_json}).value")).to eq("")
    end
  end

  # The page must stay usable for another attempt.
  def expect_key_update_refused(message)
    expect(page).to have_css("#error-message", text: message)
    expect(page).to have_button("Update My Key", disabled: false)
    expect(page).to have_no_text("Your key is updated")
    expect_no_csp_violations
  end

  # Requests the key update page has sent to the server since it was opened:
  # the unlocks, which prove the passphrase to get the envelopes, and the
  # updates, which submit the new key and envelopes.
  def key_update_unlocks
    key_update_requests.select { |exchange| URI(exchange.request.url).path.end_with?("/unlock") }
  end

  def key_update_submissions
    key_update_requests.reject { |exchange| URI(exchange.request.url).path.end_with?("/unlock") }
  end

  def key_update_requests
    page.driver.browser.network.traffic.select do |exchange|
      exchange.request&.method == "POST" && URI(exchange.request.url).path.start_with?("/key_update/")
    end
  end

  # Holds the key update page's update request (not the unlock) in the
  # browser until release_key_update_submission, so that something can
  # happen between the two. The page calls the global fetch when it sends.
  def hold_key_update_submission
    page.execute_script(<<~JS)
      const originalFetch = window.fetch;
      const released = new Promise((resolve) => { window.releaseKeyUpdateSubmission = resolve; });
      window.fetch = async (url, options) => {
        if (options?.method === 'POST' && !String(url).endsWith('/unlock')) await released;
        return originalFetch(url, options);
      };
    JS
  end

  def release_key_update_submission
    page.execute_script("window.releaseKeyUpdateSubmission()")
  end

  # Everything stored for a recipient's key and envelopes, to compare before
  # and after.
  def stored_key_and_envelopes(recipient)
    recipient.reload
    {
      key: recipient.recipient_key.attributes,
      envelopes: recipient.message_recipients.order(:id).map(&:attributes)
    }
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
    expect_passphrase_fields_cleared("passphrase")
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
    user = create(:user)
    data, recipient = load_stored_recipient(name, user: user)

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

  # Only the recipient part of a fixture: a recipient of the given author who
  # accepted the invite in the past and registered the fixture's key, stored
  # the same way. Returns the fixture and the recipient.
  def load_stored_recipient(name, user:)
    data = JSON.parse(file_fixture("#{STORED_DATA_DIR}/#{name}.json").read)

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

    [ data, recipient.reload ]
  end
end

RSpec.configure do |config|
  config.include CryptoFlowHelpers, type: :system
  config.include ActiveJob::TestHelper, type: :system
end
