//! Haven-AOL Flexible Byte Layout (FBL): manifest index + transport-agnostic tree reader.
//! Port of `FblManifest.kt`, `FblCids`, `FblReader.kt` (Fbl constants + Segment flattening).

use crate::cbor::{self, Value};
use std::collections::HashMap;

pub const LEAF_SIZE_BYTES: u64 = 8_323_072;
pub const FANOUT: usize = 1024;
pub const MAX_DEPTH: usize = 10;
pub const MAX_LEAVES: usize = 1_000_000;
pub const LAYOUT_ID: &str = "fbl-v1";
pub const INDEX_MARKER: &str = "haven_fbl_piece_index";

const CODEC_RAW: u64 = 0x55;
const CODEC_DAG_CBOR: u64 = 0x71;
const HASH_SHA2_256: u64 = 0x12;

#[derive(Debug, thiserror::Error)]
pub enum FblError {
    #[error("FBL length mismatch: {0}")]
    LengthMismatch(String),
    #[error("FBL depth exceeded: {0}")]
    DepthExceeded(String),
    #[error("FBL too many leaves: {0}")]
    TooManyLeaves(String),
    #[error("FBL invalid node: {0}")]
    InvalidNode(String),
}

// ---------------- FblCids ----------------

pub struct FblCids;

const BASE32: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";

impl FblCids {
    pub fn encode(cid: &[u8]) -> Result<String, FblError> {
        if cid.is_empty() || cid[0] != 1 {
            return Err(FblError::InvalidNode("expected CIDv1 bytes".into()));
        }
        Ok(format!("b{}", base32_encode(cid)))
    }

    pub fn decode(text: &str) -> Result<Vec<u8>, FblError> {
        let trimmed = text.trim();
        if trimmed.len() < 2 || !trimmed.starts_with('b') {
            return Err(FblError::InvalidNode("unsupported CID string (expected CIDv1 base32)".into()));
        }
        let raw = base32_decode(&trimmed[1..])?;
        if raw.is_empty() || raw[0] != 1 {
            return Err(FblError::InvalidNode("CID version is not 1".into()));
        }
        let mut pos = 0;
        let (_, p1) = read_varint(&raw, pos)?;
        pos = p1;
        let (_, p2) = read_varint(&raw, pos)?;
        pos = p2;
        let (hash_type, p3) = read_varint(&raw, pos)?;
        pos = p3;
        let (digest_len, p4) = read_varint(&raw, pos)?;
        pos = p4;
        if hash_type != HASH_SHA2_256 || digest_len != 32 || pos + digest_len as usize != raw.len() {
            return Err(FblError::InvalidNode("malformed CIDv1 sha2-256 digest".into()));
        }
        Ok(raw)
    }

    pub fn is_fbl_root_candidate_str(cid: &str) -> bool {
        (|| -> Option<bool> {
            let raw = Self::decode(cid).ok()?;
            let mut pos = 0;
            let (_, p1) = read_varint(&raw, pos).ok()?;
            pos = p1;
            let (codec, _) = read_varint(&raw, pos).ok()?;
            Some(codec == CODEC_DAG_CBOR)
        })()
        .unwrap_or(false)
    }

    pub fn is_fbl_root_candidate_bytes(cid: &[u8]) -> bool {
        (|| -> Option<bool> {
            let mut pos = 0;
            let (_, p1) = read_varint(cid, pos).ok()?;
            pos = p1;
            let (codec, _) = read_varint(cid, pos).ok()?;
            Some(codec == CODEC_DAG_CBOR)
        })()
        .unwrap_or(false)
    }
}

fn base32_encode(data: &[u8]) -> String {
    let mut sb = String::with_capacity((data.len() * 8 + 4) / 5);
    let mut buffer: u32 = 0;
    let mut bits: i32 = 0;
    for &b in data {
        buffer = (buffer << 8) | b as u32;
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            sb.push(BASE32[((buffer >> bits) & 0x1F) as usize] as char);
        }
    }
    if bits > 0 {
        sb.push(BASE32[((buffer << (5 - bits)) & 0x1F) as usize] as char);
    }
    sb
}

fn base32_decode(text: &str) -> Result<Vec<u8>, FblError> {
    let mut out: Vec<u8> = Vec::with_capacity(text.len() * 5 / 8);
    let mut buffer: u32 = 0;
    let mut bits: i32 = 0;
    for c in text.to_ascii_lowercase().chars() {
        let value = BASE32.iter().position(|&x| x as char == c)
            .ok_or_else(|| FblError::InvalidNode("invalid base32 CID".into()))? as u32;
        buffer = (buffer << 5) | value;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push(((buffer >> bits) & 0xFF) as u8);
        }
    }
    Ok(out)
}

fn read_varint(data: &[u8], start: usize) -> Result<(u64, usize), FblError> {
    let mut result: u64 = 0;
    let mut shift = 0;
    let mut pos = start;
    loop {
        if pos >= data.len() || shift > 63 {
            return Err(FblError::InvalidNode("malformed CID varint".into()));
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

pub fn cid_codec(cid: &[u8]) -> Result<u64, FblError> {
    if cid.is_empty() {
        return Err(FblError::InvalidNode("CID is empty".into()));
    }
    let mut pos = 0;
    let (version, p1) = read_varint(cid, pos)?;
    pos = p1;
    if version != 1 {
        return Err(FblError::InvalidNode("CID version is not 1".into()));
    }
    let (codec, p2) = read_varint(cid, pos)?;
    pos = p2;
    let (hash_type, p3) = read_varint(cid, pos)?;
    pos = p3;
    if hash_type != HASH_SHA2_256 {
        return Err(FblError::InvalidNode("CID hash is not sha2-256".into()));
    }
    let (digest_len, p4) = read_varint(cid, pos)?;
    pos = p4;
    if digest_len != 32 || pos + digest_len as usize != cid.len() {
        return Err(FblError::InvalidNode("malformed CID digest".into()));
    }
    Ok(codec)
}

// ---------------- FblManifest ----------------

#[derive(Debug, Clone)]
pub struct FblLeaf {
    pub cid: Vec<u8>,
    pub piece_cid: String,
    pub length: u64,
}

pub fn extract_piece_index(blocks: &HashMap<String, Vec<u8>>) -> Option<Vec<String>> {
    for block in blocks.values() {
        let value = match cbor::decode(block) {
            Ok(v) => v,
            Err(_) => continue,
        };
        if let Value::Map(entries) = &value {
            if entries.iter().any(|(k, _)| k == INDEX_MARKER) {
                let pieces = entries.iter().find(|(k, _)| k == INDEX_MARKER).map(|(_, v)| v);
                if let Some(Value::List(list)) = pieces {
                    if !list.is_empty()
                        && list.iter().all(|v| matches!(v, Value::Text(s) if s.starts_with("bafkzcib")))
                    {
                        return Some(
                            list.iter()
                                .filter_map(|v| if let Value::Text(s) = v { Some(s.clone()) } else { None })
                                .collect(),
                        );
                    }
                }
                return None;
            }
        }
    }
    None
}

struct FlatLeaf {
    cid: Option<Vec<u8>>,
    length: Option<u64>,
}

pub fn leaf_pieces_from_manifest(
    root_cid: &[u8],
    blocks: &HashMap<String, Vec<u8>>,
) -> Option<Vec<FblLeaf>> {
    let pieces = extract_piece_index(blocks)?;
    let mut flat: Vec<FlatLeaf> = Vec::new();
    flatten_manifest(root_cid, blocks, 0, &mut flat).ok()?;
    let leaves: Vec<&FlatLeaf> = flat.iter().filter(|l| l.cid.is_some()).collect();
    if leaves.len() != pieces.len() || leaves.len() > MAX_LEAVES {
        return None;
    }
    Some(
        leaves
            .iter()
            .enumerate()
            .map(|(i, leaf)| FblLeaf {
                cid: leaf.cid.clone().unwrap(),
                piece_cid: pieces[i].clone(),
                length: leaf.length.unwrap_or(0),
            })
            .collect(),
    )
}

fn flatten_manifest(
    cid: &[u8],
    blocks: &HashMap<String, Vec<u8>>,
    depth: usize,
    out: &mut Vec<FlatLeaf>,
) -> Result<(), FblError> {
    if depth > MAX_DEPTH {
        return Err(FblError::DepthExceeded(format!("FBL tree deeper than MAX_DEPTH={MAX_DEPTH}")));
    }
    match cid_codec(cid)? {
        CODEC_RAW => {
            out.push(FlatLeaf { cid: Some(cid.to_vec()), length: None });
            Ok(())
        }
        CODEC_DAG_CBOR => {
            let block = blocks
                .get(&cbor::to_hex_key(cid))
                .ok_or_else(|| FblError::InvalidNode("FBL block missing from manifest".into()))?;
            let value = cbor::decode(block).map_err(FblError::InvalidNode)?;
            let list = match &value {
                Value::List(l) => l.clone(),
                _ => return Err(FblError::InvalidNode("FBL node is not a NestedByteList".into())),
            };
            for element in &list {
                let entry = match element {
                    Value::List(l) if l.len() == 2 => l,
                    _ => return Err(FblError::InvalidNode("NestedByteList entry must be [length, part]".into())),
                };
                let length = match &entry[0] {
                    Value::Int(i) => *i,
                    _ => return Err(FblError::InvalidNode("NestedByteList length is not an int".into())),
                };
                if length < 0 {
                    return Err(FblError::LengthMismatch(format!("negative declared length {length}")));
                }
                let before = out.len();
                match &entry[1] {
                    Value::Link(link_cid) => flatten_manifest(link_cid, blocks, depth + 1, out)?,
                    Value::Bytes(_) => {
                        out.push(FlatLeaf { cid: None, length: Some(length as u64) });
                        continue;
                    }
                    _ => return Err(FblError::InvalidNode("unsupported NestedByteList part".into())),
                }
                if out.len() == before + 1 && out[before].length.is_none() {
                    out[before].length = Some(length as u64);
                }
            }
            Ok(())
        }
        other => Err(FblError::InvalidNode(format!("unsupported CID codec 0x{other:x} in FBL tree"))),
    }
}

// ---------------- FblReader (transport-agnostic flatten + read) ----------------

#[derive(Debug, Clone)]
pub enum Segment {
    Leaf { length: Option<u64>, cid: Vec<u8> },
    Inline { bytes: Vec<u8> },
}

impl Segment {
    pub fn length(&self) -> Option<u64> {
        match self {
            Segment::Leaf { length, .. } => *length,
            Segment::Inline { bytes } => Some(bytes.len() as u64),
        }
    }
}

/// Flatten an FBL tree given a whole-block fetcher. Mirrors `FblReader` flattening.
pub fn flatten<F: FnMut(&[u8]) -> Result<Vec<u8>, FblError>>(
    root_cid: &[u8],
    fetch: &mut F,
) -> Result<Vec<Segment>, FblError> {
    cid_codec(root_cid)?;
    let mut cache: HashMap<String, Vec<u8>> = HashMap::new();
    let segs = flatten_cid(root_cid, 0, None, fetch, &mut cache)?;
    if segs.len() > MAX_LEAVES {
        return Err(FblError::TooManyLeaves(format!("tree has more than MAX_LEAVES={MAX_LEAVES} leaves")));
    }
    Ok(segs)
}

fn fetch_cached<F: FnMut(&[u8]) -> Result<Vec<u8>, FblError>>(
    cid: &[u8],
    node: bool,
    fetch: &mut F,
    cache: &mut HashMap<String, Vec<u8>>,
) -> Result<Vec<u8>, FblError> {
    let key = cbor::to_hex_key(cid);
    if node {
        if let Some(v) = cache.get(&key) {
            return Ok(v.clone());
        }
    }
    let data = fetch(cid)?;
    if node {
        cache.insert(key, data.clone());
    }
    Ok(data)
}

fn flatten_cid<F: FnMut(&[u8]) -> Result<Vec<u8>, FblError>>(
    cid: &[u8],
    depth: usize,
    declared: Option<u64>,
    fetch: &mut F,
    cache: &mut HashMap<String, Vec<u8>>,
) -> Result<Vec<Segment>, FblError> {
    if depth > MAX_DEPTH {
        return Err(FblError::DepthExceeded(format!("tree deeper than MAX_DEPTH={MAX_DEPTH}")));
    }
    match cid_codec(cid)? {
        CODEC_RAW => Ok(vec![Segment::Leaf { length: declared, cid: cid.to_vec() }]),
        CODEC_DAG_CBOR => {
            let data = fetch_cached(cid, true, fetch, cache)?;
            let value = cbor::decode(&data).map_err(FblError::InvalidNode)?;
            flatten_value(&value, depth, declared, fetch, cache)
        }
        other => Err(FblError::InvalidNode(format!("unsupported CID codec 0x{other:x}"))),
    }
}

fn flatten_value<F: FnMut(&[u8]) -> Result<Vec<u8>, FblError>>(
    value: &Value,
    depth: usize,
    declared: Option<u64>,
    fetch: &mut F,
    cache: &mut HashMap<String, Vec<u8>>,
) -> Result<Vec<Segment>, FblError> {
    if depth > MAX_DEPTH {
        return Err(FblError::DepthExceeded(format!("tree deeper than MAX_DEPTH={MAX_DEPTH}")));
    }
    match value {
        Value::Bytes(b) => {
            if let Some(d) = declared {
                if b.len() as u64 != d {
                    return Err(FblError::LengthMismatch(format!(
                        "inline bytes length {} != declared {d}",
                        b.len()
                    )));
                }
            }
            Ok(vec![Segment::Inline { bytes: b.clone() }])
        }
        Value::Link(cid) => flatten_cid(cid, depth + 1, declared, fetch, cache),
        Value::List(list) => {
            let mut out = Vec::new();
            for element in list {
                out.extend(flatten_nested_byte(element, depth, fetch, cache)?);
            }
            if let Some(d) = declared {
                let mut sum: u64 = 0;
                for seg in &out {
                    let n = seg.length().ok_or_else(|| {
                        FblError::LengthMismatch(format!("node length sum has unknown segment != declared {d}"))
                    })?;
                    sum += n;
                }
                if sum != d {
                    return Err(FblError::LengthMismatch(format!("node length sum {sum} != declared {d}")));
                }
            }
            Ok(out)
        }
        _ => Err(FblError::InvalidNode("invalid FBL node value".into())),
    }
}

fn flatten_nested_byte<F: FnMut(&[u8]) -> Result<Vec<u8>, FblError>>(
    element: &Value,
    depth: usize,
    fetch: &mut F,
    cache: &mut HashMap<String, Vec<u8>>,
) -> Result<Vec<Segment>, FblError> {
    match element {
        Value::Bytes(b) => Ok(vec![Segment::Inline { bytes: b.clone() }]),
        Value::List(l) => {
            if l.len() != 2 {
                return Err(FblError::InvalidNode("NestedFBL entry must be [length, part]".into()));
            }
            let length = match &l[0] {
                Value::Int(i) => *i,
                _ => return Err(FblError::InvalidNode("NestedFBL length is not an int".into())),
            };
            if length < 0 {
                return Err(FblError::LengthMismatch(format!("negative declared length {length}")));
            }
            flatten_value(&l[1], depth + 1, Some(length as u64), fetch, cache)
        }
        _ => Err(FblError::InvalidNode("NestedByte must be bytes or [length, part]".into())),
    }
}

/// Read exactly `length` bytes at `offset` from flattened segments.
pub fn read_at<F: FnMut(&[u8]) -> Result<Vec<u8>, FblError>>(
    segments: &[Segment],
    segment_lengths: &[u64],
    offset: u64,
    length: usize,
    fetch: &mut F,
) -> Result<Vec<u8>, FblError> {
    if length == 0 {
        return Ok(Vec::new());
    }
    let total: u64 = segment_lengths.iter().sum();
    if offset + length as u64 > total {
        return Err(FblError::InvalidNode(format!(
            "read [{offset}, {}) exceeds size {total}",
            offset + length as u64
        )));
    }
    let mut out = vec![0u8; length];
    let mut written = 0usize;
    let mut pos: u64 = 0;
    let end = offset + length as u64;
    for (seg, &seg_len) in segments.iter().zip(segment_lengths.iter()) {
        let seg_end = pos + seg_len;
        if seg_end <= offset {
            pos = seg_end;
            continue;
        }
        if pos >= end {
            break;
        }
        let lo = offset.saturating_sub(pos);
        let hi = std::cmp::min(end - pos, seg_len);
        let count = (hi - lo) as usize;
        match seg {
            Segment::Inline { bytes } => {
                out[written..written + count].copy_from_slice(&bytes[lo as usize..hi as usize]);
            }
            Segment::Leaf { cid, length: declared } => {
                let data = fetch(cid)?;
                if let Some(d) = declared {
                    if data.len() as u64 != *d {
                        return Err(FblError::LengthMismatch(format!(
                            "leaf length {} != declared {d}",
                            data.len()
                        )));
                    }
                }
                out[written..written + count].copy_from_slice(&data[lo as usize..hi as usize]);
            }
        }
        written += count;
        pos = seg_end;
    }
    if written != length {
        return Err(FblError::LengthMismatch(format!("short read: wanted {length}, got {written}")));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cid_roundtrip() {
        // raw CID for sha256("") etc: construct via FblCids decode of known string
        let cid_str = "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku";
        let bytes = FblCids::decode(cid_str).unwrap();
        assert_eq!(FblCids::encode(&bytes).unwrap(), cid_str);
        assert!(!FblCids::is_fbl_root_candidate_str(cid_str)); // raw codec
    }
}
