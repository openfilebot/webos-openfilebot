//! CARv1 parsing and payload unwrapping. Port of `CarV1.kt`.

use crate::cbor::{self, Value};
use sha2::{Digest, Sha256};
use crate::fbl::FblCids;

const CODEC_RAW: u64 = 0x55;
const HASH_SHA2_256: u64 = 0x12;
const MAX_HEADER_PROBE_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone)]
pub struct CarFile {
    pub roots: Vec<Vec<u8>>,
    /// hex-key -> block bytes
    pub blocks: std::collections::HashMap<String, Vec<u8>>,
}

impl CarFile {
    pub fn root(&self) -> &[u8] {
        &self.roots[0]
    }
    pub fn block(&self, cid: &[u8]) -> Option<&Vec<u8>> {
        self.blocks.get(&cbor::to_hex_key(cid))
    }
}

fn car_err(msg: impl Into<String>) -> String {
    msg.into()
}

pub fn is_car_v1(data: &[u8]) -> bool {
    parse_header(data).is_ok()
}

/// Cheap prefix check for FBL manifest candidates (see Kotlin docs).
pub fn is_fbl_manifest_candidate_prefix(prefix: &[u8]) -> bool {
    (|| -> Option<bool> {
        let (outer_roots, first_off) = parse_header(prefix).ok()?;
        let outer_root = outer_roots.first()?.clone();
        if FblCids::is_fbl_root_candidate_bytes(&outer_root) {
            return Some(true);
        }
        if cid_codec(&outer_root).ok()? != CODEC_RAW {
            return Some(false);
        }
        let (section_len, after_len) = read_uvarint(prefix, first_off).ok()?;
        if section_len <= 0 {
            return Some(false);
        }
        let avail = std::cmp::min(section_len as usize, prefix.len().saturating_sub(after_len));
        let cid_len = cid_prefix_length_at(prefix, after_len, avail).ok()?;
        let inner_start = after_len + cid_len;
        if inner_start >= prefix.len() {
            return Some(false);
        }
        let (inner_roots, _) = parse_header(&prefix[inner_start..]).ok()?;
        Some(FblCids::is_fbl_root_candidate_bytes(inner_roots.first()?))
    })()
    .unwrap_or(false)
}

pub fn parse(data: &[u8]) -> Result<CarFile, String> {
    if data.is_empty() {
        return Err(car_err("empty CAR"));
    }
    let (roots, mut pos) = parse_header(data)?;
    let mut blocks = std::collections::HashMap::new();
    while pos < data.len() {
        let (section_len, after_len) = read_uvarint(data, pos)?;
        if section_len <= 0 || (after_len as u64 + section_len as u64) > data.len() as u64 {
            return Err(car_err("truncated CAR block section"));
        }
        let section = &data[after_len..after_len + section_len as usize];
        let cid_len = cid_prefix_length(section)?;
        blocks.insert(
            cbor::to_hex_key(&section[..cid_len]),
            section[cid_len..].to_vec(),
        );
        pos = after_len + section_len as usize;
    }
    if blocks.is_empty() {
        return Err(car_err("CAR contains no blocks"));
    }
    Ok(CarFile { roots, blocks })
}

/// Root raw block bytes when `data` is a CAR; `data` itself when not a CAR.
pub fn unwrap_payload(data: &[u8]) -> Result<Vec<u8>, String> {
    let (roots, first_pos) = match parse_header(data) {
        Ok(v) => v,
        Err(_) => return Ok(data.to_vec()),
    };
    let root = roots.first().cloned().unwrap_or_default();
    let mut pos = first_pos;
    let mut block_count = 0;
    let mut root_start: Option<usize> = None;
    let mut root_len: usize = 0;
    while pos < data.len() {
        let (section_len, after_len) = read_uvarint(data, pos)?;
        if section_len <= 0 || after_len + section_len as usize > data.len() {
            return Err(car_err("truncated CAR block section"));
        }
        let cid_len = cid_prefix_length_at(data, after_len, section_len as usize)?;
        if cid_len == root.len() && &data[after_len..after_len + cid_len] == root.as_slice() {
            root_start = Some(after_len + cid_len);
            root_len = section_len as usize - cid_len;
        }
        block_count += 1;
        pos = after_len + section_len as usize;
    }
    if block_count == 0 {
        return Err(car_err("CAR contains no blocks"));
    }
    let start = root_start.ok_or_else(|| car_err("CAR archive is missing its root block"))?;
    if cid_codec(&root)? != CODEC_RAW {
        return Err(car_err("CAR root is not a raw block; cannot unwrap as a single block"));
    }
    Ok(data[start..start + root_len].to_vec())
}

fn parse_header(data: &[u8]) -> Result<(Vec<Vec<u8>>, usize), String> {
    let (header_len, after_len) = read_uvarint(data, 0)?;
    if header_len <= 0 || after_len + header_len as usize > data.len() {
        return Err(car_err("truncated CAR header"));
    }
    let header = cbor::decode(&data[after_len..after_len + header_len as usize])
        .map_err(|e| car_err(format!("malformed CAR header: {e}")))?;
    let map = match &header {
        Value::Map(m) => m,
        _ => return Err(car_err("not a CARv1 header")),
    };
    let version = map.iter().find(|(k, _)| k == "version").map(|(_, v)| v);
    if version.and_then(|v| v.as_int()) != Some(1) {
        return Err(car_err("not a CARv1 header"));
    }
    let raw_roots = map.iter().find(|(k, _)| k == "roots").map(|(_, v)| v);
    let raw_roots = match raw_roots {
        Some(Value::List(l)) => l,
        _ => return Err(car_err("CAR header has no roots")),
    };
    let mut roots = Vec::new();
    for r in raw_roots {
        match r {
            Value::Link(cid) => roots.push(cid.clone()),
            _ => return Err(car_err("CAR root is not a CID link")),
        }
    }
    if roots.is_empty() {
        return Err(car_err("CAR header has no roots"));
    }
    Ok((roots, after_len + header_len as usize))
}

fn read_uvarint(data: &[u8], start: usize) -> Result<(i64, usize), String> {
    let mut result: i64 = 0;
    let mut shift = 0;
    let mut pos = start;
    loop {
        if pos >= data.len() || shift > 63 {
            return Err(car_err("malformed CAR varint"));
        }
        let byte = data[pos] as i64;
        pos += 1;
        result |= (byte & 0x7F) << shift;
        if byte & 0x80 == 0 {
            return Ok((result, pos));
        }
        shift += 7;
    }
}

fn read_cid_varint(data: &[u8], start: usize) -> Result<(u64, usize), String> {
    let mut result: u64 = 0;
    let mut shift = 0;
    let mut pos = start;
    loop {
        if pos >= data.len() || shift > 63 {
            return Err(car_err("malformed CID varint in CAR block"));
        }
        let byte = data[pos] as u64;
        pos += 1;
        result |= (byte & 0x7F) << shift;
        if byte & 0x80 == 0 {
            return Ok((result, pos));
        }
        shift += 7;
    }
}

fn cid_prefix_length(section: &[u8]) -> Result<usize, String> {
    cid_prefix_length_at(section, 0, section.len())
}

fn cid_prefix_length_at(data: &[u8], offset: usize, max_bytes: usize) -> Result<usize, String> {
    if max_bytes == 0 || offset + max_bytes > data.len() {
        return Err(car_err("malformed CID digest in CAR block"));
    }
    let limit = offset + max_bytes;
    let mut pos = offset;
    let (version, p1) = read_cid_varint_bounded(data, pos, limit)?;
    pos = p1;
    if version != 1 {
        return Err(car_err("CAR block CID is not CIDv1"));
    }
    let (_, p2) = read_cid_varint_bounded(data, pos, limit)?;
    pos = p2;
    let (hash_type, p3) = read_cid_varint_bounded(data, pos, limit)?;
    pos = p3;
    if hash_type != HASH_SHA2_256 {
        return Err(car_err("CAR block CID hash is not sha2-256"));
    }
    let (digest_len, p4) = read_cid_varint_bounded(data, pos, limit)?;
    pos = p4;
    if digest_len != 32 || pos + digest_len as usize > limit {
        return Err(car_err("malformed CID digest in CAR block"));
    }
    Ok(pos - offset + digest_len as usize)
}

fn read_cid_varint_bounded(data: &[u8], start: usize, limit: usize) -> Result<(u64, usize), String> {
    let mut result: u64 = 0;
    let mut shift = 0;
    let mut pos = start;
    loop {
        if pos >= limit || shift > 63 {
            return Err(car_err("malformed CID varint in CAR block"));
        }
        let byte = data[pos] as u64;
        pos += 1;
        result |= (byte & 0x7F) << shift;
        if byte & 0x80 == 0 {
            return Ok((result, pos));
        }
        shift += 7;
    }
}

pub fn cid_codec(cid: &[u8]) -> Result<u64, String> {
    let (_, p1) = read_cid_varint(cid, 0)?;
    let (codec, _) = read_cid_varint(cid, p1)?;
    Ok(codec)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_parse_unwrap_roundtrip() {
        let payload = b"hello car world".to_vec();
        let root = cid_for_bytes(CODEC_RAW, &payload);
        let car = build_car(&[root.clone()], &[(root.clone(), payload.clone())]);
        assert!(is_car_v1(&car));
        let parsed = parse(&car).unwrap();
        assert_eq!(parsed.root(), root.as_slice());
        assert_eq!(unwrap_payload(&car).unwrap(), payload);
    }

    #[test]
    fn non_car_passthrough() {
        let raw = b"hello world not a car".to_vec();
        assert_eq!(unwrap_payload(&raw).unwrap(), raw);
        assert!(!is_car_v1(&raw));
    }
}

// ---------------- Writers / CID helpers (fixtures + upload side) ----------------

fn write_uvarint(out: &mut Vec<u8>, mut v: u64) {
    loop {
        let mut b = (v & 0x7F) as u8;
        v >>= 7;
        if v > 0 {
            b |= 0x80;
        }
        out.push(b);
        if v == 0 {
            break;
        }
    }
}

/// CIDv1 bytes for `payload` under `codec` with sha2-256.
pub fn cid_for_bytes(codec: u64, payload: &[u8]) -> Vec<u8> {
    let mut h = Sha256::new();
    h.update(payload);
    let digest = h.finalize();
    let mut cid = Vec::with_capacity(36);
    write_uvarint(&mut cid, 1);
    write_uvarint(&mut cid, codec);
    write_uvarint(&mut cid, HASH_SHA2_256);
    write_uvarint(&mut cid, 32);
    cid.extend_from_slice(&digest);
    cid
}

/// Build a CARv1 archive from `(cid, block)` pairs with the given roots.
pub fn build_car(roots: &[Vec<u8>], blocks: &[(Vec<u8>, Vec<u8>)]) -> Vec<u8> {
    let header = Value::Map(vec![
        ("roots".to_string(), Value::List(roots.iter().map(|r| Value::Link(r.clone())).collect())),
        ("version".to_string(), Value::Int(1)),
    ]);
    let header_bytes = crate::cbor::encode(&header);
    let mut out = Vec::new();
    write_uvarint(&mut out, header_bytes.len() as u64);
    out.extend_from_slice(&header_bytes);
    for (cid, block) in blocks {
        write_uvarint(&mut out, (cid.len() + block.len()) as u64);
        out.extend_from_slice(cid);
        out.extend_from_slice(block);
    }
    out
}
