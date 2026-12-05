# frozen_string_literal: true

require "rails_helper"

RSpec.describe MessageRecipient, type: :model do
  describe "validations" do
    subject { build(:message_recipient) }

    it { should validate_presence_of(:encrypted_msg_key_b64u) }
    it { should validate_presence_of(:envelope_algo) }
    it { should validate_presence_of(:envelope_version) }
    it { should validate_numericality_of(:envelope_version).only_integer.is_greater_than(0) }

    describe "recipient_has_key validation" do
      it "requires recipient to have accepted and have a key" do
        recipient = create(:recipient, state: "invited")
        mr = build(:message_recipient, recipient: recipient)
        expect(mr).not_to be_valid
        expect(mr.errors[:recipient]).to include("must have accepted invite and registered a public key")
      end

      it "accepts recipient with key" do
        recipient = create(:recipient, :accepted)
        mr = build(:message_recipient, recipient: recipient)
        expect(mr).to be_valid
      end
    end

    describe "envelope format" do
      def b64u(bytes)
        Base64.urlsafe_encode64(SecureRandom.random_bytes(bytes), padding: false)
      end

      def envelope_for(recipient, algo:, version:, value:)
        build(:message_recipient, recipient: recipient, envelope_algo: algo, envelope_version: version,
                                  encrypted_msg_key_b64u: value)
      end

      context "for a recipient with a version 2 key" do
        let(:recipient) { create(:recipient, :accepted) }

        it "accepts a 1192-byte X-Wing envelope" do
          expect(envelope_for(recipient, algo: "xwing_xchacha20poly1305", version: 2, value: b64u(1192))).to be_valid
        end

        it "rejects a sealed box, made for version 1 keys" do
          mr = envelope_for(recipient, algo: "crypto_box_seal", version: 1, value: b64u(80))
          expect(mr).not_to be_valid
          expect(mr.errors[:envelope_version]).to include("must match the recipient's key version (2)")
        end

        it "rejects an envelope of the wrong length" do
          [ 80, 1191, 1193, 1120 ].each do |bytes|
            mr = envelope_for(recipient, algo: "xwing_xchacha20poly1305", version: 2, value: b64u(bytes))
            expect(mr).not_to be_valid
            expect(mr.errors[:encrypted_msg_key_b64u]).to include("must be 1192 bytes, base64url encoded without padding")
          end
        end

        it "rejects an envelope that is not unpadded base64url" do
          [ Base64.strict_encode64("\xFF" * 1192), "#{b64u(1192)}=", "#{b64u(1191)}!" ].each do |value|
            mr = envelope_for(recipient, algo: "xwing_xchacha20poly1305", version: 2, value: value)
            expect(mr).not_to be_valid, "expected #{value[-8..].inspect} to be rejected"
          end
        end

        it "rejects an algorithm that does not belong to the version, or an unknown version" do
          [ [ "crypto_box_seal", 2 ], [ "xwing_xchacha20poly1305", 1 ], [ "xwing_xchacha20poly1305", 3 ] ].each do |algo, version|
            mr = envelope_for(recipient, algo: algo, version: version, value: b64u(1192))
            expect(mr).not_to be_valid
            expect(mr.errors[:envelope_algo]).to include("is not a supported envelope format")
          end
        end
      end

      context "for a recipient who still has a version 1 key" do
        let(:recipient) { create(:recipient, :accepted, key_version: 1) }

        it "accepts an 80-byte sealed box" do
          expect(envelope_for(recipient, algo: "crypto_box_seal", version: 1, value: b64u(80))).to be_valid
        end

        it "rejects an X-Wing envelope" do
          mr = envelope_for(recipient, algo: "xwing_xchacha20poly1305", version: 2, value: b64u(1192))
          expect(mr).not_to be_valid
          expect(mr.errors[:envelope_version]).to include("must match the recipient's key version (1)")
        end

        it "rejects a sealed box of the wrong length" do
          mr = envelope_for(recipient, algo: "crypto_box_seal", version: 1, value: b64u(48))
          expect(mr).not_to be_valid
          expect(mr.errors[:encrypted_msg_key_b64u]).to include("must be 80 bytes, base64url encoded without padding")
        end
      end

      it "does not re-check envelopes already stored" do
        recipient = create(:recipient, :accepted, key_version: 1)
        mr = create(:message_recipient, recipient: recipient, message: create(:message, user: recipient.user))
        mr.update_columns(encrypted_msg_key_b64u: b64u(48))
        # The recipient later moves to a version 2 key.
        recipient.recipient_key.update_columns(key_version: 2, public_key_b64u: b64u(1216))

        mr = MessageRecipient.find(mr.id)
        expect(mr).to be_valid
        expect { mr.update!(delivery_delay_hours: 24) }.not_to raise_error
      end

      # A recipient who moves to a new key re-wraps the envelopes in place:
      # what is written then gets the same checks as a new row.
      describe "an envelope changed on a stored row" do
        let(:recipient) { create(:recipient, :accepted, key_version: 1) }
        let!(:mr) { create(:message_recipient, recipient: recipient, message: create(:message, user: recipient.user)) }

        def move_key_to_version2
          recipient.recipient_key.update_columns(key_version: 2, public_key_b64u: b64u(1216))
        end

        it "accepts an envelope in the format of the recipient's current key" do
          expect(mr.envelope_version).to eq(1)
          move_key_to_version2
          stored = MessageRecipient.find(mr.id)

          stored.update!(encrypted_msg_key_b64u: b64u(1192), envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2)
          expect(stored.reload.envelope_version).to eq(2)
        end

        it "refuses the old format, a wrong size, a wrong algorithm or bad encoding" do
          old_envelope = mr.encrypted_msg_key_b64u
          move_key_to_version2

          [
            { encrypted_msg_key_b64u: b64u(80) },
            { encrypted_msg_key_b64u: b64u(80), envelope_algo: "crypto_box_seal", envelope_version: 1 },
            { encrypted_msg_key_b64u: b64u(1191), envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2 },
            { encrypted_msg_key_b64u: b64u(1193), envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2 },
            { encrypted_msg_key_b64u: "#{b64u(1191)}==", envelope_algo: "xwing_xchacha20poly1305", envelope_version: 2 },
            { encrypted_msg_key_b64u: b64u(1192), envelope_algo: "crypto_box_seal", envelope_version: 2 },
            { encrypted_msg_key_b64u: b64u(1192), envelope_algo: "xwing_xchacha20poly1305", envelope_version: 3 }
          ].each do |attributes|
            stored = MessageRecipient.find(mr.id)
            stored.assign_attributes(attributes)
            expect(stored).not_to be_valid, "accepted #{attributes.except(:encrypted_msg_key_b64u)}"
          end

          expect(mr.reload.encrypted_msg_key_b64u).to eq(old_envelope)
        end

        it "refuses a new envelope in the format of a key the recipient no longer has" do
          move_key_to_version2
          stored = MessageRecipient.find(mr.id)

          stored.encrypted_msg_key_b64u = b64u(80)
          expect(stored).not_to be_valid
          expect(stored.errors[:envelope_version]).to include("must match the recipient's key version (2)")
        end

        it "checks an envelope moved to another recipient against that recipient's key" do
          other = create(:recipient, :accepted, user: recipient.user)
          mr.recipient = other

          expect(mr).not_to be_valid
          expect(mr.errors[:envelope_version]).to include("must match the recipient's key version (2)")
        end
      end
    end

    describe "delivery_delay_hours validation" do
      let(:recipient) { create(:recipient, :accepted) }
      let(:message) { create(:message, user: recipient.user) }

      it "allows 0" do
        mr = build(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 0)
        expect(mr).to be_valid
      end

      it "allows positive values within limit" do
        mr = build(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 24 * 30)
        expect(mr).to be_valid
      end

      it "rejects negative values" do
        mr = build(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: -1)
        expect(mr).not_to be_valid
        expect(mr.errors[:delivery_delay_hours]).to be_present
      end

      it "rejects values exceeding max delay" do
        max_hours = AppConfig.message_recipient_max_delivery_delay_days * 24
        mr = build(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: max_hours + 1)
        expect(mr).not_to be_valid
        expect(mr.errors[:delivery_delay_hours]).to be_present
      end
    end
  end

  describe "associations" do
    it { should belong_to(:message) }
    it { should belong_to(:recipient) }
  end

  describe "#available_at" do
    let(:user) { create(:user, :delivered, delivered_at: Time.current) }
    let(:message) { create(:message, user: user) }
    let(:recipient) { create(:recipient, :accepted, user: user) }

    it "returns nil if user is not delivered" do
      user.update!(state: :active, delivered_at: nil)
      mr = create(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 24)
      expect(mr.available_at).to be_nil
    end

    it "returns delivered_at + delay when user is delivered" do
      delivered_at = user.delivered_at
      mr = create(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 48)
      expect(mr.available_at).to be_within(1.second).of(delivered_at + 48.hours)
    end

    it "returns delivered_at when delay is 0" do
      delivered_at = user.delivered_at
      mr = create(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 0)
      expect(mr.available_at).to be_within(1.second).of(delivered_at)
    end
  end

  describe "#available?" do
    let(:user) { create(:user, :delivered, delivered_at: 2.days.ago) }
    let(:message) { create(:message, user: user) }
    let(:recipient) { create(:recipient, :accepted, user: user) }

    it "returns true when delay is 0" do
      mr = create(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 0)
      expect(mr.available?).to be true
    end

    it "returns true when delay has passed" do
      mr = create(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 24)
      expect(mr.available?).to be true
    end

    it "returns false when delay has not passed" do
      mr = create(:message_recipient, message: message, recipient: recipient, delivery_delay_hours: 72)
      expect(mr.available?).to be false
    end
  end

  describe "#delivery_delay_days" do
    it "converts hours to days" do
      mr = build(:message_recipient, delivery_delay_hours: 72)
      expect(mr.delivery_delay_days).to eq(3)
    end

    it "returns 0 for nil delay" do
      mr = build(:message_recipient, delivery_delay_hours: nil)
      expect(mr.delivery_delay_days).to eq(0)
    end
  end
end
