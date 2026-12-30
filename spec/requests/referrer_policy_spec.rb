# frozen_string_literal: true

require "rails_helper"

# A page reached through a token link has the token in its URL. With the
# default policy the browser sends that URL as the Referer of every
# same-origin request the page makes, and a reverse proxy logs it. Under
# the token paths the browser is told to send the origin alone.
#
# Never "no-referrer": with it a browser that submits a form itself sends
# "Origin: null" and Rails' forgery protection refuses the request
# (spec/system/token_page_referrer_spec.rb).
RSpec.describe "Referrer policy", type: :request do
  let(:user) { create(:user) }

  def referrer_policy
    response.headers.select { |name, _| name.casecmp?("referrer-policy") }.values
  end

  def expect_origin_only
    expect(referrer_policy).to eq([ "strict-origin" ])
  end

  describe "pages reached through a token link" do
    it "sends the origin alone from the magic link" do
      _record, raw_token = MagicLinkToken.generate_for(user)

      get verify_magic_link_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      post complete_magic_link_path(token: raw_token)
      expect(session[:user_id]).to eq(user.id)
      expect_origin_only

      get verify_magic_link_path(token: "invalid")
      expect_origin_only
    end

    it "sends the origin alone from the check-in page" do
      raw_token = SecureRandom.urlsafe_base64(32)
      user.update!(checkin_token_digest: Digest::SHA256.hexdigest(raw_token), last_checkin_attempt_at: 1.hour.ago)

      get confirm_checkin_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      post complete_checkin_path(token: raw_token)
      expect(response).to redirect_to(checkin_success_path)
      expect_origin_only

      get confirm_checkin_path(token: "invalid")
      expect_origin_only
    end

    it "sends the origin alone from the invite page" do
      raw_token = create(:recipient, user: user).generate_invite_token!

      get accept_invite_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      post accept_invite_path(token: raw_token), params: {}, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect_origin_only

      get accept_invite_path(token: "invalid")
      expect_origin_only
    end

    it "sends the origin alone from the key update page" do
      raw_token = create(:recipient, :accepted, user: user, key_version: 1).generate_key_update_token!

      get key_update_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      post key_update_path(token: raw_token), params: {}, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect_origin_only

      post unlock_key_update_path(token: raw_token), params: { proof_b64u: "AAAA" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect_origin_only

      post unlock_key_update_path(token: "invalid"), params: {}, as: :json
      expect(response).to have_http_status(:not_found)
      expect_origin_only

      get key_update_path(token: "invalid")
      expect_origin_only
    end

    it "sends the origin alone from the delivery page and its payload" do
      _record, raw_token = DeliveryToken.generate_for(create(:recipient, :accepted, user: user))

      get delivery_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      get delivery_payload_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      get delivery_path(token: "invalid")
      expect_origin_only
    end

    it "sends the origin alone from the trusted contact page" do
      raw_token = create(:trusted_contact, user: create(:user, :in_cooldown)).generate_token!

      get trusted_contact_path(token: raw_token)
      expect(response).to have_http_status(:ok)
      expect_origin_only

      post trusted_contact_confirm_path(token: raw_token)
      expect_origin_only

      get trusted_contact_path(token: "invalid")
      expect_origin_only
    end

    # Rails serves the first like the link itself; the others are answered
    # with an error page, which the browser still asks a favicon for.
    it "sends the origin alone however the link is spelled or answered" do
      raw_token = SecureRandom.urlsafe_base64(32)

      LogRedaction::TOKEN_PATH_PREFIXES.each do |prefix|
        get "/#{prefix}//#{raw_token}"
        expect_origin_only

        get "#{prefix}/#{raw_token}/extra"
        expect(response).to have_http_status(:not_found)
        expect_origin_only

        put "#{prefix}/#{raw_token}"
        expect(response).to have_http_status(:not_found)
        expect_origin_only
      end
    end

    # Guards new routes, like the one in spec/lib/log_redaction_spec.rb.
    it "covers every route with a :token segment" do
      token_routes = Rails.application.routes.routes.select { |route| route.path.spec.to_s.include?(":token") }

      expect(token_routes).not_to be_empty

      token_routes.each do |route|
        path = route.path.spec.to_s.sub("(.:format)", "").sub(":token", SecureRandom.urlsafe_base64(32))
        process(route.verb.downcase.to_sym, path)
        expect(referrer_policy).to eq([ "strict-origin" ]), "#{route.verb} #{route.path.spec} keeps the default policy"
      end
    end
  end

  # The author's pages rely on it: "Ask to update key" returns to the page it
  # was asked from.
  describe "every other page" do
    it "keeps sending the path to the same origin" do
      [ login_path, emergency_path, checkin_success_path, "/invites", "/no/such/page" ].each do |path|
        get path
        expect(referrer_policy).not_to include("strict-origin"), path
      end

      sign_in_as(user)
      [ dashboard_path, recipients_path, account_path ].each do |path|
        get path
        expect(referrer_policy).to eq([ "strict-origin-when-cross-origin" ]), path
      end
    end
  end
end
