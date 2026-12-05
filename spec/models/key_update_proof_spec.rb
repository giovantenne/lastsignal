# frozen_string_literal: true

require "rails_helper"

# The browser's side of the proof is app/javascript/lastsignal/crypto.js
# (proveKeyPossessionV1), exercised end to end by
# spec/system/recipient_key_update_spec.rb. Here the browser is played by
# OpenSSL's X25519.
RSpec.describe KeyUpdateProof do
  def b64u(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  let(:token_digest) { Digest::SHA256.hexdigest(SecureRandom.urlsafe_base64(32)) }
  let(:private_key) { OpenSSL::PKey.generate_key("X25519") }
  let(:old_public_key_b64u) { b64u(private_key.raw_public_key) }
  let(:new_public_key_b64u) { b64u(SecureRandom.random_bytes(1216)) }

  def proof(private_key: self.private_key, token_digest: self.token_digest, new_public_key_b64u: self.new_public_key_b64u)
    challenge = Base64.urlsafe_decode64(described_class.challenge_b64u(token_digest))
    shared = private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
    b64u(OpenSSL::Digest::SHA256.digest(
      "lastsignal:key-update-proof:v1".b + challenge + private_key.raw_public_key +
        Base64.urlsafe_decode64(new_public_key_b64u) + shared
    ))
  end

  def valid?(proof_b64u, old_public_key_b64u: self.old_public_key_b64u)
    described_class.valid?(
      token_digest: token_digest,
      old_public_key_b64u: old_public_key_b64u,
      new_public_key_b64u: new_public_key_b64u,
      proof_b64u: proof_b64u
    )
  end

  it "gives each link its own fixed challenge" do
    challenge = described_class.challenge_b64u(token_digest)

    expect(Base64.urlsafe_decode64(challenge).bytesize).to eq(32)
    expect(described_class.challenge_b64u(token_digest)).to eq(challenge)
    expect(described_class.challenge_b64u(Digest::SHA256.hexdigest("other"))).not_to eq(challenge)
  end

  it "accepts the proof of the holder of the old private key" do
    expect(valid?(proof)).to be(true)
  end

  it "refuses a proof by another key, for another link or for another new key" do
    expect(valid?(proof(private_key: OpenSSL::PKey.generate_key("X25519")))).to be(false)
    expect(valid?(proof(token_digest: Digest::SHA256.hexdigest("other")))).to be(false)
    expect(valid?(proof(new_public_key_b64u: b64u(SecureRandom.random_bytes(1216))))).to be(false)
  end

  it "refuses malformed input" do
    expect(valid?(nil)).to be(false)
    expect(valid?("")).to be(false)
    expect(valid?("#{proof}=")).to be(false)
    expect(valid?(proof[0..-2])).to be(false)
    expect(valid?(proof, old_public_key_b64u: b64u(SecureRandom.random_bytes(1216)))).to be(false)
  end

  it "refuses an old public key that is a low-order point" do
    [ "\x00" * 32, "\x01" + ("\x00" * 31) ].each do |low_order_point|
      expect(valid?(b64u(SecureRandom.random_bytes(32)), old_public_key_b64u: b64u(low_order_point.b))).to be(false)
    end
  end
end
