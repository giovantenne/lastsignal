# frozen_string_literal: true

# Proofs, from the recipient's browser, that it holds the private half of the
# version 1 key it is replacing (app/javascript/lastsignal/crypto.js, "Key
# update"). There are two, each for one request, and neither can stand in
# for the other.
#
# - The unlock proof opens the key update: only after it does the server
#   hand the page the recipient's envelopes. The page that the link opens
#   carries no public key and no envelope, so whoever reads the link has
#   nothing to test passphrase guesses against offline; each guess has to
#   go through the server, which counts the wrong ones (Recipient).
# - The update proof is bound to exactly what the page submits. Without it,
#   whoever got hold of a key update link could swap the recipient's key and
#   envelopes for their own and make every stored message unreadable to the
#   recipient; without the binding, whoever captured one refused request
#   (body and link) could replay its proof with other envelopes.
#
# The server cannot check a passphrase, but it has the recipient's X25519
# public key. Each link gets an X25519 challenge key derived from a server
# secret and the link's digest; the browser hashes the shared secret between
# its private key and the challenge with what the proof is for, and the
# server recomputes the hash from the stored public key and the challenge's
# private key. The server learns nothing it could not compute before.
#
#   unlock    = SHA-256(UNLOCK_CONTEXT || challenge (32) || v1 pk (32)
#                       || X25519(challenge sk, v1 pk))
#   proof     = SHA-256(CONTEXT || challenge (32) || v1 pk (32) || v2 pk
#                       || envelopes (32) || X25519(challenge sk, v1 pk))
#   envelopes = SHA-256(count (8) || for each, by ascending id:
#                       id (8) || previous envelope (80) || new envelope (1192))
#
# Integers are unsigned big-endian, envelopes are decoded bytes. Each context
# names what its hash is for and the transcript's version. The two contexts
# differ from their 23rd byte on, so no unlock transcript is an update
# transcript or the reverse, and each hash is over the secret shared value:
# knowing one proof does not give the other. A proof made for another
# layout cannot verify.
module KeyUpdateProof
  CONTEXT = "lastsignal:key-update-proof:v2"
  UNLOCK_CONTEXT = "lastsignal:key-update-unlock:v1"
  X25519_BYTES = 32
  PROOF_BYTES = 32
  PREVIOUS_ENVELOPE_BYTES = MessageRecipient::ENVELOPE_FORMATS.fetch(1).fetch(:bytes)
  NEW_ENVELOPE_BYTES = MessageRecipient::ENVELOPE_FORMATS.fetch(2).fetch(:bytes)
  MAX_ID = 2**64 - 1

  module_function

  # Public half of the link's challenge key, base64url, for the page.
  def challenge_b64u(token_digest)
    Base64.urlsafe_encode64(challenge_key(token_digest).raw_public_key, padding: false)
  end

  # The unlock proof: the page derived the version 1 key whose public half
  # is stored. Anything malformed makes it invalid.
  def unlock_valid?(token_digest:, old_public_key_b64u:, proof_b64u:)
    old_public_key = decode(old_public_key_b64u)
    proof = decode(proof_b64u)
    return false if token_digest.blank? || old_public_key.nil? || proof.nil?
    return false unless old_public_key.bytesize == X25519_BYTES && proof.bytesize == PROOF_BYTES

    challenge, shared = challenge_and_shared_secret(token_digest, old_public_key)
    expected = OpenSSL::Digest::SHA256.digest(UNLOCK_CONTEXT.b + challenge + old_public_key + shared)

    ActiveSupport::SecurityUtils.secure_compare(expected, proof)
  rescue OpenSSL::PKey::PKeyError
    # A stored public key that gives an all-zero shared secret.
    false
  end

  # The update proof. envelopes: [{ id:, previous_encrypted_msg_key_b64u:,
  # encrypted_msg_key_b64u: }] as submitted. Anything malformed makes the
  # proof invalid.
  def valid?(token_digest:, old_public_key_b64u:, new_public_key_b64u:, envelopes:, proof_b64u:)
    old_public_key = decode(old_public_key_b64u)
    new_public_key = decode(new_public_key_b64u)
    proof = decode(proof_b64u)
    envelopes_digest = envelopes_digest(envelopes)
    return false if token_digest.blank? || [ old_public_key, new_public_key, proof, envelopes_digest ].any?(&:nil?)
    return false unless old_public_key.bytesize == X25519_BYTES && proof.bytesize == PROOF_BYTES

    challenge, shared = challenge_and_shared_secret(token_digest, old_public_key)
    expected = OpenSSL::Digest::SHA256.digest(
      CONTEXT.b + challenge + old_public_key + new_public_key + envelopes_digest + shared
    )

    ActiveSupport::SecurityUtils.secure_compare(expected, proof)
  rescue OpenSSL::PKey::PKeyError
    # A stored public key that gives an all-zero shared secret.
    false
  end

  # Returns nil unless every envelope has an id in range and both envelopes
  # decode to their format's size.
  def envelopes_digest(envelopes)
    return nil unless envelopes.is_a?(Array)

    parts = envelopes.sort_by { |envelope| envelope[:id].is_a?(Integer) ? envelope[:id] : -1 }.map do |envelope|
      id = envelope[:id]
      previous = decode(envelope[:previous_encrypted_msg_key_b64u])
      current = decode(envelope[:encrypted_msg_key_b64u])
      return nil unless id.is_a?(Integer) && id.between?(0, MAX_ID)
      return nil unless previous&.bytesize == PREVIOUS_ENVELOPE_BYTES && current&.bytesize == NEW_ENVELOPE_BYTES

      [ id ].pack("Q>") + previous + current
    end

    OpenSSL::Digest::SHA256.digest([ envelopes.size ].pack("Q>") + parts.join.b)
  end

  # The challenge's public key and X25519(challenge sk, v1 pk), which the
  # browser computes as X25519(v1 sk, challenge). Raises
  # OpenSSL::PKey::PKeyError for a public key that gives an all-zero secret.
  def challenge_and_shared_secret(token_digest, old_public_key)
    challenge = challenge_key(token_digest)
    shared = challenge.derive(OpenSSL::PKey.new_raw_public_key("X25519", old_public_key))
    [ challenge.raw_public_key, shared ]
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
