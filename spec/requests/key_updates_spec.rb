# frozen_string_literal: true

require "rails_helper"

# The server side of a recipient moving from a version 1 to a version 2 key.
# The browser's part (deriving keys, re-wrapping envelopes) runs in
# spec/system/recipient_key_update_spec.rb; here the requests are built by
# hand, hostile ones included. The version 1 key is a real X25519 key, so
# the proof of possession can be computed as the page does.
RSpec.describe "Key updates", type: :request do
  def b64u(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def random_b64u(size)
    b64u(SecureRandom.random_bytes(size))
  end

  let(:author) { create(:user) }
  let(:old_private_key) { OpenSSL::PKey.generate_key("X25519") }
  let(:recipient) do
    create(:recipient, :accepted, user: author, key_version: 1).tap do |recipient|
      recipient.recipient_key.update_columns(public_key_b64u: b64u(old_private_key.raw_public_key))
    end
  end
  let(:first_message) { create(:message, user: author) }
  let(:second_message) { create(:message, user: author) }
  let!(:first_envelope) { create(:message_recipient, message: first_message, recipient: recipient) }
  let!(:second_envelope) do
    create(:message_recipient, message: second_message, recipient: recipient, delivery_delay_hours: 72)
  end
  let!(:raw_token) { recipient.generate_key_update_token! }
  let(:new_public_key_b64u) { random_b64u(1216) }

  # What the page computes with the recipient's version 1 private key.
  # The digest of the submitted envelopes the proof covers, written out from
  # the layout documented in crypto.js rather than taken from KeyUpdateProof.
  def envelopes_digest_for(envelopes)
    entries = envelopes.sort_by { |envelope| envelope[:id] }.map do |envelope|
      [ envelope[:id] ].pack("Q>") +
        Base64.urlsafe_decode64(envelope[:previous_encrypted_msg_key_b64u]) +
        Base64.urlsafe_decode64(envelope[:encrypted_msg_key_b64u])
    end
    OpenSSL::Digest::SHA256.digest([ envelopes.size ].pack("Q>") + entries.join.b)
  end

  # What the page computes with the recipient's version 1 private key.
  def proof_for(new_public_key_b64u, envelopes, private_key: old_private_key,
                token_digest: recipient.reload.key_update_token_digest)
    challenge = Base64.urlsafe_decode64(KeyUpdateProof.challenge_b64u(token_digest))
    shared = private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
    b64u(OpenSSL::Digest::SHA256.digest(
      "lastsignal:key-update-proof:v2".b + challenge + private_key.raw_public_key +
        Base64.urlsafe_decode64(new_public_key_b64u) + envelopes_digest_for(envelopes) + shared
    ))
  rescue ArgumentError, TypeError, NoMethodError
    random_b64u(32) # no proof can name a key or an envelope that does not decode
  end

  # One re-wrapped envelope for each row given, as the page sends them.
  def rewrapped(message_recipients = recipient.message_recipients.order(:id))
    message_recipients.map do |mr|
      {
        id: mr.id,
        previous_encrypted_msg_key_b64u: mr.encrypted_msg_key_b64u,
        encrypted_msg_key_b64u: random_b64u(1192),
        envelope_algo: "xwing_xchacha20poly1305",
        envelope_version: 2
      }
    end
  end

  # The request the page sends, with a valid proof for whatever key and
  # envelopes it carries unless one is given.
  def submission(**overrides)
    envelopes = overrides.fetch(:envelopes) { rewrapped }
    public_key_b64u = overrides.fetch(:public_key_b64u, new_public_key_b64u)
    {
      public_key_b64u: public_key_b64u,
      key_version: 2,
      proof_b64u: proof_for(public_key_b64u, envelopes),
      envelopes: envelopes
    }.merge(overrides)
  end

  def submit(token: raw_token, **overrides)
    post key_update_path(token: token), params: submission(**overrides), as: :json
  end

  def error
    JSON.parse(response.body)["error"]
  end

  def refusal_reasons
    AuditLog.for_action("recipient_key_update_refused").order(:id).map { |log| log.metadata["reason"] }
  end

  def stored_state(recipient)
    recipient.reload
    {
      key: recipient.recipient_key.attributes.except("updated_at"),
      envelopes: recipient.message_recipients.order(:id).map { |mr| mr.attributes.except("updated_at") },
      token_digest: recipient.key_update_token_digest
    }
  end

  def expect_unchanged(&block)
    before = stored_state(recipient)
    block.call
    expect(stored_state(recipient)).to eq(before)
    expect(recipient.key_update_valid?).to be(true)
  end

  # What the page computes with the recipient's version 1 private key to get
  # the envelopes, written out from the layout documented in crypto.js.
  def unlock_proof_for(private_key: old_private_key, token_digest: recipient.reload.key_update_token_digest)
    challenge = Base64.urlsafe_decode64(KeyUpdateProof.challenge_b64u(token_digest))
    shared = private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
    b64u(OpenSSL::Digest::SHA256.digest(
      "lastsignal:key-update-unlock:v1".b + challenge + private_key.raw_public_key + shared
    ))
  end

  # What a wrong passphrase gives: the proof of another key.
  def wrong_unlock_proof
    unlock_proof_for(private_key: OpenSSL::PKey.generate_key("X25519"))
  end

  def unlock(token: raw_token, proof_b64u: unlock_proof_for)
    post unlock_key_update_path(token: token), params: { proof_b64u: proof_b64u }, as: :json
  end

  def failed_attempts
    recipient.reload.key_update_failed_attempts
  end

  def stored_envelopes_json
    recipient.message_recipients.order(:id).map do |mr|
      { "id" => mr.id, "encrypted_msg_key_b64u" => mr.encrypted_msg_key_b64u,
        "envelope_algo" => mr.envelope_algo, "envelope_version" => mr.envelope_version }
    end
  end

  # Nothing in a response to someone who has not proven the passphrase may
  # help test guesses offline: not the public key, not an envelope.
  def expect_nothing_of_the_key(body = response.body)
    expect(body).not_to include(recipient.recipient_key.public_key_b64u)
    recipient.message_recipients.each do |mr|
      expect(body).not_to include(mr.encrypted_msg_key_b64u)
    end
  end

  def locked_link
    "This link no longer works because a wrong passphrase was entered too many times. " \
      "Ask the sender to send you a new one."
  end

  describe "GET /key_update/:token" do
    it "serves what derives the key from the passphrase, and nothing that depends on the key" do
      recipient.update!(passphrase_hint: "Our first trip")

      get key_update_path(token: raw_token)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")

      data = JSON.parse(Nokogiri::HTML.parse(response.body).at_css("script#key-update-data").text)
      key = recipient.recipient_key
      expect(data).to eq(
        "unlock_url" => "/key_update/#{raw_token}/unlock",
        "submit_url" => "/key_update/#{raw_token}",
        "sender_email" => author.email,
        "kdf_salt_b64u" => key.kdf_salt_b64u,
        "kdf_params" => key.kdf_params,
        "key_version" => 1,
        "challenge_b64u" => KeyUpdateProof.challenge_b64u(recipient.key_update_token_digest)
      )

      expect(response.body).not_to include(key.public_key_b64u)
      expect(response.body).not_to include(Base64.urlsafe_decode64(key.public_key_b64u).unpack1("H*"))
      [ first_envelope, second_envelope ].each do |mr|
        expect(response.body).not_to include(mr.encrypted_msg_key_b64u)
      end
      [ first_message, second_message ].each do |message|
        expect(response.body).not_to include(message.ciphertext_b64u)
        expect(response.body).not_to include(message.nonce_b64u)
      end
      expect(response.body).to include("Our first trip")
      expect(response.body).to include(author.email)
      expect(response.body).to include("After 5 wrong passphrases this link stops working")
    end

    it "redirects for a link locked by wrong passphrases" do
      recipient.update_columns(key_update_failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS)

      get key_update_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq(locked_link)
      expect(AuditLog.for_action("key_update_token_invalid").last.metadata).to eq("reason" => "locked")
    end

    # The address to check is the one the email links to, not whatever Host
    # the request came with.
    it "shows the configured address of this instance, not the request's" do
      allow(Rails.application.config.action_mailer).to receive(:default_url_options)
        .and_return(host: "lastsignal.example.org", protocol: "https")

      get key_update_path(token: raw_token), headers: { "Host" => "phish.example.net" }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("starts with <strong>https://lastsignal.example.org</strong>")
      expect(response.body).not_to include("phish.example.net")
    end

    it "redirects for an unknown token" do
      get key_update_path(token: "invalid")

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq("This key update link is not valid. It may have been used already or replaced by a newer one.")
    end

    it "redirects for an expired link" do
      recipient.update!(key_update_expires_at: 1.minute.ago)

      get key_update_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq("This link has expired. Ask the sender for a new one.")
    end

    it "redirects for a link replaced by a newer one" do
      newer_token = recipient.generate_key_update_token!

      get key_update_path(token: raw_token)
      expect(response).to redirect_to(login_path)

      get key_update_path(token: newer_token)
      expect(response).to have_http_status(:ok)
    end

    it "reassures a recipient who opens the link again after updating" do
      submit
      expect(response).to have_http_status(:ok)

      get key_update_path(token: raw_token)
      expect(response).to redirect_to(login_path)
      expect(flash[:notice]).to eq("Your key is already up to date.")
    end

    it "redirects while the author's account is delivered" do
      author.update!(state: :delivered, delivered_at: Time.current)

      get key_update_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(AuditLog.for_action("key_update_token_invalid").last.metadata).to eq("reason" => "sender_delivered")
    end
  end

  describe "POST /key_update/:token/unlock" do
    it "returns the envelopes for the proof of the version 1 key" do
      unlock

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(JSON.parse(response.body)).to eq("envelopes" => stored_envelopes_json)
      expect(JSON.parse(response.body)["envelopes"].map { |e| e["id"] }).to eq([ first_envelope.id, second_envelope.id ])
      [ first_message, second_message ].each do |message|
        expect(response.body).not_to include(message.ciphertext_b64u)
      end
      expect(response.body).not_to include(recipient.recipient_key.public_key_b64u)
      expect(failed_attempts).to eq(0)
      expect(AuditLog.for_action(%w[key_update_unlock_failed key_update_link_locked])).to be_empty
    end

    it "returns an empty list for a recipient who has no messages yet" do
      recipient.message_recipients.destroy_all

      unlock

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to eq("envelopes" => [])
    end

    it "changes nothing stored, and can be done again" do
      expect_unchanged do
        2.times do
          unlock
          expect(response).to have_http_status(:ok)
        end
      end
    end

    it "gives the envelopes stored when it is asked, which the update is then checked against" do
      first_envelope.update_columns(encrypted_msg_key_b64u: random_b64u(80))

      unlock
      expect(JSON.parse(response.body)["envelopes"]).to eq(stored_envelopes_json)

      submit
      expect(response).to have_http_status(:ok)
    end

    describe "a wrong passphrase" do
      it "is answered with the tries left and nothing else, and counted" do
        expect_unchanged { unlock(proof_b64u: wrong_unlock_proof) }

        expect(response).to have_http_status(:unprocessable_content)
        expect(JSON.parse(response.body)).to eq(
          "error" => "That passphrase does not match your key. Check it and try again: this link allows 4 more tries.",
          "locked" => false
        )
        expect_nothing_of_the_key
        expect(failed_attempts).to eq(1)

        log = AuditLog.for_action("key_update_unlock_failed").sole
        expect(log).to have_attributes(user_id: author.id, actor_type: "recipient")
        expect(log.metadata).to eq("recipient_id" => recipient.id, "attempts_left" => 4)
      end

      it "counts a proof that does not decode, or of the wrong size, like any other" do
        [ "not base64!", random_b64u(31), random_b64u(33), "" ].each_with_index do |proof, index|
          unlock(proof_b64u: proof)
          expect(response).to have_http_status(:unprocessable_content)
          expect(failed_attempts).to eq(index + 1)
        end
      end

      it "is not counted when the proof is missing, which no page sends" do
        [ nil, 7, [ "x" ] ].each do |proof|
          unlock(proof_b64u: proof)
          expect(response).to have_http_status(:unprocessable_content)
          expect(JSON.parse(response.body)).to eq("error" => "Missing or malformed parameters.")
        end
        expect(failed_attempts).to eq(0)
      end

      it "locks the link after five, for every request, the right proof included" do
        messages = Array.new(5) do
          unlock(proof_b64u: wrong_unlock_proof)
          expect(response).to have_http_status(:unprocessable_content)
          expect_nothing_of_the_key
          JSON.parse(response.body)
        end

        expect(messages.map { |m| m["error"].delete_prefix("That passphrase does not match your key") }).to eq([
          ". Check it and try again: this link allows 4 more tries.",
          ". Check it and try again: this link allows 3 more tries.",
          ". Check it and try again: this link allows 2 more tries.",
          ". Check it and try again: this link allows one more try.",
          ", and this link allows no more tries, so it no longer works. Nothing was changed. " \
            "Ask #{author.email} to send you a new link."
        ])
        expect(messages.map { |m| m["locked"] }).to eq([ false, false, false, false, true ])
        expect(failed_attempts).to eq(5)
        expect(recipient.key_update_valid?).to be(false)
        expect(AuditLog.for_action("key_update_unlock_failed").map { |log| log.metadata["attempts_left"] })
          .to contain_exactly(4, 3, 2, 1, 0)
        expect(AuditLog.for_action("key_update_link_locked").sole.metadata)
          .to eq("recipient_id" => recipient.id, "failed_attempts" => 5)

        # The right passphrase, now: refused before the proof is looked at.
        unlock
        expect(response).to have_http_status(:gone)
        expect(JSON.parse(response.body)).to eq("error" => locked_link, "locked" => true)
        expect_nothing_of_the_key

        unlock(proof_b64u: wrong_unlock_proof)
        expect(response).to have_http_status(:gone)
        expect(failed_attempts).to eq(5)
        expect(AuditLog.for_action("key_update_unlock_failed").count).to eq(5)
        expect(AuditLog.for_action("key_update_link_locked").count).to eq(1)
        expect(AuditLog.for_action("key_update_token_invalid").map(&:metadata)).to all(eq("reason" => "locked"))

        before = stored_state(recipient)
        submit
        expect(response).to have_http_status(:gone)
        expect(JSON.parse(response.body)).to eq("error" => locked_link, "locked" => true)
        expect(stored_state(recipient)).to eq(before)
      end

      it "is not counted against the next link, which the author's new request sends" do
        4.times { unlock(proof_b64u: wrong_unlock_proof) }
        expect(failed_attempts).to eq(4)

        newer_token = recipient.generate_key_update_token!
        expect(failed_attempts).to eq(0)

        unlock(token: raw_token)
        expect(response).to have_http_status(:not_found)

        unlock(token: newer_token, proof_b64u: wrong_unlock_proof)
        expect(JSON.parse(response.body)["error"]).to end_with("this link allows 4 more tries.")

        unlock(token: newer_token)
        expect(response).to have_http_status(:ok)
      end

      it "can be unlocked by a new link once locked" do
        5.times { unlock(proof_b64u: wrong_unlock_proof) }
        expect(recipient.reload.key_update_locked?).to be(true)

        newer_token = recipient.generate_key_update_token!
        unlock(token: newer_token)
        expect(response).to have_http_status(:ok)

        submit(token: newer_token)
        expect(response).to have_http_status(:ok)
        expect(recipient.reload.recipient_key.key_version).to eq(2)
      end

      it "leaves the tries already used after the right passphrase" do
        3.times { unlock(proof_b64u: wrong_unlock_proof) }
        unlock
        expect(response).to have_http_status(:ok)
        expect(failed_attempts).to eq(3)

        unlock(proof_b64u: wrong_unlock_proof)
        expect(JSON.parse(response.body)["error"]).to end_with("this link allows one more try.")
      end
    end

    # A guess sent to the update instead: with the right passphrase, any
    # answer other than "could not be verified" (here: the messages
    # changed, as the guesser does not know the envelopes) would tell so.
    # Wrong guesses there use up the same tries.
    describe "guesses sent to the update" do
      def guess(private_key)
        submit(envelopes: [], public_key_b64u: new_public_key_b64u,
               proof_b64u: proof_for(new_public_key_b64u, [], private_key: private_key))
      end

      it "count against the same limit and lock the link" do
        4.times { unlock(proof_b64u: wrong_unlock_proof) }

        guess(OpenSSL::PKey.generate_key("X25519"))

        expect(response).to have_http_status(:gone)
        expect(JSON.parse(response.body)).to eq("error" => locked_link, "locked" => true)
        expect(failed_attempts).to eq(5)
        expect(refusal_reasons).to eq([ "proof_invalid" ])
        expect(AuditLog.for_action("key_update_link_locked").count).to eq(1)

        guess(old_private_key)
        expect(response).to have_http_status(:gone)
        expect(recipient.reload.recipient_key.key_version).to eq(1)
      end

      it "count one each" do
        guess(OpenSSL::PKey.generate_key("X25519"))
        expect(response).to have_http_status(:unprocessable_content)
        expect(error).to eq("Your key could not be verified. Please reload the page and try again.")
        expect(failed_attempts).to eq(1)

        guess(old_private_key)
        expect(response).to have_http_status(:conflict)
        expect(failed_attempts).to eq(1)
      end
    end

    describe "the link" do
      it "refuses an unknown token" do
        unlock(token: "invalid")

        expect(response).to have_http_status(:not_found)
        expect(JSON.parse(response.body)).to eq(
          "error" => "This key update link is not valid. It may have been used already or replaced by a newer one."
        )
        expect(AuditLog.for_action("key_update_token_invalid").sole.metadata).to eq("reason" => "not_found")
      end

      it "refuses an expired link, without counting" do
        recipient.update!(key_update_expires_at: 1.minute.ago)

        unlock
        expect(response).to have_http_status(:gone)
        expect(JSON.parse(response.body)).to eq(
          "error" => "This link has expired or was already used. Ask the sender for a new one.", "locked" => false
        )
        expect_nothing_of_the_key

        unlock(proof_b64u: wrong_unlock_proof)
        expect(response).to have_http_status(:gone)
        expect(failed_attempts).to eq(0)
      end

      it "refuses a link replaced by a newer one" do
        recipient.generate_key_update_token!

        unlock
        expect(response).to have_http_status(:not_found)
        expect_nothing_of_the_key
      end

      it "says the key is updated once the link was used, without the envelopes" do
        submit
        expect(response).to have_http_status(:ok)

        [ unlock_proof_for, wrong_unlock_proof ].each do |proof|
          unlock(proof_b64u: proof)
          expect(response).to have_http_status(:ok)
          expect(JSON.parse(response.body)).to eq("success" => true, "already_updated" => true)
        end
        expect(failed_attempts).to eq(0)
      end

      it "refuses while the author's account is delivered, without counting" do
        author.update!(state: :delivered, delivered_at: Time.current)

        [ unlock_proof_for, wrong_unlock_proof ].each do |proof|
          unlock(proof_b64u: proof)
          expect(response).to have_http_status(:forbidden)
          expect_nothing_of_the_key
        end
        expect(failed_attempts).to eq(0)
      end

      it "answers like an invalid link when the author removed the recipient meanwhile" do
        allow_any_instance_of(Recipient).to receive(:unlock_key_update!).and_wrap_original do |original, **kwargs|
          Recipient.find(recipient.id).destroy!
          original.call(**kwargs)
        end

        unlock

        expect(response).to have_http_status(:not_found)
        expect(Recipient.exists?(recipient.id)).to be(false)
      end
    end

    # Attempts sent in parallel: each is checked and counted after the lock,
    # on the count stored then. Under SQLite each transaction takes the write
    # lock as it begins; these put another attempt just before one, after
    # the controller loaded the recipient.
    describe "racing attempts" do
      def before_the_unlock(&attempt)
        done = false
        allow_any_instance_of(Recipient).to receive(:unlock_key_update!).and_wrap_original do |original, **kwargs|
          unless done
            done = true
            attempt.call
          end
          original.call(**kwargs)
        end
      end

      def wrong_attempt_elsewhere
        Recipient.find(recipient.id).unlock_key_update!(raw_token: raw_token, proof_b64u: wrong_unlock_proof)
      rescue Recipient::KeyUpdateRefused
        nil
      end

      it "do not get past the limit" do
        4.times { unlock(proof_b64u: wrong_unlock_proof) }
        before_the_unlock { wrong_attempt_elsewhere }

        unlock(proof_b64u: wrong_unlock_proof)

        expect(response).to have_http_status(:gone)
        expect(JSON.parse(response.body)).to eq("error" => locked_link, "locked" => true)
        expect(failed_attempts).to eq(5)
      end

      it "lock out the right passphrase as soon as the limit is reached" do
        4.times { unlock(proof_b64u: wrong_unlock_proof) }
        before_the_unlock { wrong_attempt_elsewhere }

        unlock

        expect(response).to have_http_status(:gone)
        expect_nothing_of_the_key
      end

      it "are each counted" do
        before_the_unlock { 2.times { wrong_attempt_elsewhere } }

        unlock(proof_b64u: wrong_unlock_proof)

        expect(JSON.parse(response.body)["error"]).to end_with("this link allows 2 more tries.")
        expect(failed_attempts).to eq(3)
      end
    end

    it "is rate limited by IP, apart from the update" do
      original_store = Rack::Attack.cache.store
      Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new

      freeze_time do
        10.times do
          unlock(token: "invalid")
          expect(response).to have_http_status(:not_found)
        end

        unlock
        expect(response).to have_http_status(:too_many_requests)
        expect_nothing_of_the_key

        submit
        expect(response).to have_http_status(:ok)
      end
    ensure
      Rack::Attack.cache.store = original_store
    end
  end

  describe "POST /key_update/:token" do
    it "stores the version 2 key and re-wrapped envelopes in place" do
      envelopes = rewrapped
      old_key = recipient.recipient_key.attributes

      submit(envelopes: envelopes)

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to eq("success" => true)

      key = recipient.reload.recipient_key
      expect(key).to have_attributes(
        key_version: 2,
        public_key_b64u: new_public_key_b64u,
        kdf_salt_b64u: old_key["kdf_salt_b64u"],
        kdf_params: old_key["kdf_params"],
        id: old_key["id"]
      )

      rows = recipient.message_recipients.order(:id)
      expect(rows.map(&:id)).to eq([ first_envelope.id, second_envelope.id ])
      expect(rows.map(&:message_id)).to eq([ first_message.id, second_message.id ])
      expect(rows.map(&:delivery_delay_hours)).to eq([ 0, 72 ])
      expect(rows.map(&:created_at)).to eq([ first_envelope.created_at, second_envelope.created_at ])
      expect(rows.map(&:encrypted_msg_key_b64u)).to eq(envelopes.map { |e| e[:encrypted_msg_key_b64u] })
      expect(rows.map { |mr| [ mr.envelope_algo, mr.envelope_version ] }).to all(eq([ "xwing_xchacha20poly1305", 2 ]))
      expect(MessageRecipient.where(recipient: recipient, envelope_version: 1)).to be_empty

      expect(recipient.key_update_token_digest).to eq(Digest::SHA256.hexdigest(raw_token))
      expect(recipient.key_update_valid?).to be(false)
      expect(recipient.needs_key_update?).to be(false)
      expect(Recipient.with_outdated_key).not_to include(recipient)

      log = AuditLog.for_action("recipient_key_updated").sole
      expect(log).to have_attributes(user_id: author.id, actor_type: "recipient")
      expect(log.metadata).to eq("recipient_id" => recipient.id, "envelopes_count" => 2)
    end

    it "gives each row its own envelope, whatever order they come in" do
      envelopes = rewrapped.reverse
      expect(envelopes.map { |e| e[:id] }).to eq([ second_envelope.id, first_envelope.id ])

      submit(envelopes: envelopes)

      expect(response).to have_http_status(:ok)
      envelopes.each do |envelope|
        expect(MessageRecipient.find(envelope[:id]).encrypted_msg_key_b64u).to eq(envelope[:encrypted_msg_key_b64u])
      end
    end

    it "leaves the messages themselves and other recipients' envelopes alone" do
      other = create(:recipient, :accepted, user: author, key_version: 1)
      shared = create(:message_recipient, message: first_message, recipient: other)
      message_before = first_message.reload.attributes
      shared_before = shared.reload.attributes

      submit

      expect(response).to have_http_status(:ok)
      expect(first_message.reload.attributes).to eq(message_before)
      expect(shared.reload.attributes).to eq(shared_before)
      expect(other.reload.recipient_key.key_version).to eq(1)
    end

    it "updates the key of a recipient who has no messages yet" do
      recipient.message_recipients.destroy_all

      submit(envelopes: [])

      expect(response).to have_http_status(:ok)
      expect(recipient.reload.recipient_key).to have_attributes(key_version: 2, public_key_b64u: new_public_key_b64u)
      expect(recipient.key_update_token_digest).to eq(Digest::SHA256.hexdigest(raw_token))
      expect(recipient.key_update_valid?).to be(false)
    end

    describe "the link" do
      it "refuses an unknown token" do
        expect_unchanged { submit(token: "invalid") }
        expect(response).to have_http_status(:not_found)
      end

      it "refuses an expired link" do
        recipient.update!(key_update_expires_at: 1.minute.ago)

        before = stored_state(recipient)
        submit
        expect(response).to have_http_status(:gone)
        expect(stored_state(recipient)).to eq(before)
      end

      it "refuses a link replaced by a newer one, and accepts the newer one" do
        newer_token = recipient.generate_key_update_token!

        expect_unchanged { submit(token: raw_token) }
        expect(response).to have_http_status(:not_found)
        expect(error).to eq("This key update link is not valid. It may have been used already or replaced by a newer one.")

        submit(token: newer_token)
        expect(response).to have_http_status(:ok)
      end

      # A retry after a lost response, or a second tab, must not tell a
      # recipient whose key was updated that it failed.
      it "works once, and says so again to a second submission without changing anything" do
        submit
        expect(response).to have_http_status(:ok)
        after_first = stored_state(recipient)

        [ submission, submission(public_key_b64u: random_b64u(1216)) ].each do |params|
          post key_update_path(token: raw_token), params: params, as: :json

          expect(response).to have_http_status(:ok)
          expect(JSON.parse(response.body)).to eq("success" => true, "already_updated" => true)
          expect(stored_state(recipient)).to eq(after_first)
        end
        expect(AuditLog.for_action("recipient_key_updated").count).to eq(1)
      end

      it "cannot change anything once spent, even if the key were version 1 again" do
        version1 = stored_state(recipient)
        submit
        expect(response).to have_http_status(:ok)

        # Put back every version 1 row as it was, so that only the link can
        # stop a fully valid submission.
        recipient.recipient_key.update_columns(version1[:key].slice("key_version", "public_key_b64u"))
        version1[:envelopes].each do |row|
          MessageRecipient.where(id: row["id"])
                          .update_all(row.slice("encrypted_msg_key_b64u", "envelope_algo", "envelope_version"))
        end
        spent = stored_state(recipient)
        expect(spent.except(:token_digest)).to eq(version1.except(:token_digest))

        submit
        expect(response).to have_http_status(:gone)
        expect(stored_state(recipient)).to eq(spent)

        get key_update_path(token: raw_token)
        expect(flash[:alert]).to eq("This link has expired. Ask the sender for a new one.")
      end

      it "is spent even when the recipient's own row would fail today's validations" do
        recipient.update_columns(passphrase_hint: "h" * 300)
        expect(recipient.reload).not_to be_valid

        submit

        expect(response).to have_http_status(:ok)
        expect(recipient.reload.recipient_key.key_version).to eq(2)
        expect(recipient.key_update_valid?).to be(false)
        expect(recipient.passphrase_hint.length).to eq(300)
      end

      it "answers success for a committed update even if the audit log fails" do
        allow(AuditLog).to receive(:log).and_call_original
        allow(AuditLog).to receive(:log).with(hash_including(action: "recipient_key_updated")).and_raise(ActiveRecord::StatementInvalid)

        submit

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)).to eq("success" => true)
        expect(recipient.reload.recipient_key.key_version).to eq(2)
      end

      it "refuses while the author's account is delivered" do
        author.update!(state: :delivered, delivered_at: Time.current)

        expect_unchanged { submit }
        expect(response).to have_http_status(:forbidden)
      end

      it "answers like an invalid link when the author removed the recipient meanwhile" do
        allow_any_instance_of(Recipient).to receive(:apply_key_update!).and_wrap_original do |original, **kwargs|
          Recipient.find(recipient.id).destroy!
          original.call(**kwargs)
        end

        submit

        expect(response).to have_http_status(:not_found)
        expect(error).to eq("This key update link is not valid. It may have been used already or replaced by a newer one.")
        expect(Recipient.exists?(recipient.id)).to be(false)
      end

      it "changes nothing for a recipient who already has a version 2 key" do
        recipient.recipient_key.update_columns(key_version: 2, public_key_b64u: random_b64u(1216))
        before = stored_state(recipient)

        submit
        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)).to eq("success" => true, "already_updated" => true)
        expect(stored_state(recipient)).to eq(before)
        expect(AuditLog.for_action("recipient_key_updated")).to be_empty
      end
    end

    describe "the new key" do
      it "refuses a version 1 public key" do
        expect_unchanged do
          submit(public_key_b64u: random_b64u(32), key_version: 1)
          expect(response).to have_http_status(:unprocessable_content)
          expect(error).to eq("Unsupported key version. Please reload the page and try again.")

          submit(public_key_b64u: random_b64u(32), key_version: 2)
          expect(response).to have_http_status(:unprocessable_content)
          expect(error).to eq(
            "Your key could not be updated, and nothing was changed. Please let #{author.email} know: " \
            "Public key b64u must be 1216 bytes, base64url encoded without padding"
          )
        end
      end

      it "refuses a missing or unknown version" do
        expect_unchanged do
          [ nil, 3, "two" ].each do |key_version|
            submit(key_version: key_version)
            expect(response).to have_http_status(:unprocessable_content)
          end
        end
      end

      it "refuses a version 2 key of the wrong size or encoding" do
        expect_unchanged do
          [ random_b64u(1215), random_b64u(1217), "#{random_b64u(1216)}=", "not base64!" ].each do |key|
            submit(public_key_b64u: key)
            expect(response).to have_http_status(:unprocessable_content)
          end
        end
      end

      it "refuses without proof of the version 1 private key" do
        someone_else = OpenSSL::PKey.generate_key("X25519")
        other_link_digest = Digest::SHA256.hexdigest("another link")

        envelopes = rewrapped

        expect_unchanged do
          [
            nil,
            random_b64u(32),
            proof_for(new_public_key_b64u, envelopes, private_key: someone_else),
            proof_for(new_public_key_b64u, envelopes, token_digest: other_link_digest),
            # A proof made for another new key cannot carry this one.
            proof_for(random_b64u(1216), envelopes)
          ].each do |proof|
            submit(envelopes: envelopes, proof_b64u: proof)
            expect(response).to have_http_status(:unprocessable_content)
          end
        end
        # nil is malformed and refused before the proof is checked.
        expect(refusal_reasons).to eq([ "proof_invalid" ] * 4)
      end

      it "refuses a proof in the layout before the envelopes were bound into it" do
        envelopes = rewrapped
        challenge = Base64.urlsafe_decode64(KeyUpdateProof.challenge_b64u(recipient.reload.key_update_token_digest))
        shared = old_private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
        old_layout = b64u(OpenSSL::Digest::SHA256.digest(
          "lastsignal:key-update-proof:v1".b + challenge + old_private_key.raw_public_key +
            Base64.urlsafe_decode64(new_public_key_b64u) + shared
        ))

        expect_unchanged { submit(envelopes: envelopes, proof_b64u: old_layout) }
        expect(refusal_reasons).to eq([ "proof_invalid" ])
      end
    end

    # The proof covers the envelopes: a captured request (a refused one,
    # say, recorded by a proxy) cannot carry other envelopes.
    describe "a captured submission replayed with other envelopes" do
      let(:captured) { submission }

      def replay(envelopes)
        post key_update_path(token: raw_token), params: captured.merge(envelopes: envelopes), as: :json
      end

      it "is refused with other new bytes in one envelope" do
        tampered = captured[:envelopes].map(&:dup)
        tampered[1][:encrypted_msg_key_b64u] = random_b64u(1192)

        expect_unchanged { replay(tampered) }
        expect(response).to have_http_status(:unprocessable_content)
        expect(refusal_reasons).to eq([ "proof_invalid" ])
      end

      it "is refused with another previous envelope" do
        tampered = captured[:envelopes].map(&:dup)
        tampered[0][:previous_encrypted_msg_key_b64u] = random_b64u(80)

        expect_unchanged { replay(tampered) }
        expect(refusal_reasons).to eq([ "proof_invalid" ])
      end

      it "is refused with another set of ids" do
        envelopes = captured[:envelopes]
        extra = create(:message_recipient, recipient: recipient, message: create(:message, user: author))

        expect_unchanged do
          replay(envelopes.first(1))
          replay(envelopes + rewrapped([ extra ]))
        end
        expect(refusal_reasons).to eq([ "proof_invalid" ] * 2)
      end

      it "is refused with an envelope that does not decode" do
        tampered = captured[:envelopes].map(&:dup)
        tampered[0][:encrypted_msg_key_b64u] = "not base64!"

        expect_unchanged { replay(tampered) }
        expect(response).to have_http_status(:unprocessable_content)
        expect(refusal_reasons).to eq([ "proof_invalid" ])
      end

      it "is accepted with the same envelopes in another order" do
        replay(captured[:envelopes].reverse)

        expect(response).to have_http_status(:ok)
        expect(recipient.reload.recipient_key.key_version).to eq(2)
      end
    end

    describe "the envelopes" do
      it "refuses a subset of the recipient's envelopes" do
        expect_unchanged { submit(envelopes: rewrapped.first(1)) }
        expect(response).to have_http_status(:conflict)
        expect(error).to eq("Your messages changed while this page was open. Please reload the page and enter your passphrase again.")
      end

      it "refuses no envelopes for a recipient who has some" do
        expect_unchanged { submit(envelopes: []) }
        expect(response).to have_http_status(:conflict)
      end

      it "refuses a superset with another recipient's envelope, of the same author or another" do
        same_author = create(:message_recipient, message: first_message,
                                                 recipient: create(:recipient, :accepted, user: author, key_version: 1))
        other_author = create(:message_recipient, recipient: create(:recipient, :accepted, key_version: 1))

        [ same_author, other_author ].each do |foreign|
          before = foreign.attributes
          expect_unchanged { submit(envelopes: rewrapped + rewrapped([ foreign ])) }
          expect(response).to have_http_status(:conflict)
          expect(foreign.reload.attributes).to eq(before)
        end
      end

      it "refuses another recipient's envelope in place of one of the recipient's" do
        foreign = create(:message_recipient, message: second_message,
                                             recipient: create(:recipient, :accepted, user: author, key_version: 1))
        before = foreign.attributes

        expect_unchanged { submit(envelopes: rewrapped([ first_envelope, foreign ])) }
        expect(response).to have_http_status(:conflict)
        expect(foreign.reload.attributes).to eq(before)
      end

      it "refuses the same envelope twice" do
        expect_unchanged { submit(envelopes: rewrapped([ first_envelope, first_envelope ])) }
        expect(response).to have_http_status(:conflict)
      end

      it "refuses an envelope the author replaced since the page was served" do
        envelopes = rewrapped
        first_envelope.update_columns(encrypted_msg_key_b64u: random_b64u(80))

        expect_unchanged { submit(envelopes: envelopes) }
        expect(response).to have_http_status(:conflict)
      end

      it "refuses the version 1 envelopes sent back" do
        sent_back = recipient.message_recipients.order(:id).map do |mr|
          mr.slice(:id, :encrypted_msg_key_b64u, :envelope_algo, :envelope_version).symbolize_keys
            .merge(previous_encrypted_msg_key_b64u: mr.encrypted_msg_key_b64u)
        end

        expect_unchanged do
          submit(envelopes: sent_back)
          expect(response).to have_http_status(:unprocessable_content)

          # Labelled version 2 but still a sealed box.
          submit(envelopes: sent_back.map { |e| e.merge(envelope_version: 2) })
          expect(response).to have_http_status(:unprocessable_content)

          submit(envelopes: sent_back.map { |e| e.merge(envelope_version: 2, envelope_algo: "xwing_xchacha20poly1305") })
          expect(response).to have_http_status(:unprocessable_content)
        end
      end

      it "refuses envelopes of the wrong size, algorithm or encoding" do
        expect_unchanged do
          [
            { encrypted_msg_key_b64u: random_b64u(1191) },
            { encrypted_msg_key_b64u: random_b64u(1193) },
            { encrypted_msg_key_b64u: random_b64u(80) },
            { encrypted_msg_key_b64u: "#{random_b64u(1191)}==" },
            { envelope_algo: "crypto_box_seal" },
            { envelope_version: 3 }
          ].each do |change|
            envelopes = rewrapped
            envelopes[1] = envelopes[1].merge(change)

            submit(envelopes: envelopes)
            expect(response).to have_http_status(:unprocessable_content), "accepted #{change.keys}"
          end
        end
      end

      it "refuses malformed envelopes" do
        expect_unchanged do
          [
            "not a list",
            { id: first_envelope.id },
            rewrapped.map { |e| e.merge(id: e[:id].to_s) },
            rewrapped.map { |e| e.merge(envelope_version: "2") },
            rewrapped.map { |e| e.except(:previous_encrypted_msg_key_b64u) },
            rewrapped.map { |e| e.merge(encrypted_msg_key_b64u: nil) },
            [ "x" ]
          ].each do |envelopes|
            submit(envelopes: envelopes)
            expect(response).to have_http_status(:unprocessable_content)
            expect(error).to eq("Missing or malformed parameters.")
          end
        end
      end
    end

    # Under SQLite each transaction takes the write lock as it begins, so
    # another write can only land before the update's transaction or after
    # it. These put one just before it, after the controller loaded the
    # recipient: the update must judge by what is stored then.
    describe "racing writes" do
      def before_the_update(&write)
        done = false
        allow_any_instance_of(Recipient).to receive(:apply_key_update!).and_wrap_original do |original, **kwargs|
          unless done
            done = true
            write.call
          end
          original.call(**kwargs)
        end
      end

      it "refuses when the author saved one of the messages meanwhile" do
        envelopes = rewrapped
        edited = nil
        before_the_update do
          first_message.update_encrypted(
            label: "Edited", ciphertext_b64u: random_b64u(64), nonce_b64u: random_b64u(24),
            recipient_envelopes: [ { recipient_id: recipient.id, encrypted_msg_key_b64u: random_b64u(80),
                                     envelope_algo: "crypto_box_seal", envelope_version: 1 } ]
          )
          edited = stored_state(recipient)
        end

        submit(envelopes: envelopes)

        expect(response).to have_http_status(:conflict)
        expect(edited[:envelopes].map { |e| e["id"] }).not_to include(first_envelope.id)
        expect(stored_state(recipient)).to eq(edited)
        expect(edited[:key]["key_version"]).to eq(1)
      end

      it "refuses when the author added a message for the recipient meanwhile" do
        envelopes = rewrapped
        before_the_update { create(:message_recipient, message: create(:message, user: author), recipient: recipient) }

        submit(envelopes: envelopes)
        expect(response).to have_http_status(:conflict)
        expect(recipient.reload.recipient_key.key_version).to eq(1)
      end

      it "refuses a link the author replaced meanwhile" do
        before_the_update { Recipient.find(recipient.id).generate_key_update_token! }

        submit

        expect(response).to have_http_status(:gone)
        expect(recipient.reload.recipient_key.key_version).to eq(1)
        expect(recipient.key_update_valid?).to be(true)
      end

      it "lets only the first of two submissions through" do
        recipient.message_recipients.destroy_all
        first_key = random_b64u(1216)
        before_the_update do
          Recipient.find(recipient.id).apply_key_update!(
            raw_token: raw_token, public_key_b64u: first_key, key_version: 2,
            proof_b64u: proof_for(first_key, []), envelopes: []
          )
        end

        submit(envelopes: [])

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)).to eq("success" => true, "already_updated" => true)
        expect(recipient.reload.recipient_key.public_key_b64u).to eq(first_key)
      end

      it "lets only the first of two submissions through, with envelopes" do
        first_envelopes = rewrapped
        first_key = random_b64u(1216)
        before_the_update do
          Recipient.find(recipient.id).apply_key_update!(
            raw_token: raw_token, public_key_b64u: first_key, key_version: 2,
            proof_b64u: proof_for(first_key, first_envelopes), envelopes: first_envelopes
          )
        end

        submit

        expect(JSON.parse(response.body)).to eq("success" => true, "already_updated" => true)
        expect(recipient.reload.recipient_key.public_key_b64u).to eq(first_key)
        expect(recipient.message_recipients.order(:id).map(&:encrypted_msg_key_b64u))
          .to eq(first_envelopes.map { |e| e[:encrypted_msg_key_b64u] })
      end
    end

    # The last check before the commit: should the set check ever let a row
    # through untouched, the update is rolled back, not committed half-way.
    it "refuses and rolls back if a row would keep its version 1 envelope" do
      allow_any_instance_of(Recipient).to receive(:same_envelopes?).and_return(true)

      expect_unchanged { submit(envelopes: rewrapped.first(1)) }

      expect(response).to have_http_status(:internal_server_error)
      expect(error).to eq("Your key could not be updated. Nothing was changed. Please try again later.")
      expect(refusal_reasons).to eq([ "incomplete" ])
    end

    it "is rate limited by IP" do
      # The counters start again at each new period of the clock
      freeze_time
      original_store = Rack::Attack.cache.store
      Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new

      10.times do
        post key_update_path(token: "invalid"), params: {}, as: :json
        expect(response).to have_http_status(:not_found)
      end

      expect_unchanged { submit }
      expect(response).to have_http_status(:too_many_requests)
    ensure
      Rack::Attack.cache.store = original_store
    end

    # The key and every envelope are written in one transaction: a failure
    # half-way leaves the recipient exactly as before.
    it "changes nothing when writing a later envelope fails" do
      writes = 0
      allow_any_instance_of(MessageRecipient).to receive(:update!).and_wrap_original do |original, *args, **kwargs|
        writes += 1
        raise ActiveRecord::RecordInvalid.new(original.receiver) if writes == 2

        original.call(*args, **kwargs)
      end

      expect_unchanged { submit }
      expect(writes).to eq(2)
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  # After the update the author's message form seals to the new key; a form
  # opened before it still holds the old key and is refused.
  describe "messages saved after the update" do
    before do
      submit
      expect(response).to have_http_status(:ok)
      sign_in_as(author)
    end

    def save_message(envelope_algo:, envelope_version:, bytes:)
      patch message_path(first_message), params: {
        label: "Edited",
        ciphertext_b64u: random_b64u(64),
        nonce_b64u: random_b64u(24),
        recipient_envelopes: [ { recipient_id: recipient.id, encrypted_msg_key_b64u: random_b64u(bytes),
                                 envelope_algo: envelope_algo, envelope_version: envelope_version, delivery_delay_days: 0 } ]
      }, as: :json
    end

    it "refuses a version 1 envelope from a form opened before the update" do
      before = stored_state(recipient)
      save_message(envelope_algo: "crypto_box_seal", envelope_version: 1, bytes: 80)

      expect(response).to have_http_status(:unprocessable_content)
      expect(error).to start_with(
        "The encryption key of #{recipient.name} changed after this page was opened, so the message was not saved. " \
        "Copy your text, reload the page and save again."
      )
      expect(error).to include("Envelope version must match the recipient's key version (2)")
      expect(stored_state(recipient)[:envelopes]).to eq(before[:envelopes])
    end

    it "accepts a version 2 envelope" do
      save_message(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2, bytes: 1192)

      expect(response).to have_http_status(:ok)
      expect(first_message.reload.message_recipients.sole).to have_attributes(envelope_version: 2, recipient_id: recipient.id)
    end
  end
end
