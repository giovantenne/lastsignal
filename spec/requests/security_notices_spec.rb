# frozen_string_literal: true

require "rails_helper"

# Changes that could stop or redirect a delivery are written to the audit log
# and the author is told by email (AccountMailer#security_notice), so that a
# change made by someone else with access to their mailbox is noticed.
RSpec.describe "Security notices", type: :request do
  let(:user) { create(:user) }

  before { sign_in_as(user) }

  def notice_with(*changes)
    have_enqueued_mail(AccountMailer, :security_notice).with(user, changes, anything)
  end

  def entries(action)
    AuditLog.where(user: user, action: action)
  end

  def expect_notice_logged(*kinds)
    entry = entries("security_notice_sent").sole
    expect(entry.actor_type).to eq("system")
    expect(entry.metadata).to eq("changes" => kinds)
  end

  describe "POST /account/regenerate_recovery_code" do
    it "logs the new code and emails the author, without the code" do
      expect {
        post regenerate_recovery_code_account_path
      }.to notice_with({ kind: "recovery_code_regenerated" }).exactly(:once)

      entry = entries("recovery_code_regenerated").sole
      expect(entry.metadata).to eq({})
      expect_notice_logged("recovery_code_regenerated")

      shown_code = Nokogiri::HTML.parse(response.body).at_css("code").text.strip
      expect(shown_code).to match(/\A\w{4}-\w{4}-\w{4}-\w{4}\z/)
      expect(AuditLog.where(user: user).map { |log| log.metadata.to_json }.join).not_to include(shown_code.delete("-"))
    end
  end

  describe "POST /dashboard/acknowledge_recovery_code" do
    it "logs the acknowledgement once, without an email" do
      expect {
        post acknowledge_recovery_code_dashboard_path
        post acknowledge_recovery_code_dashboard_path
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)

      expect(entries("recovery_code_acknowledged").count).to eq(1)
      expect(user.reload.recovery_code_viewed?).to be true
    end
  end

  describe "the recovery code shown at a login" do
    it "is not a security notice" do
      expect {
        sign_in_as(user)
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)
    end
  end

  describe "POST /account/generate_external_checkin_token" do
    it "emails the author, without the token" do
      expect {
        post generate_external_checkin_token_account_path
      }.to notice_with({ kind: "external_checkin_token_generated" }).exactly(:once)

      expect(entries("external_checkin_token_generated").count).to eq(1)
      expect_notice_logged("external_checkin_token_generated")
    end
  end

  describe "DELETE /account/revoke_external_checkin_token" do
    it "emails the author" do
      user.generate_external_checkin_token!

      expect {
        delete revoke_external_checkin_token_account_path
      }.to notice_with({ kind: "external_checkin_token_revoked" }).exactly(:once)

      expect(entries("external_checkin_token_revoked").count).to eq(1)
      expect_notice_logged("external_checkin_token_revoked")
    end
  end

  describe "DELETE /recipients/:id" do
    let!(:recipient) { create(:recipient, :accepted, user: user, name: "Anna") }

    it "logs the removal and emails the author, naming the recipient but not their address" do
      expect {
        delete recipient_path(recipient)
      }.to notice_with({ kind: "recipient_removed", recipient_name: "Anna" }).exactly(:once)

      expect(Recipient.exists?(recipient.id)).to be false
      expect(entries("recipient_removed").sole.metadata).to eq("recipient_id" => recipient.id)
      expect_notice_logged("recipient_removed")
    end
  end

  describe "POST /emergency" do
    before { delete logout_path }

    it "emails the author when the emergency stop is used, without the new code" do
      code = user.generate_recovery_code!

      expect {
        post emergency_path, params: { email: user.email, recovery_code: code }
      }.to notice_with({ kind: "emergency_stop" }).exactly(:once)

      expect(user.reload).to be_paused
      expect_notice_logged("emergency_stop")
    end

    it "sends nothing for a wrong code" do
      expect {
        post emergency_path, params: { email: user.email, recovery_code: "WRONG-CODE-0000-0000" }
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)
    end
  end

  describe "POST /dashboard/pause" do
    it "emails the author" do
      expect {
        post pause_dashboard_path
      }.to notice_with({ kind: "checkins_paused" }).exactly(:once)

      expect(user.reload).to be_paused
      expect(entries("checkin_paused").count).to eq(1)
      expect_notice_logged("checkins_paused")
    end

    it "does not email the author when check-ins are already paused" do
      post pause_dashboard_path

      expect {
        post pause_dashboard_path
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)
    end
  end

  describe "POST /dashboard/unpause" do
    it "does not email the author" do
      user.pause!

      expect {
        post unpause_dashboard_path
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)
    end
  end

  describe "PATCH /recipients/:id" do
    let(:recipient) { create(:recipient, :accepted, user: user, name: "Anna", email: "anna@example.com") }

    it "logs the change by id and emails the author with the recipient's name" do
      expect {
        patch recipient_path(recipient), params: { recipient: { email: "anna@example.org", name: "Anna" } }
      }.to notice_with({ kind: "recipient_email_changed", recipient_name: "Anna" }).exactly(:once)

      expect(entries("recipient_email_changed").sole.metadata).to eq("recipient_id" => recipient.id)
      expect_notice_logged("recipient_email_changed")
    end

    it "names the recipient as they were known before the edit" do
      expect {
        patch recipient_path(recipient), params: { recipient: { email: "bob@example.org", name: "Bob" } }
      }.to notice_with({ kind: "recipient_email_changed", recipient_name: "Anna" })
    end

    it "leaves the name out when the recipient has none" do
      recipient.update!(name: nil)

      expect {
        patch recipient_path(recipient), params: { recipient: { email: "anna@example.org", name: "" } }
      }.to notice_with({ kind: "recipient_email_changed", recipient_name: nil })
    end

    it "does not email the author when only the name changes" do
      expect {
        patch recipient_path(recipient), params: { recipient: { email: "anna@example.com", name: "Anna B" } }
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)
    end

    it "does not email the author when the new address is invalid" do
      expect {
        patch recipient_path(recipient), params: { recipient: { email: "not an address", name: "Anna" } }
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)

      expect(response).to have_http_status(:unprocessable_content)
      expect(entries("recipient_email_changed")).to be_empty
    end
  end

  describe "PATCH /account" do
    # What the edit form sends: every field, days not hours, an empty
    # trusted contact section when there is none.
    def form_params(interval: 30, attempts: 3, attempt_interval: 7, contact: {})
      {
        user: {
          checkin_interval_days: interval,
          checkin_attempts: attempts,
          checkin_attempt_interval_days: attempt_interval,
          trusted_contact_attributes: { name: "", email: "", pause_duration_days: "" }.merge(contact)
        }
      }
    end

    def contact_params(contact, **overrides)
      {
        id: contact.id,
        name: contact.name.to_s,
        email: contact.email,
        pause_duration_days: contact.pause_duration_hours ? contact.pause_duration_hours / 24 : "",
        _destroy: "0"
      }.merge(overrides)
    end

    it "emails nothing and logs nothing when the form is saved unchanged" do
      expect {
        patch account_path, params: form_params
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)

      expect(response).to redirect_to(account_path)
      expect(AuditLog.where(user: user, action: %w[account_updated security_notice_sent])).to be_empty
    end

    it "emails nothing when a setting is cleared to a default of the same value" do
      allow(AppConfig).to receive(:checkin_default_attempts).and_return(3)

      expect {
        patch account_path, params: form_params(attempts: "")
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)

      expect(user.reload.checkin_attempts).to be_nil
    end

    it "logs the changed settings with old and new values and emails the author once" do
      settings = {
        checkin_interval_days: { from: 30, to: 60 },
        checkin_attempt_interval_days: { from: 7, to: 14 }
      }

      expect {
        patch account_path, params: form_params(interval: 60, attempt_interval: 14)
      }.to notice_with({ kind: "checkin_settings_changed", settings: settings }).exactly(:once)

      expect(entries("account_updated").sole.metadata).to eq(
        "checkin_interval_days" => { "from" => 30, "to" => 60 },
        "checkin_attempt_interval_days" => { "from" => 7, "to" => 14 }
      )
      expect_notice_logged("checkin_settings_changed")
    end

    it "emails nothing and logs nothing when validation fails" do
      expect {
        patch account_path, params: form_params(interval: 60, attempts: 999)
      }.not_to have_enqueued_mail(AccountMailer, :security_notice)

      expect(response).to have_http_status(:unprocessable_content)
      expect(AuditLog.where(user: user, action: %w[account_updated security_notice_sent])).to be_empty
      expect(user.reload.checkin_interval_hours).to eq(720)
    end

    context "with the trusted contact" do
      it "logs an added contact by id and emails the author" do
        expect {
          patch account_path, params: form_params(contact: { name: "Jo", email: "jo@example.com" })
        }.to notice_with({ kind: "trusted_contact_added" }).exactly(:once)

        contact = user.reload.trusted_contact
        expect(entries("trusted_contact_added").sole.metadata).to eq("trusted_contact_id" => contact.id)
        expect_notice_logged("trusted_contact_added")
      end

      it "logs a changed contact by the fields that changed and emails the author" do
        contact = create(:trusted_contact, user: user, email: "jo@example.com", pause_duration_hours: 168)

        expect {
          patch account_path, params: form_params(contact: contact_params(contact, email: "jo@example.org", pause_duration_days: 10))
        }.to notice_with({ kind: "trusted_contact_changed", fields: %w[email pause_duration_days] }).exactly(:once)

        metadata = entries("trusted_contact_changed").sole.metadata
        expect(metadata).to eq(
          "trusted_contact_id" => contact.id,
          "changed_fields" => %w[email pause_duration_days],
          "pause_duration_days" => { "from" => 7, "to" => 10 }
        )
        expect(metadata.to_json).not_to include("jo@example")
      end

      it "logs a removed contact by id and emails the author" do
        contact = create(:trusted_contact, user: user)

        expect {
          patch account_path, params: form_params(contact: contact_params(contact, _destroy: "1"))
        }.to notice_with({ kind: "trusted_contact_removed" }).exactly(:once)

        expect(user.reload.trusted_contact).to be_nil
        expect(entries("trusted_contact_removed").sole.metadata).to eq("trusted_contact_id" => contact.id)
      end

      it "emails nothing when the contact is saved unchanged, an empty name included" do
        contact = create(:trusted_contact, user: user, name: nil, pause_duration_hours: nil)

        expect {
          patch account_path, params: form_params(contact: contact_params(contact))
        }.not_to have_enqueued_mail(AccountMailer, :security_notice)

        expect(AuditLog.where(user: user).where("action LIKE 'trusted_contact_%'")).to be_empty
      end

      it "emails nothing when the new contact's address is invalid" do
        expect {
          patch account_path, params: form_params(interval: 60, contact: { email: "not an address" })
        }.not_to have_enqueued_mail(AccountMailer, :security_notice)

        expect(response).to have_http_status(:unprocessable_content)
        expect(user.reload.trusted_contact).to be_nil
        expect(user.checkin_interval_hours).to eq(720)
      end
    end

    it "lists settings and the trusted contact in one email" do
      settings = { checkin_attempts: { from: 3, to: 4 } }

      expect {
        patch account_path, params: form_params(attempts: 4, contact: { email: "jo@example.com" })
      }.to notice_with(
        { kind: "checkin_settings_changed", settings: settings },
        { kind: "trusted_contact_added" }
      ).exactly(:once)

      expect_notice_logged("checkin_settings_changed", "trusted_contact_added")
    end
  end

  describe "a wrong recovery code" do
    def expect_invalid_code_logged(attempted_action)
      entry = entries("recovery_code_invalid").sole
      expect(entry.metadata).to eq("attempted_action" => attempted_action)
      expect(entry.metadata.to_json).not_to include("WRONG")
    end

    context "on a delivered account" do
      let(:user) { create(:user, :delivered) }

      it "is logged on reset after delivery" do
        post reset_after_delivery_account_path, params: { recovery_code: "WRONG-CODE-0000-0000" }

        expect(user.reload).to be_delivered
        expect_invalid_code_logged("reset_after_delivery")
      end

      it "is logged on account deletion" do
        delete account_path, params: { recovery_code: "WRONG-CODE-0000-0000" }

        expect(User.exists?(user.id)).to be true
        expect_invalid_code_logged("delete_account")
      end

      it "is not logged when the code is right" do
        code = user.generate_recovery_code!
        post reset_after_delivery_account_path, params: { recovery_code: code }

        expect(entries("recovery_code_invalid")).to be_empty
      end
    end

    it "is logged on an emergency stop for an existing account" do
      delete logout_path

      post emergency_path, params: { email: user.email, recovery_code: "WRONG-CODE-0000-0000" }

      expect(response).to have_http_status(:unprocessable_content)
      expect_invalid_code_logged("emergency_stop")
    end
  end
end
