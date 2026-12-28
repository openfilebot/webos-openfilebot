//! FRC-0120 Filecoin Encryption Envelope (FEE): COSE tag 16 (Encrypt0) / 96 (Encrypt)
//! AES-256-GCM STREAM decryption. Port of `fee_source.dart` (webos-openfilebot).
//!
//! Layout: CBOR envelope header, then sealed chunks of `chunk_size + 16`.
//! Chunk nonce: `base(7) ‖ index u32 BE ‖ last(0/1)`. AAD: CBOR
//! `["Encrypt"|"Encrypt0", protected_bytes, ""]`. Only requested chunks are opened.

use aes::cipher::{BlockDecrypt, BlockEncrypt, KeyInit as BlockKeyInit};
use aes_gcm::aead::{Aead, Payload};
use aes_gcm::{Aes256Gcm, KeyInit, Nonce};
use foc_core::cose::{self, Value};
use std::collections::HashMap;
use std::sync::Mutex;
use zeroize::Zeroize;

pub const MAX_ENVELOPE_LEN: usize = 1 << 20;
const STREAM_ALGORITHM: i64 = -65793;
const AES_GCM_ALGORITHM: i64 = 3;
const TAG_LEN: usize = 16;
const KNOWN_LABELS: &[i64] = &[1, 2, 3, 4, 5, 16, -1, -65789, -65792];

#[derive(Debug, thiserror::Error)]
pub enum FeeError {
    #[error("not an encryption envelope: {0}")]
    NotEnvelope(String),
    #[error("decrypt failed: {0}")]
    DecryptFailed(String),
    #[error("key rejected: this key does not open the file")]
    KeyRejected,
    #[error("range out of bounds: read {len} at {offset} outside {total}")]
    OutOfBounds { offset: u64, len: usize, total: u64 },
}

#[derive(Debug, Clone)]
pub struct FeeEnvelope {
    /// Bytes the envelope header takes up; ciphertext follows immediately.
    pub length: usize,
    pub is_stream: bool,
    pub nonce: Vec<u8>, // 7 bytes stream, 12 bytes single
    pub chunk_size: usize,
    pub plaintext_length: Option<u64>,
    pub aad: Vec<u8>,
    /// A256KW-wrapped CEKs (40 bytes each); None when the given key IS the CEK.
    pub wrapped_keys: Option<Vec<Vec<u8>>>,
}

impl FeeEnvelope {
    pub fn parse(data: &[u8]) -> Result<Self, FeeError> {
        let (value, used) = cose::decode(data).map_err(|e| FeeError::NotEnvelope(e))?;
        let (tag, body) = match &value {
            Value::Tag(t, inner) if *t == 96 || *t == 16 => (*t, inner.as_ref().clone()),
            _ => return Err(FeeError::NotEnvelope("Not an encryption envelope".into())),
        };
        let has_recipients = tag == 96;
        let items = match &body {
            Value::List(l) => l.clone(),
            _ => return Err(FeeError::NotEnvelope("Unexpected envelope shape".into())),
        };
        if items.len() != if has_recipients { 4 } else { 3 } {
            return Err(FeeError::NotEnvelope("Unexpected envelope shape".into()));
        }
        let protected_bytes = items[0]
            .as_bytes()
            .ok_or_else(|| FeeError::NotEnvelope("Unexpected envelope shape".into()))?
            .to_vec();
        let unprotected = items[1].clone();
        if !matches!(unprotected, Value::Map(_)) || items[2] != Value::Null {
            return Err(FeeError::NotEnvelope("Unexpected envelope shape".into()));
        }
        let protected = cose::decode_all(&protected_bytes)
            .map_err(|e| FeeError::NotEnvelope(e))?;
        if !matches!(protected, Value::Map(_)) {
            return Err(FeeError::NotEnvelope("Protected header is not a map".into()));
        }
        if protected.map_get_int(6).is_some() || unprotected.map_get_int(6).is_some() {
            return Err(FeeError::NotEnvelope("Partial IV is not allowed".into()));
        }
        if let Some(critical) = protected.map_get_int(2) {
            match critical {
                Value::List(labels) if !labels.is_empty()
                    && labels.iter().all(|l| l.as_int().map(|i| KNOWN_LABELS.contains(&i)).unwrap_or(false)) => {}
                _ => {
                    return Err(FeeError::NotEnvelope(
                        "The envelope needs a feature this app does not have".into(),
                    ))
                }
            }
        }
        let algorithm = protected.map_get_int(1).and_then(|v| v.as_int());
        let is_stream = algorithm == Some(STREAM_ALGORITHM);
        if !is_stream && algorithm != Some(AES_GCM_ALGORITHM) {
            return Err(FeeError::NotEnvelope("Unknown content encryption".into()));
        }
        let nonce_val = protected
            .map_get_int(5)
            .or_else(|| unprotected.map_get_int(5));
        let nonce = nonce_val
            .and_then(|v| v.as_bytes().map(|b| b.to_vec()))
            .ok_or_else(|| FeeError::NotEnvelope("Wrong nonce length".into()))?;
        if nonce.len() != if is_stream { 7 } else { 12 } {
            return Err(FeeError::NotEnvelope("Wrong nonce length".into()));
        }
        let chunk_size = protected.map_get_int(-1).and_then(|v| v.as_int()).unwrap_or(0);
        if is_stream && !(4096..=16_777_216).contains(&chunk_size) {
            return Err(FeeError::NotEnvelope("Chunk size is out of range".into()));
        }
        let plaintext_length = protected.map_get_int(-65789).and_then(|v| v.as_int());
        if let Some(pl) = plaintext_length {
            if pl < 0 {
                return Err(FeeError::NotEnvelope("Plaintext length is not valid".into()));
            }
        }
        let aad = cose::encode(&Value::List(vec![
            Value::Text(if has_recipients { "Encrypt".into() } else { "Encrypt0".into() }),
            Value::Bytes(protected_bytes),
            Value::Bytes(Vec::new()),
        ]));
        let wrapped_keys = if has_recipients {
            Some(parse_recipients(&items[3])?)
        } else {
            None
        };
        Ok(Self {
            length: used,
            is_stream,
            nonce,
            chunk_size: if is_stream { chunk_size as usize } else { 0 },
            plaintext_length: plaintext_length.map(|v| v as u64),
            aad,
            wrapped_keys,
        })
    }

    /// Resolve the content key: direct CEK, or RFC 3394 A256KW unwrap with `key` as KEK.
    pub fn content_key(&self, key: &[u8]) -> Result<Vec<u8>, FeeError> {
        let Some(wrapped) = &self.wrapped_keys else {
            return Ok(key.to_vec());
        };
        if key.len() != 32 {
            return Err(FeeError::KeyRejected);
        }
        let mut kek = [0u8; 32];
        kek.copy_from_slice(key);
        for candidate in wrapped {
            if candidate.len() == 40 {
                let mut w = [0u8; 40];
                w.copy_from_slice(candidate);
                if let Ok(cek) = aes256_kw_unwrap(&kek, &w) {
                    return Ok(cek.to_vec());
                }
            }
        }
        Err(FeeError::KeyRejected)
    }
}

fn parse_recipients(raw: &Value) -> Result<Vec<Vec<u8>>, FeeError> {
    let list = match raw {
        Value::List(l) if !l.is_empty() && l.len() <= 16 => l,
        _ => return Err(FeeError::NotEnvelope("Recipients are not valid".into())),
    };
    let mut out = Vec::new();
    for recipient in list {
        let fields = match recipient {
            Value::List(f) if f.len() >= 3 => f,
            _ => return Err(FeeError::NotEnvelope("Recipient is not valid".into())),
        };
        let header = &fields[1];
        // Only A256KW recipients (alg -5) belong to this reader; others skipped.
        if header.map_get_int(1).and_then(|v| v.as_int()) != Some(-5) {
            continue;
        }
        if let (Value::Bytes(empty), Value::Bytes(wrapped)) = (&fields[0], &fields[2]) {
            if empty.is_empty() && wrapped.len() == 40 {
                out.push(wrapped.clone());
            }
        }
    }
    Ok(out)
}

/// `base(7) ‖ index(4 BE) ‖ last(1)` — the final byte makes truncation visible.
pub fn chunk_nonce(base: &[u8], index: u32, is_last: bool) -> [u8; 12] {
    let mut out = [0u8; 12];
    out[..7].copy_from_slice(&base[..7]);
    out[7..11].copy_from_slice(&index.to_be_bytes());
    out[11] = if is_last { 1 } else { 0 };
    out
}

/// RFC 3394 AES-256 key unwrap (32-byte key in 40-byte wrap). Mirrors haven_native.
pub fn aes256_kw_unwrap(kek: &[u8; 32], wrapped: &[u8; 40]) -> Result<[u8; 32], FeeError> {
    use aes::cipher::generic_array::GenericArray;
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
    let diff = a.iter().fold(0u8, |acc, b| acc | (b ^ 0xA6));
    if diff != 0 {
        r.zeroize();
        return Err(FeeError::DecryptFailed("aes-kw: integrity check failed".into()));
    }
    Ok(r)
}

/// RFC 3394 wrap (for sealing / fixtures).
pub fn aes256_kw_wrap(kek: &[u8; 32], cek: &[u8; 32]) -> [u8; 40] {
    use aes::cipher::generic_array::GenericArray;
    let cipher = <aes::Aes256 as BlockKeyInit>::new(GenericArray::from_slice(kek));
    let mut a = [0xA6u8; 8];
    let mut r = *cek;
    for j in 0..6u64 {
        for i in 1..=4u64 {
            let at = (i as usize - 1) * 8;
            let mut block = [0u8; 16];
            block[..8].copy_from_slice(&a);
            block[8..].copy_from_slice(&r[at..at + 8]);
            cipher.encrypt_block(GenericArray::from_mut_slice(&mut block));
            let t = u64::from_be_bytes(block[..8].try_into().unwrap()) ^ (4 * j + i);
            a = t.to_be_bytes();
            r[at..at + 8].copy_from_slice(&block[8..]);
        }
    }
    let mut out = [0u8; 40];
    out[..8].copy_from_slice(&a);
    out[8..].copy_from_slice(&r);
    out
}

pub fn aes256_gcm_open(key: &[u8], nonce: &[u8; 12], aad: &[u8], sealed: &[u8]) -> Result<Vec<u8>, FeeError> {
    if key.len() != 32 {
        return Err(FeeError::DecryptFailed("key must be 32 bytes".into()));
    }
    let cipher = <Aes256Gcm as KeyInit>::new_from_slice(key)
        .map_err(|e| FeeError::DecryptFailed(e.to_string()))?;
    cipher
        .decrypt(Nonce::from_slice(nonce), Payload { msg: sealed, aad })
        .map_err(|_| FeeError::DecryptFailed("aes-gcm: authentication failed".into()))
}

pub fn aes256_gcm_seal(key: &[u8], nonce: &[u8; 12], aad: &[u8], plain: &[u8]) -> Result<Vec<u8>, FeeError> {
    if key.len() != 32 {
        return Err(FeeError::DecryptFailed("key must be 32 bytes".into()));
    }
    let cipher = <Aes256Gcm as KeyInit>::new_from_slice(key)
        .map_err(|e| FeeError::DecryptFailed(e.to_string()))?;
    cipher
        .encrypt(Nonce::from_slice(nonce), Payload { msg: plain, aad })
        .map_err(|_| FeeError::DecryptFailed("aes-gcm: encryption failed".into()))
}

/// Decryptor over a whole encrypted blob held in memory (piece bytes).
/// For streaming sources, wrap chunk reads over a `RangeSource` instead (see media).
pub struct FeeDecryptor {
    envelope: FeeEnvelope,
    content_key: Vec<u8>,
    body: Vec<u8>, // ciphertext after the envelope header
    chunks: usize,
    opened: Mutex<HashMap<usize, Vec<u8>>>,
}

impl FeeDecryptor {
    pub fn open(blob: Vec<u8>, key: &[u8]) -> Result<Self, FeeError> {
        let envelope = FeeEnvelope::parse(&blob)?;
        Self::from_envelope(blob, envelope, key)
    }

    pub fn from_envelope(blob: Vec<u8>, envelope: FeeEnvelope, key: &[u8]) -> Result<Self, FeeError> {
        let content_key = envelope.content_key(key)?;
        if blob.len() < envelope.length {
            return Err(FeeError::DecryptFailed("blob shorter than envelope".into()));
        }
        let body = blob[envelope.length..].to_vec();
        let body_len = body.len();
        let mut chunks = 1usize;
        if envelope.is_stream {
            let stride = envelope.chunk_size + TAG_LEN;
            if body_len == 0 {
                return Err(FeeError::DecryptFailed("empty stream body".into()));
            }
            chunks = (body_len + stride - 1) / stride;
            let last = body_len - (chunks - 1) * stride;
            if chunks < 1 || last < TAG_LEN || (last == TAG_LEN && chunks > 1) {
                return Err(FeeError::DecryptFailed(
                    "The encrypted file is incomplete or damaged".into(),
                ));
            }
        } else if body_len < TAG_LEN || body_len > (32 << 20) + TAG_LEN {
            return Err(FeeError::DecryptFailed(
                "The encrypted file is incomplete or damaged".into(),
            ));
        }
        if let Some(declared) = envelope.plaintext_length {
            if declared != (body_len - chunks * TAG_LEN) as u64 {
                return Err(FeeError::DecryptFailed(
                    "The encrypted file is incomplete or damaged".into(),
                ));
            }
        }
        Ok(Self { envelope, content_key, body, chunks, opened: Mutex::new(HashMap::new()) })
    }

    pub fn envelope(&self) -> &FeeEnvelope {
        &self.envelope
    }

    pub fn plaintext_len(&self) -> u64 {
        (self.body.len() - self.chunks * TAG_LEN) as u64
    }

    fn open_chunk(&self, index: usize) -> Result<Vec<u8>, FeeError> {
        if let Some(hit) = self.opened.lock().unwrap().get(&index).cloned() {
            return Ok(hit);
        }
        let is_last = index == self.chunks - 1;
        let stride = if self.envelope.is_stream {
            self.envelope.chunk_size + TAG_LEN
        } else {
            self.body.len()
        };
        let start = index * stride;
        let end = if is_last { self.body.len() } else { start + stride };
        let sealed = &self.body[start..end];
        let nonce = if self.envelope.is_stream {
            chunk_nonce(&self.envelope.nonce, index as u32, is_last)
        } else {
            let mut n = [0u8; 12];
            n.copy_from_slice(&self.envelope.nonce[..12]);
            n
        };
        let plain = aes256_gcm_open(&self.content_key, &nonce, &self.envelope.aad, sealed)
            .map_err(|e| FeeError::DecryptFailed(format!("Part {} failed its check: {e}", index + 1)))?;
        let mut cache = self.opened.lock().unwrap();
        // keep at most 6 chunks (Dart _kept), simple FIFO eviction
        while cache.len() >= 6 {
            if let Some(k) = cache.keys().next().copied() {
                cache.remove(&k);
            } else {
                break;
            }
        }
        cache.insert(index, plain.clone());
        Ok(plain)
    }

    /// Exactly `len` plaintext bytes at `offset`; each touched chunk authenticated first.
    pub fn read_at(&self, offset: u64, len: usize) -> Result<Vec<u8>, FeeError> {
        let total = self.plaintext_len();
        if offset + len as u64 > total {
            return Err(FeeError::OutOfBounds { offset, len, total });
        }
        if len == 0 {
            return Ok(Vec::new());
        }
        if !self.envelope.is_stream {
            let chunk = self.open_chunk(0)?;
            return Ok(chunk[offset as usize..offset as usize + len].to_vec());
        }
        let size = self.envelope.chunk_size as u64;
        let mut out = vec![0u8; len];
        let mut written = 0usize;
        while written < len {
            let at = offset + written as u64;
            let chunk = self.open_chunk((at / size) as usize)?;
            let skip = (at % size) as usize;
            if skip >= chunk.len() {
                return Err(FeeError::DecryptFailed("short chunk".into()));
            }
            let take = (len - written).min(chunk.len() - skip);
            out[written..written + take].copy_from_slice(&chunk[skip..skip + take]);
            written += take;
        }
        Ok(out)
    }

    pub fn decrypt_all(&self) -> Result<Vec<u8>, FeeError> {
        self.read_at(0, self.plaintext_len() as usize)
    }
}

/// Seal `plaintext` as a STREAM envelope (tag 16, direct CEK). Used by tests/tools;
/// producers (Go/TS) remain authoritative — output parses and decrypts identically.
pub fn seal_stream(plaintext: &[u8], cek: &[u8; 32], base_nonce7: &[u8; 7], chunk_size: usize) -> Result<Vec<u8>, FeeError> {
    if !(4096..=16_777_216).contains(&chunk_size) {
        return Err(FeeError::NotEnvelope("Chunk size is out of range".into()));
    }
    let protected = cose::encode(&Value::Map(vec![
        (Value::Int(1), Value::Int(STREAM_ALGORITHM)),
        (Value::Int(5), Value::Bytes(base_nonce7.to_vec())),
        (
            Value::Int(16),
            Value::Text("application/vnd.filecoin-encryption+cose".into()),
        ),
        (Value::Int(-1), Value::Int(chunk_size as i64)),
        (Value::Int(-65789), Value::Int(plaintext.len() as i64)),
    ]));
    let aad = cose::encode(&Value::List(vec![
        Value::Text("Encrypt0".into()),
        Value::Bytes(protected.clone()),
        Value::Bytes(Vec::new()),
    ]));
    let envelope = cose::encode(&Value::Tag(
        16,
        Box::new(Value::List(vec![
            Value::Bytes(protected),
            Value::Map(Vec::new()),
            Value::Null,
        ])),
    ));
    let chunks: Vec<&[u8]> = if plaintext.is_empty() {
        vec![&[]]
    } else {
        plaintext.chunks(chunk_size).collect()
    };
    let mut out = envelope;
    for (i, chunk) in chunks.iter().enumerate() {
        let is_last = i == chunks.len() - 1;
        let nonce = chunk_nonce(base_nonce7, i as u32, is_last);
        out.extend_from_slice(&aes256_gcm_seal(cek, &nonce, &aad, chunk)?);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(b: &[u8]) -> String {
        b.iter().map(|x| format!("{x:02x}")).collect()
    }
    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    #[test]
    fn kw_wrap_unwrap_roundtrip() {
        let kek = [7u8; 32];
        let cek = [9u8; 32];
        let wrapped = aes256_kw_wrap(&kek, &cek);
        assert_eq!(aes256_kw_unwrap(&kek, &wrapped).unwrap(), cek);
        assert!(aes256_kw_unwrap(&[8u8; 32], &wrapped).is_err());
    }

    #[test]
    fn seal_parse_decrypt_roundtrip() {
        let cek = [3u8; 32];
        let plain: Vec<u8> = (0..10_000usize).map(|i| (i % 251) as u8).collect();
        let blob = seal_stream(&plain, &cek, &[1, 2, 3, 4, 5, 6, 7], 4096).unwrap();
        let dec = FeeDecryptor::open(blob, &cek).unwrap();
        assert_eq!(dec.plaintext_len(), 10_000);
        assert_eq!(dec.decrypt_all().unwrap(), plain);
        assert_eq!(dec.read_at(4000, 500).unwrap(), plain[4000..4500].to_vec());
        // wrong key fails authentication
        let blob2 = seal_stream(&plain, &cek, &[1, 2, 3, 4, 5, 6, 7], 4096).unwrap();
        let dec2 = FeeDecryptor::open(blob2, &[4u8; 32]).unwrap();
        assert!(dec2.decrypt_all().is_err());
    }

    /// Shared Go/TS fixtures from webos-openfilebot (authoritative cross-implementation oracle).
    #[test]
    fn webos_fee_fixtures() {
        let manifest = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let candidates = [
            manifest.join("../../../webos-openfilebot/test/fixtures/fee"),
            manifest.join("../../../../../test/fixtures/fee"),
            std::path::PathBuf::from("/root/webos-openfilebot/webos-openfilebot/test/fixtures/fee"),
            std::path::PathBuf::from("/root/workspace/webos-openfilebot/test/fixtures/fee"),
        ];
        let Some(root_path) = candidates.iter().find(|p| p.join("empty-file-go/meta.json").exists()) else {
            eprintln!("skipping webos_fee_fixtures: fixture dir not present in sibling paths");
            return;
        };
        let root = root_path.to_string_lossy().to_string();
        let names = [
            "empty-file-go",
            "exact-multiple-go",
            "multi-chunk-go",
            "multi-chunk-ts",
            "kidless-recipient-go",
            "multi-recipient-go",
        ];
        let mut checked = 0;
        for name in names {
            let dir = format!("{root}/{name}");
            let meta_raw = std::fs::read_to_string(format!("{dir}/meta.json"))
                .unwrap_or_else(|_| panic!("missing fixture {name}"));
            let meta: serde_json::Value = serde_json::from_str(&meta_raw).unwrap();
            let blob = std::fs::read(format!("{dir}/blob.bin")).unwrap();
            let expected = std::fs::read(format!("{dir}/plaintext.bin")).unwrap();
            // Key material: direct CEK for tag-16; for tag-96 use the A256KW KEK and
            // confirm the unwrapped CEK equals meta cek_hex.
            let key: Vec<u8> = if let Some(recips) = meta.get("recipients").and_then(|r| r.as_array()) {
                let kek_hex = recips
                    .iter()
                    .find(|r| r.get("kind").and_then(|k| k.as_str()) == Some("a256kw"))
                    .and_then(|r| r.get("a256kw_kek_hex").and_then(|k| k.as_str()))
                    .expect("a256kw kek");
                unhex(kek_hex)
            } else {
                unhex(meta["cek_hex"].as_str().unwrap())
            };
            let dec = FeeDecryptor::open(blob, &key)
                .unwrap_or_else(|e| panic!("{name}: open failed: {e}"));
            if meta.get("recipients").is_some() {
                let cek = unhex(meta["cek_hex"].as_str().unwrap());
                assert_eq!(dec.content_key, cek, "{name}: unwrapped CEK mismatch");
            }
            assert_eq!(dec.plaintext_len() as usize, expected.len(), "{name}: length");
            assert_eq!(dec.decrypt_all().unwrap(), expected, "{name}: plaintext");
            // straddling read
            if expected.len() > 5000 {
                assert_eq!(
                    dec.read_at(4000, 1000).unwrap(),
                    expected[4000..5000].to_vec(),
                    "{name}: straddle"
                );
            }
            let _ = hex(&dec.content_key);
            checked += 1;
        }
        assert_eq!(checked, 6);
    }
}
