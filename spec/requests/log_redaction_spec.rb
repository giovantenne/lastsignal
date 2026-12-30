# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tokens in the logs", type: :request do
  include ActiveJob::TestHelper

  let(:user) { create(:user) }

  describe "request log" do
    it "does not log the magic link token when the link is opened" do
      _record, raw_token = MagicLinkToken.generate_for(user)

      log = capture_log do
        get verify_magic_link_path(token: raw_token)
        post complete_magic_link_path(token: raw_token)
      end

      expect(session[:user_id]).to eq(user.id)
      expect(log).to include('Started GET "/auth/verify/[FILTERED]"')
      expect(log).to include('Started POST "/auth/verify/[FILTERED]"')
      expect(log).not_to include(raw_token)
    end

    it "does not log the invite token" do
      recipient = create(:recipient, user: user)
      raw_token = recipient.generate_invite_token!

      log = capture_log { get accept_invite_path(token: raw_token) }

      expect(response).to have_http_status(:ok)
      expect(log).to include('Started GET "/invites/[FILTERED]"')
      expect(log).not_to include(raw_token)
    end

    it "does not log the delivery token, on the page or on the payload request" do
      recipient = create(:recipient, :accepted, user: user)
      _record, raw_token = DeliveryToken.generate_for(recipient)

      log = capture_log do
        get delivery_path(token: raw_token)
        get delivery_payload_path(token: raw_token)
      end

      expect(log).to include('Started GET "/delivery/[FILTERED]"')
      expect(log).to include('Started GET "/delivery/[FILTERED]/payload"')
      expect(log).not_to include(raw_token)
    end

    it "does not log the check-in token" do
      raw_token = SecureRandom.urlsafe_base64(32)

      log = capture_log { get confirm_checkin_path(token: raw_token) }

      expect(log).to include('Started GET "/checkin/confirm/[FILTERED]"')
      expect(log).not_to include(raw_token)
    end

    it "does not log the trusted contact token" do
      contact = create(:trusted_contact, user: user)
      raw_token = contact.generate_token!

      log = capture_log { get trusted_contact_path(token: raw_token) }

      expect(log).to include('Started GET "/trusted_contact/[FILTERED]"')
      expect(log).not_to include(raw_token)
    end

    it "does not log the key update token, nor what the page submits" do
      recipient = create(:recipient, :accepted, user: user, key_version: 1)
      raw_token = recipient.generate_key_update_token!
      submitted = {
        public_key_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(1216), padding: false),
        key_version: 2,
        proof_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(32), padding: false),
        envelopes: []
      }

      log = capture_log do
        get key_update_path(token: raw_token)
        post key_update_path(token: raw_token), params: submitted, as: :json
      end

      expect(response).to have_http_status(:unprocessable_content)
      expect(log).to include('Started GET "/key_update/[FILTERED]"')
      expect(log).to include('Started POST "/key_update/[FILTERED]"')
      expect(log).to include('"proof_b64u" => "[FILTERED]"')
      expect(log).not_to include(raw_token)
      expect(log).not_to include(submitted[:proof_b64u])
      expect(log).not_to include(submitted[:public_key_b64u])
    end

    # The unlock proof, with the page's salt and challenge, tests passphrase
    # guesses; the envelopes it returns are not logged either.
    it "does not log the key update token or the unlock proof" do
      private_key = OpenSSL::PKey.generate_key("X25519")
      recipient = create(:recipient, :accepted, user: user, key_version: 1)
      recipient.recipient_key.update_columns(public_key_b64u: Base64.urlsafe_encode64(private_key.raw_public_key, padding: false))
      envelope = create(:message_recipient, recipient: recipient, message: create(:message, user: user))
      raw_token = recipient.generate_key_update_token!
      challenge = Base64.urlsafe_decode64(KeyUpdateProof.challenge_b64u(recipient.key_update_token_digest))
      shared = private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
      proof = Base64.urlsafe_encode64(OpenSSL::Digest::SHA256.digest(
        "lastsignal:key-update-unlock:v1".b + challenge + private_key.raw_public_key + shared
      ), padding: false)
      wrong_proof = Base64.urlsafe_encode64(SecureRandom.random_bytes(32), padding: false)

      log = capture_log do
        post unlock_key_update_path(token: raw_token), params: { proof_b64u: wrong_proof }, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        post unlock_key_update_path(token: raw_token), params: { proof_b64u: proof }, as: :json
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(envelope.encrypted_msg_key_b64u)
      end

      expect(log.scan('Started POST "/key_update/[FILTERED]/unlock"').size).to eq(2)
      expect(log).to include('"proof_b64u" => "[FILTERED]"')
      expect(log).not_to include(raw_token)
      expect(log).not_to include(proof)
      expect(log).not_to include(wrong_proof)
      expect(log).not_to include(envelope.encrypted_msg_key_b64u)
    end

    it "still logs ordinary paths as they are" do
      log = capture_log do
        get login_path
        get "//auth/login"
      end

      expect(log).to include('Started GET "/auth/login"')
      expect(log).to include('Started GET "//auth/login"')
    end
  end

  # Rails serves a link with repeated slashes like the link itself, and
  # refuses one with another verb, an extra segment or a parameter that does
  # not decode with an error whose message quotes what was asked for.
  describe "token links spelled differently" do
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }

    it "does not log the key update token of a link opened with repeated slashes" do
      recipient = create(:recipient, :accepted, user: user, key_version: 1)
      raw_token = recipient.generate_key_update_token!

      log = capture_log do
        get "//key_update/#{raw_token}"
        expect(response).to have_http_status(:ok)
        get "/key_update//#{raw_token}"
        expect(response).to have_http_status(:ok)
      end

      expect(log.scan('Started GET "/key_update/[FILTERED]"').size).to eq(2)
      expect(log).not_to include(raw_token)
    end

    LogRedaction::TOKEN_PATH_PREFIXES.each do |prefix|
      describe "under #{prefix}" do
        let(:link) { "#{prefix}/#{raw_token}" }

        it "does not log the token for any verb, extra segment or repeated slash" do
          spellings = [
            link, "#{link}/", "#{link}/extra", "#{link}/extra/more", "#{link}.", "#{link}.a.b", "#{link}.json",
            "/#{link}", "#{prefix}//#{raw_token}", "#{prefix.sub(%r{(?<=.)/}, '//')}///#{raw_token}//extra"
          ]

          log = capture_log do
            %w[GET HEAD POST PUT PATCH DELETE OPTIONS].each do |verb|
              spellings.each { |path| process(verb.downcase.to_sym, path) }
            end
          end

          expect(log).not_to include(raw_token)
          expect(log).to include(%(Started PUT "#{prefix}/[FILTERED]"))
          expect(log).to include(%(ActionController::RoutingError for PUT "#{prefix}/[FILTERED]"))
          expect(log).to include(%(ActionController::RoutingError for GET "#{prefix}/[FILTERED]/extra"))
        end

        it "does not log a token followed by bytes that do not decode" do
          log = capture_log { get "#{link}%FF" }

          expect(response).to have_http_status(:bad_request)
          expect(log).not_to include(raw_token)
          expect(log).to include(%(ActionController::BadRequest for GET "#{prefix}/[FILTERED]"))
        end
      end
    end

    it "still logs the message of an error anywhere else" do
      log = capture_log { get "/no/such/page" }

      expect(log).to include('ActionController::RoutingError (No route matches [GET] "/no/such/page")')
    end
  end

  describe "mail job log" do
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }

    def log_of_enqueue_and_delivery
      capture_log { perform_enqueued_jobs { yield.deliver_later } }
    end

    it "logs the job but not its arguments" do
      log = log_of_enqueue_and_delivery { AuthMailer.magic_link(user, raw_token) }

      expect(log).to include("Enqueued ActionMailer::MailDeliveryJob")
      expect(log).to include("Performing ActionMailer::MailDeliveryJob")
      expect(log).not_to include("with arguments")
    end

    it "does not log the magic link token" do
      log = log_of_enqueue_and_delivery { AuthMailer.magic_link(user, raw_token) }

      expect(log).not_to include(raw_token)
    end

    it "does not log the invite token" do
      recipient = create(:recipient, user: user)

      log = log_of_enqueue_and_delivery { RecipientMailer.invite(recipient, raw_token) }

      expect(log).not_to include(raw_token)
    end

    it "does not log the delivery token" do
      recipient = create(:recipient, :accepted, user: user)

      log = log_of_enqueue_and_delivery { RecipientMailer.delivery(recipient, raw_token, 1) }

      expect(log).not_to include(raw_token)
    end

    it "does not log the check-in token" do
      log = log_of_enqueue_and_delivery do
        CheckinMailer.reminder(user, raw_token, attempt_number: 1, attempt_total: 3)
      end

      expect(log).not_to include(raw_token)
    end

    it "does not log the trusted contact token" do
      contact = create(:trusted_contact, user: user)

      log = log_of_enqueue_and_delivery { TrustedContactMailer.ping(contact, raw_token) }

      expect(log).not_to include(raw_token)
    end
  end

  describe "queue storage" do
    it "does not keep finished jobs, whose arguments hold raw tokens" do
      expect(SolidQueue.preserve_finished_jobs?).to be(false)
    end
  end
end
