# frozen_string_literal: true

require "rails_helper"

RSpec.describe Recipient, type: :model do
  describe "validations" do
    it "keeps working with a name or an address saved before the limits" do
      recipient = create(:recipient)
      recipient.update_columns(name: "n" * 300, email: "#{'a' * 64}@#{([ 'b' * 63 ] * 3).join('.')}.com")

      expect(recipient.reload).to be_valid
      expect(recipient.update(passphrase_hint: "A hint")).to be(true)
      expect(recipient.update(email: "#{'x' * 64}@#{([ 'b' * 63 ] * 3).join('.')}.com")).to be(false)
    end

    it "takes a name of 100 characters at most" do
      expect(build(:recipient, name: "n" * 100)).to be_valid
      expect(build(:recipient, name: "n" * 101)).not_to be_valid
    end

    it "takes an email address of 254 characters at most" do
      local = "a" * 64
      domain = ("b" * 63 + ".") * 2
      at_limit = "#{local}@#{domain}#{'c' * (254 - 64 - 1 - domain.length - 4)}.com"
      expect(at_limit.length).to eq(254)

      expect(build(:recipient, email: at_limit)).to be_valid
      expect(build(:recipient, email: "x#{at_limit}")).not_to be_valid
    end

    subject { create(:recipient) }

    it { should validate_presence_of(:email) }
    it { should allow_value("recipient@example.com").for(:email) }
    it { should_not allow_value("invalid").for(:email) }
    it { should validate_uniqueness_of(:email).scoped_to(:user_id).case_insensitive }
  end

  describe "associations" do
    it { should belong_to(:user) }
    it { should have_one(:recipient_key).dependent(:destroy) }
    it { should have_many(:message_recipients).dependent(:destroy) }
    it { should have_many(:messages).through(:message_recipients) }
    it { should have_many(:delivery_tokens).dependent(:destroy) }
  end

  describe "enums" do
    it { should define_enum_for(:state).with_values(invited: "invited", accepted: "accepted").backed_by_column_of_type(:string) }
  end

  describe "callbacks" do
    describe "normalize_email" do
      it "downcases email" do
        recipient = create(:recipient, email: "RECIPIENT@EXAMPLE.COM")
        expect(recipient.email).to eq("recipient@example.com")
      end

      it "strips whitespace" do
        recipient = create(:recipient, email: "  recipient@example.com  ")
        expect(recipient.email).to eq("recipient@example.com")
      end
    end
  end

  # However the address is changed, the links sent to the old one go with it.
  describe "changing the email" do
    it "forgets the invite link" do
      recipient = create(:recipient)
      raw_token = recipient.generate_invite_token!

      recipient.update!(email: "new@example.com")

      expect(Recipient.find_by_invite_token(raw_token)).to be_nil
      expect(recipient.reload).to have_attributes(invite_token_digest: nil, invite_expires_at: nil)
      expect(recipient.invite_valid?).to be(false)
    end

    it "forgets the key update link" do
      recipient = create(:recipient, :accepted, key_version: 1)
      raw_token = recipient.generate_key_update_token!

      recipient.update!(email: "new@example.com")

      expect(Recipient.find_by_key_update_token(raw_token)).to be_nil
      expect(recipient.reload).to have_attributes(
        key_update_token_digest: nil, key_update_sent_at: nil, key_update_expires_at: nil
      )
    end

    it "keeps both links when only the name or the spelling of the address changes" do
      recipient = create(:recipient, email: "same@example.com")
      raw_token = recipient.generate_invite_token!

      recipient.update!(name: "Another Name", email: " SAME@example.com ")

      expect(Recipient.find_by_invite_token(raw_token)).to eq(recipient)
      expect(recipient.invite_valid?).to be(true)
    end
  end

  describe "scopes" do
    describe ".with_keys" do
      it "includes accepted recipients with keys" do
        recipient = create(:recipient, :accepted)
        expect(Recipient.with_keys).to include(recipient)
      end

      it "excludes invited recipients" do
        recipient = create(:recipient, state: "invited")
        expect(Recipient.with_keys).not_to include(recipient)
      end
    end

    describe ".with_outdated_key" do
      it "includes accepted recipients with a version 1 key only" do
        outdated = create(:recipient, :accepted, key_version: 1)
        current = create(:recipient, :accepted)
        invited = create(:recipient)

        expect(Recipient.with_outdated_key).to contain_exactly(outdated)
        expect([ outdated, current, invited ].map(&:needs_key_update?)).to eq([ true, false, false ])
      end
    end
  end

  describe "key update links" do
    let(:recipient) { create(:recipient, :accepted, key_version: 1) }

    it "stores a digest of the token and an expiry" do
      freeze_time do
        raw_token = recipient.generate_key_update_token!

        expect(recipient).to have_attributes(
          key_update_token_digest: Digest::SHA256.hexdigest(raw_token),
          key_update_sent_at: Time.current,
          key_update_expires_at: AppConfig.key_update_token_ttl_days.days.from_now
        )
        expect(Recipient.find_by_key_update_token(raw_token)).to eq(recipient)
        expect(recipient.key_update_token_current?(raw_token)).to be(true)
        expect(recipient.key_update_valid?).to be(true)
      end
    end

    it "replaces the previous link" do
      first = recipient.generate_key_update_token!
      second = recipient.generate_key_update_token!

      expect(Recipient.find_by_key_update_token(first)).to be_nil
      expect(recipient.key_update_token_current?(first)).to be(false)
      expect(Recipient.find_by_key_update_token(second)).to eq(recipient)
    end

    # Nothing validated changes: a stored row that today's rules would refuse
    # can still be sent a link, as it can still spend one (apply_key_update!).
    it "is stored without running the recipient's validations" do
      recipient.update_columns(passphrase_hint: "x" * 281, updated_at: 1.day.ago)
      expect(recipient.reload).not_to be_valid

      freeze_time do
        raw_token = recipient.generate_key_update_token!

        expect(recipient.reload).to have_attributes(
          key_update_token_digest: Digest::SHA256.hexdigest(raw_token),
          key_update_sent_at: Time.current,
          key_update_expires_at: AppConfig.key_update_token_ttl_days.days.from_now,
          updated_at: Time.current,
          passphrase_hint: "x" * 281
        )
        expect(recipient.key_update_valid?).to be(true)
      end
    end

    it "is not valid once expired, or for a recipient who no longer needs it" do
      recipient.generate_key_update_token!
      travel_to(recipient.key_update_expires_at + 1.second) { expect(recipient.key_update_valid?).to be(false) }

      recipient.recipient_key.update_columns(key_version: 2)
      expect(recipient.reload.key_update_valid?).to be(false)
    end

    it "finds nothing for a blank or unknown token" do
      recipient.generate_key_update_token!

      expect(Recipient.find_by_key_update_token(nil)).to be_nil
      expect(Recipient.find_by_key_update_token("")).to be_nil
      expect(Recipient.find_by_key_update_token("invalid")).to be_nil
      expect(recipient.key_update_token_current?(nil)).to be(false)
    end

    it "is not valid once locked, and a new link starts again from zero" do
      recipient.generate_key_update_token!
      recipient.update_columns(key_update_failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS - 1)
      expect(recipient.key_update_valid?).to be(true)
      expect(recipient.key_update_attempts_left).to eq(1)

      recipient.update_columns(key_update_failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS)
      expect(recipient).to be_key_update_locked
      expect(recipient.key_update_valid?).to be(false)
      expect(recipient.key_update_attempts_left).to eq(0)

      recipient.generate_key_update_token!
      expect(recipient.reload.key_update_failed_attempts).to eq(0)
      expect(recipient.key_update_valid?).to be(true)
    end

    it "forgets the count with the link when the email changes" do
      recipient.generate_key_update_token!
      recipient.update_columns(key_update_failed_attempts: 3)

      recipient.update!(email: "new@example.com")

      expect(recipient.reload.key_update_failed_attempts).to eq(0)
    end
  end

  # The request side, hostile requests and races included, is in
  # spec/requests/key_updates_spec.rb.
  describe "#unlock_key_update!" do
    let(:private_key) { OpenSSL::PKey.generate_key("X25519") }
    let(:recipient) do
      create(:recipient, :accepted, key_version: 1).tap do |recipient|
        recipient.recipient_key.update_columns(
          public_key_b64u: Base64.urlsafe_encode64(private_key.raw_public_key, padding: false)
        )
      end
    end
    let!(:envelope) { create(:message_recipient, recipient: recipient, message: create(:message, user: recipient.user)) }
    let!(:raw_token) { recipient.generate_key_update_token! }

    def unlock_proof(private_key: self.private_key)
      challenge = Base64.urlsafe_decode64(KeyUpdateProof.challenge_b64u(recipient.reload.key_update_token_digest))
      shared = private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
      Base64.urlsafe_encode64(
        OpenSSL::Digest::SHA256.digest("lastsignal:key-update-unlock:v1".b + challenge + private_key.raw_public_key + shared),
        padding: false
      )
    end

    def wrong_proof
      unlock_proof(private_key: OpenSSL::PKey.generate_key("X25519"))
    end

    def refusal
      yield
      nil
    rescue Recipient::KeyUpdateRefused => e
      [ e.reason, e.attempts_left ]
    end

    it "returns the envelopes for the right proof, and leaves the count alone" do
      recipient.update_columns(key_update_failed_attempts: 2)

      expect(recipient.unlock_key_update!(raw_token: raw_token, proof_b64u: unlock_proof)).to eq([ envelope ])
      expect(recipient.reload.key_update_failed_attempts).to eq(2)
    end

    it "counts each wrong proof, then refuses everything, the right proof included" do
      attempts = Array.new(Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS) do
        refusal { recipient.unlock_key_update!(raw_token: raw_token, proof_b64u: wrong_proof) }
      end

      expect(attempts).to eq([ [ :unlock_invalid, 4 ], [ :unlock_invalid, 3 ], [ :unlock_invalid, 2 ],
                               [ :unlock_invalid, 1 ], [ :unlock_invalid, 0 ] ])
      expect(refusal { recipient.unlock_key_update!(raw_token: raw_token, proof_b64u: unlock_proof) })
        .to eq([ :link_locked, nil ])
      expect(recipient.reload.key_update_failed_attempts).to eq(Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS)
    end

    it "judges by the count stored when it runs, not by the one it was loaded with" do
      stale = Recipient.find(recipient.id)
      recipient.update_columns(key_update_failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS)

      expect(stale.key_update_failed_attempts).to eq(0)
      expect(refusal { stale.unlock_key_update!(raw_token: raw_token, proof_b64u: unlock_proof) }).to eq([ :link_locked, nil ])
    end

    it "counts a refused update proof as a wrong passphrase" do
      update = {
        raw_token: raw_token, key_version: 2, proof_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(32), padding: false),
        public_key_b64u: Base64.urlsafe_encode64(SecureRandom.random_bytes(1216), padding: false), envelopes: []
      }

      expect(refusal { recipient.apply_key_update!(**update) }).to eq([ :proof_invalid, 4 ])
      expect(recipient.reload.key_update_failed_attempts).to eq(1)

      recipient.update_columns(key_update_failed_attempts: Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS)
      expect(refusal { recipient.apply_key_update!(**update) }).to eq([ :link_locked, nil ])
      expect(recipient.reload.recipient_key.key_version).to eq(1)
    end
  end

  describe "#generate_invite_token!" do
    let(:recipient) { create(:recipient) }

    it "returns raw token" do
      raw_token = recipient.generate_invite_token!
      expect(raw_token).to be_present
    end

    it "stores hashed token" do
      raw_token = recipient.generate_invite_token!
      expect(recipient.invite_token_digest).to eq(Digest::SHA256.hexdigest(raw_token))
    end

    it "sets invite_sent_at" do
      freeze_time do
        recipient.generate_invite_token!
        expect(recipient.invite_sent_at).to eq(Time.current)
      end
    end

    it "sets invite_expires_at" do
      recipient.generate_invite_token!
      expect(recipient.invite_expires_at).to be > Time.current
    end

    # As for key update links: nothing validated changes.
    it "is stored without running the recipient's validations" do
      create(:recipient, user: recipient.user, email: "stored@example.com")
      recipient.update_columns(email: "Stored@Example.com", updated_at: 1.day.ago)
      expect(recipient.reload).not_to be_valid

      freeze_time do
        raw_token = recipient.generate_invite_token!

        expect(recipient.reload).to have_attributes(
          invite_token_digest: Digest::SHA256.hexdigest(raw_token),
          invite_sent_at: Time.current,
          invite_expires_at: AppConfig.invite_token_ttl_days.days.from_now,
          updated_at: Time.current,
          email: "Stored@Example.com"
        )
        expect(recipient.invite_valid?).to be(true)
      end
    end
  end

  describe ".find_by_invite_token" do
    let(:recipient) { create(:recipient) }
    let(:raw_token) { recipient.generate_invite_token! }

    it "finds recipient by raw token" do
      found = Recipient.find_by_invite_token(raw_token)
      expect(found).to eq(recipient)
    end

    it "returns nil for invalid token" do
      expect(Recipient.find_by_invite_token("invalid")).to be_nil
    end

    it "returns nil for blank token" do
      expect(Recipient.find_by_invite_token("")).to be_nil
      expect(Recipient.find_by_invite_token(nil)).to be_nil
    end
  end

  describe "#invite_valid?" do
    it "returns true for valid invite" do
      recipient = create(:recipient,
        state: "invited",
        invite_token_digest: "some-digest",
        invite_expires_at: 1.day.from_now)
      expect(recipient.invite_valid?).to be true
    end

    it "returns false if not invited state" do
      recipient = create(:recipient, :accepted)
      expect(recipient.invite_valid?).to be false
    end

    it "returns false if token expired" do
      recipient = create(:recipient, :expired_invite)
      expect(recipient.invite_valid?).to be false
    end

    it "returns false if no token" do
      recipient = build(:recipient, :accepted)  # accepted state has nil token
      recipient.state = "invited"  # Change back to invited to test the token check
      expect(recipient.invite_valid?).to be false
    end
  end

  describe "#accept!" do
    let(:recipient) { create(:recipient) }
    let(:public_key) { Base64.urlsafe_encode64(SecureRandom.random_bytes(1216), padding: false) }
    let(:kdf_salt) { Base64.urlsafe_encode64(SecureRandom.random_bytes(16), padding: false) }
    let(:kdf_params) { { "opslimit" => 3, "memlimit" => 268_435_456, "algo" => "argon2id13" } }

    it "changes state to accepted" do
      recipient.accept!(public_key_b64u: public_key, kdf_salt_b64u: kdf_salt, kdf_params: kdf_params, key_version: 2)
      expect(recipient.state).to eq("accepted")
    end

    it "creates recipient_key" do
      expect {
        recipient.accept!(public_key_b64u: public_key, kdf_salt_b64u: kdf_salt, kdf_params: kdf_params, key_version: 2)
      }.to change { recipient.reload.recipient_key }.from(nil)

      expect(recipient.recipient_key.public_key_b64u).to eq(public_key)
    end

    it "sets accepted_at" do
      freeze_time do
        recipient.accept!(public_key_b64u: public_key, kdf_salt_b64u: kdf_salt, kdf_params: kdf_params, key_version: 2)
        expect(recipient.accepted_at).to eq(Time.current)
      end
    end

    it "clears invite token" do
      recipient.accept!(public_key_b64u: public_key, kdf_salt_b64u: kdf_salt, kdf_params: kdf_params, key_version: 2)
      expect(recipient.invite_token_digest).to be_nil
    end

    it "refuses a version 1 key and leaves the invite as it was" do
      x25519_key = Base64.urlsafe_encode64(SecureRandom.random_bytes(32), padding: false)

      expect {
        recipient.accept!(public_key_b64u: x25519_key, kdf_salt_b64u: kdf_salt, kdf_params: kdf_params, key_version: 1)
      }.to raise_error(ActiveRecord::RecordInvalid, /Key version must be 2 for a new key/)

      expect(recipient.reload).to have_attributes(state: "invited", recipient_key: nil)
    end
  end

  describe "#can_receive_messages?" do
    it "returns true for accepted recipient with key" do
      recipient = create(:recipient, :accepted)
      expect(recipient.can_receive_messages?).to be true
    end

    it "returns false for invited recipient" do
      recipient = create(:recipient, state: "invited")
      expect(recipient.can_receive_messages?).to be false
    end
  end

  describe "#display_name" do
    it "returns name when present" do
      recipient = build(:recipient, name: "John Doe")
      expect(recipient.display_name).to eq("John Doe")
    end

    it "returns email when name is blank" do
      recipient = build(:recipient, name: nil, email: "john@example.com")
      expect(recipient.display_name).to eq("john@example.com")
    end

    it "returns email when name is empty string" do
      recipient = build(:recipient, name: "", email: "john@example.com")
      expect(recipient.display_name).to eq("john@example.com")
    end
  end
end
