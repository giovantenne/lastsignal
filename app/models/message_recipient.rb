# frozen_string_literal: true

class MessageRecipient < ApplicationRecord
  include Base64urlBytesValidation

  # The message key sealed to the recipient's public key, by envelope
  # version (app/javascript/lastsignal/crypto.js). An envelope is sealed to
  # the recipient's key, so its version is the recipient's key version.
  #   1  crypto_box_seal of the 32-byte key: ephemeral X25519 public key (32)
  #      + key (32) + Poly1305 tag (16)
  #   2  X-Wing ciphertext (1120) + nonce (24) + key (32) + Poly1305 tag (16)
  ENVELOPE_FORMATS = {
    1 => { algo: "crypto_box_seal", bytes: 80 },
    2 => { algo: "xwing_xchacha20poly1305", bytes: 1192 }
  }.freeze

  belongs_to :message
  belongs_to :recipient

  validates :encrypted_msg_key_b64u, presence: true
  validates :envelope_algo, presence: true
  validates :envelope_version, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :message_id, uniqueness: { scope: :recipient_id }
  validates :delivery_delay_hours,
            numericality: {
              only_integer: true,
              greater_than_or_equal_to: 0,
              less_than_or_equal_to: ->(mr) { AppConfig.message_recipient_max_delivery_delay_days * 24 },
              message: ->(object, data) {
                max_days = AppConfig.message_recipient_max_delivery_delay_days
                "must be at most #{max_days} #{'day'.pluralize(max_days)}"
              }
            },
            allow_nil: true

  # Validate recipient has a key
  validate :recipient_has_key

  # Envelopes come from the author's browser. They are checked when the row
  # is created, which happens on every save of a message
  # (Message#update_encrypted replaces its rows), so rows stored earlier
  # stay valid whatever formats are accepted later.
  validate :envelope_matches_recipient_key, on: :create

  # Returns the datetime when this message becomes available to the recipient
  # Returns nil if the user hasn't been delivered yet
  def available_at
    delivered_at = message&.user&.delivered_at
    return nil unless delivered_at

    delivered_at + (delivery_delay_hours || 0).hours
  end

  # Returns true if the message is currently available to the recipient
  def available?
    return true if delivery_delay_hours.nil? || delivery_delay_hours.zero?

    avail = available_at
    avail.present? && Time.current >= avail
  end

  # Returns the delay in days (for display purposes)
  def delivery_delay_days
    (delivery_delay_hours || 0) / 24
  end

  private

  # The server cannot open an envelope, but it can check that its format is
  # a known one, is the one for the key the recipient has now, and has the
  # size that format prescribes. This refuses, for example, a message form
  # that was opened before the recipient moved to a new key.
  def envelope_matches_recipient_key
    key_version = recipient&.recipient_key&.key_version
    return if key_version.nil? || envelope_version.blank? # recipient_has_key, presence

    format = ENVELOPE_FORMATS[envelope_version]
    if format.nil? || format[:algo] != envelope_algo
      errors.add(:envelope_algo, "is not a supported envelope format")
    elsif envelope_version != key_version
      errors.add(:envelope_version, "must match the recipient's key version (#{key_version})")
    else
      validate_base64url_bytes(:encrypted_msg_key_b64u, format[:bytes])
    end
  end

  def recipient_has_key
    return if recipient.blank?

    unless recipient.can_receive_messages?
      errors.add(:recipient, "must have accepted invite and registered a public key")
    end
  end
end
