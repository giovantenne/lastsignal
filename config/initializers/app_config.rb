# frozen_string_literal: true

# Centralized application configuration loaded from environment variables
# with sensible defaults for development.

module AppConfig
  MAGIC_LINK_TTL_MINUTES = 15

  CHECKIN_DEFAULT_INTERVAL_HOURS = 720
  CHECKIN_DEFAULT_ATTEMPTS = 3
  CHECKIN_DEFAULT_ATTEMPT_INTERVAL_HOURS = 168
  CHECKIN_MIN_INTERVAL_HOURS = 24
  CHECKIN_MIN_ATTEMPTS = 3
  CHECKIN_MIN_ATTEMPT_INTERVAL_HOURS = 24
  CHECKIN_MAX_INTERVAL_HOURS = 8_760
  CHECKIN_MAX_ATTEMPTS = 12
  CHECKIN_MAX_ATTEMPT_INTERVAL_HOURS = 8_760

  RATE_LIMIT_MAGIC_LINK_PER_IP = 5
  RATE_LIMIT_MAGIC_LINK_PERIOD = 300
  RATE_LIMIT_EXTERNAL_CHECKIN_PER_IP = 20
  RATE_LIMIT_EXTERNAL_CHECKIN_PERIOD = 60
  RATE_LIMIT_EXTERNAL_CHECKIN_PER_TOKEN = 20

  ARGON2ID_OPS_LIMIT = 3
  ARGON2ID_MEM_LIMIT = 268_435_456

  INVITE_TOKEN_TTL_DAYS = 7

  TRUSTED_CONTACT_DEFAULT_PAUSE_DURATION_HOURS = 360
  TRUSTED_CONTACT_MIN_PAUSE_DURATION_HOURS = 24
  TRUSTED_CONTACT_MAX_PAUSE_DURATION_HOURS = 8_760
  TRUSTED_CONTACT_TOKEN_TTL_HOURS = 168

  MESSAGE_RECIPIENT_MAX_DELIVERY_DELAY_DAYS = 365

  # What one account can store. Messages are text: 64 KiB is some thirty
  # pages. The counts bound what one account, signed up on an instance
  # without an allowlist, can make the server keep and send.
  MESSAGE_MAX_BYTES = 65_536
  MESSAGE_LABEL_MAX_LENGTH = 100
  MESSAGES_PER_USER_MAX = 100
  RECIPIENTS_PER_USER_MAX = 50
  # Emails one account has sent to recipients in 24 hours: invites, however
  # they come about (new recipients, new addresses, invites sent again), and
  # key update requests.
  RECIPIENT_EMAILS_PER_USER_PER_DAY = 20
  # The longest address SMTP carries (RFC 5321), and a name for a person.
  # Checked when the value changes: rows saved before these limits keep
  # working (the periodic job saves trusted contacts and users).
  EMAIL_MAX_LENGTH = 254
  NAME_MAX_LENGTH = 100

  CSP_REPORT_ONLY = false

  class << self
    # Application
    def app_base_url
      ENV.fetch("APP_BASE_URL", "http://localhost:3000")
    end

    # Optional link to a privacy policy, shown in the footer of mails to
    # recipients. Only http(s) URLs are used; nothing is shown when unset.
    def privacy_policy_url
      url = ENV["PRIVACY_POLICY_URL"].to_s.strip
      url if url.match?(%r{\Ahttps?://}i)
    end

    # SMTP
    def smtp_host
      ENV.fetch("SMTP_HOST", "localhost")
    end

    def smtp_port
      ENV.fetch("SMTP_PORT", "1025").to_i
    end

    def smtp_user
      ENV.fetch("SMTP_USER", nil)
    end

    def smtp_pass
      ENV.fetch("SMTP_PASS", nil)
    end

    def smtp_domain
      ENV.fetch("SMTP_DOMAIN", "localhost")
    end

    def smtp_from_email
      ENV.fetch("SMTP_FROM_EMAIL", "noreply@lastsignal.app")
    end

    def smtp_from_name
      ENV.fetch("SMTP_FROM_NAME", "LastSignal")
    end

    # Authentication
    def magic_link_ttl_minutes
      MAGIC_LINK_TTL_MINUTES
    end

    def allowed_emails
      ENV.fetch("ALLOWED_EMAILS", "")
        .split(",")
        .map { |email| email.strip.downcase }
        .reject(&:blank?)
    end

    def allowlist_enabled?
      allowed_emails.any?
    end

    def allowlisted_email?(email)
      return true unless allowlist_enabled?

      allowed_emails.include?(email.to_s.strip.downcase)
    end

    # Check-in defaults
    def checkin_default_interval_hours
      CHECKIN_DEFAULT_INTERVAL_HOURS
    end

    def checkin_default_attempts
      CHECKIN_DEFAULT_ATTEMPTS
    end

    def checkin_default_attempt_interval_hours
      CHECKIN_DEFAULT_ATTEMPT_INTERVAL_HOURS
    end

    # Check-in minimum bounds
    def checkin_min_interval_hours
      CHECKIN_MIN_INTERVAL_HOURS
    end

    def checkin_min_attempts
      CHECKIN_MIN_ATTEMPTS
    end

    def checkin_min_attempt_interval_hours
      CHECKIN_MIN_ATTEMPT_INTERVAL_HOURS
    end

    # Check-in maximum bounds
    def checkin_max_interval_hours
      CHECKIN_MAX_INTERVAL_HOURS
    end

    def checkin_max_attempts
      CHECKIN_MAX_ATTEMPTS
    end

    def checkin_max_attempt_interval_hours
      CHECKIN_MAX_ATTEMPT_INTERVAL_HOURS
    end

    # Rate limiting
    def rate_limit_magic_link_per_ip
      RATE_LIMIT_MAGIC_LINK_PER_IP
    end

    def rate_limit_magic_link_period
      RATE_LIMIT_MAGIC_LINK_PERIOD
    end

    def rate_limit_external_checkin_per_ip
      RATE_LIMIT_EXTERNAL_CHECKIN_PER_IP
    end

    def rate_limit_external_checkin_period
      RATE_LIMIT_EXTERNAL_CHECKIN_PERIOD
    end

    def rate_limit_external_checkin_per_token
      RATE_LIMIT_EXTERNAL_CHECKIN_PER_TOKEN
    end

    # Crypto (Argon2id parameters for client-side JS)
    def argon2id_ops_limit
      ARGON2ID_OPS_LIMIT
    end

    def argon2id_mem_limit
      ARGON2ID_MEM_LIMIT
    end

    # Returns KDF params as a hash for JSON serialization
    def kdf_params
      {
        opslimit: argon2id_ops_limit,
        memlimit: argon2id_mem_limit,
        algo: "argon2id13"
      }
    end

    # Limits per account
    def message_max_bytes
      MESSAGE_MAX_BYTES
    end

    def message_label_max_length
      MESSAGE_LABEL_MAX_LENGTH
    end

    def messages_per_user_max
      MESSAGES_PER_USER_MAX
    end

    def recipients_per_user_max
      RECIPIENTS_PER_USER_MAX
    end

    def recipient_emails_per_user_per_day
      RECIPIENT_EMAILS_PER_USER_PER_DAY
    end

    def email_max_length
      EMAIL_MAX_LENGTH
    end

    def name_max_length
      NAME_MAX_LENGTH
    end

    # Invite tokens
    def invite_token_ttl_days
      INVITE_TOKEN_TTL_DAYS
    end

    # Key update links (an accepted recipient moving to the current key
    # version) last as long as invite links.
    def key_update_token_ttl_days
      INVITE_TOKEN_TTL_DAYS
    end

    # Trusted contact
    def trusted_contact_default_pause_duration_hours
      TRUSTED_CONTACT_DEFAULT_PAUSE_DURATION_HOURS
    end

    def trusted_contact_min_pause_duration_hours
      TRUSTED_CONTACT_MIN_PAUSE_DURATION_HOURS
    end

    def trusted_contact_max_pause_duration_hours
      TRUSTED_CONTACT_MAX_PAUSE_DURATION_HOURS
    end

    def trusted_contact_token_ttl_hours
      TRUSTED_CONTACT_TOKEN_TTL_HOURS
    end

    # Message recipient delivery delay
    def message_recipient_max_delivery_delay_days
      MESSAGE_RECIPIENT_MAX_DELIVERY_DELAY_DAYS
    end
  end
end
