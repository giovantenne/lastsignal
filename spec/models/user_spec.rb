# frozen_string_literal: true

require "rails_helper"

RSpec.describe User, type: :model do
  describe "validations" do
    it "keeps checking in with an address saved before the limit" do
      user = create(:user)
      user.update_columns(email: "#{'a' * 64}@#{([ 'b' * 63 ] * 3).join('.')}.com")

      expect { user.reload.confirm_checkin! }.not_to raise_error
    end

    it "takes an email address of 254 characters at most" do
      local = "a" * 64
      domain = ("b" * 63 + ".") * 2
      at_limit = "#{local}@#{domain}#{'c' * (254 - 64 - 1 - domain.length - 4)}.com"
      expect(at_limit.length).to eq(254)

      expect(build(:user, email: at_limit)).to be_valid
      expect(build(:user, email: "x#{at_limit}")).not_to be_valid
    end

    subject { build(:user) }

    it { should validate_presence_of(:email) }
    it { should validate_uniqueness_of(:email).case_insensitive }
    it { should allow_value("user@example.com").for(:email) }
    it { should_not allow_value("invalid").for(:email) }
    it { should_not allow_value("invalid@").for(:email) }

    it "validates checkin_interval_days within bounds" do
      user = build(:user, checkin_interval_hours: 0)
      expect(user).not_to be_valid
      expect(user.errors[:checkin_interval_days]).to be_present
    end

    it "validates checkin_attempts within bounds" do
      user = build(:user, checkin_attempts: 0)
      expect(user).not_to be_valid
      expect(user.errors[:checkin_attempts]).to be_present
    end

    it "validates checkin_attempt_interval_days within bounds" do
      user = build(:user, checkin_attempt_interval_hours: 0)
      expect(user).not_to be_valid
      expect(user.errors[:checkin_attempt_interval_days]).to be_present
    end
  end

  describe "associations" do
    it { should have_many(:magic_link_tokens).dependent(:destroy) }
    it { should have_many(:messages).dependent(:destroy) }
    it { should have_many(:recipients).dependent(:destroy) }
    it { should have_many(:audit_logs).dependent(:nullify) }
  end

  describe "enums" do
    it { should define_enum_for(:state).with_values(active: "active", grace: "grace", cooldown: "cooldown", delivered: "delivered", paused: "paused").backed_by_column_of_type(:string) }
  end

  describe "callbacks" do
    describe "normalize_email" do
      it "downcases email" do
        user = create(:user, email: "USER@EXAMPLE.COM")
        expect(user.email).to eq("user@example.com")
      end

      it "strips whitespace" do
        user = create(:user, email: "  user@example.com  ")
        expect(user.email).to eq("user@example.com")
      end
    end

    describe "schedule_first_checkin" do
      it "sets next_checkin_at after create" do
        user = create(:user)
        expect(user.next_checkin_at).to be > Time.current
      end
    end
  end

  describe "scopes" do
    describe ".needing_initial_attempt" do
      it "includes active users past their checkin time" do
        user = create(:user, :needs_checkin)
        expect(User.needing_initial_attempt).to include(user)
      end

      it "excludes active users before their checkin time" do
        user = create(:user, next_checkin_at: 1.hour.from_now)
        expect(User.needing_initial_attempt).not_to include(user)
      end

      it "excludes users in other states" do
        user = create(:user, :in_grace)
        expect(User.needing_initial_attempt).not_to include(user)
      end
    end

    describe ".needing_followup_attempt" do
      it "includes grace users past their attempt interval" do
        user = create(:user, :in_grace, last_checkin_attempt_at: 8.days.ago, checkin_attempt_interval_hours: 168)
        expect(User.needing_followup_attempt).to include(user)
      end

      it "excludes grace users before their attempt interval" do
        user = create(:user, :in_grace, last_checkin_attempt_at: 1.hour.ago, checkin_attempt_interval_hours: 168)
        expect(User.needing_followup_attempt).not_to include(user)
      end
    end

    describe ".needing_delivery" do
      it "includes cooldown users past their attempt interval" do
        user = create(:user, :in_cooldown, cooldown_warning_sent_at: 8.days.ago, checkin_attempt_interval_hours: 168)
        expect(User.needing_delivery).to include(user)
      end

      it "excludes cooldown users before their attempt interval" do
        user = create(:user, :in_cooldown, cooldown_warning_sent_at: 1.hour.ago, checkin_attempt_interval_hours: 168)
        expect(User.needing_delivery).not_to include(user)
      end
    end
  end

  describe "instance methods" do
    describe "#effective_checkin_interval_hours" do
      it "returns user value when set" do
        user = build(:user, checkin_interval_hours: 100)
        expect(user.effective_checkin_interval_hours).to eq(100)
      end

      it "returns system default when nil" do
        user = build(:user, checkin_interval_hours: nil)
        expect(user.effective_checkin_interval_hours).to eq(AppConfig.checkin_default_interval_hours)
      end
    end

    describe "#effective_checkin_attempts" do
      it "returns user value when set" do
        user = build(:user, checkin_attempts: 5)
        expect(user.effective_checkin_attempts).to eq(5)
      end

      it "returns system default when nil" do
        user = build(:user, checkin_attempts: nil)
        expect(user.effective_checkin_attempts).to eq(AppConfig.checkin_default_attempts)
      end
    end

    describe "#effective_checkin_attempt_interval_hours" do
      it "returns user value when set" do
        user = build(:user, checkin_attempt_interval_hours: 200)
        expect(user.effective_checkin_attempt_interval_hours).to eq(200)
      end

      it "returns system default when nil" do
        user = build(:user, checkin_attempt_interval_hours: nil)
        expect(user.effective_checkin_attempt_interval_hours).to eq(AppConfig.checkin_default_attempt_interval_hours)
      end
    end

    describe "#confirm_checkin!" do
      it "resets state to active" do
        user = create(:user, :in_grace)
        user.confirm_checkin!
        expect(user.state).to eq("active")
      end

      it "updates last_checkin_confirmed_at" do
        user = create(:user, :in_grace)
        freeze_time do
          user.confirm_checkin!
          expect(user.last_checkin_confirmed_at).to eq(Time.current)
        end
      end

      it "schedules next checkin" do
        user = create(:user, :in_grace, checkin_interval_hours: 168)
        freeze_time do
          user.confirm_checkin!
          expect(user.next_checkin_at).to eq(Time.current + 168.hours)
        end
      end

      it "clears attempt tracking and delivered timestamps" do
        user = create(
          :user,
          :in_grace,
          checkin_attempts_sent: 3,
          last_checkin_attempt_at: 2.days.ago,
          delivered_at: 2.days.ago
        )
        user.confirm_checkin!
        expect(user.last_checkin_attempt_at).to be_nil
        expect(user.checkin_attempts_sent).to eq(0)
        expect(user.delivered_at).to be_nil
      end

      it "does not reactivate delivered users" do
        user = create(:user, :delivered, delivered_at: Time.current)
        delivered_at = user.delivered_at

        expect { user.confirm_checkin! }.not_to change(user, :state)
        expect(user.reload.delivered_at).to eq(delivered_at)
      end
    end

    describe "#reset_after_delivery!" do
      let(:user) do
        create(
          :user,
          :delivered,
          checkin_interval_hours: 168,
          checkin_attempts_sent: 3,
          cooldown_warning_sent_at: 3.days.ago,
          delivery_notice_sent_at: 1.hour.ago,
          checkin_token_digest: "abc"
        )
      end
      let(:recovery_code) { user.generate_recovery_code! }
      let(:recipient) { create(:recipient, :accepted, user: user) }
      let!(:active_token) { create(:delivery_token, recipient: recipient) }
      let!(:other_user_token) { create(:delivery_token) }

      context "with a valid recovery code" do
        it "returns true and sets the user back to active with a fresh cycle" do
          freeze_time do
            expect(user.reset_after_delivery!(recovery_code: recovery_code)).to be true

            user.reload
            expect(user.state).to eq("active")
            expect(user.last_checkin_confirmed_at).to eq(Time.current)
            expect(user.next_checkin_at).to eq(Time.current + 168.hours)
            expect(user.delivered_at).to be_nil
            expect(user.cooldown_warning_sent_at).to be_nil
            expect(user.delivery_notice_sent_at).to be_nil
            expect(user.checkin_token_digest).to be_nil
            expect(user.checkin_attempts_sent).to eq(0)
            expect(user.last_checkin_attempt_at).to be_nil
          end
        end

        it "revokes the user's active delivery tokens only" do
          user.reset_after_delivery!(recovery_code: recovery_code)

          expect(active_token.reload).to be_revoked
          expect(other_user_token.reload).not_to be_revoked
        end

        it "keeps messages, recipients and trusted contact" do
          message = create(:message, user: user)
          create(:trusted_contact, user: user)

          user.reset_after_delivery!(recovery_code: recovery_code)

          expect(Message.exists?(message.id)).to be true
          expect(Recipient.exists?(recipient.id)).to be true
          expect(user.reload.trusted_contact).to be_present
        end

        it "does not invalidate the recovery code" do
          user.reset_after_delivery!(recovery_code: recovery_code)
          expect(user.reload.verify_recovery_code(recovery_code)).to be true
        end

        it "writes an audit log entry" do
          expect {
            user.reset_after_delivery!(recovery_code: recovery_code)
          }.to change(AuditLog, :count).by(1)

          audit = AuditLog.last
          expect(audit.action).to eq("state_reset_after_delivery")
          expect(audit.user).to eq(user)
          expect(audit.metadata["revoked_delivery_links"]).to eq(1)
          expect(audit.metadata["delivered_at"]).to be_present
        end

        it "accepts codes without dashes and in lowercase" do
          expect(user.reset_after_delivery!(recovery_code: recovery_code.delete("-").downcase)).to be true
          expect(user.reload.state).to eq("active")
        end
      end

      context "with an invalid recovery code" do
        before { recovery_code }

        it "returns false and changes nothing" do
          expect {
            expect(user.reset_after_delivery!(recovery_code: "WRONG-CODE-0000-0000")).to be false
          }.not_to change(AuditLog, :count)

          expect(user.reload.state).to eq("delivered")
          expect(user.delivered_at).to be_present
          expect(active_token.reload).not_to be_revoked
        end
      end

      context "when the user is not delivered" do
        it "returns false and changes nothing" do
          active_user = create(:user, :in_cooldown)
          code = active_user.generate_recovery_code!
          token = create(:delivery_token, recipient: create(:recipient, :accepted, user: active_user))

          expect {
            expect(active_user.reset_after_delivery!(recovery_code: code)).to be false
          }.not_to change(AuditLog, :count)

          expect(active_user.reload.state).to eq("cooldown")
          expect(token.reload).not_to be_revoked
        end
      end
    end

    # A request loads the user, delivery is decided meanwhile, and the request
    # then writes. It must not write the account out of the delivered state.
    describe "state changes on a copy loaded before delivery" do
      let(:user) { create(:user, :in_cooldown) }
      let(:stale) { User.find(user.id) }

      before do
        stale
        user.mark_delivered!
      end

      it "does not count a check-in" do
        stale.confirm_checkin!

        expect(user.reload).to be_delivered
        expect(user.delivered_at).to be_present
      end

      it "does not pause" do
        stale.pause!

        expect(user.reload).to be_delivered
      end

      it "does not stop in an emergency" do
        stale.emergency_stop!

        expect(user.reload).to be_delivered
      end

      it "does not accept an external check-in" do
        stale.accept_external_checkin!

        expect(user.reload).to be_delivered
      end
    end

    describe "#generate_external_checkin_token!" do
      it "returns a token and stores only its digest" do
        user = create(:user)

        token = user.generate_external_checkin_token!

        expect(token).to be_present
        expect(user.external_checkin_token_digest).to eq(Digest::SHA256.hexdigest(token))
        expect(user.external_checkin_token_generated_at).to be_present
        expect(user.external_checkin_last_used_at).to be_nil
      end
    end

    describe "#revoke_external_checkin_token!" do
      it "clears the external check-in token fields" do
        user = create(:user)
        user.generate_external_checkin_token!
        user.update!(external_checkin_last_used_at: Time.current)

        user.revoke_external_checkin_token!

        expect(user.external_checkin_token_digest).to be_nil
        expect(user.external_checkin_token_generated_at).to be_nil
        expect(user.external_checkin_last_used_at).to be_nil
      end
    end

    describe "#accept_external_checkin!" do
      it "confirms check-in and records last use" do
        user = create(:user, :in_grace)

        freeze_time do
          expect(user.accept_external_checkin!).to be(true)
          expect(user.state).to eq("active")
          expect(user.last_checkin_confirmed_at).to eq(Time.current)
          expect(user.external_checkin_last_used_at).to eq(Time.current)
        end
      end

      it "returns false for paused accounts" do
        user = create(:user, :paused)

        expect(user.accept_external_checkin!).to be(false)
        expect(user.reload.state).to eq("paused")
        expect(user.external_checkin_last_used_at).to be_nil
      end
    end

    describe "#mark_delivered!" do
      it "transitions from cooldown to delivered" do
        user = create(:user, :in_cooldown)
        user.mark_delivered!
        expect(user.state).to eq("delivered")
      end

      it "sets delivered_at" do
        user = create(:user, :in_cooldown)
        freeze_time do
          user.mark_delivered!
          expect(user.delivered_at).to eq(Time.current)
        end
      end

      it "does nothing if not in cooldown" do
        user = create(:user, :in_grace)
        user.mark_delivered!
        expect(user.state).to eq("grace")
      end
    end

    describe "#next_attempt_due_at" do
      it "calculates the next attempt time" do
        user = build(:user, last_checkin_attempt_at: Time.current, checkin_attempt_interval_hours: 48)
        expect(user.next_attempt_due_at).to eq(user.last_checkin_attempt_at + 48.hours)
      end

      it "returns nil without last attempt" do
        user = build(:user, last_checkin_attempt_at: nil)
        expect(user.next_attempt_due_at).to be_nil
      end
    end

    describe "#delivery_due_at" do
      it "returns the delivery time from cooldown warning" do
        user = build(:user, :in_cooldown, cooldown_warning_sent_at: Time.current, checkin_attempt_interval_hours: 48)
        expect(user.delivery_due_at).to eq(user.cooldown_warning_sent_at + 48.hours)
      end

      it "returns nil when not in cooldown" do
        user = build(:user, cooldown_warning_sent_at: Time.current)
        expect(user.delivery_due_at).to be_nil
      end
    end

    describe "#generate_recovery_code!" do
      it "returns a formatted recovery code" do
        user = create(:user)
        code = user.generate_recovery_code!
        expect(code).to match(/\A[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}\z/)
      end

      it "stores a digest of the code" do
        user = create(:user)
        code = user.generate_recovery_code!
        expect(user.recovery_code_digest).to be_present
        # Verify it's a valid SHA256 hex digest
        expect(user.recovery_code_digest).to match(/\A[a-f0-9]{64}\z/)
      end

      it "clears recovery_code_viewed_at" do
        user = create(:user)
        user.update!(recovery_code_viewed_at: Time.current)
        user.generate_recovery_code!
        expect(user.recovery_code_viewed_at).to be_nil
      end
    end

    describe "#verify_recovery_code" do
      it "returns true for correct code" do
        user = create(:user)
        code = user.generate_recovery_code!
        expect(user.verify_recovery_code(code)).to be true
      end

      it "returns true for code without dashes" do
        user = create(:user)
        code = user.generate_recovery_code!
        expect(user.verify_recovery_code(code.delete("-"))).to be true
      end

      it "returns true for lowercase code" do
        user = create(:user)
        code = user.generate_recovery_code!
        expect(user.verify_recovery_code(code.downcase)).to be true
      end

      it "returns false for incorrect code" do
        user = create(:user)
        user.generate_recovery_code!
        expect(user.verify_recovery_code("WRONG-CODE-HERE-1234")).to be false
      end

      it "returns false if no recovery code set" do
        user = create(:user)
        user.update_column(:recovery_code_digest, nil)
        expect(user.verify_recovery_code("XXXX-XXXX-XXXX-XXXX")).to be false
      end
    end

    describe "#use_recovery_code!" do
      it "returns new code on success" do
        user = create(:user, :in_cooldown)
        old_code = user.generate_recovery_code!
        new_code = user.use_recovery_code!(old_code)
        expect(new_code).to be_present
        expect(new_code).not_to eq(old_code)
      end

      it "sets user to paused state" do
        user = create(:user, :in_cooldown)
        code = user.generate_recovery_code!
        user.use_recovery_code!(code)
        expect(user.reload.state).to eq("paused")
      end

      it "returns nil on invalid code" do
        user = create(:user, :in_cooldown)
        user.generate_recovery_code!
        result = user.use_recovery_code!("WRONG-CODE-1234-5678")
        expect(result).to be_nil
      end

      it "invalidates old code after use" do
        user = create(:user, :in_cooldown)
        old_code = user.generate_recovery_code!
        user.use_recovery_code!(old_code)
        expect(user.verify_recovery_code(old_code)).to be false
      end

      # The controller loads the account, then asks for the stop. The
      # periodic job may decide the delivery in between.
      it "stops nothing and keeps the code when the delivery was decided after the account was loaded" do
        user = create(:user, :in_cooldown)
        code = user.generate_recovery_code!
        described_class.find(user.id).mark_delivered!

        expect(user.use_recovery_code!(code)).to be_nil
        expect(user.reload).to be_delivered
        expect(user.verify_recovery_code(code)).to be true
      end

      it "takes a code once, also through a copy loaded before it was used" do
        user = create(:user, :in_cooldown)
        code = user.generate_recovery_code!
        loaded_earlier = described_class.find(user.id)
        new_code = user.use_recovery_code!(code)

        expect(loaded_earlier.use_recovery_code!(code)).to be_nil
        expect(user.reload.verify_recovery_code(new_code)).to be true
      end

      it "leaves the code of a delivered account as it is" do
        user = create(:user, :delivered)
        code = user.generate_recovery_code!

        expect(user.use_recovery_code!(code)).to be_nil
        expect(user.reload.verify_recovery_code(code)).to be true
      end
    end

    describe "#recovery_code_viewed?" do
      it "returns false when not viewed" do
        user = create(:user)
        expect(user.recovery_code_viewed?).to be false
      end

      it "returns true when viewed" do
        user = create(:user)
        user.update!(recovery_code_viewed_at: Time.current)
        expect(user.recovery_code_viewed?).to be true
      end
    end

    describe "#mark_recovery_code_viewed!" do
      it "sets recovery_code_viewed_at" do
        user = create(:user)
        freeze_time do
          user.mark_recovery_code_viewed!
          expect(user.recovery_code_viewed_at).to eq(Time.current)
        end
      end

      it "does not update if already viewed" do
        user = create(:user)
        user.update!(recovery_code_viewed_at: 1.day.ago)
        original_time = user.recovery_code_viewed_at
        user.mark_recovery_code_viewed!
        expect(user.recovery_code_viewed_at).to eq(original_time)
      end
    end

    describe "#pause!" do
      it "sets state to paused from active" do
        user = create(:user)
        user.pause!
        expect(user.reload.state).to eq("paused")
      end

      it "sets state to paused from grace" do
        user = create(:user, :in_grace)
        user.pause!
        expect(user.reload.state).to eq("paused")
      end

      it "sets state to paused from cooldown" do
        user = create(:user, :in_cooldown)
        user.pause!
        expect(user.reload.state).to eq("paused")
      end

      it "clears attempt tracking" do
        user = create(:user, :in_cooldown, last_checkin_attempt_at: 2.hours.ago, checkin_attempts_sent: 2)
        user.pause!
        user.reload
        expect(user.last_checkin_attempt_at).to be_nil
        expect(user.checkin_attempts_sent).to eq(0)
        expect(user.next_checkin_at).to be_nil
      end

      it "does nothing if already paused" do
        user = create(:user)
        user.pause!
        original_updated_at = user.updated_at
        sleep(0.01)
        user.pause!
        expect(user.reload.updated_at).to eq(original_updated_at)
      end

      it "does not pause delivered users" do
        user = create(:user, :delivered)
        user.pause!
        expect(user.reload.state).to eq("delivered")
      end
    end

    describe "#unpause!" do
      it "sets state to active from paused" do
        user = create(:user)
        user.pause!
        user.unpause!
        expect(user.reload.state).to eq("active")
      end

      it "schedules next check-in" do
        user = create(:user)
        user.pause!
        freeze_time do
          user.unpause!
          expect(user.reload.next_checkin_at).to eq(Time.current + user.effective_checkin_interval_hours.hours)
        end
      end

      it "does nothing if not paused" do
        user = create(:user)
        expect(user.state).to eq("active")
        user.unpause!
        expect(user.reload.state).to eq("active")
      end
    end
  end

  # A check-in by the owner is stronger evidence than anything the trusted
  # contact can say: the link the contact holds and the pause they granted
  # end with the cycle they were issued in.
  describe "the trusted contact's part in a cycle" do
    let(:user) { create(:user, :in_cooldown) }
    let(:contact) { create(:trusted_contact, user: user, paused_until: 200.days.from_now) }
    let!(:link) { contact.generate_token! }

    def expect_contact_cycle_ended
      expect(contact.reload).to have_attributes(token_digest: nil, token_expires_at: nil, paused_until: nil)
      expect(TrustedContact.find_by_token(link)).to be_nil
    end

    it "ends when the owner checks in" do
      user.confirm_checkin!

      expect_contact_cycle_ended
    end

    it "leaves what a check-in returns as it was, with or without a contact" do
      expect(user.confirm_checkin!).to be(true)
      expect(create(:user, :in_cooldown).confirm_checkin!).to be(true)
    end

    it "ends when the owner resumes paused check-ins" do
      user.pause!
      expect(contact.reload.token_digest).to be_present

      user.unpause!

      expect_contact_cycle_ended
    end

    it "ends when a delivered account is reset" do
      code = user.generate_recovery_code!
      user.mark_delivered!

      expect(user.reset_after_delivery!(recovery_code: code)).to be(true)

      expect_contact_cycle_ended
    end

    it "is untouched by a check-in that is refused because the account is delivered" do
      user.mark_delivered!

      user.confirm_checkin!

      expect(contact.reload.token_digest).to be_present
      expect(contact.paused_until).to be_present
    end

    it "does not carry a pause into the next cycle" do
      create(:message, :with_recipient, user: user)
      user.confirm_checkin!

      travel_to(60.days.from_now) do
        user.update_columns(state: "cooldown", cooldown_warning_sent_at: 8.days.ago, last_checkin_attempt_at: 8.days.ago,
                            checkin_attempts_sent: 3, next_checkin_at: 30.days.ago)

        expect { ProcessCheckinsJob.new.perform }.to have_enqueued_job(DeliverMessagesJob)
      end
    end
  end
end
