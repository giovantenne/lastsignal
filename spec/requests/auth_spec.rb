# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Auth", type: :request do
  describe "GET /auth/login" do
    it "renders the login page" do
      get login_path
      expect(response).to have_http_status(:ok)
    end

    context "when allowlist is enabled" do
      before do
        ENV["ALLOWED_EMAILS"] = "allowed@example.com"
      end

      after do
        ENV["ALLOWED_EMAILS"] = ""
      end

      it "shows private instance notice" do
        get login_path

        expect(response.body).to include("Private instance: only allowlisted emails can sign in.")
        expect(response.body).not_to include("New here?")
      end
    end

    context "when allowlist is disabled" do
      before do
        ENV["ALLOWED_EMAILS"] = ""
      end

      it "shows new user message" do
        get login_path

        expect(response.body).to include("New here?")
        expect(response.body).not_to include("Private instance: only allowlisted emails can sign in.")
      end
    end

    context "when already authenticated" do
      let(:user) { create(:user) }

      it "redirects to dashboard" do
        sign_in_as(user)
        get login_path
        expect(response).to redirect_to(dashboard_path)
      end
    end
  end

  describe "POST /auth/magic_link" do
    it "treats an address longer than 254 characters as invalid, creating nobody" do
      long = "#{'a' * 64}@#{([ 'b' * 63 ] * 3).join('.')}.com"

      expect {
        post "/auth/magic_link", params: { email: long }
      }.not_to change(User, :count)

      expect(response).to redirect_to(login_path)
      expect(flash[:alert]).to eq("Please enter a valid email address.")
    end

    context "with valid email" do
      it "creates user if not exists" do
        expect {
          post magic_link_path, params: { email: "newuser@example.com" }
        }.to change(User, :count).by(1)
      end

      it "finds existing user" do
        user = create(:user, email: "existing@example.com")
        expect {
          post magic_link_path, params: { email: "existing@example.com" }
        }.not_to change(User, :count)
      end

      it "creates a magic link token" do
        expect {
          post magic_link_path, params: { email: "test@example.com" }
        }.to change(MagicLinkToken, :count).by(1)
      end

      it "enqueues email" do
        expect {
          post magic_link_path, params: { email: "test@example.com" }
        }.to have_enqueued_mail(AuthMailer, :magic_link)
      end

      it "creates audit log" do
        expect {
          post magic_link_path, params: { email: "test@example.com" }
        }.to change(AuditLog, :count).by(2)
      end

      it "redirects to login with notice" do
        post magic_link_path, params: { email: "test@example.com" }
        expect(response).to redirect_to(login_path)
        follow_redirect!
        expect(response.body).to include("Check your email")
      end

      it "normalizes email case" do
        post magic_link_path, params: { email: "TEST@EXAMPLE.COM" }
        expect(User.last.email).to eq("test@example.com")
      end
    end

    context "with allowlist enabled" do
      before do
        ENV["ALLOWED_EMAILS"] = "allowed@example.com,owner@example.com"
      end

      after do
        ENV["ALLOWED_EMAILS"] = ""
      end

      it "blocks emails not on the list" do
        expect {
          post magic_link_path, params: { email: "blocked@example.com" }
        }.not_to change(User, :count)

        expect(MagicLinkToken.count).to eq(0)
        expect(response).to redirect_to(login_path)
        follow_redirect!
        expect(response.body).to include("This instance is private")
      end

      it "allows emails on the list" do
        expect {
          post magic_link_path, params: { email: "allowed@example.com" }
        }.to change(User, :count).by(1)
      end

      it "blocks existing users not on the list" do
        create(:user, email: "blocked@example.com")

        expect {
          post magic_link_path, params: { email: "blocked@example.com" }
        }.not_to change(MagicLinkToken, :count)
      end
    end

    context "with invalid email" do
      it "does not create user" do
        expect {
          post magic_link_path, params: { email: "invalid" }
        }.not_to change(User, :count)
      end

      it "redirects with alert" do
        post magic_link_path, params: { email: "invalid" }
        expect(response).to redirect_to(login_path)
        follow_redirect!
        expect(response.body).to include("valid email")
      end
    end

    context "with blank email" do
      it "does not create user" do
        expect {
          post magic_link_path, params: { email: "" }
        }.not_to change(User, :count)
      end
    end
  end

  describe "GET /auth/verify/:token" do
    let(:user) { create(:user, :in_cooldown) }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let!(:token) { create(:magic_link_token, user: user, raw_token: raw_token) }

    # What a mail scanner does with the link.
    %i[get head].each do |verb|
      it "changes nothing on #{verb.upcase}: no sign-in, no check-in, no recovery code, no audit entry" do
        expect {
          public_send(verb, verify_magic_link_path(token: raw_token))
        }.not_to change { [ user.reload.attributes, token.reload.attributes, AuditLog.count ] }

        expect(response).to have_http_status(:ok)
        expect(session[:user_id]).to be_nil
      end
    end

    it "asks to sign in, naming the account" do
      get verify_magic_link_path(token: raw_token)

      form = response.parsed_body.at_css("form[action='#{complete_magic_link_path(token: raw_token)}']")
      expect(form["method"]).to eq("post")
      expect(response.body).to include(user.email)
      expect(response.body).not_to include("Save Your Emergency Recovery Code")
      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "says what signing in does to the check-ins, which depends on the account" do
      get verify_magic_link_path(token: raw_token)
      expect(response.body).to include("counts as a check-in")
      expect(response.body).not_to include("resumes")

      user.update!(state: :paused)
      get verify_magic_link_path(token: raw_token)
      expect(response.body).to include("resumes your paused check-ins")

      user.update!(state: :delivered, delivered_at: Time.current)
      get verify_magic_link_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("check-in")
    end

    it "leaves the link good for the owner after a scanner opened it" do
      3.times { get verify_magic_link_path(token: raw_token) }
      post complete_magic_link_path(token: raw_token)

      expect(session[:user_id]).to eq(user.id)
      expect(user.reload).to be_active
    end

    it "redirects to login when the link is invalid, expired or used" do
      expired = SecureRandom.urlsafe_base64(32)
      used = SecureRandom.urlsafe_base64(32)
      create(:magic_link_token, :expired, user: user, raw_token: expired)
      create(:magic_link_token, :used, user: user, raw_token: used)

      [ "invalid", expired, used ].each do |bad|
        get verify_magic_link_path(token: bad)
        expect(response).to redirect_to(login_path)
      end
    end

    it "redirects to the dashboard when already signed in" do
      sign_in_as(user)
      get verify_magic_link_path(token: raw_token)
      expect(response).to redirect_to(dashboard_path)
    end
  end

  describe "POST /auth/verify/:token" do
    let(:user) { create(:user) }
    let(:raw_token) { SecureRandom.urlsafe_base64(32) }
    let!(:token) { create(:magic_link_token, user: user, raw_token: raw_token) }

    context "with valid token" do
      it "signs in the user" do
        post complete_magic_link_path(token: raw_token)
        expect(session[:user_id]).to eq(user.id)
      end

      it "marks token as used" do
        post complete_magic_link_path(token: raw_token)
        expect(token.reload.used?).to be true
      end

      it "renders the recovery code screen for users who have not saved it yet" do
        post complete_magic_link_path(token: raw_token)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Save Your Emergency Recovery Code")
        expect(response.headers["Cache-Control"]).to include("no-store")
      end

      it "creates audit log" do
        expect {
          post complete_magic_link_path(token: raw_token)
        }.to change(AuditLog, :count).by(1)

        expect(AuditLog.last.action).to eq("login_success")
      end

      it "updates last_checkin_confirmed_at" do
        freeze_time do
          post complete_magic_link_path(token: raw_token)
          expect(user.reload.last_checkin_confirmed_at).to eq(Time.current)
        end
      end

      # Leaving the delivered state takes the recovery code, so that reading
      # the mailbox is not enough. Signing in must not give out a new one.
      context "when the account is delivered and the code was never acknowledged" do
        # The code the owner holds offline.
        let!(:owner_code) { user.generate_recovery_code! }
        let(:code_format) { /\b[A-Z0-9]{4}(?:-[A-Z0-9]{4}){3}\b/ }

        before { user.update!(state: :delivered, delivered_at: Time.current) }

        it "signs in without issuing a recovery code" do
          expect {
            post complete_magic_link_path(token: raw_token)
          }.not_to change { user.reload.recovery_code_digest }

          expect(session[:user_id]).to eq(user.id)
          expect(response).to redirect_to(dashboard_path)
        end

        it "shows no recovery code, on the sign-in response or on the dashboard" do
          post complete_magic_link_path(token: raw_token)
          pages = [ response.body ]
          if response.redirect?
            follow_redirect!
            pages << response.body
          end

          pages.each do |body|
            expect(body).not_to include("Save Your Emergency Recovery Code")
            expect(body.scan(code_format) - [ "XXXX-XXXX-XXXX-XXXX" ]).to be_empty
          end
        end

        it "leaves the owner's code as the one that resets the account" do
          post complete_magic_link_path(token: raw_token)

          post reset_after_delivery_account_path, params: { recovery_code: owner_code }

          expect(user.reload).to be_active
        end

        it "leaves the owner's code as the one that deletes the account" do
          post complete_magic_link_path(token: raw_token)

          expect {
            delete account_path, params: { recovery_code: owner_code }
          }.to change(User, :count).by(-1)
        end
      end

      it "redirects to dashboard when the recovery code was already acknowledged" do
        user.update!(recovery_code_viewed_at: Time.current)

        post complete_magic_link_path(token: raw_token)

        expect(response).to redirect_to(dashboard_path)
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end

    context "with allowlist enabled" do
      before do
        ENV["ALLOWED_EMAILS"] = "allowed@example.com"
      end

      after do
        ENV["ALLOWED_EMAILS"] = ""
      end

      it "blocks users not on the list" do
        user.update!(email: "blocked@example.com")

        post complete_magic_link_path(token: raw_token)
        expect(session[:user_id]).to be_nil
        expect(response).to redirect_to(login_path)
        follow_redirect!
        expect(response.body).to include("This instance is private")
      end

      it "allows users on the list" do
        user.update!(email: "allowed@example.com")

        post complete_magic_link_path(token: raw_token)
        expect(session[:user_id]).to eq(user.id)
      end
    end

    context "with invalid token" do
      it "does not sign in" do
        post complete_magic_link_path(token: "invalid")
        expect(session[:user_id]).to be_nil
      end

      it "redirects to login with alert" do
        post complete_magic_link_path(token: "invalid")
        expect(response).to redirect_to(login_path)
      end
    end

    context "with expired token" do
      let!(:token) { create(:magic_link_token, :expired, user: user, raw_token: raw_token) }

      it "does not sign in" do
        post complete_magic_link_path(token: raw_token)
        expect(session[:user_id]).to be_nil
      end
    end

    context "with used token" do
      let!(:token) { create(:magic_link_token, :used, user: user, raw_token: raw_token) }

      it "does not sign in" do
        post complete_magic_link_path(token: raw_token)
        expect(session[:user_id]).to be_nil
      end
    end
  end

  describe "DELETE /auth/logout" do
    let(:user) { create(:user) }

    before { sign_in_as(user) }

    it "clears session" do
      delete logout_path
      expect(session[:user_id]).to be_nil
    end

    it "redirects to login" do
      delete logout_path
      expect(response).to redirect_to(login_path)
    end

    it "creates audit log" do
      expect {
        delete logout_path
      }.to change(AuditLog, :count).by(1)

      expect(AuditLog.last.action).to eq("logout")
    end
  end
end
