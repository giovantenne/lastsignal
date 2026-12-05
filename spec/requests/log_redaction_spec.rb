# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tokens in the logs", type: :request do
  include ActiveJob::TestHelper

  let(:user) { create(:user) }

  describe "request log" do
    it "does not log the magic link token when the link is opened" do
      _record, raw_token = MagicLinkToken.generate_for(user)

      log = capture_log { get verify_magic_link_path(token: raw_token) }

      expect(response).to have_http_status(:ok).or have_http_status(:found)
      expect(log).to include('Started GET "/auth/verify/[FILTERED]"')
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

    it "still logs ordinary paths as they are" do
      log = capture_log { get login_path }

      expect(log).to include('Started GET "/auth/login"')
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
