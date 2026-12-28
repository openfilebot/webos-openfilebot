//! Haven's native half: VetKD key unwrap, content decryption and WalletConnect transport crypto.
//!
//! `transport_keypair` and `unwrap_content_key` are the functions the Android app ships in
//! `core-haven-aol/src/main/rust/haven_vetkeys`; only the JNI layer around them is replaced, by
//! the C ABI in [`ffi`]. All protocol logic stays inside `ic-vetkeys`, and every other primitive
//! is a RustCrypto or dalek crate. Nothing here is home-made except RFC 3394 unwrapping, which is
//! a short loop over the AES block cipher and is tested against the RFC's own vector.

pub mod device_wallet;
pub mod ffi;

// foc-local-first-rs retrieval engine (Mode A cache + Mode B media server).
// The foc_* C ABI is re-exported so its #[no_mangle] symbols are linked into
// libhaven_native.so alongside the haven_* ABI; Dart binds them via
// package:haven_native/foc_native.dart (optional: absent on older builds).
#[allow(unused_imports)]
pub use foc_ffi::{
    foc_abi_version, foc_cache_free, foc_cache_get, foc_cache_get_ex, foc_cache_new,
    foc_cache_stream_spill_bytes, foc_file_buffer_status, foc_file_close, foc_file_length,
    foc_file_prepare, foc_file_read, foc_file_reserve, foc_file_serve, foc_file_trouble,
    foc_file_unlock, foc_file_warmup, foc_free_bytes, foc_last_error, foc_last_error_code,
    foc_media_publish_fee_piece, foc_media_publish_piece, foc_media_publish_piece_ex,
    foc_media_server_free, foc_media_server_new, foc_media_withdraw, foc_stream_close,
    foc_stream_length, foc_stream_open_ipfs, foc_stream_open_piece, foc_stream_read,
};

use aes::cipher::{generic_array::GenericArray, BlockDecrypt, KeyInit as BlockKeyInit};
use aes_gcm::aead::{Aead, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use chacha20poly1305::ChaCha20Poly1305;
use ed25519_dalek::{Signer, SigningKey};
use hkdf::Hkdf;
use ic_vetkeys::{
    is_valid_transport_public_key_encoding, DerivedPublicKey, EncryptedVetKey, IbeCiphertext,
    TransportSecretKey,
};
use rand::Rng;
use sha2::Sha256;
use zeroize::Zeroize;

pub type Outcome<T> = Result<T, String>;

/// Fills `out` from the operating system's generator.
pub fn random_bytes(out: &mut [u8]) {
    rand::rng().fill_bytes(out);
}

/// 48-byte compressed G1 transport public key and its 32-byte secret scalar.
pub fn transport_keypair() -> Outcome<(Vec<u8>, Vec<u8>)> {
    let mut seed = [0u8; 32];
    random_bytes(&mut seed);
    let secret = TransportSecretKey::from_seed(seed.to_vec()).map_err(|e| e.to_string())?;
    seed.zeroize();
    let public = secret.public_key();
    debug_assert!(is_valid_transport_public_key_encoding(&public));
    Ok((public, secret.serialize()))
}

/// Recovers the VetKey from the canister's reply and opens the record's sealed AES key with it.
///
/// `decrypt_and_verify` checks the key against `verification_key` and `derivation_input`, so a
/// forged or mismatched reply fails here instead of producing a wrong key.
pub fn unwrap_content_key(
    encrypted_vet_key: &[u8],
    transport_secret: &[u8],
    verification_key: &[u8],
    derivation_input: &[u8],
    encrypted_aes_key_b64: &[u8],
) -> Outcome<Vec<u8>> {
    let tsk = TransportSecretKey::deserialize(transport_secret)
        .map_err(|e| format!("transport_secret.deserialize: {e}"))?;
    let dpk = DerivedPublicKey::deserialize(verification_key)
        .map_err(|e| format!("verification_key.deserialize: {e:?}"))?;
    let enc_key = EncryptedVetKey::deserialize(encrypted_vet_key)
        .map_err(|e| format!("encrypted_vet_key.deserialize: {e}"))?;
    let vet_key = enc_key
        .decrypt_and_verify(&tsk, &dpk, derivation_input)
        .map_err(|e| format!("vetkd.decrypt_and_verify: {e}"))?;

    let b64 = std::str::from_utf8(encrypted_aes_key_b64)
        .map_err(|_| "sealed_key.utf8: not valid UTF-8".to_string())?;
    let sealed = base64::Engine::decode(&base64::engine::general_purpose::STANDARD, b64.trim())
        .map_err(|_| "sealed_key.base64: not valid base64".to_string())?;
    let ibe = IbeCiphertext::deserialize(&sealed).map_err(|e| format!("ibe.deserialize: {e}"))?;
    ibe.decrypt(&vet_key).map_err(|e| format!("ibe.decrypt: {e}"))
}

pub fn aes256_gcm_open(
    key: &[u8; 32],
    nonce: &[u8; 12],
    aad: &[u8],
    sealed: &[u8],
) -> Outcome<Vec<u8>> {
    let cipher = <Aes256Gcm as aes_gcm::KeyInit>::new(GenericArray::from_slice(key));
    cipher
        .decrypt(Nonce::from_slice(nonce), Payload { msg: sealed, aad })
        .map_err(|_| "aes-gcm: authentication failed".to_string())
}

pub fn aes256_gcm_seal(
    key: &[u8; 32],
    nonce: &[u8; 12],
    aad: &[u8],
    plain: &[u8],
) -> Outcome<Vec<u8>> {
    let cipher = <Aes256Gcm as aes_gcm::KeyInit>::new(GenericArray::from_slice(key));
    cipher
        .encrypt(Nonce::from_slice(nonce), Payload { msg: plain, aad })
        .map_err(|_| "aes-gcm: encryption failed".to_string())
}

/// RFC 3394 key unwrap for a 32-byte key wrapped to 40 bytes.
pub fn aes256_kw_unwrap(kek: &[u8; 32], wrapped: &[u8; 40]) -> Outcome<[u8; 32]> {
    let cipher = <aes::Aes256 as BlockKeyInit>::new(GenericArray::from_slice(kek));
    let mut a = [0u8; 8];
    a.copy_from_slice(&wrapped[..8]);
    let mut r = [0u8; 32];
    r.copy_from_slice(&wrapped[8..]);

    for j in (0..6u64).rev() {
        for i in (1..=4u64).rev() {
            let at = (i as usize - 1) * 8;
            let mut block = [0u8; 16];
            let t = u64::from_be_bytes(a) ^ (4 * j + i);
            block[..8].copy_from_slice(&t.to_be_bytes());
            block[8..].copy_from_slice(&r[at..at + 8]);
            cipher.decrypt_block(GenericArray::from_mut_slice(&mut block));
            a.copy_from_slice(&block[..8]);
            r[at..at + 8].copy_from_slice(&block[8..]);
            block.zeroize();
        }
    }

    // Constant-time comparison with the RFC's initial value.
    let difference = a.iter().fold(0u8, |acc, byte| acc | (byte ^ 0xA6));
    if difference != 0 {
        r.zeroize();
        return Err("aes-kw: integrity check failed".to_string());
    }
    Ok(r)
}

pub fn hkdf_sha256(ikm: &[u8], salt: &[u8], info: &[u8], out: &mut [u8]) -> Outcome<()> {
    let salt = if salt.is_empty() { None } else { Some(salt) };
    Hkdf::<Sha256>::new(salt, ikm)
        .expand(info, out)
        .map_err(|_| "hkdf: output too long".to_string())
}

pub fn x25519_public(secret: [u8; 32]) -> [u8; 32] {
    let secret = x25519_dalek::StaticSecret::from(secret);
    x25519_dalek::PublicKey::from(&secret).to_bytes()
}

/// Shared secret, refusing the all-zero result a malicious low-order public key would give.
pub fn x25519_shared(secret: [u8; 32], public: [u8; 32]) -> Outcome<[u8; 32]> {
    let secret = x25519_dalek::StaticSecret::from(secret);
    let shared = secret.diffie_hellman(&x25519_dalek::PublicKey::from(public));
    if !shared.was_contributory() {
        return Err("x25519: low-order public key".to_string());
    }
    Ok(shared.to_bytes())
}

pub fn ed25519_public(seed: &[u8; 32]) -> [u8; 32] {
    SigningKey::from_bytes(seed).verifying_key().to_bytes()
}

pub fn ed25519_sign(seed: &[u8; 32], message: &[u8]) -> [u8; 64] {
    SigningKey::from_bytes(seed).sign(message).to_bytes()
}

pub fn chacha20poly1305_seal(
    key: &[u8; 32],
    nonce: &[u8; 12],
    plain: &[u8],
) -> Outcome<Vec<u8>> {
    let cipher =
        <ChaCha20Poly1305 as chacha20poly1305::KeyInit>::new(GenericArray::from_slice(key));
    cipher
        .encrypt(GenericArray::from_slice(nonce), plain)
        .map_err(|_| "chacha20poly1305: encryption failed".to_string())
}

pub fn chacha20poly1305_open(
    key: &[u8; 32],
    nonce: &[u8; 12],
    sealed: &[u8],
) -> Outcome<Vec<u8>> {
    let cipher =
        <ChaCha20Poly1305 as chacha20poly1305::KeyInit>::new(GenericArray::from_slice(key));
    cipher
        .decrypt(GenericArray::from_slice(nonce), sealed)
        .map_err(|_| "chacha20poly1305: authentication failed".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(text: &str) -> Vec<u8> {
        (0..text.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn key_unwrap_matches_rfc3394_section_4_6() {
        let kek: [u8; 32] =
            hex("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F")
                .try_into()
                .unwrap();
        let wrapped: [u8; 40] =
            hex("28C9F404C4B810F4CBCCB35CFB87F8263F5786E2D80ED326CBC7F0E71A99F43BFB988B9B7A02DD21")
                .try_into()
                .unwrap();
        let expected = hex("00112233445566778899AABBCCDDEEFF000102030405060708090A0B0C0D0E0F");
        assert_eq!(aes256_kw_unwrap(&kek, &wrapped).unwrap().to_vec(), expected);
    }

    #[test]
    fn key_unwrap_rejects_a_changed_byte() {
        let kek = [7u8; 32];
        assert!(aes256_kw_unwrap(&kek, &[9u8; 40]).is_err());
    }

    #[test]
    fn gcm_round_trips_and_rejects_changes() {
        let (key, nonce) = ([1u8; 32], [2u8; 12]);
        let mut sealed = aes256_gcm_seal(&key, &nonce, b"aad", b"hello").unwrap();
        assert_eq!(aes256_gcm_open(&key, &nonce, b"aad", &sealed).unwrap(), b"hello");
        assert!(aes256_gcm_open(&key, &nonce, b"other", &sealed).is_err());
        sealed[0] ^= 1;
        assert!(aes256_gcm_open(&key, &nonce, b"aad", &sealed).is_err());
    }

    #[test]
    fn x25519_agrees_and_rejects_low_order_keys() {
        let (a, b) = ([3u8; 32], [4u8; 32]);
        let left = x25519_shared(a, x25519_public(b)).unwrap();
        let right = x25519_shared(b, x25519_public(a)).unwrap();
        assert_eq!(left, right);
        assert!(x25519_shared(a, [0u8; 32]).is_err());
    }

    #[test]
    fn chacha_round_trips() {
        let (key, nonce) = ([5u8; 32], [6u8; 12]);
        let sealed = chacha20poly1305_seal(&key, &nonce, b"wc").unwrap();
        assert_eq!(chacha20poly1305_open(&key, &nonce, &sealed).unwrap(), b"wc");
    }

    #[test]
    fn transport_keypair_has_the_expected_shape() {
        let (public, secret) = transport_keypair().unwrap();
        assert_eq!((public.len(), secret.len()), (48, 32));
    }

    #[test]
    fn unwrap_fails_closed_on_garbage() {
        assert!(unwrap_content_key(&[], &[], &[], &[], &[]).is_err());
        assert!(unwrap_content_key(&[7; 48], &[7; 32], &[7; 48], &[7; 32], b"QUJD").is_err());
    }
}
