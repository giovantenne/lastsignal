# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261210120000_announce_again_deliveries_whose_date_may_have_moved")

RSpec::Matchers.define_negated_matcher :not_have_enqueued_job, :have_enqueued_job
RSpec::Matchers.define_negated_matcher :not_have_enqueued_mail, :have_enqueued_mail

RSpec.describe AnnounceAgainDeliveriesWhoseDateMayHaveMoved do
  def migrate
    ActiveRecord::Migration.suppress_messages { described_class.new.up }
  end

  # An account as an earlier version left it in cooldown: the final warning
  # went out `warned` ago, and nothing has saved the account row since.
  def account_in_cooldown(warned: 2.days, interval: 7.days)
    at = warned.ago
    user = create(:user, :in_cooldown, checkin_attempts: 3, checkin_attempt_interval_hours: interval.in_hours.to_i,
      last_checkin_attempt_at: at, cooldown_warning_sent_at: at)
    create(:message, :with_recipient, user: user)
    user.update_columns(updated_at: at - 10.days, last_checkin_confirmed_at: at - 60.days)
    user
  end

  # What the account form of an earlier version did in cooldown: it saved
  # the setting and left the cycle as it was.
  def shorten_interval(user, to:, at: 1.day.ago)
    user.update_columns(checkin_attempt_interval_hours: to.in_hours.to_i, updated_at: at)
  end

  def run_job
    ProcessCheckinsJob.new.perform
  end

  describe "an account whose attempt interval was shortened during cooldown" do
    let(:user) { account_in_cooldown(warned: 2.days, interval: 7.days) }

    before { shorten_interval(user, to: 1.day) }

    it "would be delivered by the first run without the migration, days before the date announced" do
      expect { run_job }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
    end

    it "is told a new date instead, and delivered one whole interval after that" do
      migrate
      expect(user.reload.cooldown_warning_sent_at).to be_nil

      expect { run_job }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
        .and(not_have_enqueued_job(DeliverMessagesJob))
      expect(user.reload).to be_cooldown
      expect(user.delivery_due_at).to be_within(1.second).of(1.day.from_now)

      travel 23.hours
      expect { run_job }.not_to have_enqueued_job(DeliverMessagesJob)
      expect { run_job }.not_to have_enqueued_mail(CheckinMailer)

      travel 1.hour + 1.minute
      expect { run_job }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
      expect(user.reload).to be_delivered
    end

    it "keeps the interval its owner chose" do
      migrate

      expect(user.reload.checkin_attempt_interval_hours).to eq(24)
    end

    it "does not depend on the audit log, which may hold no final warning or another date" do
      AuditLog.create!(user: user, action: "cooldown_warning_sent", actor_type: "system", created_at: 2.days.ago,
        metadata: { delivery_due_at: 1.day.ago.iso8601 })

      migrate

      expect { run_job }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_cooldown
    end

    it "still waits for a trusted contact's pause, then for the new ping and a whole interval" do
      contact = create(:trusted_contact, user: user)
      contact.update!(last_pinged_at: 2.days.ago, last_confirmed_at: 36.hours.ago, paused_until: 3.days.from_now)
      migrate

      expect { run_job }.to have_enqueued_mail(CheckinMailer, :cooldown_warning)
        .and(not_have_enqueued_mail(TrustedContactMailer, :ping))

      travel 2.days
      expect { run_job }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_cooldown

      travel 1.day + 1.minute
      expect { run_job }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
        .and(not_have_enqueued_job(DeliverMessagesJob))

      travel 1.day + 1.minute
      expect { run_job }.to have_enqueued_job(DeliverMessagesJob).with(user.id)
    end
  end

  it "clears the clock when reminders were added and the new final warning kept the first one's clock" do
    user = account_in_cooldown(warned: 10.minutes)
    user.update_columns(checkin_attempts: 4, checkin_attempts_sent: 4, cooldown_warning_sent_at: 3.days.ago)

    migrate

    expect(user.reload.cooldown_warning_sent_at).to be_nil
    expect { run_job }.to have_enqueued_mail(CheckinMailer, :cooldown_warning).and(not_have_enqueued_job(DeliverMessagesJob))
  end

  it "clears the clock when the audit log shows the trusted contact removed, or a setting changed, since the warning" do
    removed = account_in_cooldown
    changed = account_in_cooldown
    AuditLog.create!(user: removed, action: "trusted_contact_removed", actor_type: "user", created_at: 1.day.ago)
    AuditLog.create!(user: changed, action: "account_updated", actor_type: "user", created_at: 1.day.ago)

    migrate

    expect(removed.reload.cooldown_warning_sent_at).to be_nil
    expect(changed.reload.cooldown_warning_sent_at).to be_nil
  end

  it "goes by the final warning, not by a clock that restarted after a pause, to tell what came since" do
    user = account_in_cooldown(warned: 20.days)
    AuditLog.create!(user: user, action: "account_updated", actor_type: "user", created_at: 10.days.ago)
    user.update_columns(cooldown_warning_sent_at: 1.day.ago)

    migrate

    expect(user.reload.cooldown_warning_sent_at).to be_nil
  end

  it "clears the clock of an account with no record of a final warning" do
    user = account_in_cooldown
    user.update_columns(last_checkin_attempt_at: nil)

    migrate

    expect(user.reload.cooldown_warning_sent_at).to be_nil
  end

  # Versions before 1.2.0 logged neither the removal of the trusted contact
  # nor a change of settings. They did log the pause.
  describe "an account whose trusted contact granted a pause since the final warning" do
    let(:user) { account_in_cooldown }

    before do
      AuditLog.create!(user: user, action: "trusted_contact_pause_set", actor_type: "trusted_contact", created_at: 1.day.ago)
    end

    it "is told a new date when the contact is gone" do
      migrate

      expect(user.reload.cooldown_warning_sent_at).to be_nil
    end

    it "is told a new date whatever pauses other accounts hold" do
      create(:trusted_contact, user: account_in_cooldown, paused_until: 3.days.from_now)

      migrate

      expect(user.reload.cooldown_warning_sent_at).to be_nil
    end

    it "is found by the other entry a pause leaves, too" do
      AuditLog.where(user: user).update_all(action: "trusted_contact_confirmed")

      migrate

      expect(user.reload.cooldown_warning_sent_at).to be_nil
    end

    it "is found when the clock restarted after the pause, by the time of the final warning" do
      restarted = account_in_cooldown(warned: 20.days)
      AuditLog.create!(user: restarted, action: "trusted_contact_pause_set", actor_type: "trusted_contact", created_at: 19.days.ago)
      restarted.update_columns(cooldown_warning_sent_at: 1.day.ago)

      migrate

      expect(restarted.reload.cooldown_warning_sent_at).to be_nil
    end

    it "is told a new date when the contact is there and holds no pause any more" do
      create(:trusted_contact, user: user, paused_until: nil)

      migrate

      expect(user.reload.cooldown_warning_sent_at).to be_nil
    end

    it "is left alone while the pause is stored, running or over" do
      create(:trusted_contact, user: user, paused_until: 3.days.from_now)
      over = account_in_cooldown
      AuditLog.create!(user: over, action: "trusted_contact_confirmed", actor_type: "trusted_contact", created_at: 1.day.ago)
      create(:trusted_contact, user: over, paused_until: 1.hour.ago)

      expect { migrate }.not_to change { [ user, over ].map { |account| account.reload.cooldown_warning_sent_at } }
    end
  end

  # Until 1.2.1 a pause outlived the owner's check-in, so one granted in an
  # earlier cycle could be holding this delivery when the contact was removed.
  describe "an account whose trusted contact granted a pause before the final warning" do
    let(:user) { account_in_cooldown(warned: 2.days) }

    def pause_logged(until_time, at: 30.days.ago)
      AuditLog.create!(user: user, action: "trusted_contact_pause_set", actor_type: "trusted_contact", created_at: at,
        metadata: { trusted_contact_id: 7, paused_until: until_time&.iso8601 }.compact)
    end

    it "is told a new date when the pause reached past the warning and is stored no more" do
      pause_logged(5.days.from_now)

      migrate

      expect(user.reload.cooldown_warning_sent_at).to be_nil
      expect { run_job }.to have_enqueued_mail(CheckinMailer, :cooldown_warning).and(not_have_enqueued_job(DeliverMessagesJob))
    end

    it "is told a new date when that pause has ended since" do
      pause_logged(1.day.ago)

      migrate

      expect(user.reload.cooldown_warning_sent_at).to be_nil
    end

    it "is left alone when the pause had ended before the warning" do
      pause_logged(10.days.ago)

      expect { migrate }.not_to change { user.reload.cooldown_warning_sent_at }
    end

    it "does not make other accounts in cooldown be told a new date" do
      pause_logged(5.days.from_now)
      other = account_in_cooldown

      expect { migrate }.not_to change { other.reload.cooldown_warning_sent_at }
    end

    it "is left alone when it is not in cooldown" do
      pause_logged(5.days.from_now)
      user.update_columns(state: "grace")

      expect { migrate }.not_to change { user.reload.cooldown_warning_sent_at }
    end

    it "is left alone when the entry does not say until when, or says it unreadably" do
      pause_logged(nil)
      AuditLog.create!(user: user, action: "trusted_contact_confirmed", actor_type: "trusted_contact", created_at: 30.days.ago,
        metadata: { paused_until: "not a date" })
      [ "[1,2]", "5", "null", "not json" ].each do |raw|
        entry = AuditLog.create!(user: user, action: "trusted_contact_confirmed", actor_type: "trusted_contact", created_at: 30.days.ago)
        AuditLog.connection.execute("UPDATE audit_logs SET metadata = #{AuditLog.connection.quote(raw)} WHERE id = #{entry.id}")
      end
      AuditLog.connection.execute("UPDATE audit_logs SET metadata = NULL WHERE id = #{AuditLog.where(user: user).first.id}")

      expect { migrate }.not_to raise_error
      expect(user.reload.cooldown_warning_sent_at).to be_present
    end

    it "is left alone while that pause is still stored" do
      pause_logged(5.days.from_now)
      create(:trusted_contact, user: user, paused_until: 5.days.from_now)

      expect { migrate }.not_to change { user.reload.cooldown_warning_sent_at }
    end
  end

  it "leaves alone an account in cooldown that nothing has changed since its final warning" do
    untouched = account_in_cooldown
    restarted_after_pause = account_in_cooldown(warned: 20.days)
    restarted_after_pause.update_columns(cooldown_warning_sent_at: 1.day.ago)
    changed_before = account_in_cooldown
    AuditLog.create!(user: changed_before, action: "account_updated", actor_type: "user", created_at: 5.days.ago)
    AuditLog.create!(user: create(:user), action: "account_updated", actor_type: "user", created_at: 1.hour.ago)

    expect { migrate }.not_to change {
      [ untouched, restarted_after_pause, changed_before ].map { |user| user.reload.cooldown_warning_sent_at }
    }

    travel 5.days + 1.minute
    expect { run_job }.to have_enqueued_job(DeliverMessagesJob).with(untouched.id)
  end

  it "leaves alone accounts that are not in cooldown" do
    users = %w[active grace paused delivered].map do |state|
      account_in_cooldown.tap do |user|
        shorten_interval(user, to: 1.day)
        user.update_columns(state: state)
      end
    end

    expect { migrate }.not_to change { users.map { |user| user.reload.cooldown_warning_sent_at } }
  end

  it "changes nothing when run again, once the final warning has gone out again" do
    user = account_in_cooldown
    shorten_interval(user, to: 1.day)
    migrate
    run_job
    clock = user.reload.cooldown_warning_sent_at

    migrate

    expect(clock).to be_present
    expect(user.reload.cooldown_warning_sent_at).to eq(clock)
  end
end
