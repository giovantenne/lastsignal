# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Trusted Contact", type: :request do
  # The link is sent when the account enters cooldown, and is only of use there.
  let(:user) { create(:user, :in_cooldown) }
  let(:contact) { create(:trusted_contact, user: user) }

  def invalid_link_entries(reason)
    AuditLog.for_action("trusted_contact_token_invalid").select { |entry| entry.metadata["reason"] == reason }
  end

  describe "GET /trusted_contact/:token" do
    it "redirects for invalid token" do
      get trusted_contact_path(token: "invalid")

      expect(response).to redirect_to(login_path)
    end

    it "renders confirmation page for valid token" do
      raw_token = contact.generate_token!

      get trusted_contact_path(token: raw_token)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.body).to include("Confirm status")
    end
  end

  describe "POST /trusted_contact/:token/confirm" do
    it "confirms and pauses delivery" do
      raw_token = contact.generate_token!

      post trusted_contact_confirm_path(token: raw_token)

      expect(response).to have_http_status(:ok)
      expect(contact.reload.paused_until).to be_present
      expect(contact.token_digest).to be_nil
    end

    it "rejects expired token" do
      raw_token = contact.generate_token!

      travel_to(AppConfig.trusted_contact_token_ttl_hours.hours.from_now + 1.hour) do
        post trusted_contact_confirm_path(token: raw_token)
      end

      expect(response).to redirect_to(login_path)
    end

    it "works once" do
      raw_token = contact.generate_token!
      post trusted_contact_confirm_path(token: raw_token)
      first_pause = contact.reload.paused_until

      travel_to(1.day.from_now) { post trusted_contact_confirm_path(token: raw_token) }

      expect(response).to redirect_to(login_path)
      expect(contact.reload.paused_until).to eq(first_pause)
    end
  end

  # GHSA-8m94-7cpv-xmw3: the link sent to a contact kept working after the
  # owner replaced that contact with another address.
  describe "after the owner replaces the contact" do
    let(:contact) { create(:trusted_contact, user: user, email: "former@example.com") }
    let!(:former_link) { contact.generate_token! }

    # The owner edits the account from a session that is already open:
    # signing in would itself count as a check-in.
    def replace_contact_from_open_session(attributes)
      sign_in_as(user)
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: 1.hour.ago, last_checkin_attempt_at: 1.hour.ago,
                          checkin_attempts_sent: 3, next_checkin_at: 20.days.ago)
      contact.update_columns(token_digest: Digest::SHA256.hexdigest(former_link),
                             token_expires_at: 6.days.from_now, last_pinged_at: 1.hour.ago)

      patch account_path, params: { user: { trusted_contact_attributes: { id: contact.id }.merge(attributes) } }
      expect(response).to redirect_to(account_path)
      delete logout_path
    end

    it "refuses the former contact's link, on the page and on confirmation" do
      replace_contact_from_open_session(email: "replacement@example.com")
      expect(user.reload).to be_cooldown
      expect(contact.reload.email).to eq("replacement@example.com")

      get trusted_contact_path(token: former_link)
      expect(response).to redirect_to(login_path)

      expect {
        post trusted_contact_confirm_path(token: former_link)
      }.not_to have_enqueued_mail(TrustedContactMailer, :confirmation_notice)

      expect(response).to redirect_to(login_path)
      expect(contact.reload.paused_until).to be_nil
      expect(AuditLog.for_action("trusted_contact_pause_set")).to be_empty
      expect(invalid_link_entries("not_found").size).to eq(2)
    end

    it "pings the replacement on the next run, with a link that works" do
      create(:message, :with_recipient, user: user)
      replace_contact_from_open_session(email: "replacement@example.com")

      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)

      expect(contact.reload.token_digest).to be_present
      expect(contact.token_digest).not_to eq(Digest::SHA256.hexdigest(former_link))
      expect(TrustedContact.find_by_token(former_link)).to be_nil
    end

    it "keeps the former contact's link when the address is unchanged" do
      replace_contact_from_open_session(email: " FORMER@example.com", name: "Renamed", pause_duration_days: 20)

      post trusted_contact_confirm_path(token: former_link)

      expect(response).to have_http_status(:ok)
      expect(contact.reload.paused_until).to be_within(1.minute).of(20.days.from_now)
    end

    it "does not start a delivery that the former contact had paused" do
      create(:message, :with_recipient, user: user)
      sign_in_as(user)
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: 20.days.ago, last_checkin_attempt_at: 20.days.ago,
                          checkin_attempts_sent: 3, next_checkin_at: 40.days.ago)
      contact.update_columns(paused_until: 3.days.from_now, last_pinged_at: 12.days.ago, last_confirmed_at: 12.days.ago)
      expect(user.reload.delivery_due_at).to be < Time.current

      patch account_path, params: { user: { trusted_contact_attributes: { id: contact.id, email: "replacement@example.com" } } }

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_cooldown
      expect(contact.reload.pause_active?).to be(true)
    end
  end

  describe "when no delivery is pending" do
    {
      "active" => [],
      "in grace" => [ :in_grace ],
      "paused" => [ :paused ],
      "delivered" => [ :delivered ]
    }.each do |description, traits|
      it "refuses a link that has not expired on an account that is #{description}" do
        contact = create(:trusted_contact, user: create(:user, *traits))
        raw_token = contact.generate_token!

        get trusted_contact_path(token: raw_token)
        expect(response).to redirect_to(login_path)

        post trusted_contact_confirm_path(token: raw_token)

        expect(response).to redirect_to(login_path)
        expect(contact.reload.paused_until).to be_nil
        expect(contact.token_digest).to be_present
        expect(invalid_link_entries("no_delivery_pending").map(&:user_id)).to eq([ contact.user_id ] * 2)
      end
    end

    it "refuses the link once the owner has checked in" do
      raw_token = contact.generate_token!
      user.update!(checkin_token_digest: Digest::SHA256.hexdigest("owner-checkin-link"))

      post complete_checkin_path(token: "owner-checkin-link")
      expect(user.reload).to be_active

      post trusted_contact_confirm_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(contact.reload).to have_attributes(paused_until: nil, token_digest: nil)
    end

    it "refuses the link when the owner checks in while the contact has the page open" do
      raw_token = contact.generate_token!
      get trusted_contact_path(token: raw_token)
      expect(response).to have_http_status(:ok)

      user.update_columns(state: "active", cooldown_warning_sent_at: nil)

      post trusted_contact_confirm_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(contact.reload.paused_until).to be_nil
      expect(invalid_link_entries("no_delivery_pending").size).to eq(1)
    end
  end
end
