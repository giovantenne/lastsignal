# frozen_string_literal: true

# Keeps the secret part of token URLs out of the logs.
#
# Every public flow (login, check-in, invite, key update, delivery, trusted
# contact) is reached through a link whose path carries a token. Rails
# filters request parameters, but it logs the path as it is, so the token
# would end up in the "Started GET ..." line.
module LogRedaction
  FILTERED = "[FILTERED]"

  # One entry per route scope that takes a :token segment in config/routes.rb.
  # spec/lib/log_redaction_spec.rb fails if a token route is missing here.
  # Responses under these paths also tell the browser to keep the path out
  # of the Referer header (config/initializers/security_headers.rb).
  TOKEN_PATH_PREFIXES = %w[
    /auth/verify
    /checkin/confirm
    /invites
    /key_update
    /delivery
    /trusted_contact
  ].freeze

  # Repeated slashes match too: Rails squeezes them before routing, so
  # "//invites//<token>" opens the same page as "/invites/<token>".
  TOKEN_PATH = %r{\A(#{TOKEN_PATH_PREFIXES.map { |prefix| Regexp.escape(prefix).gsub("/", "/+") }.join("|")})/+[^/?]+}

  def self.path(path)
    path.to_s.sub(TOKEN_PATH) { "#{Regexp.last_match(1).squeeze('/')}/#{FILTERED}" }
  end

  def self.token_path?(path)
    TOKEN_PATH.match?(path.to_s)
  end
end
