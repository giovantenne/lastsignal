# frozen_string_literal: true

require "rails_helper"

# The browser's side of the proof is app/javascript/lastsignal/crypto.js
# (proveKeyPossessionV1), exercised end to end by
# spec/system/recipient_key_update_spec.rb. Here the browser is played by
# OpenSSL's X25519, with the transcript written out from its documented
# layout.
RSpec.describe KeyUpdateProof do
  def b64u(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def random_b64u(size)
    b64u(SecureRandom.random_bytes(size))
  end

  def envelope(id)
    { id: id, previous_encrypted_msg_key_b64u: random_b64u(80), encrypted_msg_key_b64u: random_b64u(1192) }
  end

  let(:token_digest) { Digest::SHA256.hexdigest(SecureRandom.urlsafe_base64(32)) }
  let(:private_key) { OpenSSL::PKey.generate_key("X25519") }
  let(:old_public_key_b64u) { b64u(private_key.raw_public_key) }
  let(:new_public_key_b64u) { random_b64u(1216) }
  let(:envelopes) { [ envelope(7), envelope(300) ] }

  def envelopes_digest(envelopes)
    entries = envelopes.sort_by { |e| e[:id] }.map do |e|
      [ e[:id] ].pack("Q>") + Base64.urlsafe_decode64(e[:previous_encrypted_msg_key_b64u]) +
        Base64.urlsafe_decode64(e[:encrypted_msg_key_b64u])
    end
    OpenSSL::Digest::SHA256.digest([ envelopes.size ].pack("Q>") + entries.join.b)
  end

  def proof(private_key: self.private_key, token_digest: self.token_digest,
            new_public_key_b64u: self.new_public_key_b64u, envelopes: self.envelopes)
    challenge = Base64.urlsafe_decode64(described_class.challenge_b64u(token_digest))
    shared = private_key.derive(OpenSSL::PKey.new_raw_public_key("X25519", challenge))
    b64u(OpenSSL::Digest::SHA256.digest(
      "lastsignal:key-update-proof:v2".b + challenge + private_key.raw_public_key +
        Base64.urlsafe_decode64(new_public_key_b64u) + envelopes_digest(envelopes) + shared
    ))
  end

  def valid?(proof_b64u, old_public_key_b64u: self.old_public_key_b64u, envelopes: self.envelopes)
    described_class.valid?(
      token_digest: token_digest,
      old_public_key_b64u: old_public_key_b64u,
      new_public_key_b64u: new_public_key_b64u,
      envelopes: envelopes,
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

  it "accepts the envelopes in any order, and none at all when it was made for none" do
    expect(valid?(proof, envelopes: envelopes.reverse)).to be(true)
    expect(valid?(proof(envelopes: []), envelopes: [])).to be(true)
  end

  it "refuses a proof by another key, for another link or for another new key" do
    expect(valid?(proof(private_key: OpenSSL::PKey.generate_key("X25519")))).to be(false)
    expect(valid?(proof(token_digest: Digest::SHA256.hexdigest("other")))).to be(false)
    expect(valid?(proof(new_public_key_b64u: random_b64u(1216)))).to be(false)
  end

  it "refuses a proof made for other envelopes" do
    made_for = proof

    [
      [ envelopes[0], envelopes[1].merge(encrypted_msg_key_b64u: random_b64u(1192)) ],
      [ envelopes[0].merge(previous_encrypted_msg_key_b64u: random_b64u(80)), envelopes[1] ],
      [ envelopes[0].merge(id: 8), envelopes[1] ],
      envelopes.first(1),
      envelopes + [ envelope(301) ],
      []
    ].each do |other|
      expect(valid?(made_for, envelopes: other)).to be(false)
    end
    expect(valid?(proof(envelopes: []), envelopes: envelopes)).to be(false)
  end

  it "refuses envelopes that do not decode to their format's size, or ids out of range" do
    [
      [ envelope(7).merge(encrypted_msg_key_b64u: "not base64!") ],
      [ envelope(7).merge(previous_encrypted_msg_key_b64u: "#{random_b64u(80)}=") ],
      [ envelope(7).merge(previous_encrypted_msg_key_b64u: nil) ],
      [ envelope(7).merge(encrypted_msg_key_b64u: random_b64u(1191)) ],
      [ envelope(7).merge(previous_encrypted_msg_key_b64u: random_b64u(81)) ],
      [ envelope(7).merge(id: -1) ],
      [ envelope(7).merge(id: 2**64) ],
      [ envelope(7).merge(id: "7") ],
      "not a list"
    ].each do |malformed|
      expect(valid?(random_b64u(32), envelopes: malformed)).to be(false)
    end
  end

  it "refuses malformed input" do
    expect(valid?(nil)).to be(false)
    expect(valid?("")).to be(false)
    expect(valid?("#{proof}=")).to be(false)
    expect(valid?(proof[0..-2])).to be(false)
    expect(valid?(proof, old_public_key_b64u: random_b64u(1216))).to be(false)
  end

  it "refuses an old public key that is a low-order point" do
    [ "\x00" * 32, "\x01" + ("\x00" * 31) ].each do |low_order_point|
      expect(valid?(random_b64u(32), old_public_key_b64u: b64u(low_order_point.b))).to be(false)
    end
  end
end
