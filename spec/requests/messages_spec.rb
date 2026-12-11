# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Messages", type: :request do
  let(:user) { create(:user) }
  let!(:recipient) { create(:recipient, :accepted, user: user) }

  before { sign_in_as(user) }

  describe "GET /messages" do
    it "lists user's messages" do
      message = create(:message, user: user, label: "Test Message")
      other_message = create(:message, label: "Other Message")

      get messages_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Test Message")
      expect(response.body).not_to include("Other Message")
    end

    context "when not authenticated" do
      it "redirects to login" do
        delete logout_path
        get messages_path
        expect(response).to redirect_to(login_path)
      end
    end
  end

  describe "GET /messages/new" do
    it "says when the account holds as many messages as it may" do
      stub_const("AppConfig::MESSAGES_PER_USER_MAX", 1)
      create(:message, user: user)

      get new_message_path

      expect(response.body).to include("This account holds 1 messages, the most it may.")
    end

    it "renders new message form" do
      get new_message_path
      expect(response).to have_http_status(:ok)
    end

    it "only shows recipients with keys" do
      invited_recipient = create(:recipient, user: user, state: "invited")

      get new_message_path

      expect(response.body).to include(recipient.email)
      expect(response.body).not_to include(invited_recipient.email)
    end
  end

  describe "POST /messages" do
    let(:ciphertext) { Base64.urlsafe_encode64(SecureRandom.random_bytes(64), padding: false) }
    let(:nonce) { Base64.urlsafe_encode64(SecureRandom.random_bytes(24), padding: false) }
    let(:encrypted_key) { Base64.urlsafe_encode64(SecureRandom.random_bytes(1192), padding: false) }

    let(:valid_params) do
      {
        label: "My Secret Message",
        ciphertext_b64u: ciphertext,
        nonce_b64u: nonce,
        recipient_envelopes: [
          {
            recipient_id: recipient.id,
            encrypted_msg_key_b64u: encrypted_key,
            envelope_algo: "xwing_xchacha20poly1305",
            envelope_version: 2
          }
        ].to_json
      }
    end

    context "with valid params" do
      it "creates a message" do
        expect {
          post messages_path, params: valid_params
        }.to change(Message, :count).by(1)
      end

      it "creates message recipient records" do
        expect {
          post messages_path, params: valid_params
        }.to change(MessageRecipient, :count).by(1)
      end

      it "creates audit log" do
        expect {
          post messages_path, params: valid_params
        }.to change { AuditLog.where(action: "message_created").count }.by(1)
      end

      it "returns JSON success response" do
        post messages_path, params: valid_params

        expect(response).to have_http_status(:ok)
        json = JSON.parse(response.body)
        expect(json["success"]).to be true
        expect(json["redirect_url"]).to eq(messages_path)
      end

      it "resets check-in cycle when first active message is created" do
        user.update!(next_checkin_at: 2.months.ago, checkin_interval_hours: nil)

        travel_to(Time.current) do
          post messages_path, params: valid_params

          expect(user.reload.next_checkin_at).to be_within(1.second)
            .of(Time.current + AppConfig.checkin_default_interval_hours.hours)
          expect(user.reload.state).to eq("active")
        end

        expect(AuditLog.where(action: "checkin_resumed_for_messages", user: user).count).to eq(1)
      end
    end

    context "with invalid params" do
      it "refuses a message over the size limit, and says why" do
        too_long = Base64.urlsafe_encode64(SecureRandom.random_bytes(AppConfig.message_max_bytes + 17), padding: false)

        expect {
          post messages_path, params: valid_params.merge(ciphertext_b64u: too_long)
        }.not_to change(Message, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to include("The message is too long: at most 64 KB of text.")
      end

      it "returns error for missing ciphertext" do
        post messages_path, params: valid_params.except(:ciphertext_b64u)

        expect(response).to have_http_status(:unprocessable_content)
      end
    end

    describe "envelopes by recipient key version" do
      let!(:v1_recipient) { create(:recipient, :accepted, user: user, key_version: 1) }

      def b64u(bytes)
        Base64.urlsafe_encode64(SecureRandom.random_bytes(bytes), padding: false)
      end

      def post_envelopes(*envelopes)
        post messages_path,
             params: { label: "Mixed", ciphertext_b64u: ciphertext, nonce_b64u: nonce, recipient_envelopes: envelopes },
             as: :json
      end

      let(:v2_envelope) do
        { recipient_id: recipient.id, encrypted_msg_key_b64u: b64u(1192),
          envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2 }
      end
      let(:v1_envelope) do
        { recipient_id: v1_recipient.id, encrypted_msg_key_b64u: b64u(80),
          envelope_algo: "crypto_box_seal", envelope_version: 1 }
      end

      it "accepts one message for a version 1 and a version 2 recipient" do
        expect { post_envelopes(v1_envelope, v2_envelope) }.to change(MessageRecipient, :count).by(2)

        expect(response).to have_http_status(:ok)
        expect(MessageRecipient.order(:recipient_id).pluck(:envelope_algo, :envelope_version))
          .to eq([ [ "xwing_xchacha20poly1305", 2 ], [ "crypto_box_seal", 1 ] ])
      end

      it "refuses an envelope version that does not match the recipient's key" do
        [
          v2_envelope.merge(envelope_algo: "crypto_box_seal", envelope_version: 1, encrypted_msg_key_b64u: b64u(80)),
          v1_envelope.merge(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2, encrypted_msg_key_b64u: b64u(1192)),
          # What a message form opened before this change sends: no algorithm or version.
          v2_envelope.except(:envelope_algo, :envelope_version)
        ].each do |envelope|
          expect { post_envelopes(envelope) }.not_to change(Message, :count)

          expect(response).to have_http_status(:unprocessable_content)
          expect(JSON.parse(response.body)["error"]).to match(/must match the recipient's key version/)
        end
      end

      it "tells the author what to do only when the envelope does not match the recipient's key" do
        post_envelopes(v1_envelope.merge(envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2,
                                         encrypted_msg_key_b64u: b64u(1192)))
        expect(JSON.parse(response.body)["error"]).to include("Copy your text, reload the page and save again.")

        post_envelopes(v2_envelope.merge(encrypted_msg_key_b64u: b64u(1191)))
        expect(response).to have_http_status(:unprocessable_content)
        expect(JSON.parse(response.body)["error"]).not_to include("reload the page")
      end

      it "refuses an envelope of the wrong length" do
        [
          v2_envelope.merge(encrypted_msg_key_b64u: b64u(1191)),
          v1_envelope.merge(encrypted_msg_key_b64u: b64u(48))
        ].each do |envelope|
          expect { post_envelopes(envelope) }.not_to change(Message, :count)

          expect(response).to have_http_status(:unprocessable_content)
          expect(JSON.parse(response.body)["error"]).to match(/must be (1192|80) bytes, base64url encoded without padding/)
        end
      end
    end
  end

  describe "PATCH /messages/:id" do
    let!(:v1_recipient) { create(:recipient, :accepted, user: user, key_version: 1) }
    let!(:message) { create(:message, user: user, label: "Stored") }

    before { create(:message_recipient, message: message, recipient: v1_recipient) }

    it "re-saves a message to a recipient who still has a version 1 key" do
      patch message_path(message),
            params: {
              label: "Edited",
              ciphertext_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(64), padding: false),
              nonce_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(24), padding: false),
              recipient_envelopes: [ {
                recipient_id: v1_recipient.id,
                encrypted_msg_key_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(80), padding: false),
                envelope_algo: "crypto_box_seal",
                envelope_version: 1
              } ]
            },
            as: :json

      expect(response).to have_http_status(:ok)
      expect(message.reload.label).to eq("Edited")
      expect(message.message_recipients.pluck(:envelope_algo, :envelope_version)).to eq([ [ "crypto_box_seal", 1 ] ])
    end
  end

  describe "GET /messages/:id" do
    let(:message) { create(:message, user: user) }

    it "shows the message" do
      get message_path(message)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(message.label)
    end

    it "cannot view other user's message" do
      other_message = create(:message)
      get message_path(other_message)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "DELETE /messages/:id" do
    let!(:message) { create(:message, user: user) }

    it "deletes the message" do
      expect {
        delete message_path(message)
      }.to change(Message, :count).by(-1)
    end

    it "creates audit log" do
      expect {
        delete message_path(message)
      }.to change { AuditLog.where(action: "message_deleted").count }.by(1)
    end

    it "redirects to messages list" do
      delete message_path(message)
      expect(response).to redirect_to(messages_path)
    end
  end
end
