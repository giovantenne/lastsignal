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
//
//   Envelope        the message key sealed to one recipient. Its version is
//                   the version of the recipient key it was sealed to.
//                   version 1, "crypto_box_seal": crypto_box_seal(msg_key, pk),
//                     80 bytes.
//
//   Message body    XChaCha20-Poly1305 under a random 32-byte message key and a
//                   random 24-byte nonce, no associated data (payload_version 1).
//
// Every function waits for libsodium itself, so callers only await them.
import sodium from "libsodium-wrappers-sumo";

export const CURRENT_KEY_VERSION = 1;

// Envelope algorithm by envelope version (= recipient key version).
export const ENVELOPE_ALGOS = Object.freeze({
  1: "crypto_box_seal"
});

const SEED_BYTES = 32;
const MESSAGE_KEY_BYTES = 32;

// Resolves once libsodium has loaded. Optional: lets a page report a library
// that failed to load apart from data that failed to decrypt.
export async function ready() {
  await sodium.ready;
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
    default:
      throw new Error(`Unsupported key version: ${keyVersion}`);
  }
}

// --- Envelopes, one function per version ------------------------------------
// They work on bytes.

export async function sealEnvelopeV1(msgKey, publicKey) {
  await sodium.ready;
  return sodium.crypto_box_seal(msgKey, publicKey);
}

export async function openEnvelopeV1(envelope, keypair) {
  await sodium.ready;
  return sodium.crypto_box_seal_open(envelope, keypair.publicKey, keypair.privateKey);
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
// which keypair to derive and how to open it. Throws if the envelope cannot
// be opened.
export async function openEnvelope(stored, seed) {
  const version = stored.envelope_version;
  if (ENVELOPE_ALGOS[version] === undefined || ENVELOPE_ALGOS[version] !== stored.envelope_algo) {
    throw new Error(`Unsupported envelope: ${stored.envelope_algo} v${version}`);
  }

  const envelope = await fromBase64Url(stored.encrypted_msg_key_b64u);
  const keypair = await deriveRecipientKeypair(seed, version);
  try {
    return await openEnvelopeV1(envelope, keypair);
  } finally {
    sodium.memzero(keypair.privateKey);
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
