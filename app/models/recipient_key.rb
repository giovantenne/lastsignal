# frozen_string_literal: true

class RecipientKey < ApplicationRecord
  include Base64urlBytesValidation

  # Public key size by key version. The browser derives the key from the
  # recipient's passphrase (app/javascript/lastsignal/crypto.js):
  #   1  X25519, crypto_box_seed_keypair
  #   2  X-Wing (X25519 + ML-KEM-768), crypto_kem_xwing_seed_keypair
  PUBLIC_KEY_BYTES = { 1 => 32, 2 => 1216 }.freeze
  # The only version a browser may register now. Keys registered with an
  # older version keep it until the recipient moves to a new key.
  CURRENT_KEY_VERSION = 2
  # Argon2id salt size (libsodium).
  KDF_SALT_BYTES = 16

  belongs_to :recipient

  validates :public_key_b64u, presence: true
  validates :kdf_salt_b64u, presence: true
  validates :kdf_params, presence: true
  validates :key_version, presence: true, numericality: { only_integer: true, greater_than: 0 }
  validates :recipient_id, uniqueness: true

  # Validate KDF params structure
  validate :validate_kdf_params

  # The key material comes from the recipient's browser. It is checked only
  # when the key is registered, so rows stored before a change of the server
  # KDF settings stay valid.
  validate :kdf_params_match_server_config, on: :create
  # Same for the key itself, checked whenever the browser sets it: rows
  # stored with an older key version stay valid as long as nobody changes
  # their key material.
  validate :key_version_is_current, if: :key_material_changing?
  validate :validate_key_material_encoding, if: :key_material_changing?

  private

  def validate_kdf_params
    return if kdf_params.blank?

    unless kdf_params.is_a?(Hash)
      errors.add(:kdf_params, "must be an object")
      return
    end

    required_keys = %w[opslimit memlimit algo]
    missing_keys = required_keys - kdf_params.keys.map(&:to_s)

    if missing_keys.any?
      errors.add(:kdf_params, "missing required keys: #{missing_keys.join(', ')}")
    end
  end

  # The browser derives the key with the parameters the server handed out on
  # the invite page and sends them back. Anything else is rejected: weaker
  # values would make an offline attack on the passphrase cheaper, heavier ones
  # would make decryption unusable. They are compared rather than overwritten
  # because the key was derived with whatever the client actually used.
  def kdf_params_match_server_config
    return unless kdf_params.is_a?(Hash) && errors[:kdf_params].empty?

    expected = AppConfig.kdf_params.stringify_keys
    actual = kdf_params.stringify_keys

    matches = actual.keys.sort == expected.keys.sort &&
      expected.all? { |key, value| actual[key].eql?(value) }

    errors.add(:kdf_params, "do not match the server configuration") unless matches
  end

  def key_material_changing?
    new_record? ||
      will_save_change_to_public_key_b64u? ||
      will_save_change_to_kdf_salt_b64u? ||
      will_save_change_to_key_version?
  end

  def key_version_is_current
    return if key_version.blank? || key_version == CURRENT_KEY_VERSION

    errors.add(:key_version, "must be #{CURRENT_KEY_VERSION} for a new key")
  end

  def validate_key_material_encoding
    public_key_bytes = PUBLIC_KEY_BYTES[key_version]
    validate_base64url_bytes(:public_key_b64u, public_key_bytes) if public_key_bytes
    validate_base64url_bytes(:kdf_salt_b64u, KDF_SALT_BYTES)
  end
end
