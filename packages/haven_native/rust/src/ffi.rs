//! C ABI. Dart allocates every buffer; nothing allocated here crosses the boundary.
//!
//! Each call returns 0 on success and -1 on failure, with a message available from
//! [`haven_last_error`]. Messages never contain key material. Panics are caught, because one
//! crossing the boundary would abort the app.

use crate::*;
use std::cell::RefCell;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::slice;
use zeroize::Zeroize;

thread_local! {
    static LAST_ERROR: RefCell<String> = const { RefCell::new(String::new()) };
}

const OK: i32 = 0;
const FAILED: i32 = -1;

fn guard(body: impl FnOnce() -> Outcome<()>) -> i32 {
    let message = match catch_unwind(AssertUnwindSafe(body)) {
        Ok(Ok(())) => return OK,
        Ok(Err(message)) => message,
        Err(_) => "internal failure".to_string(),
    };
    LAST_ERROR.with(|slot| *slot.borrow_mut() = message);
    FAILED
}

/// A null pointer is accepted only for an empty input.
unsafe fn input<'a>(data: *const u8, len: usize) -> Outcome<&'a [u8]> {
    if len == 0 {
        return Ok(&[]);
    }
    if data.is_null() {
        return Err("null input".to_string());
    }
    Ok(slice::from_raw_parts(data, len))
}

unsafe fn fixed<const N: usize>(data: *const u8) -> Outcome<[u8; N]> {
    let bytes = input(data, N)?;
    bytes.try_into().map_err(|_| "wrong input length".to_string())
}

/// Copies `value` into the caller's buffer, which must be exactly the right size.
unsafe fn output(value: &[u8], out: *mut u8, out_len: usize) -> Outcome<()> {
    if value.len() != out_len {
        return Err(format!("expected {out_len} output bytes, have {}", value.len()));
    }
    if out_len == 0 {
        return Ok(());
    }
    if out.is_null() {
        return Err("null output".to_string());
    }
    slice::from_raw_parts_mut(out, out_len).copy_from_slice(value);
    Ok(())
}

/// Raised whenever a signature below changes. Dart refuses to run against another version.
#[no_mangle]
pub extern "C" fn haven_abi_version() -> u32 {
    2
}

/// Copies up to `capacity` bytes of the last error on this thread and returns the count.
///
/// # Safety
/// `out` must be valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn haven_last_error(out: *mut u8, capacity: usize) -> usize {
    if out.is_null() {
        return 0;
    }
    LAST_ERROR.with(|slot| {
        let message = slot.borrow();
        let count = message.len().min(capacity);
        slice::from_raw_parts_mut(out, count).copy_from_slice(&message.as_bytes()[..count]);
        count
    })
}

/// # Safety
/// `out` must be valid for `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn haven_random(out: *mut u8, len: usize) -> i32 {
    guard(|| {
        if len == 0 {
            return Ok(());
        }
        if out.is_null() {
            return Err("null output".to_string());
        }
        random_bytes(slice::from_raw_parts_mut(out, len));
        Ok(())
    })
}

/// # Safety
/// `out_public` must be valid for 48 bytes and `out_secret` for 32.
#[no_mangle]
pub unsafe extern "C" fn haven_transport_keypair(out_public: *mut u8, out_secret: *mut u8) -> i32 {
    guard(|| {
        let (public, mut secret) = transport_keypair()?;
        let result =
            output(&public, out_public, 48).and_then(|()| output(&secret, out_secret, 32));
        secret.zeroize();
        result
    })
}

/// # Safety
/// Each pointer must be valid for its paired length; `transport_secret` and `out_key` for 32.
#[no_mangle]
pub unsafe extern "C" fn haven_unwrap_content_key(
    encrypted_key: *const u8,
    encrypted_key_len: usize,
    transport_secret: *const u8,
    verification_key: *const u8,
    verification_key_len: usize,
    derivation_input: *const u8,
    derivation_input_len: usize,
    sealed_b64: *const u8,
    sealed_b64_len: usize,
    out_key: *mut u8,
) -> i32 {
    guard(|| {
        let mut secret: [u8; 32] = fixed(transport_secret)?;
        let result = unwrap_content_key(
            input(encrypted_key, encrypted_key_len)?,
            &secret,
            input(verification_key, verification_key_len)?,
            input(derivation_input, derivation_input_len)?,
            input(sealed_b64, sealed_b64_len)?,
        );
        secret.zeroize();
        let mut key = result?;
        let written = output(&key, out_key, 32);
        key.zeroize();
        written
    })
}

type AeadFn = fn(&[u8; 32], &[u8; 12], &[u8], &[u8]) -> Outcome<Vec<u8>>;

#[allow(clippy::too_many_arguments)]
unsafe fn aead(
    run: AeadFn,
    key: *const u8,
    nonce: *const u8,
    aad: *const u8,
    aad_len: usize,
    data: *const u8,
    data_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    guard(|| {
        let mut key: [u8; 32] = fixed(key)?;
        let nonce: [u8; 12] = fixed(nonce)?;
        let result = run(&key, &nonce, input(aad, aad_len)?, input(data, data_len)?);
        key.zeroize();
        let mut value = result?;
        let written = output(&value, out, out_len);
        value.zeroize();
        written
    })
}

/// `out_len` must be `data_len - 16`.
///
/// # Safety
/// `key` must be valid for 32 bytes, `nonce` for 12, and the rest for their paired lengths.
#[no_mangle]
pub unsafe extern "C" fn haven_aes256_gcm_open(
    key: *const u8,
    nonce: *const u8,
    aad: *const u8,
    aad_len: usize,
    data: *const u8,
    data_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    aead(aes256_gcm_open, key, nonce, aad, aad_len, data, data_len, out, out_len)
}

/// `out_len` must be `data_len + 16`.
///
/// # Safety
/// As [`haven_aes256_gcm_open`].
#[no_mangle]
pub unsafe extern "C" fn haven_aes256_gcm_seal(
    key: *const u8,
    nonce: *const u8,
    aad: *const u8,
    aad_len: usize,
    data: *const u8,
    data_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    aead(aes256_gcm_seal, key, nonce, aad, aad_len, data, data_len, out, out_len)
}

/// WalletConnect sends no associated data, so `aad` is not part of these two calls.
///
/// # Safety
/// As [`haven_aes256_gcm_open`].
#[no_mangle]
pub unsafe extern "C" fn haven_chacha20poly1305_open(
    key: *const u8,
    nonce: *const u8,
    data: *const u8,
    data_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    let run: AeadFn = |key, nonce, _aad, data| chacha20poly1305_open(key, nonce, data);
    aead(run, key, nonce, std::ptr::null(), 0, data, data_len, out, out_len)
}

/// # Safety
/// As [`haven_aes256_gcm_open`].
#[no_mangle]
pub unsafe extern "C" fn haven_chacha20poly1305_seal(
    key: *const u8,
    nonce: *const u8,
    data: *const u8,
    data_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    let run: AeadFn = |key, nonce, _aad, data| chacha20poly1305_seal(key, nonce, data);
    aead(run, key, nonce, std::ptr::null(), 0, data, data_len, out, out_len)
}

/// # Safety
/// `kek` and `out_key` must be valid for 32 bytes, `wrapped` for 40.
#[no_mangle]
pub unsafe extern "C" fn haven_aes256_kw_unwrap(
    kek: *const u8,
    wrapped: *const u8,
    out_key: *mut u8,
) -> i32 {
    guard(|| {
        let mut kek: [u8; 32] = fixed(kek)?;
        let result = aes256_kw_unwrap(&kek, &fixed(wrapped)?);
        kek.zeroize();
        let mut key = result?;
        let written = output(&key, out_key, 32);
        key.zeroize();
        written
    })
}

/// # Safety
/// Each pointer must be valid for its paired length.
#[no_mangle]
pub unsafe extern "C" fn haven_hkdf_sha256(
    ikm: *const u8,
    ikm_len: usize,
    salt: *const u8,
    salt_len: usize,
    info: *const u8,
    info_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    guard(|| {
        let mut value = vec![0u8; out_len];
        hkdf_sha256(
            input(ikm, ikm_len)?,
            input(salt, salt_len)?,
            input(info, info_len)?,
            &mut value,
        )?;
        let written = output(&value, out, out_len);
        value.zeroize();
        written
    })
}

/// # Safety
/// Both pointers must be valid for 32 bytes.
#[no_mangle]
pub unsafe extern "C" fn haven_x25519_public(secret: *const u8, out: *mut u8) -> i32 {
    guard(|| output(&x25519_public(fixed(secret)?), out, 32))
}

/// # Safety
/// All pointers must be valid for 32 bytes.
#[no_mangle]
pub unsafe extern "C" fn haven_x25519_shared(
    secret: *const u8,
    public: *const u8,
    out: *mut u8,
) -> i32 {
    guard(|| {
        let mut shared = x25519_shared(fixed(secret)?, fixed(public)?)?;
        let written = output(&shared, out, 32);
        shared.zeroize();
        written
    })
}

/// # Safety
/// Both pointers must be valid for 32 bytes.
#[no_mangle]
pub unsafe extern "C" fn haven_ed25519_public(seed: *const u8, out: *mut u8) -> i32 {
    guard(|| {
        let mut seed: [u8; 32] = fixed(seed)?;
        let public = ed25519_public(&seed);
        seed.zeroize();
        output(&public, out, 32)
    })
}

/// # Safety
/// `seed` must be valid for 32 bytes, `message` for `message_len` and `out` for 64.
#[no_mangle]
pub unsafe extern "C" fn haven_ed25519_sign(
    seed: *const u8,
    message: *const u8,
    message_len: usize,
    out: *mut u8,
) -> i32 {
    guard(|| {
        let mut seed: [u8; 32] = fixed(seed)?;
        let signature = ed25519_sign(&seed, input(message, message_len)?);
        seed.zeroize();
        output(&signature, out, 64)
    })
}

/// Generates 16 bytes of entropy for a new device wallet and derives its 42-byte EIP-55 `0x…`
/// address.
///
/// # Safety
/// `out_entropy` must be valid for 16 bytes and `out_address` for 42.
#[no_mangle]
pub unsafe extern "C" fn haven_device_wallet_create(
    out_entropy: *mut u8,
    out_address: *mut u8,
) -> i32 {
    guard(|| {
        let mut entropy = [0u8; device_wallet::ENTROPY_LEN];
        random_bytes(&mut entropy);
        let address = device_wallet::device_wallet_address(&entropy)
            .map(|raw| device_wallet::eip55_address(&raw));
        let result = address.and_then(|checksum| {
            output(&entropy, out_entropy, device_wallet::ENTROPY_LEN)
                .and_then(|()| output(&checksum, out_address, 42))
        });
        entropy.zeroize();
        result
    })
}

/// Derives the 42-byte EIP-55 `0x…` address for 16 bytes of device-wallet entropy.
///
/// # Safety
/// `entropy` must be valid for 16 bytes and `out_address` for 42.
#[no_mangle]
pub unsafe extern "C" fn haven_device_wallet_address(
    entropy: *const u8,
    out_address: *mut u8,
) -> i32 {
    guard(|| {
        let mut entropy: [u8; device_wallet::ENTROPY_LEN] = fixed(entropy)?;
        let result = device_wallet::device_wallet_address(&entropy)
            .map(|raw| device_wallet::eip55_address(&raw));
        entropy.zeroize();
        output(&result?, out_address, 42)
    })
}

/// Writes the 12-word English BIP-39 recovery phrase (space-separated UTF-8) into `out` and stores
/// the byte count in `out_len`.
///
/// # Safety
/// `entropy` must be valid for 16 bytes, `out` for `capacity` bytes, and `out_len` must be a valid
/// pointer.
#[no_mangle]
pub unsafe extern "C" fn haven_device_wallet_words(
    entropy: *const u8,
    out: *mut u8,
    capacity: usize,
    out_len: *mut usize,
) -> i32 {
    guard(|| {
        if out.is_null() || out_len.is_null() {
            return Err("null output".to_string());
        }
        let mut entropy: [u8; device_wallet::ENTROPY_LEN] = fixed(entropy)?;
        let result = device_wallet::device_wallet_words(&entropy);
        entropy.zeroize();
        let phrase = result?;
        let bytes = phrase.as_bytes();
        if bytes.len() > capacity {
            return Err("output buffer too small".to_string());
        }
        slice::from_raw_parts_mut(out, bytes.len()).copy_from_slice(bytes);
        *out_len = bytes.len();
        Ok(())
    })
}

/// Signs a `HavenAOL` EIP-712 gate request JSON payload for `chain_id`, writing the 65-byte
/// recoverable secp256k1 signature (`r ‖ s ‖ v`, `v ∈ {27, 28}`) into `out_sig`.
///
/// # Safety
/// `entropy` must be valid for 16 bytes, `json` for `json_len`, and `out_sig` for 65.
#[no_mangle]
pub unsafe extern "C" fn haven_device_wallet_sign_typed_data(
    entropy: *const u8,
    chain_id: u64,
    json: *const u8,
    json_len: usize,
    out_sig: *mut u8,
) -> i32 {
    guard(|| {
        let mut entropy: [u8; device_wallet::ENTROPY_LEN] = fixed(entropy)?;
        let result = device_wallet::device_wallet_sign_typed_data(
            &entropy,
            chain_id,
            input(json, json_len)?,
        );
        entropy.zeroize();
        let mut sig = result?;
        let written = output(&sig, out_sig, 65);
        sig.zeroize();
        written
    })
}
