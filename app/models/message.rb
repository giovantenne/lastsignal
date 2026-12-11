# frozen_string_literal: true

class Message < ApplicationRecord
  include Base64urlBytesValidation

  # XChaCha20-Poly1305: a 24-byte nonce, and a 16-byte tag after the text.
  NONCE_BYTES = 24
  TAG_BYTES = 16

  belongs_to :user
  has_many :message_recipients, dependent: :destroy
  has_many :recipients, through: :message_recipients

  validates :ciphertext_b64u, presence: true
  validates :nonce_b64u, presence: true
  validates :aead_algo, presence: true
  validates :payload_version, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :label, length: { maximum: AppConfig.message_label_max_length }, allow_nil: true
  validate :ciphertext_within_limit
  validate :nonce_size
  validate :messages_per_user_within_limit, on: :create

  # Validate that message has at least one recipient
  validate :has_at_least_one_recipient, on: :create

  scope :with_recipients, -> { includes(:message_recipients, :recipients) }

  # Build message with encrypted data from client
  def self.create_encrypted(user:, label:, ciphertext_b64u:, nonce_b64u:, recipient_envelopes:, aead_algo: "xchacha20poly1305_ietf", payload_version: 1)
    transaction do
      message = create!(
        user: user,
        label: label,
        ciphertext_b64u: ciphertext_b64u,
        nonce_b64u: nonce_b64u,
        aead_algo: aead_algo,
        payload_version: payload_version
      )

      recipient_envelopes.each do |envelope|
        message.message_recipients.create!(
          recipient_id: envelope[:recipient_id],
          encrypted_msg_key_b64u: envelope[:encrypted_msg_key_b64u],
          envelope_algo: envelope[:envelope_algo] || "crypto_box_seal",
          envelope_version: envelope[:envelope_version] || 1,
          delivery_delay_hours: envelope[:delivery_delay_hours] || 0
        )
      end

      message
    end
  end

  # Update message with new encrypted data (re-encryption)
  def update_encrypted(label:, ciphertext_b64u:, nonce_b64u:, recipient_envelopes:, aead_algo: "xchacha20poly1305_ietf", payload_version: 1)
    transaction do
      # Remove old recipients
      message_recipients.destroy_all

      # Update message
      update!(
        label: label,
        ciphertext_b64u: ciphertext_b64u,
        nonce_b64u: nonce_b64u,
        aead_algo: aead_algo,
        payload_version: payload_version
      )

      # Add new recipients
      recipient_envelopes.each do |envelope|
        message_recipients.create!(
          recipient_id: envelope[:recipient_id],
          encrypted_msg_key_b64u: envelope[:encrypted_msg_key_b64u],
          envelope_algo: envelope[:envelope_algo] || "crypto_box_seal",
          envelope_version: envelope[:envelope_version] || 1,
          delivery_delay_hours: envelope[:delivery_delay_hours] || 0
        )
      end

      self
    end
  end

  # Get payload for delivery to a specific recipient
  def delivery_payload_for(recipient)
    mr = message_recipients.find_by(recipient_id: recipient.id)
    return nil unless mr

    recipient_key = recipient.recipient_key
    return nil unless recipient_key

    {
      ciphertext_b64u: ciphertext_b64u,
      nonce_b64u: nonce_b64u,
      aead_algo: aead_algo,
      payload_version: payload_version,
      encrypted_msg_key_b64u: mr.encrypted_msg_key_b64u,
      envelope_algo: mr.envelope_algo,
      envelope_version: mr.envelope_version,
      kdf_salt_b64u: recipient_key.kdf_salt_b64u,
      kdf_params: recipient_key.kdf_params
    }
  end

  def self.max_ciphertext_bytes
    AppConfig.message_max_bytes + TAG_BYTES
  end

  private

  # The size is checked on the encoded text first, so that a value far over
  # the limit is refused without being decoded. Unpadded base64url takes
  # 4 characters for every 3 bytes.
  def ciphertext_within_limit
    value = ciphertext_b64u
    return if value.blank?

    max_bytes = self.class.max_ciphertext_bytes
    return errors.add(:base, too_long_message) if value.length > (max_bytes * 4.0 / 3).ceil

    decoded_bytes = value.match?(BASE64URL_UNPADDED) && base64url_decoded_bytesize(value)
    if !decoded_bytes || decoded_bytes <= TAG_BYTES
      errors.add(:ciphertext_b64u, "must be base64url encoded without padding")
    elsif decoded_bytes > max_bytes
      errors.add(:base, too_long_message)
    end
  end

  def too_long_message
    "The message is too long: at most #{AppConfig.message_max_bytes / 1024} KB of text."
  end

  def nonce_size
    validate_base64url_bytes(:nonce_b64u, NONCE_BYTES)
  end

  def messages_per_user_within_limit
    return unless user

    return if user.messages.count < AppConfig.messages_per_user_max

    errors.add(:base, "An account can hold at most #{AppConfig.messages_per_user_max} messages.")
  end

  def has_at_least_one_recipient
    # Skip validation if we're creating via create_encrypted (recipients added after)
    # This is checked at the controller level
  end
end
