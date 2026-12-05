# frozen_string_literal: true

# Additional security headers for hardening
# These are applied in addition to Rails defaults

Rails.application.configure do
  config.action_dispatch.default_headers = {
    "X-Frame-Options" => "DENY",
    "X-Content-Type-Options" => "nosniff",
    "X-XSS-Protection" => "0", # Disabled as per modern best practices (CSP is better)
    "Referrer-Policy" => "strict-origin-when-cross-origin",
    "Permissions-Policy" => "accelerometer=(), camera=(), geolocation=(), gyroscope=(), magnetometer=(), microphone=(), payment=(), usb=()"
  }
end

# A page reached through a token link (invite, key update, delivery, ...)
# has the token in its URL, and with the policy above the browser sends that
# URL as the Referer of every same-origin request the page makes: its
# stylesheets and scripts, the favicon, the form it submits. A reverse proxy
# writes them to its access log. Under the token paths the browser is told
# to send the origin alone, whatever answers the request: a controller or an
# error page.
#
# Not "no-referrer": with it a browser that submits a form itself, not
# through fetch, sends "Origin: null", and Rails' forgery protection refuses
# the request (spec/system/token_page_referrer_spec.rb).
class TokenPathReferrerPolicy
  POLICY = "strict-origin"

  def initialize(app)
    @app = app
  end

  def call(env)
    # Asked before the request goes on: the router rewrites PATH_INFO.
    token_path = LogRedaction.token_path?(env["PATH_INFO"])
    status, headers, body = @app.call(env)
    headers["referrer-policy"] = POLICY if token_path
    [ status, headers, body ]
  end
end

Rails.application.config.middleware.insert_before ActionDispatch::ShowExceptions, TokenPathReferrerPolicy
