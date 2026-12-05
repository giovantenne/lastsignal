# frozen_string_literal: true

FactoryBot.define do
  factory :recipient_key do
    association :recipient
    key_version { RecipientKey::CURRENT_KEY_VERSION }
    public_key_b64u do
      Base64.urlsafe_encode64(SecureRandom.random_bytes(RecipientKey::PUBLIC_KEY_BYTES.fetch(key_version)), padding: false)
    end
    kdf_salt_b64u { Base64.urlsafe_encode64(SecureRandom.random_bytes(16), padding: false) }
    kdf_params do
      {
        "opslimit" => 3,
        "memlimit" => 268_435_456,
        "algo" => "argon2id13"
      }
    end

    # A version 1 (X25519) key as registered before version 2 existed. New
    # keys of that version are refused, so it is stored the way it sits in an
    # existing database: without the registration checks.
    trait :version1 do
      key_version { 1 }
      to_create { |key| key.save!(validate: false) }
    end
  end
end
