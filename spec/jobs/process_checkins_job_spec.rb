# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProcessCheckinsJob, type: :job do
  before do
    allow(AuditLog).to receive(:log)
  end

  describe "#perform" do
    it "processes all phases" do
      job = ProcessCheckinsJob.new

      expect(job).to receive(:process_initial_attempts)
      expect(job).to receive(:process_delivery)
      expect(job).to receive(:process_followup_attempts)
      expect(job).to receive(:process_trusted_contact_pings)

      job.perform
    end
  end

  describe "initial attempts" do
    let!(:user_due) { create(:user).tap { |u| u.update_column(:next_checkin_at, 2.hours.ago) } }
    let!(:user_future) { create(:user).tap { |u| u.update_column(:next_checkin_at, 3.days.from_now) } }

    before do
      create(:message, :with_recipient, user: user_due)
      create(:message, :with_recipient, user: user_future)
    end

    it "sends a reminder for due check-ins and stays in active state" do
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(CheckinMailer, :reminder).with(user_due, anything, a_hash_including(attempt_number: 1, attempt_total: 3))

      expect(user_due.reload.state).to eq("active")
      expect(user_due.checkin_attempts_sent).to eq(1)
    end

    it "does not send reminders for future check-ins" do
      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_mail(CheckinMailer, :reminder).with(user_future, anything, anything)
    end
  end

  describe "followup attempts" do
    let!(:user_active_due) do
      # User in active state with 1 attempt already sent
      user = create(:user, state: :active, checkin_attempt_interval_hours: 24, last_checkin_attempt_at: 2.days.ago)
      user.update_column(:checkin_attempts_sent, 1)
      user
    end
    let!(:user_grace_due) do
      create(:user, :in_grace, checkin_attempt_interval_hours: 24, last_checkin_attempt_at: 2.days.ago)
    end
    let!(:user_grace_not_due) do
      create(:user, :in_grace, checkin_attempt_interval_hours: 24, last_checkin_attempt_at: 1.hour.ago)
    end

    before do
      create(:message, :with_recipient, user: user_active_due)
      create(:message, :with_recipient, user: user_grace_due)
      create(:message, :with_recipient, user: user_grace_not_due)
    end

    it "sends second reminder and transitions to grace" do
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(CheckinMailer, :grace_period_warning).with(user_active_due, anything, a_hash_including(attempt_number: 2, attempt_total: 3))

      user_active_due.reload
      expect(user_active_due.state).to eq("grace")
      expect(user_active_due.checkin_attempts_sent).to eq(2)
    end

    it "sends a followup reminder when due" do
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(CheckinMailer, :grace_period_warning).with(user_grace_due, anything, a_hash_including(attempt_number: 2, attempt_total: 3))

      expect(user_grace_due.reload.checkin_attempts_sent).to eq(2)
    end

    it "does not send followup reminders before interval" do
      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_mail(CheckinMailer, :grace_period_warning).with(user_grace_not_due, anything, anything)
    end

    it "does not send more attempts after max is reached" do
      # User already at max attempts (3 of 3), still in cooldown
      user_max_attempts = create(
        :user,
        :in_cooldown,
        checkin_attempts: 3,
        checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 2.days.ago,
        cooldown_warning_sent_at: 2.days.ago
      )
      user_max_attempts.update_column(:checkin_attempts_sent, 3)
      create(:message, :with_recipient, user: user_max_attempts)

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_mail(CheckinMailer, :cooldown_warning).with(user_max_attempts, anything, anything)
    end
  end

  describe "delivery" do
    let!(:user_delivery_due) do
      create(
        :user,
        :in_cooldown,
        checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 2.days.ago,
        cooldown_warning_sent_at: 2.days.ago
      )
    end
    let!(:user_delivery_not_due) do
      create(
        :user,
        :in_cooldown,
        checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 1.hour.ago,
        cooldown_warning_sent_at: 1.hour.ago
      )
    end

    before do
      create(:message, :with_recipient, user: user_delivery_due)
      create(:message, :with_recipient, user: user_delivery_not_due)
    end

    it "delivers messages when due" do
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_job(DeliverMessagesJob).with(user_delivery_due.id)

      expect(user_delivery_due.reload.state).to eq("delivered")
    end

    it "does not deliver before interval" do
      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob).with(user_delivery_not_due.id)
    end
  end

  # A delivered account whose recipients have no link: the delivery job was
  # lost, or never reached the queue.
  describe "missed deliveries" do
    let(:user) { create(:user, :delivered, delivered_at: 1.hour.ago) }
    let!(:message) { create(:message, :with_recipient, user: user) }
    let(:recipient) { user.recipients.first }

    it "starts the delivery again" do
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
    end

    it "gives the recipient a link, once, however often it runs" do
      3.times do
        ProcessCheckinsJob.new.perform
        perform_enqueued_jobs(only: DeliverMessagesJob)
      end

      expect(recipient.delivery_tokens.active.count).to eq(1)
    end

    it "does nothing when every recipient has a link" do
      DeliverMessagesJob.new.perform(user.id)

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob)
    end

    it "delivers again to a recipient whose only links were revoked by an earlier reset" do
      create(:delivery_token, recipient: recipient, revoked_at: 1.year.ago)

      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
    end

    it "leaves a delivery that was just decided the time to run" do
      user.update!(delivered_at: 1.minute.ago)

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob)
    end

    it "ignores recipients with no key or no message" do
      recipient.message_recipients.destroy_all
      create(:recipient, user: user)

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob)
    end

    it "ignores accounts that are not delivered" do
      user.update!(state: :active)

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob)
    end
  end

  describe "trusted contact pings" do
    let!(:user_cooldown) { create(:user, :in_cooldown, cooldown_warning_sent_at: 1.hour.ago) }
    let!(:contact) { create(:trusted_contact, user: user_cooldown) }

    before do
      create(:message, :with_recipient, user: user_cooldown)
    end

    it "pings trusted contact after cooldown warning" do
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
    end

    it "pings trusted contact again after pause expires" do
      # Simulate: TC was pinged and confirmed, pause is now expired
      contact.update!(
        last_pinged_at: 20.days.ago,
        last_confirmed_at: 19.days.ago,
        paused_until: 4.days.ago  # Pause expired 4 days ago
      )

      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)

      # Should also reset cooldown_warning_sent_at to restart delivery timer
      expect(user_cooldown.reload.cooldown_warning_sent_at).to be_within(1.second).of(Time.current)
    end

    # The ping step runs before the delivery step. A pause that is still
    # running at the first and over at the second has not restarted the
    # delivery clock yet: the clock shows the time from before the pause.
    context "when the pause ends between the ping step and the delivery step" do
      before do
        user_cooldown.update_columns(cooldown_warning_sent_at: 30.days.ago)
        contact.update!(last_pinged_at: 20.days.ago, last_confirmed_at: 15.days.ago, paused_until: 1.minute.from_now)
      end

      it "does not deliver in that run, and restarts the clock in the next one" do
        job = ProcessCheckinsJob.new
        allow(job).to receive(:process_delivery).and_wrap_original do |step|
          travel 2.minutes
          step.call
        end

        expect { job.perform }.not_to have_enqueued_job(DeliverMessagesJob)
        expect(user_cooldown.reload).to be_cooldown

        expect {
          ProcessCheckinsJob.new.perform
        }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
        expect(user_cooldown.reload).to be_cooldown
        expect(user_cooldown.cooldown_warning_sent_at).to be_within(1.second).of(Time.current)

        travel user_cooldown.effective_checkin_attempt_interval_hours.hours + 1.minute
        expect { ProcessCheckinsJob.new.perform }.to have_enqueued_job(DeliverMessagesJob).with(user_cooldown.id)
        expect(user_cooldown.reload).to be_delivered
      end
    end

    it "pings once after the pause, and the link of that ping keeps working" do
      contact.update!(last_pinged_at: 20.days.ago, last_confirmed_at: 19.days.ago, paused_until: 4.days.ago)

      ProcessCheckinsJob.new.perform
      link_digest = contact.reload.token_digest
      expect(user_cooldown.reload.cooldown_warning_sent_at).to eq(contact.last_pinged_at)

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_mail(TrustedContactMailer, :ping)
      expect(contact.reload.token_digest).to eq(link_digest)
    end

    it "does not ping trusted contact while pause is active" do
      contact.update!(
        last_pinged_at: 5.days.ago,
        last_confirmed_at: 4.days.ago,
        paused_until: 10.days.from_now  # Pause still active
      )

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
    end
  end

  # Raising the number of reminders during cooldown brings more reminders
  # (through grace, when more than one is added) and a new final warning. The
  # delivery clock of the first cooldown must not decide the delivery after it.
  describe "a number of reminders raised during cooldown" do
    let!(:user) do
      create(:user, :in_cooldown, checkin_attempts: 3, checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 3.days.ago, cooldown_warning_sent_at: 3.days.ago)
    end

    before do
      create(:message, :with_recipient, user: user)
      user.update!(checkin_attempts: 5)
    end

    it "starts the delivery clock again with the new final warning" do
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_grace

      travel 24.hours + 1.minute
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
      expect(user.reload).to be_cooldown
      expect(user.cooldown_warning_sent_at).to be_within(1.second).of(Time.current)

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_cooldown

      travel 24.hours
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
      expect(user.reload).to be_delivered
    end

    it "starts the clock again when one reminder is added and the account stays in cooldown" do
      user.update!(checkin_attempts: 4)

      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
      expect(user.reload).to be_cooldown
      expect(user.cooldown_warning_sent_at).to be_within(1.second).of(Time.current)

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)

      travel 24.hours
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
    end

    it "does the same when a trusted contact's pause ended in the meantime" do
      contact = create(:trusted_contact, user: user)
      contact.update!(last_pinged_at: 3.days.ago, last_confirmed_at: 2.days.ago, paused_until: 12.hours.from_now)

      ProcessCheckinsJob.new.perform
      expect(user.reload).to be_grace

      travel 24.hours + 1.minute
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
      expect(user.reload).to be_cooldown

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_cooldown
    end
  end

  # Reachable before the account form restarted the cycle on such a change,
  # so a database may hold accounts in this state.
  describe "an account that has had more reminders than its setting now asks for" do
    let!(:user) do
      create(:user, :in_grace, checkin_attempts: 3, checkin_attempts_sent: 4, checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 2.days.ago)
    end

    before do
      create(:message, :with_recipient, user: user)
    end

    it "gets its final warning and is delivered after the attempt interval" do
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
      expect(user.reload).to be_cooldown
      expect(user.checkin_attempts_sent).to eq(3)
      expect(user.cooldown_warning_sent_at).to be_within(1.second).of(Time.current)

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_mail(CheckinMailer)
      expect(user.reload).to be_cooldown

      travel 24.hours
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
      expect(user.reload).to be_delivered
    end

    it "gets it too when exactly as many were sent" do
      user.update_columns(checkin_attempts_sent: 3)

      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
      expect(user.reload).to be_cooldown
    end
  end

  # The state the upgrade to 1.2.2 leaves an account in when the date its
  # owner was told may no longer hold.
  describe "a cooldown without a delivery clock" do
    let!(:user) do
      create(:user, :in_cooldown, checkin_attempts: 3, checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 5.days.ago, cooldown_warning_sent_at: nil)
    end

    before do
      create(:message, :with_recipient, user: user)
    end

    it "puts the date in the warning itself, so the email does not depend on when it is rendered" do
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning).with(
        user, an_instance_of(String),
        attempt_number: 3, attempt_total: 3, delivery_due_at: a_value_within(1.second).of(24.hours.from_now)
      )
    end

    it "is not delivered, gets its final warning again, and is delivered one interval later" do
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
      expect(user.reload).to be_cooldown
      expect(user.checkin_attempts_sent).to eq(3)
      expect(user.cooldown_warning_sent_at).to be_within(1.second).of(Time.current)

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_mail(CheckinMailer)
      expect(user.reload).to be_cooldown

      travel 24.hours
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
    end

    it "pings the trusted contact with the new warning" do
      contact = create(:trusted_contact, user: user)

      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything).once
    end

    it "sends one warning and one ping in the run, and nothing in the next" do
      contact = create(:trusted_contact, user: user)
      contact.update!(last_pinged_at: 5.days.ago, last_confirmed_at: 4.days.ago, paused_until: 1.day.ago)

      expect { ProcessCheckinsJob.new.perform }
        .to have_enqueued_mail(CheckinMailer).once
        .and(have_enqueued_mail(TrustedContactMailer, :ping).once)

      travel 5.minutes
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_mail
      expect(user.reload).to be_cooldown
    end

    it "gives the final warning also to an account that has had more reminders than its setting asks for" do
      user.update_columns(checkin_attempts_sent: 5)

      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :cooldown_warning).once
      expect(user.reload).to have_attributes(state: "cooldown", checkin_attempts_sent: 3)
    end

    it "sends the next reminder itself when reminders are left and none has a time on record" do
      user.update_columns(checkin_attempts: 5, last_checkin_attempt_at: nil)

      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :grace_period_warning).once
      expect(user.reload).to be_grace
    end

    it "leaves reminders that are still to be sent to their own time" do
      user.update_columns(checkin_attempts: 5, last_checkin_attempt_at: 1.hour.ago)

      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_mail(CheckinMailer)
      expect(user.reload.cooldown_warning_sent_at).to be_nil

      travel 24.hours
      expect { ProcessCheckinsJob.new.perform }.to have_enqueued_mail(CheckinMailer, :grace_period_warning)
      expect(user.reload).to be_grace
    end

    it "does nothing for an account with no message to deliver" do
      user.messages.destroy_all

      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_mail(CheckinMailer)
    end
  end

  # Names and addresses are checked when they change. A trusted contact
  # saved before the limits must not stop the job, which would hold every
  # delivery on the instance.
  describe "a trusted contact with a name longer than the limit" do
    it "is pinged, and other accounts are still delivered" do
      owner = create(:user, :in_grace, checkin_attempts: 3, checkin_attempts_sent: 2, last_checkin_attempt_at: 8.days.ago)
      create(:message, :with_recipient, user: owner)
      contact = create(:trusted_contact, user: owner)
      contact.update_columns(name: "n" * 300)

      due = create(:user, :in_cooldown, cooldown_warning_sent_at: 30.days.ago)
      create(:message, :with_recipient, user: due)

      expect { ProcessCheckinsJob.new.perform }
        .to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
        .and(have_enqueued_job(DeliverMessagesJob).with(due.id))
    end
  end

  describe "one email per user per run" do
    it "sends only one email even if multiple phases would trigger" do
      # Simulate a user whose server was off for a long time:
      # - next_checkin_at is way in the past (would trigger initial attempt)
      # - already has attempts sent and next_attempt_due_at is past (would trigger followup)
      # - is in cooldown with delivery_due_at in the past (would trigger delivery)
      user = create(
        :user,
        :in_cooldown,
        checkin_attempts: 3,
        checkin_attempt_interval_hours: 24,
        last_checkin_attempt_at: 30.days.ago,
        cooldown_warning_sent_at: 30.days.ago
      )
      user.update_columns(
        next_checkin_at: 60.days.ago,
        checkin_attempts_sent: 3
      )
      create(:message, :with_recipient, user: user)

      # Without protection, this would trigger delivery immediately
      # With protection, only delivery should happen (last phase for this user)
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_job(DeliverMessagesJob).with(user.id).once

      # User should be delivered
      expect(user.reload.state).to eq("delivered")
    end

    it "processes only one reminder per run even after long downtime" do
      # User in active state with next_checkin_at way in the past
      user = create(:user, state: :active, checkin_attempt_interval_hours: 24)
      user.update_columns(
        next_checkin_at: 60.days.ago,
        checkin_attempts_sent: 0
      )
      create(:message, :with_recipient, user: user)

      # Should only send first reminder, not jump to delivery
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(CheckinMailer, :reminder).with(user, anything, a_hash_including(attempt_number: 1, attempt_total: 3)).once

      expect(user.reload.state).to eq("active")
      expect(user.checkin_attempts_sent).to eq(1)

      # Simulate time passing (next job run after interval)
      user.update_column(:last_checkin_attempt_at, 2.days.ago)

      # Second run should send second reminder
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(CheckinMailer, :grace_period_warning).with(user, anything, a_hash_including(attempt_number: 2, attempt_total: 3)).once

      expect(user.reload.state).to eq("grace")
      expect(user.checkin_attempts_sent).to eq(2)
    end
  end
end
