//! CARv1 parsing, raw payload unwrapping, and streaming UnixFS `dag-pb` extent indexing.
//!
//! Combines `CarV1.kt` (`foc-local-first-android`) and `car_source.dart` (`webos-openfilebot`).
//! All file/stream offsets and lengths use `u64` for 32-bit ARMv7 (`armv7-unknown-linux-gnueabi`).

#![forbid(unsafe_code)]

use crate::cbor::{self, Value};
use crate::dag_pb::{dag_links, unix_fs_data, DagLink};
use crate::fbl::FblCids;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};

pub const CODEC_RAW: u64 = 0x55;
pub const CODEC_DAG_PB: u64 = 0x70;
pub const CODEC_DAG_CBOR: u64 = 0x71;
const HASH_SHA2_256: u64 = 0x12;
const MAX_UNIXFS_DEPTH: usize = 8;

#[derive(Debug, Clone)]
pub struct CarFile {
    pub roots: Vec<Vec<u8>>,
    /// hex-key -> block bytes
    pub blocks: HashMap<String, Vec<u8>>,
}

impl CarFile {
    pub fn root(&self) -> &[u8] {
        &self.roots[0]
    }
    pub fn block(&self, cid: &[u8]) -> Option<&Vec<u8>> {
        self.blocks.get(&cbor::to_hex_key(cid))
    }
}

/// Binary CIDv0 or CIDv1 parsed from a CAR header or block prefix.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedCid {
    pub codec: u64,
    pub multihash: Vec<u8>,
    pub byte_len: usize,
}

impl ParsedCid {
    pub fn multihash_hex(&self) -> String {
        cbor::to_hex_key(&self.multihash)
    }

    pub fn sha256_digest(&self) -> Option<&[u8]> {
        if self.multihash.len() == 34 && self.multihash[0] == HASH_SHA2_256 as u8 && self.multihash[1] == 32 {
            Some(&self.multihash[2..34])
        } else {
            None
        }
    }
}

/// Logical-to-physical byte extent inside a CARv1 archive.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CarExtent {
    /// Logical byte offset in the unwrapped file.
    pub logical: u64,
    /// Physical byte offset inside the CAR piece/source.
    pub at: u64,
    /// Byte length of this contiguous raw/inline slice.
    pub length: u64,
}

/// Parsed CARv1 prefix header (no block scan required).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CarHeaderInfo {
    pub roots: Vec<Vec<u8>>,
    pub first_root_codec: Option<u64>,
    pub first_frame_offset: u64,
}

/// Parsed CARv1 block frame prefix at a known byte offset.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CarFrameHeader {
    pub cid: ParsedCid,
    pub payload_offset: u64,
    pub end_offset: u64,
}

/// Verified `dag-pb` node located inside a CARv1 archive.
#[derive(Debug, Clone)]
pub struct ScannedDagNode {
    pub bytes: Vec<u8>,
    pub start: u64,
    pub end: u64,
    pub payload: u64,
}

fn car_err(msg: impl Into<String>) -> String {
    msg.into()
}

pub fn varint_length(mut value: u64) -> u64 {
    let mut len = 1u64;
    value >>= 7;
    while value > 0 {
        len += 1;
        value >>= 7;
    }
    len
}

pub fn read_uvarint_u64(data: &[u8], start: usize) -> Option<(u64, usize)> {
    let mut value: u64 = 0;
    for i in 0..9usize {
        let at = start.checked_add(i)?;
        if at >= data.len() {
            return None;
        }
        let b = data[at];
        value |= ((b & 0x7F) as u64) << (7 * i);
        if b & 0x80 == 0 {
            return Some((value, at + 1));
        }
    }
    None
}

/// Reads a CIDv0 (`0x12 0x20 <32B>`, implicit `dag-pb`) or CIDv1 at `offset`.
pub fn try_read_cid(data: &[u8], offset: usize) -> Option<ParsedCid> {
    if offset.checked_add(34).map(|end| end <= data.len()).unwrap_or(false)
        && data[offset] == HASH_SHA2_256 as u8
        && data[offset + 1] == 32
    {
        return Some(ParsedCid {
            codec: CODEC_DAG_PB,
            multihash: data[offset..offset + 34].to_vec(),
            byte_len: 34,
        });
    }
    let (version, p1) = read_uvarint_u64(data, offset)?;
    if version != 1 {
        return None;
    }
    let (codec, p2) = read_uvarint_u64(data, p1)?;
    let (_hash_code, p3) = read_uvarint_u64(data, p2)?;
    let (digest_len, p4) = read_uvarint_u64(data, p3)?;
    if digest_len > 128 {
        return None;
    }
    let end = p4.checked_add(digest_len as usize)?;
    if end > data.len() {
        return None;
    }
    Some(ParsedCid {
        codec,
        multihash: data[p2..end].to_vec(),
        byte_len: end - offset,
    })
}

/// Parses a CARv1 header from a prefix buffer (`<= 4096` bytes typically).
/// Returns `None` cleanly if `head` is not a CARv1 archive.
pub fn read_car_header(head: &[u8]) -> Option<CarHeaderInfo> {
    let (len, after_len) = read_uvarint_u64(head, 0)?;
    if len < 10 || len > (head.len().saturating_sub(after_len)) as u64 {
        return None;
    }
    let end = after_len + len as usize;
    let (roots, _) = parse_header(&head[..end]).ok()?;
    let first_root_codec = roots.first().and_then(|r| try_read_cid(r, 0).map(|c| c.codec));
    Some(CarHeaderInfo {
        roots,
        first_root_codec,
        first_frame_offset: end as u64,
    })
}

/// Parses a CARv1 block frame header from `head` read at byte offset `at` of a `total`-byte CAR.
pub fn read_frame_header_at(head: &[u8], at: u64, total: u64) -> Option<CarFrameHeader> {
    if at >= total {
        return None;
    }
    let (section_len, after_len) = read_uvarint_u64(head, 0)?;
    let cid = try_read_cid(head, after_len)?;
    if section_len < cid.byte_len as u64 {
        return None;
    }
    let end = at.checked_add(after_len as u64)?.checked_add(section_len)?;
    if end > total {
        return None;
    }
    let payload_offset = at + after_len as u64 + cid.byte_len as u64;
    Some(CarFrameHeader {
        cid,
        payload_offset,
        end_offset: end,
    })
}

/// Scans a tail buffer (read from `tail_start`) for SHA-256-verified CIDv1 `dag-pb` blocks.
/// Mirrors `CarSource._nodesIn` in `webos-openfilebot`.
pub fn scan_dag_pb_nodes(tail: &[u8], tail_start: u64) -> HashMap<String, ScannedDagNode> {
    let mut out = HashMap::new();
    if tail.len() < 37 {
        return out;
    }
    for at in 1..=tail.len() - 36 {
        if tail[at] != 1
            || tail[at + 1] != CODEC_DAG_PB as u8
            || tail[at + 2] != HASH_SHA2_256 as u8
            || tail[at + 3] != 32
        {
            continue;
        }
        let max_back = 5.min(at);
        for back in 1..=max_back {
            let Some((section_len, var_end)) = read_uvarint_u64(tail, at - back) else {
                continue;
            };
            if var_end != at || section_len <= 36 {
                continue;
            }
            let Some(end) = at.checked_add(section_len as usize) else {
                continue;
            };
            if end > tail.len() {
                continue;
            }
            let payload = &tail[at + 36..end];
            let expected_digest = &tail[at + 4..at + 36];
            let actual = Sha256::digest(payload);
            if actual.as_slice() != expected_digest {
                continue;
            }
            let mh_hex = cbor::to_hex_key(&tail[at + 2..at + 36]);
            out.insert(
                mh_hex,
                ScannedDagNode {
                    bytes: payload.to_vec(),
                    start: tail_start + (at - back) as u64,
                    end: tail_start + end as u64,
                    payload: tail_start + (at + 36) as u64,
                },
            );
            break;
        }
    }
    out
}

/// Expands a candidate UnixFS root `dag-pb` node against `nodes` scanned from the CAR tail.
/// Returns `(Some(leaves), incomplete)`. If `incomplete == true`, a larger tail window is needed.
pub fn expand_tail_leaves(
    root_bytes: &[u8],
    nodes: &HashMap<String, ScannedDagNode>,
) -> (Option<Vec<DagLink>>, bool) {
    let mut incomplete = false;
    let res = expand_tail_leaves_rec(root_bytes, nodes, 0, &mut incomplete);
    (res, incomplete)
}

fn expand_tail_leaves_rec(
    node: &[u8],
    nodes: &HashMap<String, ScannedDagNode>,
    depth: usize,
    incomplete: &mut bool,
) -> Option<Vec<DagLink>> {
    if depth > MAX_UNIXFS_DEPTH {
        return None;
    }
    let links = dag_links(node)?;
    if links.is_empty() {
        return None;
    }
    let mut out = Vec::with_capacity(links.len());
    for link in links {
        let size = link.size?;
        if size == 0 {
            return None;
        }
        if let Some(child) = nodes.get(&link.hash) {
            let below = expand_tail_leaves_rec(&child.bytes, nodes, depth + 1, incomplete)?;
            out.extend(below);
        } else {
            // > 4 MiB exceeds any single UnixFS raw leaf block: must be an unindexed inner node.
            if size > (4 << 20) {
                *incomplete = true;
            }
            out.push(link);
        }
    }
    Some(out)
}

/// Computes arithmetic extents for `leaves` starting at `leaves_start` with fixed `cid_len`.
/// Caller still verifies the first and last leaf frame headers against `leaves[0]` and `leaves.last()`.
pub fn compute_arithmetic_extents(
    leaves_start: u64,
    total: u64,
    cid_len: u64,
    leaves: &[DagLink],
    nodes: &HashMap<String, ScannedDagNode>,
) -> Option<(Vec<CarExtent>, u64)> {
    if leaves.is_empty() {
        return None;
    }
    let mut extents = Vec::with_capacity(leaves.len());
    let mut at = leaves_start;
    let mut logical = 0u64;
    for leaf in leaves {
        let size = leaf.size?;
        let frame_body = cid_len.checked_add(size)?;
        let payload = at.checked_add(varint_length(frame_body))?.checked_add(cid_len)?;
        let next_at = payload.checked_add(size)?;
        if next_at > total {
            return None;
        }
        extents.push(CarExtent {
            logical,
            at: payload,
            length: size,
        });
        logical = logical.checked_add(size)?;
        at = next_at;
    }
    if at != total && !nodes.values().any(|n| n.start == at) {
        return None;
    }
    let last = extents.last()?;
    let last_frame_start = last.at - cid_len - varint_length(cid_len + last.length);
    Some((extents, last_frame_start))
}

/// Resolves logical file extents from a full frame-header walk (`raw` leaves + `dag-pb` nodes).
/// Supports arbitrary block order and inline UnixFS leaf data.
pub fn expand_walked_tree(
    raw: &HashMap<String, CarExtent>,
    nodes: &HashMap<String, ScannedDagNode>,
) -> Option<Vec<CarExtent>> {
    let mut linked = HashSet::new();
    for node in nodes.values() {
        if let Some(links) = dag_links(&node.bytes) {
            for link in links {
                linked.insert(link.hash);
            }
        }
    }
    for (key, node) in nodes {
        if linked.contains(key) {
            continue;
        }
        let Some(parts) = expand_walked_node(node, nodes, raw, 0) else {
            continue;
        };
        if parts.is_empty() {
            continue;
        }
        let mut extents = Vec::with_capacity(parts.len());
        let mut logical = 0u64;
        for part in parts {
            extents.push(CarExtent {
                logical,
                at: part.at,
                length: part.length,
            });
            logical = logical.checked_add(part.length)?;
        }
        let declared = unix_fs_data(&node.bytes).and_then(|u| u.file_size);
        if declared.is_none() || declared == Some(logical) {
            return Some(extents);
        }
    }
    None
}

fn expand_walked_node(
    node: &ScannedDagNode,
    nodes: &HashMap<String, ScannedDagNode>,
    raw: &HashMap<String, CarExtent>,
    depth: usize,
) -> Option<Vec<CarExtent>> {
    if depth > MAX_UNIXFS_DEPTH {
        return None;
    }
    let links = dag_links(&node.bytes)?;
    if links.is_empty() {
        let data = unix_fs_data(&node.bytes)?;
        if data.length == 0 {
            return None;
        }
        return Some(vec![CarExtent {
            logical: 0,
            at: node.payload + data.start as u64,
            length: data.length as u64,
        }]);
    }
    let mut out = Vec::with_capacity(links.len());
    for link in links {
        if let Some(child) = nodes.get(&link.hash) {
            if let Some(below) = expand_walked_node(child, nodes, raw, depth + 1) {
                out.extend(below);
                continue;
            }
        }
        if let Some(leaf) = raw.get(&link.hash) {
            out.push(*leaf);
        } else {
            return None;
        }
    }
    Some(out)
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
    let mut blocks = HashMap::new();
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

/// Build a multi-block UnixFS `dag-pb` CARv1 archive (raw leaves first, `dag-pb` root at the end,
/// matching standard `synapse-sdk` / `ipfs-car` layout).
pub fn build_unixfs_car(payload: &[u8], chunk_size: usize, root_first: bool) -> Vec<u8> {
    use crate::dag_pb::build_unixfs_pb_node;
    let chunk_size = chunk_size.max(1);
    if payload.len() <= chunk_size {
        let root = cid_for_bytes(CODEC_RAW, payload);
        return build_car(&[root.clone()], &[(root, payload.to_vec())]);
    }
    let mut leaf_blocks: Vec<(Vec<u8>, Vec<u8>)> = Vec::new();
    let mut block_sizes: Vec<u64> = Vec::new();
    for part in payload.chunks(chunk_size) {
        let cid = cid_for_bytes(CODEC_RAW, part);
        leaf_blocks.push((cid, part.to_vec()));
        block_sizes.push(part.len() as u64);
    }
    let link_refs: Vec<(&[u8], u64)> = leaf_blocks
        .iter()
        .map(|(cid, part)| (cid.as_slice(), part.len() as u64))
        .collect();
    let root_pb = build_unixfs_pb_node(&link_refs, Some(payload.len() as u64), None, &block_sizes);
    let root_cid = cid_for_bytes(CODEC_DAG_PB, &root_pb);
    let mut blocks = Vec::with_capacity(leaf_blocks.len() + 1);
    if root_first {
        blocks.push((root_cid.clone(), root_pb));
        blocks.extend(leaf_blocks);
    } else {
        blocks.extend(leaf_blocks);
        blocks.push((root_cid.clone(), root_pb));
    }
    build_car(&[root_cid], &blocks)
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
        assert!(read_car_header(&raw).is_none());
    }

    #[test]
    fn unixfs_car_tail_scan_and_arithmetic_extents() {
        let payload: Vec<u8> = (0..10_000usize).map(|i| ((i * 19 + 3) % 251) as u8).collect();
        let car = build_unixfs_car(&payload, 2048, false);
        let total = car.len() as u64;
        let hdr = read_car_header(&car[..car.len().min(4096)]).unwrap();
        assert_eq!(hdr.first_root_codec, Some(CODEC_DAG_PB));

        let first = read_frame_header_at(&car[hdr.first_frame_offset as usize..], hdr.first_frame_offset, total).unwrap();
        assert_eq!(first.cid.codec, CODEC_RAW);

        let nodes = scan_dag_pb_nodes(&car, 0);
        assert_eq!(nodes.len(), 1);
        let root_node = nodes.values().find(|n| n.end == total).unwrap();
        let (leaves, incomplete) = expand_tail_leaves(&root_node.bytes, &nodes);
        assert!(!incomplete);
        let leaves = leaves.unwrap();
        assert_eq!(leaves.len(), 5);
        assert_eq!(first.cid.multihash_hex(), leaves[0].hash);

        let (extents, last_frame_start) = compute_arithmetic_extents(
            hdr.first_frame_offset,
            total,
            first.cid.byte_len as u64,
            &leaves,
            &nodes,
        )
        .unwrap();
        let last = read_frame_header_at(&car[last_frame_start as usize..], last_frame_start, total).unwrap();
        assert_eq!(last.cid.multihash_hex(), leaves.last().unwrap().hash);

        let mut reconstructed = Vec::new();
        for ext in extents {
            reconstructed.extend_from_slice(&car[ext.at as usize..(ext.at + ext.length) as usize]);
        }
        assert_eq!(reconstructed, payload);
    }
}
