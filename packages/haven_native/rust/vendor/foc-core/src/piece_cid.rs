//! FRC-0069 PieceCIDv2 (`CIDv1` + `0x55` raw + `0x1011` fr32-sha256-trunc254-padbintree)
//! parser, streaming Merkle root calculator, and fail-closed verifier.
//! Port of `PieceCidVerifier.kt` / `PieceTreeHasher` from foc-local-first-android.

use sha2::{Digest, Sha256};

#[derive(Debug, thiserror::Error)]
pub enum PieceCidError {
    #[error("malformed piece CID: {0}")]
    Malformed(String),
    #[error("unsupported commitment: {0}")]
    Unsupported(String),
    #[error("integrity mismatch: {0}")]
    IntegrityMismatch(String),
}

const CID_V1: u64 = 1;
const RAW_CODEC: u64 = 0x55;
const PIECE_V2_MULTIHASH: u64 = 0x1011;
const MIN_TREE_HEIGHT: u32 = 2;
const MAX_SUPPORTED_TREE_HEIGHT: u32 = 56;
pub const IN_BYTES_PER_QUAD: u64 = 127;
pub const NODE_BYTES: usize = 32;

#[derive(Debug, Clone)]
pub struct ParsedPieceCidV2 {
    pub cid: String,
    pub raw_size: u64,
    pub padding: u64,
    pub tree_height: u32,
    pub expected_root: [u8; 32],
}

fn zero_tree_hashes() -> Vec<[u8; 32]> {
    let mut table = vec![[0u8; 32]; (MAX_SUPPORTED_TREE_HEIGHT + 2) as usize];
    for h in 1..table.len() {
        let mut hsh = Sha256::new();
        hsh.update(table[h - 1]);
        hsh.update(table[h - 1]);
        let d = hsh.finalize();
        let mut node = [0u8; 32];
        node.copy_from_slice(&d);
        node[31] &= 0x3F;
        table[h] = node;
    }
    table
}

pub fn zero_tree_hash(height: u32) -> [u8; 32] {
    zero_tree_hashes()[height as usize]
}

fn sha256_trunc254(data64: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data64);
    let d = h.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&d);
    out[31] &= 0x3F;
    out
}

pub fn hash_pair(left: &[u8; 32], right: &[u8; 32]) -> [u8; 32] {
    let mut buf = [0u8; 64];
    buf[..32].copy_from_slice(left);
    buf[32..].copy_from_slice(right);
    sha256_trunc254(&buf)
}

// ---------------- CID / varint codecs ----------------

const BASE32_LOWER: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
const BASE58: &[u8; 58] = b"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

pub fn read_minimal_unsigned_varint(data: &[u8], offset: usize) -> Option<(u64, usize)> {
    let mut value: u64 = 0;
    let mut shift = 0u32;
    let mut pos = offset;
    while pos < data.len() && pos - offset < 9 {
        let b = data[pos] as u64;
        pos += 1;
        if b & 0x80 == 0 {
            if pos - offset > 1 && b == 0 {
                return None; // non-minimal
            }
            value |= b << shift;
            return Some((value, pos));
        }
        value |= (b & 0x7F) << shift;
        shift += 7;
    }
    None
}

pub fn encode_unsigned_varint(mut v: u64) -> Vec<u8> {
    let mut out = Vec::new();
    while v >= 0x80 {
        out.push(((v & 0x7F) as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
    out
}

fn decode_base32_strict(input: &str, lowercase: bool) -> Option<Vec<u8>> {
    if input.is_empty() {
        return None;
    }
    let rem = input.len() % 8;
    if rem == 1 || rem == 3 || rem == 6 {
        return None;
    }
    let mut out = vec![0u8; input.len() * 5 / 8];
    let mut buffer: u32 = 0;
    let mut bits_left: i32 = 0;
    let mut out_pos = 0usize;
    for ch in input.chars() {
        let v: u32 = if lowercase && ch.is_ascii_lowercase() {
            (ch as u32) - ('a' as u32)
        } else if !lowercase && ch.is_ascii_uppercase() {
            (ch as u32) - ('A' as u32)
        } else if ('2'..='7').contains(&ch) {
            (ch as u32) - ('2' as u32) + 26
        } else {
            return None;
        };
        buffer = (buffer << 5) | v;
        bits_left += 5;
        if bits_left >= 8 {
            bits_left -= 8;
            out[out_pos] = ((buffer >> bits_left) & 0xFF) as u8;
            out_pos += 1;
        }
    }
    if bits_left > 0 && (buffer & ((1u32 << bits_left) - 1)) != 0 {
        return None;
    }
    Some(out)
}

fn encode_base32_lower(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    let mut sb = String::with_capacity((bytes.len() * 8 + 4) / 5);
    let mut buffer: u32 = 0;
    let mut bits_left: i32 = 0;
    for &b in bytes {
        buffer = (buffer << 8) | b as u32;
        bits_left += 8;
        while bits_left >= 5 {
            bits_left -= 5;
            sb.push(BASE32_LOWER[((buffer >> bits_left) & 0x1F) as usize] as char);
        }
    }
    if bits_left > 0 {
        sb.push(BASE32_LOWER[((buffer << (5 - bits_left)) & 0x1F) as usize] as char);
    }
    sb
}

fn decode_hex_strict(input: &str, lowercase: bool) -> Option<Vec<u8>> {
    if input.is_empty() || input.len() % 2 != 0 {
        return None;
    }
    let mut out = vec![0u8; input.len() / 2];
    for i in 0..out.len() {
        let hi = hex_digit(input.as_bytes()[i * 2] as char, lowercase)?;
        let lo = hex_digit(input.as_bytes()[i * 2 + 1] as char, lowercase)?;
        out[i] = ((hi << 4) | lo) as u8;
    }
    Some(out)
}

fn hex_digit(ch: char, lowercase: bool) -> Option<u32> {
    if ch.is_ascii_digit() {
        Some(ch as u32 - '0' as u32)
    } else if lowercase && ('a'..='f').contains(&ch) {
        Some(ch as u32 - 'a' as u32 + 10)
    } else if !lowercase && ('A'..='F').contains(&ch) {
        Some(ch as u32 - 'A' as u32 + 10)
    } else {
        None
    }
}

fn decode_base58(data: &[u8]) -> Option<Vec<u8>> {
    // Big-int base58 decode (mirrors Kotlin BigInteger path).
    if data.is_empty() {
        return None;
    }
    let mut leading = 0usize;
    while leading < data.len() && data[leading] == b'1' {
        leading += 1;
    }
    // Use Vec<u8> big number base-256
    let mut num: Vec<u8> = vec![0u8; 1];
    for &c in &data[leading..] {
        let digit = BASE58.iter().position(|&x| x == c)? as u32;
        let mut carry = digit;
        for byte in num.iter_mut().rev() {
            let cur = (*byte as u32) * 58 + carry;
            *byte = (cur & 0xFF) as u8;
            carry = cur >> 8;
        }
        while carry > 0 {
            num.insert(0, (carry & 0xFF) as u8);
            carry >>= 8;
        }
    }
    // strip leading zero
    while num.len() > 1 && num[0] == 0 {
        num.remove(0);
    }
    if num == vec![0u8] && leading == 0 && data.iter().all(|&c| c == b'1') {
        // handled below
    }
    let num_bytes: Vec<u8> = if num.iter().all(|&b| b == 0) {
        Vec::new()
    } else {
        num
    };
    let mut out = vec![0u8; leading];
    out.extend_from_slice(&num_bytes);
    Some(out)
}

fn decode_base58_str(input: &str) -> Option<Vec<u8>> {
    decode_base58(input.as_bytes())
}

fn decode_multibase_cid_bytes(cid: &str) -> Result<Vec<u8>, PieceCidError> {
    if cid.len() < 2 {
        return Err(PieceCidError::Malformed(format!("CID too short: '{cid}'")));
    }
    let prefix = cid.as_bytes()[0] as char;
    let body = &cid[1..];
    let bytes = match prefix {
        'b' => decode_base32_strict(body, true),
        'B' => decode_base32_strict(body, false),
        'f' => decode_hex_strict(body, true),
        'F' => decode_hex_strict(body, false),
        'z' => decode_base58_str(body),
        _ => {
            return Err(PieceCidError::Malformed(format!(
                "Unsupported or invalid multibase prefix '{prefix}' in '{cid}'"
            )))
        }
    };
    bytes.ok_or_else(|| PieceCidError::Malformed(format!("Invalid multibase in '{cid}'")))
}

pub fn parse_piece_cid_v2(piece_cid: &str) -> Result<ParsedPieceCidV2, PieceCidError> {
    if piece_cid.trim().is_empty() {
        return Err(PieceCidError::Malformed("PieceCID must not be blank".into()));
    }
    if piece_cid.len() == 46 && piece_cid.starts_with("Qm") {
        if let Some(v0) = decode_base58_str(piece_cid) {
            if v0.len() == 34 && v0[0] == 0x12 && v0[1] == 0x20 {
                return Err(PieceCidError::Unsupported(format!(
                    "CIDv0 (dag-pb sha2-256) is not a supported piece commitment: {piece_cid}"
                )));
            }
        }
        return Err(PieceCidError::Malformed(format!(
            "Malformed CIDv0 string: {piece_cid}"
        )));
    }

    let bytes = decode_multibase_cid_bytes(piece_cid)?;
    let (version, p1) = read_minimal_unsigned_varint(&bytes, 0)
        .ok_or_else(|| PieceCidError::Malformed(format!("Invalid CID version varint in '{piece_cid}'")))?;
    if version != CID_V1 {
        return Err(PieceCidError::Malformed(format!(
            "Expected CIDv1 (version 1), got version {version} in '{piece_cid}'"
        )));
    }
    let (codec, p2) = read_minimal_unsigned_varint(&bytes, p1)
        .ok_or_else(|| PieceCidError::Malformed(format!("Invalid CID codec varint in '{piece_cid}'")))?;
    let (mh_code, p3) = read_minimal_unsigned_varint(&bytes, p2)
        .ok_or_else(|| PieceCidError::Malformed(format!("Invalid multihash code varint in '{piece_cid}'")))?;
    let (mh_len, p4) = read_minimal_unsigned_varint(&bytes, p3)
        .ok_or_else(|| PieceCidError::Malformed(format!("Invalid multihash length varint in '{piece_cid}'")))?;

    if mh_len == 0 || mh_len > (bytes.len() - p4) as u64 || p4 + mh_len as usize != bytes.len() {
        return Err(PieceCidError::Malformed(format!(
            "CID multihash length mismatch in '{piece_cid}' (declared {mh_len}, remaining {})",
            bytes.len() - p4
        )));
    }
    if codec != RAW_CODEC || mh_code != PIECE_V2_MULTIHASH {
        return Err(PieceCidError::Unsupported(format!(
            "Unsupported CID commitment (codec=0x{codec:x}, multihash=0x{mh_code:x}) in '{piece_cid}'; expected PieceCIDv2 (0x55 + 0x1011)"
        )));
    }
    if mh_len < 34 {
        return Err(PieceCidError::Malformed(format!(
            "PieceCIDv2 digest too short ({mh_len} bytes < 34) in '{piece_cid}'"
        )));
    }
    let (padding, p5) = read_minimal_unsigned_varint(&bytes, p4)
        .ok_or_else(|| PieceCidError::Malformed(format!("Invalid PieceCIDv2 padding varint in '{piece_cid}'")))?;
    if bytes.len() - p5 != 33 {
        return Err(PieceCidError::Malformed(format!(
            "Invalid PieceCIDv2 digest layout in '{piece_cid}': expected 33 bytes after padding varint, got {}",
            bytes.len() - p5
        )));
    }
    let height = bytes[p5] as u32;
    if height < MIN_TREE_HEIGHT {
        return Err(PieceCidError::Malformed(format!(
            "PieceCIDv2 tree height ({height}) must be >= {MIN_TREE_HEIGHT} in '{piece_cid}'"
        )));
    }
    if height > MAX_SUPPORTED_TREE_HEIGHT {
        return Err(PieceCidError::Unsupported(format!(
            "PieceCIDv2 tree height ({height}) exceeds max supported height ({MAX_SUPPORTED_TREE_HEIGHT})"
        )));
    }
    let max_padding = if height == MIN_TREE_HEIGHT {
        IN_BYTES_PER_QUAD
    } else {
        (1u64 << (height - 3)) * IN_BYTES_PER_QUAD - 1
    };
    if padding > max_padding {
        return Err(PieceCidError::Malformed(format!(
            "PieceCIDv2 tree height ({height}) is non-minimal for padding ({padding}) in '{piece_cid}'"
        )));
    }
    let unpadded_capacity = (1u64 << (height - 2)) * IN_BYTES_PER_QUAD;
    let raw_size = unpadded_capacity - padding;
    let mut expected_root = [0u8; 32];
    expected_root.copy_from_slice(&bytes[p5 + 1..p5 + 33]);
    Ok(ParsedPieceCidV2 {
        cid: piece_cid.to_string(),
        raw_size,
        padding,
        tree_height: height,
        expected_root,
    })
}

pub fn parse_piece_cid_v2_or_null(piece_cid: &str) -> Option<ParsedPieceCidV2> {
    parse_piece_cid_v2(piece_cid).ok()
}

pub fn piece_cid_v2_raw_size(piece_cid: &str) -> Option<u64> {
    parse_piece_cid_v2_or_null(piece_cid).map(|p| p.raw_size)
}

pub fn encode_piece_cid_v2(padding: u64, height: u32, root: &[u8; 32]) -> String {
    let pad_varint = encode_unsigned_varint(padding);
    let digest_len = pad_varint.len() + 1 + 32;
    let mh_code_varint = encode_unsigned_varint(PIECE_V2_MULTIHASH);
    let mh_len_varint = encode_unsigned_varint(digest_len as u64);
    let mut cid_bytes = Vec::with_capacity(2 + mh_code_varint.len() + mh_len_varint.len() + digest_len);
    cid_bytes.push(CID_V1 as u8);
    cid_bytes.push(RAW_CODEC as u8);
    cid_bytes.extend_from_slice(&mh_code_varint);
    cid_bytes.extend_from_slice(&mh_len_varint);
    cid_bytes.extend_from_slice(&pad_varint);
    cid_bytes.push(height as u8);
    cid_bytes.extend_from_slice(root);
    format!("b{}", encode_base32_lower(&cid_bytes))
}

pub fn compute_aligned_subtree_root(
    raw_block: &[u8],
    offset: usize,
    length: usize,
    subtree_height: u32,
) -> [u8; 32] {
    assert!((MIN_TREE_HEIGHT..=MAX_SUPPORTED_TREE_HEIGHT).contains(&subtree_height));
    let capacity = (1u64 << (subtree_height - 2)) * IN_BYTES_PER_QUAD;
    assert!((length as u64) <= capacity);
    let mut hasher = PieceTreeHasher::new();
    hasher.update(&raw_block[offset..offset + length]);
    hasher.finish_root(subtree_height)
}

// ---------------- PieceTreeHasher ----------------

pub struct PieceTreeHasher {
    quad_buf: [u8; 127],
    quad_fill: usize,
    padded_quad: [u8; 128],
    scratch_node: [u8; 32],
    stack: Vec<[u8; 32]>,
    leaf_count: u64,
    pub total_bytes: u64,
    zero_hashes: Vec<[u8; 32]>,
}

impl Default for PieceTreeHasher {
    fn default() -> Self {
        Self::new()
    }
}

impl PieceTreeHasher {
    pub fn new() -> Self {
        Self {
            quad_buf: [0u8; 127],
            quad_fill: 0,
            padded_quad: [0u8; 128],
            scratch_node: [0u8; 32],
            stack: vec![[0u8; 32]; 58],
            leaf_count: 0,
            total_bytes: 0,
            zero_hashes: zero_tree_hashes(),
        }
    }

    pub fn update(&mut self, buf: &[u8]) {
        let mut pos = 0usize;
        let mut rem = buf.len();
        self.total_bytes += buf.len() as u64;
        if self.quad_fill > 0 && rem > 0 {
            let take = std::cmp::min(127 - self.quad_fill, rem);
            self.quad_buf[self.quad_fill..self.quad_fill + take].copy_from_slice(&buf[pos..pos + take]);
            self.quad_fill += take;
            pos += take;
            rem -= take;
            if self.quad_fill == 127 {
                let q = self.quad_buf;
                self.process_full_quad(&q, 0);
                self.quad_fill = 0;
            }
        }
        while rem >= 127 {
            let chunk: [u8; 127] = buf[pos..pos + 127].try_into().unwrap();
            self.process_full_quad(&chunk, 0);
            pos += 127;
            rem -= 127;
        }
        if rem > 0 {
            self.quad_buf[..rem].copy_from_slice(&buf[pos..pos + rem]);
            self.quad_fill = rem;
        }
    }

    pub fn finish_root(mut self, target_height: u32) -> [u8; 32] {
        assert!(target_height >= 2);
        if self.quad_fill > 0 {
            for i in self.quad_fill..127 {
                self.quad_buf[i] = 0;
            }
            let q = self.quad_buf;
            self.process_full_quad(&q, 0);
            self.quad_fill = 0;
        }
        if self.leaf_count == 0 {
            return self.zero_hashes[target_height as usize];
        }
        let max_leaves: u64 = 1u64 << target_height;
        assert!(self.leaf_count <= max_leaves);
        if self.leaf_count == max_leaves {
            return self.stack[target_height as usize];
        }
        let lowest = self.leaf_count.trailing_zeros();
        let mut cur = self.stack[lowest as usize];
        let mask = self.leaf_count ^ (1u64 << lowest);
        cur = hash_pair(&cur, &self.zero_hashes[lowest as usize]);
        for h in (lowest + 1)..target_height {
            if mask & (1u64 << h) != 0 {
                cur = hash_pair(&self.stack[h as usize], &cur);
            } else {
                cur = hash_pair(&cur, &self.zero_hashes[h as usize]);
            }
        }
        cur
    }

    /// Non-consuming root computation (clones hasher state shallowly via re-hash is avoided;
    /// this consumes a clone of the stack). Used where Kotlin's finishRoot is called mid-stream.
    pub fn finish_cid_v2(self) -> String {
        let total = self.total_bytes;
        let mut h: u32 = 2;
        while (1u64 << (h - 2)) * 127 < total {
            h += 1;
        }
        let capacity = (1u64 << (h - 2)) * 127;
        let padding = capacity - total;
        // finish_root consumes; capture height first
        let root = self.finish_root(h);
        encode_piece_cid_v2(padding, h, &root)
    }

    fn process_full_quad(&mut self, src: &[u8; 127], _off: usize) {
        expand_fr32_quad(src, &mut self.padded_quad);
        let pq = self.padded_quad;
        hash_leaves_to_height2(&pq, &mut self.scratch_node, &mut self.stack);
        let node = self.scratch_node;
        self.push_height2_node(node);
    }

    fn push_height2_node(&mut self, mut node: [u8; 32]) {
        let mut lvl: u32 = 2;
        while self.leaf_count & (1u64 << lvl) != 0 {
            node = hash_pair(&self.stack[lvl as usize], &node);
            lvl += 1;
        }
        self.stack[lvl as usize] = node;
        self.leaf_count += 4;
    }
}

fn expand_fr32_quad(src: &[u8; 127], dst: &mut [u8; 128]) {
    dst[..31].copy_from_slice(&src[..31]);
    dst[31] = src[31] & 0x3F;
    for j in 0..31 {
        let prev = src[31 + j] as u32;
        let next = src[32 + j] as u32;
        dst[32 + j] = ((prev >> 6) | (next << 2)) as u8;
    }
    dst[63] = (((src[62] as u32) >> 6) | ((src[63] as u32 & 0x0F) << 2)) as u8;
    for j in 0..31 {
        let prev = src[63 + j] as u32;
        let next = src[64 + j] as u32;
        dst[64 + j] = ((prev >> 4) | (next << 4)) as u8;
    }
    dst[95] = (((src[94] as u32) >> 4) | ((src[95] as u32 & 0x03) << 4)) as u8;
    for j in 0..31 {
        let prev = src[95 + j] as u32;
        let next = src[96 + j] as u32;
        dst[96 + j] = ((prev >> 2) | (next << 6)) as u8;
    }
    dst[127] = (src[126] >> 2) & 0xFF;
}

fn hash_leaves_to_height2(q128: &[u8; 128], out: &mut [u8; 32], stack: &mut [[u8; 32]]) {
    let left_hash = sha256_trunc254(&q128[..64]);
    let right_hash = sha256_trunc254(&q128[64..]);
    stack[0] = left_hash;
    stack[1] = right_hash;
    *out = hash_pair(&left_hash, &right_hash);
}

pub fn compute_piece_cid_v2(data: &[u8]) -> String {
    let mut hasher = PieceTreeHasher::new();
    hasher.update(data);
    hasher.finish_cid_v2()
}

pub fn verify_bytes(piece_cid: &str, data: &[u8]) -> Result<(), PieceCidError> {
    let parsed = parse_piece_cid_v2(piece_cid)?;
    if data.len() as u64 != parsed.raw_size {
        return Err(PieceCidError::IntegrityMismatch(format!(
            "Piece size mismatch for {}: got {} bytes, expected {}",
            parsed.cid,
            data.len(),
            parsed.raw_size
        )));
    }
    let mut hasher = PieceTreeHasher::new();
    hasher.update(data);
    let height = parsed.tree_height;
    let actual = hasher.finish_root(height);
    if actual != parsed.expected_root {
        return Err(PieceCidError::IntegrityMismatch(format!(
            "PieceCIDv2 Merkle root mismatch for {}",
            parsed.cid
        )));
    }
    Ok(())
}

pub fn verify_hasher_result(parsed: &ParsedPieceCidV2, hasher: PieceTreeHasher) -> Result<(), PieceCidError> {
    if hasher.total_bytes != parsed.raw_size {
        return Err(PieceCidError::IntegrityMismatch(format!(
            "Piece byte count mismatch for {}: got {}, expected {}",
            parsed.cid, hasher.total_bytes, parsed.raw_size
        )));
    }
    let height = parsed.tree_height;
    let actual = hasher.finish_root(height);
    if actual != parsed.expected_root {
        return Err(PieceCidError::IntegrityMismatch(format!(
            "PieceCIDv2 Merkle root mismatch for {}",
            parsed.cid
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frc0069_zero_byte() {
        let expected = "bafkzcibcp4bdomn3tgwgrh3g532zopskstnbrd2n3sxfqbze7rxt7vqn7veigmy";
        assert_eq!(compute_piece_cid_v2(&[]), expected);
        let p = parse_piece_cid_v2(expected).unwrap();
        assert_eq!(p.raw_size, 0);
        assert_eq!(p.padding, 127);
        assert_eq!(p.tree_height, 2);
        verify_bytes(expected, &[]).unwrap();
    }

    #[test]
    fn frc0069_small_payloads() {
        let cases: Vec<(usize, u64, &str)> = vec![
            (1, 126, "bafkzcibcpyba3vw24qoc65kvaeuvst5witskqqwpv6zrniwvsmq6hch6qsq6yly"),
            (64, 63, "bafkzcibch4beda6pru25m2g5kbvsnsj3za7le45vcauwicz2wsmjs43q3dajkpy"),
            (65, 62, "bafkzcibchybkmpf2ifpzvzxjq4hxunlb6hsgyy4tladusdjlvykymhwpdifkkny"),
        ];
        for (len, pad, cid) in cases {
            let payload = vec![1u8; len];
            assert_eq!(compute_piece_cid_v2(&payload), cid, "len={len}");
            let p = parse_piece_cid_v2(cid).unwrap();
            assert_eq!(p.raw_size, len as u64);
            assert_eq!(p.padding, pad);
            assert_eq!(p.tree_height, 2);
            verify_bytes(cid, &payload).unwrap();
        }
    }

    #[test]
    fn frc0069_boundaries() {
        let cid127 = "bafkzcibcaabdomn3tgwgrh3g532zopskstnbrd2n3sxfqbze7rxt7vqn7veigmy";
        assert_eq!(compute_piece_cid_v2(&vec![0u8; 127]), cid127);
        let cid128 = "bafkzcibcpybwiktap34inmaex4wbs6cghlq5i2j2yd2bb2zndn5ep7ralzphkdy";
        assert_eq!(compute_piece_cid_v2(&vec![0u8; 128]), cid128);
        let p = parse_piece_cid_v2(cid128).unwrap();
        assert_eq!(p.raw_size, 128);
        assert_eq!(p.padding, 126);
        assert_eq!(p.tree_height, 3);
    }

    #[test]
    fn frc0069_multi_quad() {
        let mut base508 = vec![0u8; 127 * 4];
        for i in 0..base508.len() {
            base508[i] = (i / 127) as u8;
        }
        let cid508 = "bafkzcibcaaces3nobte6ezpp4wqan2age2s5yxcatzotcvobhgcmv5wi2xh5mbi";
        assert_eq!(compute_piece_cid_v2(&base508), cid508);
        verify_bytes(cid508, &base508).unwrap();
        verify_bytes("f01559120220004496dae0cc9e265efe5a006e80626a5dc5c409e5d3155c13984caf6c8d5cfd605", &base508).unwrap();

        let mut data1016 = base508.clone();
        data1016.extend_from_slice(&vec![0u8; 127 * 4]);
        assert_eq!(
            compute_piece_cid_v2(&data1016),
            "bafkzcibcaac542av3szurbbscwuu3zjssvfwbpsvbjf6y3tukvlgl2nf5rha6pa"
        );

        let mut data512 = base508.clone();
        data512.extend_from_slice(&[0u8; 4]);
        let cid512 = "bafkzcibd7abqlxticxolgseegik2stpfgkkuwyf6kufex3doorkvmzpjuxwe4dz4";
        assert_eq!(compute_piece_cid_v2(&data512), cid512);
        let p = parse_piece_cid_v2(cid512).unwrap();
        assert_eq!(p.raw_size, 512);
        assert_eq!(p.padding, 504);
        assert_eq!(p.tree_height, 5);

        let mut data513 = base508.clone();
        data513.extend_from_slice(&[0u8; 5]);
        assert_eq!(
            compute_piece_cid_v2(&data513),
            "bafkzcibd64bqlxticxolgseegik2stpfgkkuwyf6kufex3doorkvmzpjuxwe4dz4"
        );
    }

    #[test]
    fn zero_subtrees() {
        let p32 = parse_piece_cid_v2("bafkzcibcaapao7s73y24kcutaosvacpdjgfe5pw76ooefnyqw4ynr3d2y6x2mpq").unwrap();
        assert_eq!(p32.tree_height, 30);
        assert_eq!(p32.expected_root, zero_tree_hash(30));
        let p64 = parse_piece_cid_v2("bafkzcibcaap6mqafu276g53zko4k23xzh4h4uecjwicbmvhsuqi7o4bhthhm4aq").unwrap();
        assert_eq!(p64.tree_height, 31);
        assert_eq!(p64.expected_root, zero_tree_hash(31));
    }

    #[test]
    fn rejects_invalid_and_unsupported() {
        assert!(matches!(
            parse_piece_cid_v2("bafkzcibd7qbqlxticxolgseegik2stpfgkkuwyf6kufex3doorkvmzpjuxwe4dz4"),
            Err(PieceCidError::Malformed(_))
        ));
        assert!(matches!(
            parse_piece_cid_v2("baga6ea4seaqes3nobte6ezpp4wqan2age2s5yxcatzotcvobhgcmv5wi2xh5mbi"),
            Err(PieceCidError::Unsupported(_))
        ));
        assert!(matches!(
            parse_piece_cid_v2("bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"),
            Err(PieceCidError::Unsupported(_))
        ));
        assert!(matches!(
            parse_piece_cid_v2("QmYwAPJzv5CZsnA625s3Xf2nemtYgPpHdWEz79ojWnPbdG"),
            Err(PieceCidError::Unsupported(_))
        ));
        for bad in ["", "   ", "bafk-test-1", "not-a-cid-at-all", "f01559120"] {
            assert!(parse_piece_cid_v2(bad).is_err(), "bad={bad}");
        }
    }

    #[test]
    fn streaming_and_subtrees() {
        let size = 127 * 16 + 73;
        let data: Vec<u8> = (0..size).map(|i| ((i * 31 + 17) & 0xFF) as u8).collect();
        let cid = compute_piece_cid_v2(&data);
        let parsed = parse_piece_cid_v2(&cid).unwrap();
        for step in [1usize, 7, 127, 128, 509, 4096] {
            let mut hasher = PieceTreeHasher::new();
            let mut pos = 0;
            while pos < data.len() {
                let n = step.min(data.len() - pos);
                hasher.update(&data[pos..pos + n]);
                pos += n;
            }
            assert_eq!(hasher.total_bytes, data.len() as u64);
            assert_eq!(hasher.finish_root(parsed.tree_height), parsed.expected_root, "step={step}");
        }
        // subtree equivalence
        let two: Vec<u8> = (0..2032).map(|i| ((i * 13 + 5) & 0xFF) as u8).collect();
        let p = parse_piece_cid_v2(&compute_piece_cid_v2(&two)).unwrap();
        assert_eq!(p.tree_height, 6);
        let l = compute_aligned_subtree_root(&two, 0, 1016, 5);
        let r = compute_aligned_subtree_root(&two, 1016, 1016, 5);
        assert_eq!(hash_pair(&l, &r), p.expected_root);
    }

    #[test]
    fn corruption_detected() {
        let data: Vec<u8> = (0..1500).map(|i| (i & 0xFF) as u8).collect();
        let cid = compute_piece_cid_v2(&data);
        for flip in [0usize, 31, 126, 127, 750, 1499] {
            let mut c = data.clone();
            c[flip] ^= 0x01;
            assert!(verify_bytes(&cid, &c).is_err(), "flip={flip}");
        }
        assert!(verify_bytes(&cid, &data[..data.len() - 1]).is_err());
    }
}
