# frozen_string_literal: true

require "rails_helper"

RSpec.describe CheckinMailer, type: :mailer do
  describe "#reminder" do
    let(:user) { create(:user, email: "test@example.com", next_checkin_at: 1.day.from_now) }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let(:mail) { described_class.reminder(user, raw_token, attempt_number: 1, attempt_total: 3) }

    it "sends to user email" do
      expect(mail.to).to eq([ "test@example.com" ])
    end

    it "has appropriate subject" do
      expect(mail.subject).to include("Check-in reminder")
    end

    it "includes check-in URL with token" do
      expect(mail.body.encoded).to include(raw_token)
    end
  end

  describe "#grace_period_warning" do
    let(:user) { create(:user, :in_grace, email: "test@example.com") }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let(:mail) { described_class.grace_period_warning(user, raw_token, attempt_number: 2, attempt_total: 3) }

    it "sends to user email" do
      expect(mail.to).to eq([ "test@example.com" ])
    end

    it "has urgent subject" do
      expect(mail.subject).to include("missed your")
    end

    it "includes check-in URL" do
      expect(mail.body.encoded).to include(raw_token)
    end
  end

  describe "#cooldown_warning" do
    let(:user) { create(:user, :in_cooldown, email: "test@example.com") }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let(:mail) { described_class.cooldown_warning(user, raw_token, attempt_number: 3, attempt_total: 3) }

    it "sends to user email" do
      expect(mail.to).to eq([ "test@example.com" ])
    end

    it "has urgent subject" do
      expect(mail.subject).to include("URGENT")
    end

    it "includes check-in URL with token" do
      expect(mail.body.encoded).to include(raw_token)
    end

    # The email is rendered by a worker of the queue, which may read the
    # account before the transaction that started the delivery clock commits.
    context "when the account as stored has no delivery clock yet" do
      let(:user) { create(:user, :in_cooldown, email: "test@example.com", cooldown_warning_sent_at: nil) }
      let(:due) { Time.utc(2026, 12, 24, 9, 30) }

      it "shows the date it was given, in both parts" do
        mail = described_class.cooldown_warning(user, raw_token, attempt_number: 3, attempt_total: 3, delivery_due_at: due)

        [ mail.text_part, mail.html_part ].each do |part|
          expect(part.body.decoded).to include("December 24, 2026 at 09:30 UTC")
          expect(part.body.decoded).not_to include("Soon")
        end
      end
    end

    it "reads the date from the account when it is given none, as for an email queued by an earlier version" do
      user.update_columns(cooldown_warning_sent_at: Time.utc(2026, 12, 1, 9, 30), checkin_attempt_interval_hours: 48)

      expect(mail.text_part.body.decoded).to include("MESSAGES WILL BE DELIVERED: December 03, 2026 at 09:30 UTC")
    end

    it "tells the next reminder's time it was given, not the one the account shows when it is rendered" do
      stale = create(:user, :in_grace, last_checkin_attempt_at: Time.utc(2026, 12, 1, 9, 30), checkin_attempt_interval_hours: 24)
      given = Time.utc(2026, 12, 9, 9, 30)

      [
        described_class.reminder(stale, raw_token, attempt_number: 1, attempt_total: 3, next_attempt_at: given),
        described_class.grace_period_warning(stale, raw_token, attempt_number: 2, attempt_total: 3, next_attempt_at: given)
      ].each do |email|
        expect(email.text_part.body.decoded).to include("Next reminder: December 09, 2026 at 09:30 UTC")
      end

      old_shape = described_class.grace_period_warning(stale, raw_token, attempt_number: 2, attempt_total: 3)
      expect(old_shape.text_part.body.decoded).to include("Next reminder: December 02, 2026 at 09:30 UTC")
    end
  end

  describe "#delivery_notice" do
    let(:user) { create(:user, :in_cooldown, delivered_at: Time.current, email: "test@example.com") }
    let(:recipients) { [ "recipient1@example.com", "recipient2@example.com" ] }
    let(:mail) { described_class.delivery_notice(user, recipients) }

    it "sends to user email" do
      expect(mail.to).to eq([ "test@example.com" ])
    end

    it "has delivered subject" do
      expect(mail.subject).to include("delivered to recipients")
    end

    it "includes recipient emails" do
      expect(mail.body.encoded).to include("recipient1@example.com")
    end
  end

  describe "#reset_after_delivery_notice" do
    let(:user) { create(:user, email: "test@example.com", next_checkin_at: 1.week.from_now) }
    let(:mail) { described_class.reset_after_delivery_notice(user) }

    it "sends to user email" do
      expect(mail.to).to eq([ "test@example.com" ])
    end

    it "has reset subject" do
      expect(mail.subject).to include("reset to active")
    end

    it "explains what happened and what to do if it wasn't the user" do
      expect(mail.body.encoded).to include("delivery links")
      expect(mail.body.encoded).to include("If this wasn")
      expect(mail.body.encoded).to include(login_url)
    end
  end
end
