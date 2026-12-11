# frozen_string_literal: true

require "rails_helper"

RSpec.describe Message, type: :model do
  describe "validations" do
    it { should validate_presence_of(:ciphertext_b64u) }
    it { should validate_presence_of(:nonce_b64u) }
    it { should validate_presence_of(:aead_algo) }
    it { should validate_presence_of(:payload_version) }
    it { should validate_numericality_of(:payload_version).only_integer.is_greater_than(0) }
  end

  describe "limits" do
    def b64u(bytes)
      Base64.urlsafe_encode64(SecureRandom.random_bytes(bytes), padding: false)
    end

    let(:user) { create(:user) }
    let(:max_ciphertext) { AppConfig.message_max_bytes + described_class::TAG_BYTES }

    it "takes a message at the limit, and refuses one byte more" do
      expect(build(:message, user: user, ciphertext_b64u: b64u(max_ciphertext))).to be_valid

      over = build(:message, user: user, ciphertext_b64u: b64u(max_ciphertext + 1))
      expect(over).not_to be_valid
      expect(over.errors[:base]).to include("The message is too long: at most 64 KB of text.")
    end

    it "refuses a value far over the limit without decoding it" do
      huge = "A" * 10_000_000
      message = build(:message, user: user, ciphertext_b64u: huge)
      allow(Base64).to receive(:urlsafe_decode64).and_call_original
      expect(Base64).not_to receive(:urlsafe_decode64).with(huge)

      expect(message).not_to be_valid
      expect(message.errors[:base]).to include("The message is too long: at most 64 KB of text.")
    end

    it "refuses a ciphertext that is not base64url, or too short to hold the tag" do
      [ "not base64url!", "abcde", b64u(described_class::TAG_BYTES) ].each do |value|
        expect(build(:message, user: user, ciphertext_b64u: value).tap(&:validate).errors[:ciphertext_b64u]).to be_present
      end
    end

    it "takes a nonce of 24 bytes only" do
      expect(build(:message, user: user, nonce_b64u: b64u(23))).not_to be_valid
      expect(build(:message, user: user, nonce_b64u: b64u(24))).to be_valid
    end

    it "takes a label of 100 characters at most" do
      expect(build(:message, user: user, label: "x" * 100)).to be_valid
      expect(build(:message, user: user, label: "x" * 101)).not_to be_valid
    end

    it "takes 100 messages per account, and still lets them be edited" do
      stub_const("AppConfig::MESSAGES_PER_USER_MAX", 2)
      first = create(:message, user: user)
      create(:message, user: user)

      extra = build(:message, user: user)
      expect(extra).not_to be_valid
      expect(extra.errors[:base]).to include("An account can hold at most 2 messages.")
      expect(build(:message)).to be_valid
      expect(first.update(label: "Edited")).to be(true)
    end
  end

  describe "associations" do
    it { should belong_to(:user) }
    it { should have_many(:message_recipients).dependent(:destroy) }
    it { should have_many(:recipients).through(:message_recipients) }
  end

  describe "scopes" do
    describe ".with_recipients" do
      it "eager loads message_recipients and recipients" do
        message = create(:message, :with_recipient)

        # Should not trigger additional queries
        loaded = Message.with_recipients.find(message.id)
        expect(loaded.message_recipients).to be_loaded
      end
    end
  end

  describe ".create_encrypted" do
    let(:user) { create(:user) }
    let(:recipient) { create(:recipient, :accepted, user: user) }
    let(:ciphertext) { Base64.urlsafe_encode64(SecureRandom.random_bytes(64), padding: false) }
    let(:nonce) { Base64.urlsafe_encode64(SecureRandom.random_bytes(24), padding: false) }
    let(:encrypted_key) { Base64.urlsafe_encode64(SecureRandom.random_bytes(1192), padding: false) }

    let(:recipient_envelopes) do
      [ {
        recipient_id: recipient.id,
        encrypted_msg_key_b64u: encrypted_key,
        envelope_algo: "xwing_xchacha20poly1305",
        envelope_version: 2
      } ]
    end

    it "creates a message" do
      expect {
        Message.create_encrypted(
          user: user,
          label: "Test Message",
          ciphertext_b64u: ciphertext,
          nonce_b64u: nonce,
          recipient_envelopes: recipient_envelopes
        )
      }.to change(Message, :count).by(1)
    end

    it "creates message_recipients" do
      expect {
        Message.create_encrypted(
          user: user,
          label: "Test Message",
          ciphertext_b64u: ciphertext,
          nonce_b64u: nonce,
          recipient_envelopes: recipient_envelopes
        )
      }.to change(MessageRecipient, :count).by(1)
    end

    it "returns the created message" do
      message = Message.create_encrypted(
        user: user,
        label: "Test Message",
        ciphertext_b64u: ciphertext,
        nonce_b64u: nonce,
        recipient_envelopes: recipient_envelopes
      )

      expect(message).to be_a(Message)
      expect(message).to be_persisted
      expect(message.label).to eq("Test Message")
    end

    it "uses default algorithm values" do
      message = Message.create_encrypted(
        user: user,
        label: "Test",
        ciphertext_b64u: ciphertext,
        nonce_b64u: nonce,
        recipient_envelopes: recipient_envelopes
      )

      expect(message.aead_algo).to eq("xchacha20poly1305_ietf")
      expect(message.payload_version).to eq(1)
    end
  end

  describe "#update_encrypted" do
    let(:user) { create(:user) }
    let(:recipient1) { create(:recipient, :accepted, user: user) }
    let(:recipient2) { create(:recipient, :accepted, user: user) }
    let(:message) { create(:message, user: user) }

    before do
      create(:message_recipient, message: message, recipient: recipient1)
    end

    let(:new_ciphertext) { Base64.urlsafe_encode64(SecureRandom.random_bytes(64), padding: false) }
    let(:new_nonce) { Base64.urlsafe_encode64(SecureRandom.random_bytes(24), padding: false) }
    let(:encrypted_key) { Base64.urlsafe_encode64(SecureRandom.random_bytes(1192), padding: false) }

    it "updates message content" do
      message.update_encrypted(
        label: "Updated Label",
        ciphertext_b64u: new_ciphertext,
        nonce_b64u: new_nonce,
        recipient_envelopes: [ {
          recipient_id: recipient2.id,
          encrypted_msg_key_b64u: encrypted_key,
          envelope_algo: "xwing_xchacha20poly1305",
          envelope_version: 2
        } ]
      )

      message.reload
      expect(message.label).to eq("Updated Label")
      expect(message.ciphertext_b64u).to eq(new_ciphertext)
    end

    it "replaces recipients" do
      message.update_encrypted(
        label: "Updated",
        ciphertext_b64u: new_ciphertext,
        nonce_b64u: new_nonce,
        recipient_envelopes: [ {
          recipient_id: recipient2.id,
          encrypted_msg_key_b64u: encrypted_key,
          envelope_algo: "xwing_xchacha20poly1305",
          envelope_version: 2
        } ]
      )

      expect(message.recipients).to contain_exactly(recipient2)
    end

    it "re-seals to a recipient who still has a version 1 key" do
      v1_recipient = create(:recipient, :accepted, user: user, key_version: 1)
      stored_v1_message = create(:message, user: user)
      create(:message_recipient, message: stored_v1_message, recipient: v1_recipient)

      stored_v1_message.update_encrypted(
        label: "Edited",
        ciphertext_b64u: new_ciphertext,
        nonce_b64u: new_nonce,
        recipient_envelopes: [ {
          recipient_id: v1_recipient.id,
          encrypted_msg_key_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(80), padding: false),
          envelope_algo: "crypto_box_seal",
          envelope_version: 1
        } ]
      )

      expect(stored_v1_message.message_recipients.reload.pluck(:envelope_algo, :envelope_version))
        .to eq([ [ "crypto_box_seal", 1 ] ])
    end
  end

  describe "envelopes for recipients with different key versions" do
    let(:user) { create(:user) }
    let(:v1_recipient) { create(:recipient, :accepted, user: user, key_version: 1) }
    let(:v2_recipient) { create(:recipient, :accepted, user: user) }

    def envelope(recipient, version, bytes: MessageRecipient::ENVELOPE_FORMATS.fetch(version)[:bytes])
      {
        recipient_id: recipient.id,
        encrypted_msg_key_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(bytes), padding: false),
        envelope_algo: MessageRecipient::ENVELOPE_FORMATS.fetch(version)[:algo],
        envelope_version: version
      }
    end

    def create_message(envelopes)
      Message.create_encrypted(
        user: user,
        label: "Both",
        ciphertext_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(64), padding: false),
        nonce_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(24), padding: false),
        recipient_envelopes: envelopes
      )
    end

    it "stores each recipient's envelope in the format of their key" do
      message = create_message([ envelope(v1_recipient, 1), envelope(v2_recipient, 2) ])

      expect(message.message_recipients.order(:recipient_id).pluck(:recipient_id, :envelope_algo, :envelope_version)).to eq([
        [ v1_recipient.id, "crypto_box_seal", 1 ],
        [ v2_recipient.id, "xwing_xchacha20poly1305", 2 ]
      ])
    end

    it "refuses the whole message if one envelope does not match its recipient's key" do
      envelopes = [ envelope(v1_recipient, 1), envelope(v2_recipient, 1, bytes: 80) ]

      expect { create_message(envelopes) }
        .to raise_error(ActiveRecord::RecordInvalid, /Envelope version must match the recipient's key version \(2\)/)
      expect(Message.count).to eq(0)
      expect(MessageRecipient.count).to eq(0)
    end
  end

  describe "#delivery_payload_for" do
    let(:user) { create(:user) }
    let(:recipient) { create(:recipient, :accepted, user: user) }
    let(:message) { create(:message, user: user) }
    let!(:message_recipient) { create(:message_recipient, message: message, recipient: recipient) }

    it "returns payload hash for valid recipient" do
      payload = message.delivery_payload_for(recipient)

      expect(payload).to include(
        :ciphertext_b64u,
        :nonce_b64u,
        :aead_algo,
        :payload_version,
        :encrypted_msg_key_b64u,
        :envelope_algo,
        :kdf_salt_b64u,
        :kdf_params
      )
    end

    it "returns nil for non-recipient" do
      other_recipient = create(:recipient, :accepted)
      payload = message.delivery_payload_for(other_recipient)
      expect(payload).to be_nil
    end

    it "returns nil for recipient without key" do
      recipient_without_key = create(:recipient, user: user)
      payload = message.delivery_payload_for(recipient_without_key)
      expect(payload).to be_nil
    end
  end
end
