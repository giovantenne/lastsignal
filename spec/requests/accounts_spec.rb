# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Accounts", type: :request do
  describe "GET /account" do
    it "disables caching for authenticated pages" do
      user = create(:user)
      sign_in_as(user)

      get account_path

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.headers["Pragma"]).to eq("no-cache")
    end

    it "disables Turbo for one-time secret generation forms" do
      user = create(:user)
      sign_in_as(user)

      get account_path

      document = Nokogiri::HTML.parse(response.body)

      generate_token_form = document.at_css("form[action='#{generate_external_checkin_token_account_path}']")
      recovery_code_form = document.at_css("form[action='#{regenerate_recovery_code_account_path}']")

      expect(generate_token_form).to be_present
      expect(generate_token_form["data-turbo"]).to eq("false")

      expect(recovery_code_form).to be_present
      expect(recovery_code_form["data-turbo"]).to eq("false")
    end

    it "points delivered users to the dashboard to delete their account" do
      user = create(:user, :delivered)
      sign_in_as(user)

      get account_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("delete it from the")
      expect(response.body).not_to include("Delete Account")
    end
  end

  describe "PATCH /account while reminders are running" do
    let(:user) do
      create(:user, :in_cooldown, checkin_interval_hours: 30 * 24, checkin_attempts: 3,
        checkin_attempt_interval_hours: 7 * 24, last_checkin_attempt_at: 2.days.ago, cooldown_warning_sent_at: 2.days.ago)
    end

    before do
      create(:message, :with_recipient, user: user)
      sign_in_as(user)
      # Signing in is a check-in. Put the account back where it was.
      user.update_columns(state: "cooldown", checkin_attempts_sent: 3, last_checkin_attempt_at: 2.days.ago,
        cooldown_warning_sent_at: 2.days.ago, last_checkin_confirmed_at: 40.days.ago)
    end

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

    it "does not deliver earlier than announced when the attempt interval is shortened in cooldown" do
      patch account_path, params: form_params(attempt_interval: 1)

      expect(user.reload).to be_active
      expect(user.last_checkin_confirmed_at).to be_within(1.second).of(Time.current)
      expect(user.cooldown_warning_sent_at).to be_nil
      expect(flash[:notice]).to include("counted as a check-in")
      expect(AuditLog.where(user: user, action: "checkin_confirmed").last.metadata).to include("source" => "account_settings")
      expect(AuditLog.where(user: user, action: "security_notice_sent").last.metadata)
        .to eq("changes" => %w[checkin_settings_changed checkin_cycle_restarted])

      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_active
    end

    it "does not strand the account when the number of reminders is lowered in grace" do
      user.update_columns(state: "grace", checkin_attempts: 5, checkin_attempts_sent: 3, cooldown_warning_sent_at: nil)

      patch account_path, params: form_params(attempts: 3)

      expect(user.reload).to be_active
      expect(user.checkin_attempts_sent).to eq(0)
      expect(user.next_checkin_at).to be_within(1.second).of(30.days.from_now)
    end

    it "does not deliver when the trusted contact is removed while its pause holds the delivery" do
      contact = create(:trusted_contact, user: user)
      contact.update!(last_pinged_at: 2.days.ago, last_confirmed_at: 1.day.ago, paused_until: 10.days.from_now)
      user.update_columns(cooldown_warning_sent_at: 20.days.ago)

      patch account_path, params: form_params(contact: contact_params(contact, _destroy: "1"))

      expect(TrustedContact.where(user_id: user.id)).to be_empty
      expect(user.reload).to be_active
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_active
    end

    it "leaves the cycle alone when nothing about check-ins changes" do
      contact = create(:trusted_contact, user: user)

      patch account_path, params: form_params(contact: contact_params(contact, name: "Another name"))

      expect(contact.reload.name).to eq("Another name")
      expect(user.reload).to be_cooldown
      expect(user.cooldown_warning_sent_at).to be_within(1.second).of(2.days.ago)
      expect(flash[:notice]).to eq("Your settings have been updated.")
      expect(AuditLog.where(user: user, action: "checkin_confirmed", created_at: 1.minute.ago..)).to be_empty
    end

    # A blank setting is the default. The audit entry and the security notice
    # see no change there, so neither may the cycle: it would restart with
    # nothing telling the owner.
    it "leaves the cycle alone when a default is typed out or cleared" do
      user.update_columns(checkin_attempts: nil, checkin_attempt_interval_hours: nil)
      default_interval_days = AppConfig.checkin_default_attempt_interval_hours / 24

      [
        form_params(attempts: AppConfig.checkin_default_attempts, attempt_interval: default_interval_days),
        form_params(attempts: "", attempt_interval: "")
      ].each do |params|
        expect { patch account_path, params: params }.not_to have_enqueued_mail(AccountMailer, :security_notice)

        expect(user.reload).to be_cooldown
        expect(flash[:notice]).to eq("Your settings have been updated.")
      end
      expect(AuditLog.where(user: user, action: "checkin_confirmed", created_at: 1.minute.ago..)).to be_empty
    end

    it "says on the form that saving counts as a check-in, only while reminders are running" do
      get edit_account_path
      expect(response.body).to include("counts as a check-in")

      user.update_columns(state: "active", checkin_attempts_sent: 0, cooldown_warning_sent_at: nil)
      get edit_account_path
      expect(response.body).not_to include("counts as a check-in")
    end

    it "saves nothing when the delivery was decided after the request was let in" do
      allow_any_instance_of(AccountsController).to receive(:prevent_delivered_actions).and_wrap_original do |guard, *args|
        result = guard.call(*args)
        user.update_columns(state: "delivered", delivered_at: Time.current) unless User.find(user.id).delivered?
        result
      end

      patch account_path, params: form_params(attempt_interval: 1)

      expect(response).to redirect_to(dashboard_path)
      expect(user.reload).to be_delivered
      expect(user.checkin_attempt_interval_hours).to eq(7 * 24)
    end

    it "does not resume check-ins that are paused" do
      user.update_columns(state: "paused", next_checkin_at: nil, checkin_attempts_sent: 0, last_checkin_attempt_at: nil)

      patch account_path, params: form_params(attempts: 5)

      expect(user.reload).to be_paused
      expect(user.checkin_attempts).to eq(5)
    end

    it "reschedules without a check-in when the account is active" do
      user.update_columns(state: "active", checkin_attempts_sent: 0, last_checkin_attempt_at: nil,
        cooldown_warning_sent_at: nil, last_checkin_confirmed_at: 5.days.ago, next_checkin_at: 25.days.from_now)

      patch account_path, params: form_params(interval: 60)

      expect(user.reload).to be_active
      expect(user.last_checkin_confirmed_at).to be_within(1.second).of(5.days.ago)
      expect(user.next_checkin_at).to be_within(1.second).of(55.days.from_now)
      expect(flash[:notice]).to eq("Your settings have been updated.")
    end
  end

  describe "POST /account/generate_external_checkin_token" do
    it "generates a token and logs the action" do
      user = create(:user)
      sign_in_as(user)

      expect {
        post generate_external_checkin_token_account_path
      }.to change(AuditLog, :count).by(2)

      expect(response).to have_http_status(:ok)
      expect(AuditLog.order(:id).last(2).map(&:action)).to eq(%w[external_checkin_token_generated security_notice_sent])
      expect(response.headers["Cache-Control"]).to include("no-store")

      user.reload
      expect(user.external_checkin_token_digest).to be_present
      expect(user.external_checkin_token_generated_at).to be_present
      expect(response.body).to include("Copy this token now")
    end
  end

  describe "DELETE /account/revoke_external_checkin_token" do
    it "revokes the token and logs the action" do
      user = create(:user)
      user.generate_external_checkin_token!
      sign_in_as(user)

      expect {
        delete revoke_external_checkin_token_account_path
      }.to change(AuditLog.for_action("external_checkin_token_revoked"), :count).by(1)

      expect(response).to redirect_to(account_path)

      user.reload
      expect(user.external_checkin_token_digest).to be_nil
      expect(user.external_checkin_token_generated_at).to be_nil
      expect(user.external_checkin_last_used_at).to be_nil
    end
  end

  describe "POST /account/reset_after_delivery" do
    let(:user) { create(:user, :delivered) }
    let(:recovery_code) { user.generate_recovery_code! }
    let(:recipient) { create(:recipient, :accepted, user: user) }
    let!(:delivery_token) { create(:delivery_token, recipient: recipient) }

    before do
      sign_in_as(user)
      recovery_code
    end

    it "requires authentication" do
      delete logout_path
      post reset_after_delivery_account_path, params: { recovery_code: recovery_code }
      expect(response).to redirect_to(login_path)
    end

    context "with a valid recovery code" do
      it "resets the account, revokes delivery links, logs and emails the user" do
        expect {
          post reset_after_delivery_account_path, params: { recovery_code: recovery_code }
        }.to change(AuditLog, :count).by(1)
          .and have_enqueued_mail(CheckinMailer, :reset_after_delivery_notice).with(user)

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:notice]).to include("active again")
        expect(AuditLog.last.action).to eq("state_reset_after_delivery")

        user.reload
        expect(user.state).to eq("active")
        expect(user.delivered_at).to be_nil
        expect(user.next_checkin_at).to be > Time.current
        expect(delivery_token.reload).to be_revoked
      end

      it "makes the delivered dashboard card disappear" do
        get dashboard_path
        expect(response.body).to include("Account Is Read-Only")
        expect(response.body).to include(reset_after_delivery_account_path)

        post reset_after_delivery_account_path, params: { recovery_code: recovery_code }

        get dashboard_path
        expect(response.body).not_to include("Account Is Read-Only")
      end
    end

    context "with an invalid recovery code" do
      it "changes nothing, logs the failed attempt and shows an alert" do
        expect {
          post reset_after_delivery_account_path, params: { recovery_code: "WRONG-CODE-0000-0000" }
        }.to change(AuditLog, :count).by(1)

        expect(AuditLog.last.action).to eq("recovery_code_invalid")

        expect(user.reload.state).to eq("delivered")
        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to include("Invalid recovery code")
        expect(delivery_token.reload).not_to be_revoked
        expect(ActionMailer::Base.deliveries).to be_empty
      end

      it "changes nothing when the code is missing" do
        post reset_after_delivery_account_path
        expect(response).to redirect_to(dashboard_path)
        expect(user.reload.state).to eq("delivered")
      end
    end

    context "when the user is not delivered" do
      let(:user) { create(:user, :in_cooldown) }

      it "redirects with an alert and does not change state" do
        post reset_after_delivery_account_path, params: { recovery_code: recovery_code }

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to include("not in delivered state")
        # Login counts as a check-in, so the user is active (not delivered) here.
        expect(user.reload.state).to eq("active")
        expect(delivery_token.reload).not_to be_revoked
      end
    end

    it "rate limits repeated attempts" do
      # The counters start again at each new period of the clock
      freeze_time
      original_store = Rack::Attack.cache.store
      Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new

      5.times do
        post reset_after_delivery_account_path, params: { recovery_code: "WRONG-CODE-0000-0000" }
        expect(response).not_to have_http_status(:too_many_requests)
      end

      post reset_after_delivery_account_path, params: { recovery_code: "WRONG-CODE-0000-0000" }

      expect(response).to have_http_status(:too_many_requests)
    ensure
      Rack::Attack.cache.store = original_store
    end
  end

  describe "DELETE /account" do
    context "when the user is not delivered" do
      it "deletes the account without a recovery code" do
        user = create(:user)
        sign_in_as(user)

        delete account_path

        expect(response).to redirect_to(login_path)
        expect(User.exists?(user.id)).to be false
      end
    end

    context "when the user is delivered" do
      let(:user) { create(:user, :delivered) }
      let(:recovery_code) { user.generate_recovery_code! }

      before do
        sign_in_as(user)
        recovery_code
      end

      it "deletes the account with a valid recovery code" do
        recipient = create(:recipient, :accepted, user: user)
        token = create(:delivery_token, recipient: recipient)

        delete account_path, params: { recovery_code: recovery_code }

        expect(response).to redirect_to(login_path)
        expect(flash[:notice]).to include("deleted")
        expect(User.exists?(user.id)).to be false
        expect(DeliveryToken.exists?(token.id)).to be false
      end

      it "refuses to delete with an invalid recovery code" do
        delete account_path, params: { recovery_code: "WRONG-CODE-0000-0000" }

        expect(response).to redirect_to(dashboard_path)
        expect(flash[:alert]).to include("Invalid recovery code")
        expect(User.exists?(user.id)).to be true
        expect(user.reload.state).to eq("delivered")
      end

      it "refuses to delete without a recovery code" do
        delete account_path

        expect(response).to redirect_to(dashboard_path)
        expect(User.exists?(user.id)).to be true
      end
    end
  end
end
