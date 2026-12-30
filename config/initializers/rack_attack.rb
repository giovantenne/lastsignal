# frozen_string_literal: true

# Rate limiting configuration using Rack::Attack
# https://github.com/rack/rack-attack

class Rack::Attack
  # Every rule below matches on what Rails routes, not on the request as it
  # was written: a rule that compares the raw path or tests only for GET is
  # bypassed by a spelling the router accepts all the same.
  class Request < ::Rack::Request
    # The path as the router sees it. Rails squeezes repeated slashes, drops
    # a trailing one and takes a trailing ".json" as the format, so
    # "//auth/magic_link.json/" reaches the same action as
    # "/auth/magic_link". Tokens are urlsafe base64 and contain no dot.
    def routed_path
      @routed_path ||= begin
        squeezed = path.squeeze("/")
        squeezed = squeezed.delete_suffix("/") unless squeezed == "/"
        squeezed.sub(/\.[^.\/]*\z/, "")
      end
    end

    # Rails routes HEAD to the GET action.
    def get_or_head?
      get? || head?
    end

    # The email of a submitted form, as the action reads it
    # (ApplicationController#form_value): from the form only, never from the
    # query string, and only if it is text. Normalized, so that case and
    # spaces do not make one address count as several. Bytes that are not
    # valid text are left to Rails, which refuses the request.
    def form_email
      email = self.POST["email"]
      email.downcase.strip.presence if email.is_a?(String) && email.valid_encoding?
    end
  end

  # Use Redis for caching if available, otherwise use Rails cache
  Rack::Attack.cache.store = Rails.cache

  # ==========================================================================
  # Magic Link Rate Limiting (by IP and by Email)
  # ==========================================================================

  # Throttle magic link requests by IP
  throttle("magic_link/ip",
    limit: AppConfig.rate_limit_magic_link_per_ip,
    period: AppConfig.rate_limit_magic_link_period
  ) do |req|
    if req.routed_path == "/auth/magic_link" && req.post?
      req.ip
    end
  end

  # Throttle magic link requests by email (prevents abuse with IP rotation)
  # Limit: 3 requests per email per hour
  throttle("magic_link/email", limit: 3, period: 3600) do |req|
    req.form_email if req.routed_path == "/auth/magic_link" && req.post?
  end

  # Throttle magic link verification by IP
  throttle("magic_link_verify/ip", limit: 10, period: 60) do |req|
    if req.routed_path.start_with?("/auth/verify") && req.get_or_head?
      req.ip
    end
  end

  # Throttle sign-ins by IP
  throttle("magic_link_complete/ip", limit: 10, period: 60) do |req|
    if req.routed_path.start_with?("/auth/verify") && req.post?
      req.ip
    end
  end

  # Throttle login page by IP
  throttle("login/ip", limit: 30, period: 60) do |req|
    if req.routed_path == "/auth/login" && req.get_or_head?
      req.ip
    end
  end

  # Throttle invite accept by IP
  throttle("invite_accept/ip", limit: 10, period: 60) do |req|
    if req.routed_path.start_with?("/invites/") && req.post?
      req.ip
    end
  end

  # Throttle invite view by IP
  throttle("invite_view/ip", limit: 30, period: 60) do |req|
    if req.routed_path.start_with?("/invites/") && req.get_or_head?
      req.ip
    end
  end

  # Throttle key update submission by IP
  throttle("key_update_submit/ip", limit: 10, period: 60) do |req|
    if req.routed_path.start_with?("/key_update/") && req.post? && !req.routed_path.end_with?("/unlock")
      req.ip
    end
  end

  # Throttle key update unlock by IP (each attempt is a passphrase guess).
  # Every link also locks after a few wrong passphrases, whatever the IP
  # (Recipient::KEY_UPDATE_MAX_FAILED_ATTEMPTS); this limits guesses across
  # links. Each try costs the browser seconds of Argon2id, and a reload
  # after the author saved a message needs another one: 10 in 5 minutes
  # leaves a person room.
  throttle("key_update_unlock/ip", limit: 10, period: 300) do |req|
    if req.routed_path.start_with?("/key_update/") && req.routed_path.end_with?("/unlock") && req.post?
      req.ip
    end
  end

  # Throttle key update view by IP
  throttle("key_update_view/ip", limit: 30, period: 60) do |req|
    if req.routed_path.start_with?("/key_update/") && req.get_or_head?
      req.ip
    end
  end

  # Throttle delivery page by IP
  throttle("delivery/ip", limit: 30, period: 60) do |req|
    if req.routed_path.start_with?("/delivery/") && req.get_or_head? && !req.routed_path.end_with?("/payload")
      req.ip
    end
  end

  # Throttle delivery payload fetch by IP
  throttle("delivery_payload/ip", limit: 30, period: 60) do |req|
    if req.routed_path.start_with?("/delivery/") && req.routed_path.end_with?("/payload") && req.get_or_head?
      req.ip
    end
  end

  # Throttle trusted contact by IP
  throttle("trusted_contact/ip", limit: 10, period: 60) do |req|
    if req.routed_path.start_with?("/trusted_contact/") && (req.get_or_head? || req.post?)
      req.ip
    end
  end

  # Throttle check-in confirm by IP
  throttle("checkin_confirm/ip", limit: 20, period: 60) do |req|
    if req.routed_path.start_with?("/checkin/confirm/") && (req.get_or_head? || req.post?)
      req.ip
    end
  end

  # Throttle external keep-alive endpoint by IP
  throttle("external_checkin/ip",
    limit: AppConfig.rate_limit_external_checkin_per_ip,
    period: AppConfig.rate_limit_external_checkin_period
  ) do |req|
    if req.routed_path == "/webhooks/keepalive" && req.post?
      req.ip
    end
  end

  # Throttle external keep-alive requests by token fingerprint as well.
  throttle("external_checkin/token",
    limit: AppConfig.rate_limit_external_checkin_per_token,
    period: AppConfig.rate_limit_external_checkin_period
  ) do |req|
    next unless req.routed_path == "/webhooks/keepalive" && req.post?

    authorization = req.get_header("HTTP_AUTHORIZATION").to_s
    scheme, token = authorization.split(" ", 2)
    next unless scheme&.casecmp("Bearer")&.zero?
    next if token.blank?

    Digest::SHA256.hexdigest(token)
  end

  # Throttle emergency stop by IP (strict - potential brute force target)
  throttle("emergency/ip", limit: 5, period: 300) do |req|
    if req.routed_path == "/emergency" && req.post?
      req.ip
    end
  end

  # Throttle emergency stop by email (prevents brute force across IPs)
  # Limit: 5 attempts per email per hour
  throttle("emergency/email", limit: 5, period: 3600) do |req|
    req.form_email if req.routed_path == "/emergency" && req.post?
  end

  # Throttle delivered-state reset by IP (recovery code brute force target)
  throttle("reset_after_delivery/ip", limit: 5, period: 300) do |req|
    if req.routed_path == "/account/reset_after_delivery" && req.post?
      req.ip
    end
  end

  # Throttle account deletion by IP (requires recovery code while delivered)
  throttle("account_destroy/ip", limit: 5, period: 300) do |req|
    if req.routed_path == "/account" && (req.delete? || req.post?)
      req.ip
    end
  end

  # Throttle saving messages by IP. Each save stores a message the browser
  # encrypted; a person writing does not save more than a few a minute.
  throttle("messages_write/ip", limit: 20, period: 60) do |req|
    req.ip if req.routed_path.match?(%r{\A/messages(/[^/]+)?\z}) && (req.post? || req.patch? || req.put?)
  end

  # Throttle adding and editing recipients, and asking them again, by IP:
  # each can email an invite or a key update request.
  throttle("recipients_write/ip", limit: 30, period: 3600) do |req|
    req.ip if req.routed_path.match?(%r{\A/recipients(/[^/]+(/(resend_invite|request_key_update))?)?\z}) &&
              (req.post? || req.patch? || req.put?)
  end

  # Throttle emergency stop form by IP
  throttle("emergency_form/ip", limit: 20, period: 60) do |req|
    if req.routed_path == "/emergency" && req.get_or_head?
      req.ip
    end
  end

  # Block suspicious requests
  blocklist("block_bad_ips") do |req|
    # Add known bad IPs here if needed
    # Rack::Attack::Allow2Ban.filter(req.ip, maxretry: 10, findtime: 1.minute, bantime: 1.hour) do
    #   req.routed_path == "/auth/magic_link" && req.post?
    # end
    false
  end

  # Custom response for throttled requests
  self.throttled_responder = lambda do |req|
    [
      429,
      { "Content-Type" => "application/json" },
      [ { error: "Rate limit exceeded. Please try again later." }.to_json ]
    ]
  end
end
