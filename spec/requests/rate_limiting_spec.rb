# frozen_string_literal: true

require "rails_helper"

# Rails routes more than the path written in config/routes.rb to an action:
# a format suffix, repeated slashes and a trailing slash all reach it, and
# HEAD reaches the GET action. Each of them must count against the same
# limit as the plain request (config/initializers/rack_attack.rb).
RSpec.describe "Rate limiting", type: :request do
  around do |example|
    original_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    # A throttle counts per clock window: an example that ran across the end
    # of one would start counting again.
    freeze_time { example.run }
  ensure
    Rack::Attack.cache.store = original_store
  end

  let(:token) { SecureRandom.urlsafe_base64(32) }

  # Other spellings of a path that Rails routes to the same action.
  def spellings_of(path)
    [ "#{path}.json", "/#{path}", path.sub(%r{/(?=[^/]*\z)}, "//"), "#{path}/", "/#{path}.html/" ]
  end

  def use_up(limit)
    limit.times do
      yield
      expect(response).not_to have_http_status(:too_many_requests)
    end
  end

  def expect_throttled(description)
    yield
    expect(response).to have_http_status(:too_many_requests), "#{description} was not throttled (#{response.status})"
  end

  describe "pages" do
    {
      "the login page" => [ 30, "/auth/login" ],
      "the magic link" => [ 10, "/auth/verify/%s" ],
      "the check-in page" => [ 20, "/checkin/confirm/%s" ],
      "the invite page" => [ 30, "/invites/%s" ],
      "the key update page" => [ 30, "/key_update/%s" ],
      "the delivery page" => [ 30, "/delivery/%s" ],
      "the delivery payload" => [ 30, "/delivery/%s/payload" ],
      "the trusted contact page" => [ 10, "/trusted_contact/%s" ],
      "the emergency stop form" => [ 20, "/emergency" ]
    }.each do |name, (limit, template)|
      it "counts every spelling of #{name}, and HEAD, as the page itself" do
        path = format(template, token)
        use_up(limit) { get path }

        expect_throttled("GET #{path}") { get path }
        expect_throttled("HEAD #{path}") { head path }
        spellings_of(path).each do |spelling|
          expect_throttled("GET #{spelling}") { get spelling }
          expect_throttled("HEAD #{spelling}") { head spelling }
        end
      end
    end

    it "writes no audit entry for a throttled key update link, however it is spelled" do
      path = key_update_path(token: token)
      use_up(30) { get path }

      expect {
        head path
        spellings_of(path).each { |spelling| get spelling }
      }.not_to change(AuditLog.for_action("key_update_token_invalid"), :count).from(30)
    end
  end

  describe "saving messages" do
    let(:user) { create(:user) }

    it "lets 20 saves a minute through from one address, and refuses the next" do
      sign_in_as(user)
      message = create(:message, user: user)

      use_up(20) { patch message_path(message), params: { label: "x" }, env: { "REMOTE_ADDR" => "198.51.100.7" } }
      post messages_path, params: { label: "x" }, env: { "REMOTE_ADDR" => "198.51.100.7" }
      expect(response).to have_http_status(:too_many_requests)

      post messages_path, params: { label: "x" }, env: { "REMOTE_ADDR" => "198.51.100.8" }
      expect(response).not_to have_http_status(:too_many_requests)
    end

    it "counts every spelling of the path the router accepts" do
      sign_in_as(user)
      message = create(:message, user: user)
      spellings = spellings_of(message_path(message))

      use_up(20) { patch spellings.sample, params: { label: "x" } }
      spellings.each do |path|
        patch path, params: { label: "x" }
        expect(response).to have_http_status(:too_many_requests), "#{path} was not counted"
      end
    end
  end

  describe "adding and editing recipients" do
    it "lets 30 an hour through from one address, and refuses the next" do
      sign_in_as(create(:user))

      use_up(30) { post recipients_path, params: { recipient: { email: "" } } }
      spellings_of(recipients_path).each do |path|
        post path, params: { recipient: { email: "" } }
        expect(response).to have_http_status(:too_many_requests), "#{path} was not counted"
      end
    end

    it "counts edits, invites sent again and key update requests in the same limit" do
      user = create(:user)
      sign_in_as(user)
      recipient = create(:recipient, user: user)

      use_up(10) { patch recipient_path(recipient), params: { recipient: { name: "x" } } }
      use_up(10) { put recipient_path(recipient), params: { recipient: { name: "y" } } }
      use_up(5) { post resend_invite_recipient_path(recipient) }
      use_up(5) { post request_key_update_recipient_path(recipient) }

      post resend_invite_recipient_path(recipient)
      expect(response).to have_http_status(:too_many_requests)
    end
  end

  describe "submissions" do
    {
      "a magic link request" => [ AppConfig.rate_limit_magic_link_per_ip, :post, "/auth/magic_link" ],
      "a sign-in" => [ 10, :post, "/auth/verify/%s" ],
      "a check-in" => [ 20, :post, "/checkin/confirm/%s" ],
      "an invite acceptance" => [ 10, :post, "/invites/%s" ],
      "a key update" => [ 10, :post, "/key_update/%s" ],
      "a key update unlock" => [ 10, :post, "/key_update/%s/unlock" ],
      "a trusted contact confirmation" => [ 10, :post, "/trusted_contact/%s/confirm" ],
      "a keep-alive" => [ AppConfig.rate_limit_external_checkin_per_ip, :post, "/webhooks/keepalive" ],
      "an emergency stop" => [ 5, :post, "/emergency" ],
      "a reset after delivery" => [ 5, :post, "/account/reset_after_delivery" ],
      "an account deletion" => [ 5, :delete, "/account" ]
    }.each do |name, (limit, verb, template)|
      it "counts every spelling of #{name} as the request itself" do
        path = format(template, token)
        use_up(limit) { send(verb, path) }

        expect_throttled("#{verb.upcase} #{path}") { send(verb, path) }
        spellings_of(path).each do |spelling|
          expect_throttled("#{verb.upcase} #{spelling}") { send(verb, spelling) }
        end
      end
    end

    # Each unlock is a passphrase guess: its limit runs over five minutes,
    # and apart from the update's, which a page that unlocked still needs.
    it "counts key update unlocks over five minutes, apart from key updates" do
      unlock_path = "/key_update/#{token}/unlock"
      # At the start of a window, which is what the throttle counts in.
      travel_to Time.zone.at((Time.current.to_i / 300 + 1) * 300)
      use_up(10) { post unlock_path }

      travel 299.seconds
      expect_throttled("POST #{unlock_path}") { post unlock_path }
      post "/key_update/#{token}"
      expect(response).to have_http_status(:not_found)

      travel 2.seconds
      post unlock_path
      expect(response).to have_http_status(:not_found)
    end

    it "limits magic links per email address, however the path is spelled" do
      user = create(:user)

      expect {
        [ "/auth/magic_link.json", "//auth/magic_link", "/auth/magic_link/", "/auth/magic_link.json" ].each do |spelling|
          post spelling, params: { email: user.email }
        end
      }.to have_enqueued_mail(AuthMailer, :magic_link).exactly(3).times

      expect(response).to have_http_status(:too_many_requests)
    end

    it "limits emergency stop attempts per email address, however the path is spelled" do
      user = create(:user)
      attempt = { email: user.email, recovery_code: "WRONG-CODE-0000-0000" }

      5.times { |n| post "/emergency.html", params: attempt, env: { "REMOTE_ADDR" => "192.0.2.#{n}" } }
      expect(response).to have_http_status(:unprocessable_content)

      post "//emergency", params: attempt, env: { "REMOTE_ADDR" => "198.51.100.10" }
      expect(response).to have_http_status(:too_many_requests)
    end

    # Rails prefers a query string field to a form field of the same name,
    # and the limit reads the form. The address in the query string must not
    # be the one the action uses, or the limit would count another one.
    it "does not take the email of a magic link request from the query string" do
      victim = create(:user)

      expect {
        5.times do |n|
          post "/auth/magic_link?email=#{CGI.escape(victim.email)}",
            params: { email: "someone#{n}@example.com" }, env: { "REMOTE_ADDR" => "192.0.2.#{n}" }
        end
      }.not_to change { victim.magic_link_tokens.count }
    end

    it "does not take the email of an emergency stop attempt from the query string" do
      victim = create(:user)
      code = victim.generate_recovery_code!

      7.times do |n|
        post "/emergency?email=#{CGI.escape(victim.email)}",
          params: { email: "someone#{n}@example.com", recovery_code: code }, env: { "REMOTE_ADDR" => "192.0.2.#{n}" }
        expect(response).to have_http_status(:unprocessable_content)
      end

      expect(victim.reload).not_to be_paused
      expect(victim.verify_recovery_code(code)).to be(true)
    end

    it "counts an emergency stop attempt under the email of the form, whatever the query string says" do
      user = create(:user)
      attempt = { email: user.email, recovery_code: "WRONG-CODE-0000-0000" }

      5.times { |n| post "/emergency?email=other#{n}@example.com", params: attempt, env: { "REMOTE_ADDR" => "192.0.2.#{n}" } }
      expect(response).to have_http_status(:unprocessable_content)

      post "/emergency?email=another@example.com", params: attempt, env: { "REMOTE_ADDR" => "198.51.100.10" }
      expect(response).to have_http_status(:too_many_requests)
    end

    it "does not count a request under an email that only the query string carries" do
      user = create(:user)

      5.times do |n|
        post "/auth/magic_link?email=#{CGI.escape(user.email)}", params: { note: "no email in the form" },
          env: { "REMOTE_ADDR" => "192.0.2.#{n}" }
        expect(response).to redirect_to(login_path)
      end

      expect {
        3.times { |n| post "/auth/magic_link", params: { email: user.email }, env: { "REMOTE_ADDR" => "198.51.100.#{n}" } }
      }.to have_enqueued_mail(AuthMailer, :magic_link).exactly(3).times
    end

    it "shows the email of the form again after a refused emergency stop, not the one in the query string" do
      post "/emergency?email=query@example.com", params: { email: "form@example.com", recovery_code: "WRONG-CODE-0000-0000" }

      expect(response.body).to include('value="form@example.com"')
      expect(response.body).not_to include("query@example.com")
    end

    it "refuses an email that is not valid text, for both forms" do
      [ "/auth/magic_link", "/emergency" ].each do |path|
        post path, params: "email=%FF%FE%40example.com&recovery_code=WRONG-CODE-0000-0000",
          headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }
        expect(response).to have_http_status(:bad_request), "#{path} answered #{response.status}"
      end
    end

    it "takes a list of emails as no email" do
      expect {
        post "/auth/magic_link", params: { email: [ "a@example.com" ] }
      }.not_to have_enqueued_mail
      expect(response).to redirect_to(login_path)

      post "/emergency", params: { email: [ "a@example.com" ], recovery_code: "WRONG-CODE-0000-0000" }
      expect(response).to have_http_status(:unprocessable_content)
    end

    # The per-email limits read the address from the form body. Rails would
    # also accept it as JSON, where the limit cannot see it.
    it "refuses a magic link request that is not a form submission" do
      user = create(:user)

      expect {
        8.times do |n|
          post "/auth/magic_link", params: { email: user.email }, as: :json, env: { "REMOTE_ADDR" => "192.0.2.#{n}" }
          expect(response).to have_http_status(:unsupported_media_type)
        end
      }.not_to have_enqueued_mail
    end

    it "refuses an emergency stop attempt that is not a form submission" do
      user = create(:user)

      post "/emergency", params: { email: user.email, recovery_code: "WRONG-CODE-0000-0000" }, as: :json

      expect(response).to have_http_status(:unsupported_media_type)
    end

    it "limits keep-alives per token, however the path is spelled" do
      raw_token = create(:user).generate_external_checkin_token!
      headers = { "Authorization" => "Bearer #{raw_token}" }

      AppConfig.rate_limit_external_checkin_per_token.times do |n|
        post "/webhooks/keepalive.json", headers: headers, env: { "REMOTE_ADDR" => "192.0.2.#{n}" }
        expect(response).not_to have_http_status(:too_many_requests)
      end

      post "/webhooks/keepalive/", headers: headers, env: { "REMOTE_ADDR" => "198.51.100.10" }
      expect(response).to have_http_status(:too_many_requests)
    end
  end
end
