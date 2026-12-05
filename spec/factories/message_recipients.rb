# frozen_string_literal: true

FactoryBot.define do
  factory :message_recipient do
    association :message
    association :recipient, factory: [ :recipient, :accepted ]
    # The envelope format of the recipient's key version, with random bytes
    # of the right size.
    envelope_version { recipient&.recipient_key&.key_version || RecipientKey::CURRENT_KEY_VERSION }
    envelope_algo { MessageRecipient::ENVELOPE_FORMATS.dig(envelope_version, :algo) }
    encrypted_msg_key_b64u do
      bytes = MessageRecipient::ENVELOPE_FORMATS.dig(envelope_version, :bytes) || 80
      Base64.urlsafe_encode64(SecureRandom.random_bytes(bytes), padding: false)
    end
  end
end
