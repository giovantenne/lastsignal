// Client-side cryptography shared by the invite page (key registration), the
// message form (encryption) and the delivery page (decryption). The server
// only ever stores what these functions produce: public keys, salts, sealed
// message keys and ciphertext. Passphrases, seeds, private keys and message
// keys never leave the browser.
//
// Formats. Every value that crosses the network is base64url without padding.
//
//   Seed            Argon2id(passphrase, kdf_salt) -> 32 bytes, with the
//                   parameters stored next to the recipient's key.
//
//   Recipient key   version 1: crypto_box_seed_keypair(seed), X25519.
//                   version 2: crypto_kem_xwing_seed_keypair(kem_seed) with
//                     kem_seed = crypto_kdf_derive_from_key(32, 2, "LSRCPKEY", seed),
//                   X-Wing (X25519 + ML-KEM-768). The subkey id is the key
//                   version, so the version 2 key does not reuse the seed
//                   that version 1 feeds to X25519 directly.
//
//   Envelope        the message key sealed to one recipient. Its version is
//                   the version of the recipient key it was sealed to.
//                   version 1, "crypto_box_seal": crypto_box_seal(msg_key, pk),
//                     80 bytes.
//                   version 2, "xwing_xchacha20poly1305":
//                     kem_ct (1120) || nonce (24) || wrapped (48) = 1192 bytes,
//                     where (kem_ct, ss) = crypto_kem_xwing_enc(pk) and
//                     wrapped = XChaCha20-Poly1305(msg_key, aad, nonce, key = ss)
//                     with aad = "lastsignal:envelope:v2".
//
//   Message body    XChaCha20-Poly1305 under a random 32-byte message key and a
//                   random 24-byte nonce, no associated data (payload_version 1).
//
//   Key update      a recipient with a version 1 key moves to version 2 on
//                   the key update page: the same passphrase and salt give
//                   both keys, each version 1 envelope is opened and its
//                   message key sealed again in a version 2 envelope.
//                   The page proves to the server twice that it holds the
//                   version 1 private key. First to get the envelopes: the
//                   page is served without the public key or any
//                   envelope, so whoever holds the link has nothing to test
//                   passphrase guesses against, and the server counts the
//                   wrong ones:
//                     unlock = SHA-256("lastsignal:key-update-unlock:v1"
//                                      || challenge (32) || v1 pk (32)
//                                      || X25519(v1 sk, challenge))
//                   Then with what it submits, so the link alone cannot
//                   replace a recipient's key, and bound to exactly that,
//                   so a captured request cannot be replayed with other
//                   envelopes:
//                     proof = SHA-256("lastsignal:key-update-proof:v2"
//                                     || challenge (32) || v1 pk (32)
//                                     || v2 pk (1216) || envelopes (32)
//                                     || X25519(v1 sk, challenge))
//                     envelopes = SHA-256(count (8)
//                                         || for each envelope, by
//                                            ascending id: id (8)
//                                            || previous envelope (80)
//                                            || new envelope (1192))
//                   Integers are unsigned big-endian and envelopes are the
//                   decoded bytes, so every field has a fixed width; any
//                   other size makes the proof invalid. challenge is an
//                   X25519 public key the server derives from the link and
//                   keeps the private half of (app/models/key_update_proof.rb).
//                   The server can compute the same shared secret from the
//                   stored version 1 public key, so it learns nothing it
//                   could not compute before. The two contexts differ, so
//                   neither proof can stand in for the other. Either one,
//                   with the salt and the challenge, lets its holder test
//                   passphrase guesses: they go only to the server, and are
//                   never logged.
//
// Version 2 uses the X-Wing functions by name rather than the generic
// crypto_kem_* ones, which are X-Wing today: the stored format must not follow
// a future change of libsodium's default KEM.
//
// Every function waits for libsodium itself, so callers only await them.
import sodium from "libsodium-wrappers-sumo";

export const CURRENT_KEY_VERSION = 2;

// Envelope algorithm by envelope version (= recipient key version).
export const ENVELOPE_ALGOS = Object.freeze({
  1: "crypto_box_seal",
  2: "xwing_xchacha20poly1305"
});

const SEED_BYTES = 32;
const MESSAGE_KEY_BYTES = 32;

const KEY_DERIVATION_CONTEXT = "LSRCPKEY"; // crypto_kdf contexts are 8 bytes
const V2_ENVELOPE_AAD = "lastsignal:envelope:v2";
const V2_KEM_CIPHERTEXT_BYTES = 1120; // crypto_kem_xwing_CIPHERTEXTBYTES
const V2_NONCE_BYTES = 24;            // crypto_aead_xchacha20poly1305_ietf_NPUBBYTES
const V2_WRAPPED_KEY_BYTES = MESSAGE_KEY_BYTES + 16; // + Poly1305 tag
const V2_ENVELOPE_BYTES = V2_KEM_CIPHERTEXT_BYTES + V2_NONCE_BYTES + V2_WRAPPED_KEY_BYTES; // 1192

// Resolves once libsodium has loaded. Optional: lets a page report a library
// that failed to load apart from data that failed to decrypt.
export async function ready() {
  await sodium.ready;
}

// Overwrites secrets the page no longer needs (seeds, private keys, message
// keys) with zeros. Best effort: JavaScript may have copied them elsewhere,
// but the buffers this module hands out do not linger with their contents.
// Skips anything that is not a byte array, so callers can pass values that
// were never set.
export async function wipe(...buffers) {
  await sodium.ready;
  for (const buffer of buffers) {
    if (buffer instanceof Uint8Array) sodium.memzero(buffer);
  }
}

// --- Encoding ---------------------------------------------------------------

export async function toBase64Url(bytes) {
  await sodium.ready;
  return sodium.to_base64(bytes, sodium.base64_variants.URLSAFE_NO_PADDING);
}

export async function fromBase64Url(text) {
  await sodium.ready;
  return sodium.from_base64(text, sodium.base64_variants.URLSAFE_NO_PADDING);
}

// --- Recipient keys ---------------------------------------------------------

// Argon2id over the passphrase. kdfParams is the object stored with the key
// ({ opslimit, memlimit, algo }); the algorithm is always Argon2id13, as it
// has been since the first version.
export async function deriveSeed(passphrase, kdfSaltB64u, kdfParams) {
  await sodium.ready;
  return sodium.crypto_pwhash(
    SEED_BYTES,
    passphrase,
    await fromBase64Url(kdfSaltB64u),
    kdfParams.opslimit,
    kdfParams.memlimit,
    sodium.crypto_pwhash_ALG_ARGON2ID13
  );
}

// Returns { keyVersion, publicKey, privateKey } (bytes) for the given key
// version, deterministically from the seed.
export async function deriveRecipientKeypair(seed, keyVersion) {
  await sodium.ready;

  switch (keyVersion) {
    case 1: {
      const { publicKey, privateKey } = sodium.crypto_box_seed_keypair(seed);
      return { keyVersion, publicKey, privateKey };
    }
    case 2: {
      const kemSeed = sodium.crypto_kdf_derive_from_key(SEED_BYTES, 2, KEY_DERIVATION_CONTEXT, seed);
      try {
        const { publicKey, privateKey } = sodium.crypto_kem_xwing_seed_keypair(kemSeed);
        return { keyVersion, publicKey, privateKey };
      } finally {
        sodium.memzero(kemSeed);
      }
    }
    default:
      throw new Error(`Unsupported key version: ${keyVersion}`);
  }
}

// --- Envelopes, one function per version ------------------------------------
// They work on bytes. Re-wrapping a version 1 envelope into version 2 is
// openEnvelopeV1 with the version 1 keypair, then sealEnvelopeV2 with the
// version 2 public key.

export async function sealEnvelopeV1(msgKey, publicKey) {
  await sodium.ready;
  return sodium.crypto_box_seal(msgKey, publicKey);
}

export async function openEnvelopeV1(envelope, keypair) {
  await sodium.ready;
  return sodium.crypto_box_seal_open(envelope, keypair.publicKey, keypair.privateKey);
}

export async function sealEnvelopeV2(msgKey, publicKey) {
  await sodium.ready;
  if (msgKey.length !== MESSAGE_KEY_BYTES) throw new Error("Invalid message key length");

  const { ciphertext: kemCiphertext, sharedSecret } = sodium.crypto_kem_xwing_enc(publicKey);
  try {
    const nonce = sodium.randombytes_buf(V2_NONCE_BYTES);
    const wrapped = sodium.crypto_aead_xchacha20poly1305_ietf_encrypt(
      msgKey,
      sodium.from_string(V2_ENVELOPE_AAD),
      null, // nsec, unused
      nonce,
      sharedSecret
    );

    const envelope = new Uint8Array(V2_ENVELOPE_BYTES);
    envelope.set(kemCiphertext, 0);
    envelope.set(nonce, V2_KEM_CIPHERTEXT_BYTES);
    envelope.set(wrapped, V2_KEM_CIPHERTEXT_BYTES + V2_NONCE_BYTES);
    return envelope;
  } finally {
    sodium.memzero(sharedSecret);
  }
}

export async function openEnvelopeV2(envelope, keypair) {
  await sodium.ready;
  if (envelope.length !== V2_ENVELOPE_BYTES) throw new Error("Invalid envelope length");

  const kemCiphertext = envelope.subarray(0, V2_KEM_CIPHERTEXT_BYTES);
  const nonce = envelope.subarray(V2_KEM_CIPHERTEXT_BYTES, V2_KEM_CIPHERTEXT_BYTES + V2_NONCE_BYTES);
  const wrapped = envelope.subarray(V2_KEM_CIPHERTEXT_BYTES + V2_NONCE_BYTES);

  // X-Wing decapsulation does not fail on a wrong key or a tampered
  // ciphertext (implicit rejection): it returns an unrelated secret, and the
  // AEAD below is what refuses it.
  const sharedSecret = sodium.crypto_kem_xwing_dec(kemCiphertext, keypair.privateKey);
  try {
    return sodium.crypto_aead_xchacha20poly1305_ietf_decrypt(
      null, // nsec, unused
      wrapped,
      sodium.from_string(V2_ENVELOPE_AAD),
      nonce,
      sharedSecret
    );
  } finally {
    sodium.memzero(sharedSecret);
  }
}

// --- Envelopes as stored ----------------------------------------------------

// Seals the message key for one recipient, in the envelope format that
// matches the recipient's key version. Returns the fields stored on the
// message_recipients row.
export async function sealMessageKey(msgKey, publicKeyB64u, keyVersion) {
  const publicKey = await fromBase64Url(publicKeyB64u);
  let envelope;

  switch (keyVersion) {
    case 1: envelope = await sealEnvelopeV1(msgKey, publicKey); break;
    case 2: envelope = await sealEnvelopeV2(msgKey, publicKey); break;
    default: throw new Error(`Unsupported key version: ${keyVersion}`);
  }

  return {
    encrypted_msg_key_b64u: await toBase64Url(envelope),
    envelope_algo: ENVELOPE_ALGOS[keyVersion],
    envelope_version: keyVersion
  };
}

// Opens a stored envelope ({ encrypted_msg_key_b64u, envelope_algo,
// envelope_version }) with the recipient's seed. The envelope's version says
// which keypair to derive and how to open it, so envelopes of either version
// open with the same passphrase. Throws if the envelope cannot be opened.
export async function openEnvelope(stored, seed) {
  const version = stored.envelope_version;
  if (ENVELOPE_ALGOS[version] === undefined || ENVELOPE_ALGOS[version] !== stored.envelope_algo) {
    throw new Error(`Unsupported envelope: ${stored.envelope_algo} v${version}`);
  }

  const envelope = await fromBase64Url(stored.encrypted_msg_key_b64u);
  const keypair = await deriveRecipientKeypair(seed, version);
  try {
    return version === 1 ? await openEnvelopeV1(envelope, keypair) : await openEnvelopeV2(envelope, keypair);
  } finally {
    sodium.memzero(keypair.privateKey);
  }
}

// --- Moving a recipient from a version 1 to a version 2 key -----------------

// Re-wraps one stored version 1 envelope ({ encrypted_msg_key_b64u,
// envelope_algo, envelope_version }) for the version 2 key derived from the
// same seed: opens it with the version 1 keypair, seals the message key to
// the version 2 public key, then opens the new envelope with the version 2
// keypair and checks that it gives back the same message key. Throws if any
// step fails, so a caller that stops at the first error never sends an
// envelope that does not open. Returns the fields stored on the
// message_recipients row.
//
// The re-open check shows that the new envelope opens with the version 2
// keypair in hand and gives back the same message key. It does not show
// that this keypair is the one the passphrase derives: the browser specs
// cover that, by decrypting delivered messages with the passphrase after
// the update.
export async function rewrapEnvelopeV1ToV2(stored, v1Keypair, v2Keypair) {
  await sodium.ready;
  if (stored.envelope_version !== 1 || stored.envelope_algo !== ENVELOPE_ALGOS[1]) {
    throw new Error(`Not a version 1 envelope: ${stored.envelope_algo} v${stored.envelope_version}`);
  }
  if (v1Keypair.keyVersion !== 1 || v2Keypair.keyVersion !== 2) throw new Error("Wrong keypair versions");

  const msgKey = await openEnvelopeV1(await fromBase64Url(stored.encrypted_msg_key_b64u), v1Keypair);
  let reopened = null;
  try {
    if (msgKey.length !== MESSAGE_KEY_BYTES) throw new Error("Invalid message key length");

    const envelope = await sealEnvelopeV2(msgKey, v2Keypair.publicKey);
    reopened = await openEnvelopeV2(envelope, v2Keypair);
    if (reopened.length !== msgKey.length || !sodium.memcmp(reopened, msgKey)) {
      throw new Error("The new envelope does not open to the same message key");
    }

    return {
      encrypted_msg_key_b64u: await toBase64Url(envelope),
      envelope_algo: ENVELOPE_ALGOS[2],
      envelope_version: 2
    };
  } finally {
    sodium.memzero(msgKey);
    if (reopened) sodium.memzero(reopened);
  }
}

const KEY_UPDATE_PROOF_CONTEXT = "lastsignal:key-update-proof:v2";
const KEY_UPDATE_UNLOCK_CONTEXT = "lastsignal:key-update-unlock:v1";
const V1_ENVELOPE_BYTES = 80; // crypto_box_SEALBYTES (48) + 32-byte message key

function concatBytes(parts) {
  const bytes = new Uint8Array(parts.reduce((length, part) => length + part.length, 0));
  let offset = 0;
  for (const part of parts) {
    bytes.set(part, offset);
    offset += part.length;
  }
  return bytes;
}

function uint64BigEndian(value) {
  if (!Number.isSafeInteger(value) || value < 0) throw new Error(`Not an unsigned integer: ${value}`);
  const bytes = new Uint8Array(8);
  new DataView(bytes.buffer).setBigUint64(0, BigInt(value));
  return bytes;
}

// SHA-256 over the envelopes the page submits ({ id,
// previous_encrypted_msg_key_b64u, encrypted_msg_key_b64u }), in the
// canonical form described under "Key update" above.
async function keyUpdateEnvelopesDigest(envelopes) {
  const sorted = [...envelopes].sort((a, b) => a.id - b.id);
  const parts = [uint64BigEndian(sorted.length)];
  for (const envelope of sorted) {
    const previous = await fromBase64Url(envelope.previous_encrypted_msg_key_b64u);
    const current = await fromBase64Url(envelope.encrypted_msg_key_b64u);
    if (previous.length !== V1_ENVELOPE_BYTES || current.length !== V2_ENVELOPE_BYTES) {
      throw new Error("Unexpected envelope length");
    }
    parts.push(uint64BigEndian(envelope.id), previous, current);
  }
  return sodium.crypto_hash_sha256(concatBytes(parts));
}

// Proof that this browser holds the version 1 private key, for the server
// to hand over the envelopes (see "Key update" above). Returns it base64url.
export async function proveKeyUnlockV1(v1Keypair, challengeB64u) {
  await sodium.ready;
  if (v1Keypair.keyVersion !== 1) throw new Error("Not a version 1 keypair");

  const challenge = await fromBase64Url(challengeB64u);
  // Throws on a challenge that gives an all-zero secret (a low-order point).
  const shared = sodium.crypto_scalarmult(v1Keypair.privateKey, challenge);
  const transcript = concatBytes([
    sodium.from_string(KEY_UPDATE_UNLOCK_CONTEXT), challenge, v1Keypair.publicKey, shared
  ]);
  try {
    return await toBase64Url(sodium.crypto_hash_sha256(transcript));
  } finally {
    sodium.memzero(shared);
    sodium.memzero(transcript);
  }
}

// Proof that this browser holds the version 1 private key, bound to the
// server's challenge, to the version 2 public key it registers and to the
// envelopes it submits (see "Key update" above). Returns it base64url.
export async function proveKeyPossessionV1(v1Keypair, challengeB64u, v2PublicKey, envelopes) {
  await sodium.ready;
  if (v1Keypair.keyVersion !== 1) throw new Error("Not a version 1 keypair");

  const challenge = await fromBase64Url(challengeB64u);
  const envelopesDigest = await keyUpdateEnvelopesDigest(envelopes);
  // Throws on a challenge that gives an all-zero secret (a low-order point).
  const shared = sodium.crypto_scalarmult(v1Keypair.privateKey, challenge);
  const transcript = concatBytes([
    sodium.from_string(KEY_UPDATE_PROOF_CONTEXT), challenge, v1Keypair.publicKey, v2PublicKey, envelopesDigest, shared
  ]);
  try {
    return await toBase64Url(sodium.crypto_hash_sha256(transcript));
  } finally {
    sodium.memzero(shared);
    sodium.memzero(transcript);
  }
}

// --- Message body -----------------------------------------------------------

// Returns the new message key (bytes) and the fields stored on the message.
export async function encryptMessage(plaintext) {
  await sodium.ready;
  const msgKey = sodium.randombytes_buf(MESSAGE_KEY_BYTES);
  const nonce = sodium.randombytes_buf(24);
  const ciphertext = sodium.crypto_aead_xchacha20poly1305_ietf_encrypt(
    sodium.from_string(plaintext),
    null, // no associated data
    null, // nsec, unused
    nonce,
    msgKey
  );

  return {
    msgKey,
    ciphertext_b64u: await toBase64Url(ciphertext),
    nonce_b64u: await toBase64Url(nonce)
  };
}

export async function decryptMessage(stored, msgKey) {
  await sodium.ready;
  const plaintext = sodium.crypto_aead_xchacha20poly1305_ietf_decrypt(
    null, // nsec, unused
    await fromBase64Url(stored.ciphertext_b64u),
    null, // no associated data
    await fromBase64Url(stored.nonce_b64u),
    msgKey
  );
  return sodium.to_string(plaintext);
}
