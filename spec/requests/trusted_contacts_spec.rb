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
      expect(response).to redirect_to(account_path)
      expect(contact.reload.email).to eq("replacement@example.com")

      expect {
        ProcessCheckinsJob.new.perform
      }.not_to have_enqueued_job(DeliverMessagesJob)
      expect(user.reload).to be_cooldown
      expect(contact.reload.pause_active?).to be(true)
    end

    # A form sent without the contact's id used to replace the record, and
    # with it the pause that was holding back the delivery.
    it "edits the same contact when the form is sent without its id" do
      create(:message, :with_recipient, user: user)
      sign_in_as(user)
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: 20.days.ago, last_checkin_attempt_at: 20.days.ago,
                          checkin_attempts_sent: 3, next_checkin_at: 40.days.ago)
      contact.update_columns(token_digest: Digest::SHA256.hexdigest(former_link), token_expires_at: 6.days.from_now,
                             paused_until: 3.days.from_now, last_pinged_at: 12.days.ago)

      patch account_path, params: { user: { trusted_contact_attributes: { email: "replacement@example.com" } } }

      expect(response).to redirect_to(account_path)
      expect(TrustedContact.where(user: user).pluck(:id, :email)).to eq([ [ contact.id, "replacement@example.com" ] ])
      expect(TrustedContact.find_by_token(former_link)).to be_nil
      expect(contact.reload.pause_active?).to be(true)
      expect { ProcessCheckinsJob.new.perform }.not_to have_enqueued_job(DeliverMessagesJob)
    end

    it "does not restart the delivery clock when the former contact's pause had run out" do
      create(:message, :with_recipient, user: user)
      sign_in_as(user)
      warned_at = 2.days.ago.change(usec: 0)
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: warned_at, last_checkin_attempt_at: 20.days.ago,
                          checkin_attempts_sent: 3, next_checkin_at: 40.days.ago)
      contact.update_columns(paused_until: 3.days.ago, last_pinged_at: 2.days.ago, last_confirmed_at: 12.days.ago)

      patch account_path, params: { user: { trusted_contact_attributes: { id: contact.id, email: "replacement@example.com" } } }

      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)
      expect(user.reload.cooldown_warning_sent_at).to eq(warned_at)
    end
  end

  # A pause that ran out is followed, on the next run of the periodic job, by
  # a new ping and a new deadline. An edit made before that run must not
  # take the new deadline away.
  describe "when the contact is replaced after a pause ran out and before the job has run" do
    let(:contact) { create(:trusted_contact, user: user, email: "former@example.com") }

    before do
      create(:message, :with_recipient, user: user)
      sign_in_as(user)
      user.update_columns(state: "cooldown", cooldown_warning_sent_at: 30.days.ago, last_checkin_attempt_at: 30.days.ago,
                          checkin_attempts_sent: 3, next_checkin_at: 50.days.ago)
      contact.update_columns(paused_until: 10.minutes.ago, last_pinged_at: 16.days.ago, last_confirmed_at: 15.days.ago)
    end

    def expect_new_deadline_and_ping
      expect {
        ProcessCheckinsJob.new.perform
      }.to have_enqueued_mail(TrustedContactMailer, :ping).with(contact, anything)

      expect(DeliverMessagesJob).not_to have_been_enqueued
      expect(user.reload).to be_cooldown
      expect(user.cooldown_warning_sent_at).to be_within(1.minute).of(Time.current)
    end

    it "gives a new deadline when nothing is edited" do
      expect_new_deadline_and_ping
    end

    it "gives the same new deadline when the address is changed first, and pings the replacement" do
      patch account_path, params: { user: { trusted_contact_attributes: { id: contact.id, email: "replacement@example.com" } } }
      expect(contact.reload).to have_attributes(email: "replacement@example.com", last_pinged_at: nil)

      expect_new_deadline_and_ping
      expect(contact.reload.token_digest).to be_present
    end
  end

  # What is true when the contact opens the page may no longer be true when
  # they confirm: the decision is taken on what is stored once the contact's
  # row is locked.
  describe "when something changes between opening the link and confirming" do
    let!(:raw_token) { contact.generate_token! }

    # The block runs on the request's own connection, inside its transaction,
    # so what it writes is rolled back with a refusal: only the refusal can
    # be asserted here.
    def just_before_the_lock
      allow_any_instance_of(TrustedContact).to receive(:lock!).and_wrap_original do |original, *args|
        yield
        original.call(*args)
      end
    end

    def expect_refused(reason)
      post trusted_contact_confirm_path(token: raw_token)

      expect(response).to redirect_to(login_path)
      expect(contact.reload.paused_until).to be_nil
      expect(AuditLog.for_action("trusted_contact_pause_set")).to be_empty
      expect(invalid_link_entries(reason).map(&:user_id)).to eq([ user.id ])
    end

    it "refuses the link when the owner replaces the contact" do
      just_before_the_lock { TrustedContact.find(contact.id).update!(email: "replacement@example.com") }

      expect_refused("stale")
    end

    it "refuses the link when the owner checks in" do
      just_before_the_lock { User.find(user.id).confirm_checkin! }

      expect_refused("stale")
    end

    it "refuses the link when the delivery starts" do
      just_before_the_lock { User.find(user.id).mark_delivered! }

      expect_refused("no_delivery_pending")
    end

    it "refuses the link when the owner pauses check-ins" do
      just_before_the_lock { User.find(user.id).pause! }

      expect_refused("no_delivery_pending")
    end

    it "refuses a link that a new ping has replaced" do
      just_before_the_lock { TrustedContact.find(contact.id).generate_token! }

      expect_refused("stale")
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

    it "refuses the link when the account left cooldown while the contact had the page open" do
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
