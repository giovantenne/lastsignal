# frozen_string_literal: true

# Proof, from the recipient's browser, that it holds the private half of the
# version 1 key it is replacing (app/javascript/lastsignal/crypto.js, "Key
# update"). Without it, whoever got hold of a key update link could swap the
# recipient's key and envelopes for their own and make every stored message
# unreadable to the recipient.
#
# The server cannot check a passphrase, but it has the recipient's X25519
# public key. Each link gets an X25519 challenge key derived from a server
# secret and the link's digest; the browser sends a hash of the shared
# secret between its private key and the challenge, which the server can
# compute from the stored public key and the challenge's private key. The
# server learns nothing it could not compute before.
module KeyUpdateProof
  CONTEXT = "lastsignal:key-update-proof:v1"
  X25519_BYTES = 32

  module_function

  # Public half of the link's challenge key, base64url, for the page.
  def challenge_b64u(token_digest)
    Base64.urlsafe_encode64(challenge_key(token_digest).raw_public_key, padding: false)
  end

  def valid?(token_digest:, old_public_key_b64u:, new_public_key_b64u:, proof_b64u:)
    old_public_key = decode(old_public_key_b64u)
    new_public_key = decode(new_public_key_b64u)
    proof = decode(proof_b64u)
    return false if token_digest.blank? || old_public_key.nil? || new_public_key.nil? || proof.nil?
    return false unless old_public_key.bytesize == X25519_BYTES && proof.bytesize == 32

    challenge = challenge_key(token_digest)
    shared = challenge.derive(OpenSSL::PKey.new_raw_public_key("X25519", old_public_key))
    expected = OpenSSL::Digest::SHA256.digest(
      CONTEXT.b + challenge.raw_public_key + old_public_key + new_public_key + shared
    )

    ActiveSupport::SecurityUtils.secure_compare(expected, proof)
  rescue OpenSSL::PKey::PKeyError
    # A stored public key that gives an all-zero shared secret.
    false
  end

  def challenge_key(token_digest)
    seed = OpenSSL::HMAC.digest("SHA256", challenge_secret, token_digest.to_s)
    OpenSSL::PKey.new_raw_private_key("X25519", seed)
  end

  def challenge_secret
    Rails.application.key_generator.generate_key("lastsignal key update challenge", 32)
  end

  def decode(value)
    return nil unless value.is_a?(String) && value.match?(Base64urlBytesValidation::BASE64URL_UNPADDED)

    Base64.urlsafe_decode64(value).b
  rescue ArgumentError
    nil
  end
end
