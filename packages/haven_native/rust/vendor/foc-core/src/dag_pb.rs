//! Minimal UnixFS `dag-pb` protobuf decoder and test-vector builder.
//!
//! Pure synchronous, `no_unsafe`, 32-bit safe (`u64` file/link sizes).
//! Matches `webos-openfilebot/lib/content/dag_pb.dart`.

#![forbid(unsafe_code)]

use crate::car::try_read_cid;
use crate::cbor::to_hex_key;

/// One `PBLink` entry in a `PBNode` (field 2).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DagLink {
    /// Hex-encoded multihash (`0x12 || 0x20 || sha256_digest` for SHA-256 CIDs).
    pub hash: String,
    /// `PBLink.Tsize` (field 3), when present.
    pub size: Option<u64>,
}

/// Inline UnixFS `Data` payload slice and total `filesize` inside a `PBNode` (field 1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UnixFsData {
    /// Byte offset inside the `PBNode` payload where inline file bytes start.
    pub start: usize,
    /// Byte count of inline file bytes inside this node.
    pub length: usize,
    /// Declared UnixFS `filesize` (field 3), when present.
    pub file_size: Option<u64>,
}

fn read_varint(data: &[u8], offset: usize, end: usize) -> Option<(u64, usize)> {
    let mut value: u64 = 0;
    for i in 0..10usize {
        let at = offset.checked_add(i)?;
        if at >= end || at >= data.len() {
            return None;
        }
        let byte = data[at];
        if i == 9 && byte > 1 {
            return None;
        }
        value |= ((byte & 0x7F) as u64) << (7 * i);
        if byte & 0x80 == 0 {
            return Some((value, at + 1));
        }
    }
    None
}

/// Walks protobuf fields in `data[start..end]`.
/// `visit(field_number, slice_start, slice_end, varint_value)` receives `Some(v)` for wire-type 0
/// varints and `None` for wire-type 2 length-delimited byte slices; 32-bit/64-bit fixed fields
/// are skipped; other wire types fail closed (`false`).
fn walk_fields<F>(data: &[u8], start: usize, end: usize, mut visit: F) -> bool
where
    F: FnMut(u64, usize, usize, Option<u64>) -> bool,
{
    if end > data.len() || start > end {
        return false;
    }
    let mut at = start;
    while at < end {
        let Some((tag, after_tag)) = read_varint(data, at, end) else {
            return false;
        };
        at = after_tag;
        let field = tag >> 3;
        if field == 0 {
            return false;
        }
        match tag & 7 {
            0 => {
                let Some((val, after_val)) = read_varint(data, at, end) else {
                    return false;
                };
                if !visit(field, at, after_val, Some(val)) {
                    return false;
                }
                at = after_val;
            }
            1 => {
                let Some(next) = at.checked_add(8) else {
                    return false;
                };
                if next > end {
                    return false;
                }
                at = next;
            }
            5 => {
                let Some(next) = at.checked_add(4) else {
                    return false;
                };
                if next > end {
                    return false;
                }
                at = next;
            }
            2 => {
                let Some((len, after_len)) = read_varint(data, at, end) else {
                    return false;
                };
                if len > (end - after_len) as u64 {
                    return false;
                }
                let stop = after_len + len as usize;
                if !visit(field, after_len, stop, None) {
                    return false;
                }
                at = stop;
            }
            _ => return false,
        }
    }
    at == end
}

/// Ordered `PBLink`s in `node`, or `None` if `node` is not valid `dag-pb`.
pub fn dag_links(node: &[u8]) -> Option<Vec<DagLink>> {
    let mut out = Vec::new();
    let valid = walk_fields(node, 0, node.len(), |field, start, end, value| {
        if field != 2 || value.is_some() {
            return true;
        }
        let mut hash: Option<String> = None;
        let mut size: Option<u64> = None;
        let ok = walk_fields(node, start, end, |inner, from, to, number| {
            if inner == 1 && number.is_none() {
                let raw = &node[from..to];
                // Writers store either a full CIDv0/CIDv1 or a bare multihash.
                let mh = match try_read_cid(raw, 0) {
                    Some(cid) if cid.byte_len == raw.len() => cid.multihash,
                    _ => raw.to_vec(),
                };
                hash = Some(to_hex_key(&mh));
            } else if inner == 3 && number.is_some() {
                size = number;
            }
            true
        });
        if !ok || hash.is_none() {
            return false;
        }
        out.push(DagLink {
            hash: hash.unwrap(),
            size,
        });
        true
    });
    if valid {
        Some(out)
    } else {
        None
    }
}

/// Inline UnixFS `Data` location and declared `filesize` inside a `dag-pb` `PBNode`.
pub fn unix_fs_data(node: &[u8]) -> Option<UnixFsData> {
    let mut msg_range: Option<(usize, usize)> = None;
    let outer = walk_fields(node, 0, node.len(), |field, start, end, value| {
        if field == 1 && value.is_none() {
            msg_range = Some((start, end));
        }
        true
    });
    if !outer {
        return None;
    }
    let Some((msg_start, msg_end)) = msg_range else {
        return Some(UnixFsData {
            start: 0,
            length: 0,
            file_size: None,
        });
    };

    let mut data_start = 0usize;
    let mut data_length = 0usize;
    let mut file_size: Option<u64> = None;
    let inner = walk_fields(node, msg_start, msg_end, |field, start, end, value| {
        if field == 2 && value.is_none() {
            data_start = start;
            data_length = end - start;
        } else if field == 3 && value.is_some() {
            file_size = value;
        }
        true
    });
    if inner {
        Some(UnixFsData {
            start: data_start,
            length: data_length,
            file_size,
        })
    } else {
        None
    }
}

// ---------------- Protobuf encoder for UnixFS CAR test fixtures ----------------

fn push_varint(out: &mut Vec<u8>, mut v: u64) {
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

/// Build a canonical `dag-pb` `PBNode` with optional UnixFS `Data` (type=File=2) and `PBLink`s.
/// In `PBNode` canonical form, `PBLink`s (field 2) precede `Data` (field 1) or vice versa;
/// standard `go-merkledag` serializes field 2 (`Links`) then field 1 (`Data`).
pub fn build_unixfs_pb_node(
    links: &[(&[u8], u64)],
    file_size: Option<u64>,
    inline_data: Option<&[u8]>,
    block_sizes: &[u64],
) -> Vec<u8> {
    let mut out = Vec::new();
    for (cid_bytes, tsize) in links {
        let mut link_buf = Vec::with_capacity(cid_bytes.len() + 16);
        // inner field 1: Hash (bytes)
        push_varint(&mut link_buf, (1 << 3) | 2);
        push_varint(&mut link_buf, cid_bytes.len() as u64);
        link_buf.extend_from_slice(cid_bytes);
        // inner field 2: Name ("")
        push_varint(&mut link_buf, (2 << 3) | 2);
        push_varint(&mut link_buf, 0);
        // inner field 3: Tsize (varint)
        push_varint(&mut link_buf, (3 << 3) | 0);
        push_varint(&mut link_buf, *tsize);

        // outer field 2: Links
        push_varint(&mut out, (2 << 3) | 2);
        push_varint(&mut out, link_buf.len() as u64);
        out.extend_from_slice(&link_buf);
    }

    if file_size.is_some() || inline_data.is_some() || !block_sizes.is_empty() {
        let mut unixfs = Vec::new();
        // field 1: Type = File (2)
        push_varint(&mut unixfs, (1 << 3) | 0);
        push_varint(&mut unixfs, 2);
        if let Some(bytes) = inline_data {
            // field 2: Data
            push_varint(&mut unixfs, (2 << 3) | 2);
            push_varint(&mut unixfs, bytes.len() as u64);
            unixfs.extend_from_slice(bytes);
        }
        if let Some(sz) = file_size {
            // field 3: filesize
            push_varint(&mut unixfs, (3 << 3) | 0);
            push_varint(&mut unixfs, sz);
        }
        for &bs in block_sizes {
            // field 4: blocksizes
            push_varint(&mut unixfs, (4 << 3) | 0);
            push_varint(&mut unixfs, bs);
        }
        // outer field 1: Data
        push_varint(&mut out, (1 << 3) | 2);
        push_varint(&mut out, unixfs.len() as u64);
        out.extend_from_slice(&unixfs);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::car::{cid_for_bytes, CODEC_RAW};

    #[test]
    fn roundtrip_dag_links_and_unixfs() {
        let b1 = b"first block";
        let b2 = b"second block";
        let c1 = cid_for_bytes(CODEC_RAW, b1);
        let c2 = cid_for_bytes(CODEC_RAW, b2);
        let total = (b1.len() + b2.len()) as u64;
        let node = build_unixfs_pb_node(
            &[(&c1, b1.len() as u64), (&c2, b2.len() as u64)],
            Some(total),
            None,
            &[b1.len() as u64, b2.len() as u64],
        );
        let links = dag_links(&node).unwrap();
        assert_eq!(links.len(), 2);
        assert_eq!(links[0].size, Some(b1.len() as u64));
        assert_eq!(links[1].size, Some(b2.len() as u64));
        assert_eq!(links[0].hash, to_hex_key(&c1[2..]));
        assert_eq!(links[1].hash, to_hex_key(&c2[2..]));

        let ufs = unix_fs_data(&node).unwrap();
        assert_eq!(ufs.file_size, Some(total));
        assert_eq!(ufs.length, 0);
    }

    #[test]
    fn inline_unixfs_data_extracts_exact_slice() {
        let payload = b"inline unixfs bytes";
        let node = build_unixfs_pb_node(&[], Some(payload.len() as u64), Some(payload), &[]);
        assert!(dag_links(&node).unwrap().is_empty());
        let ufs = unix_fs_data(&node).unwrap();
        assert_eq!(ufs.file_size, Some(payload.len() as u64));
        assert_eq!(&node[ufs.start..ufs.start + ufs.length], payload);
    }
}
