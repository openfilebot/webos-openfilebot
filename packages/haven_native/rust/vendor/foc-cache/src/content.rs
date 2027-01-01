//! Unified native content pipeline for Haven / FOC files:
//! `StreamingPiece` -> `CarRangeSource` (raw `0x55` & UnixFS `dag-pb` `0x70`)
//! -> `FblRangeSource` (multi-piece `dag-cbor` `0x71` manifest) -> `FeeRangeSource`
//! (FRC-0120 AES-256-GCM) + Two-Zone Paced Sealed Prefetcher.
//!
//! Eliminates all FFI serialization, double-buffering, and double-decryption:
//! - Prefetching operates exclusively on **sealed** `1.04 MiB` piece blocks
//!   inside Rust (Zone 1 Hot RAM lead + Zone 2 Direct-to-Spill flash lead),
//!   never decrypting ahead of the playhead and sleeping at 0% CPU once the
//!   bounded sliding horizon or EOF is banked.
//! - `buffer_status()` is a 100% non-blocking in-memory check (`< 5 µs`),
//!   mapping logical plaintext offsets -> FEE -> FBL -> CAR -> piece blocks.
//! - `close()` fires an immediate cancellation signal that aborts any in-flight
//!   prepare, warmup, HTTP stream, or background prefetch task.

use crate::config::{FocChain, PieceRef};
use crate::fee::FeeEnvelope;
use crate::lan::{LanGateway, PlaybackSource, RawContentRef, RetrievalPolicy};
use crate::media::{
    envelope_of, BoxFut, FeeRangeSource, MediaErrorCode, MediaServer, RangeSource,
};
use crate::remote::FetchError;
use crate::scheduler::TransferPriority;
use crate::stream::StreamingPiece;
use crate::FocCache;
use foc_core::car::{
    compute_arithmetic_extents, expand_tail_leaves, expand_walked_tree, read_car_header,
    read_frame_header_at, read_uvarint_u64, scan_dag_pb_nodes, try_read_cid, CarExtent,
    ScannedDagNode, CODEC_DAG_CBOR, CODEC_DAG_PB, CODEC_RAW,
};
use foc_core::cbor::{self, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, Weak};
use tokio::sync::{Mutex as AsyncMutex, Notify};
use tokio::task::JoinHandle;

/// Zone 1 Hot RAM cushion kept resident in `SharedStreamPool` ahead of `cursor`.
pub const ZONE1_RAM_LEAD_BYTES: u64 = 24 * 1024 * 1024;
const ZONE1_BATCH_CONCURRENCY: usize = 4;

/// Maximum sliding Zone 2 sealed disk-spill lead ahead of `cursor` (~30-60 min of 1080p).
/// Even when `SpillCache` holds 2-4 GiB across the whole session, active idle read-ahead
/// sleeps once 256 MiB ahead of `cursor` is banked, resuming smoothly as `cursor` advances.
pub const MAX_ACTIVE_SPILL_LEAD_BYTES: u64 = 256 * 1024 * 1024;
const ZONE2_PACE_DELAY: std::time::Duration = std::time::Duration::from_millis(35);

const MAX_FBL_MANIFEST_BYTES: u64 = 64 << 20;
const MAX_FBL_LEAVES: usize = 1_000_000;
const MAX_FBL_DEPTH: usize = 10;
const FBL_WARM_LEAD_BYTES: u64 = 8 << 20;
const FBL_OPEN_LEAF_CACHE: usize = 4;
const FBL_INDEX_MARKER: &str = "haven_fbl_piece_index";

#[derive(Debug, Clone)]
pub struct ContentError {
    pub code: MediaErrorCode,
    pub detail: String,
}

impl ContentError {
    pub fn new(code: MediaErrorCode, detail: impl Into<String>) -> Self {
        Self {
            code,
            detail: detail.into(),
        }
    }

    pub fn from_fetch(err: FetchError) -> Self {
        let code = MediaErrorCode::from_fetch_error(&err);
        Self {
            code,
            detail: err.to_string(),
        }
    }

    pub fn into_fetch(self) -> FetchError {
        match self.code {
            MediaErrorCode::Cancelled => FetchError::Cancelled,
            MediaErrorCode::RateLimited => FetchError::RateLimited,
            MediaErrorCode::PieceUnavailable | MediaErrorCode::Network => {
                FetchError::Unavailable(self.detail)
            }
            MediaErrorCode::DecryptFailed => FetchError::Integrity(self.detail),
            _ => FetchError::Http(self.detail),
        }
    }
}

impl std::fmt::Display for ContentError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.detail)
    }
}

impl std::error::Error for ContentError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BufferStatus {
    pub length: u64,
    pub cursor: u64,
    pub buffered_end: u64,
    pub buffered_ahead: u64,
}

// ---------------- Streaming CARv1 + UnixFS DAG-PB RangeSource ----------------

pub enum CarLayer {
    Passthrough(Arc<dyn RangeSource>),
    Indexed(Arc<CarRangeSource>),
}

pub struct CarRangeSource {
    inner: Arc<dyn RangeSource>,
    extents: Vec<CarExtent>,
    length: u64,
}

impl CarRangeSource {
    /// Inspects `inner`: returns `Passthrough` for non-CAR or `dag-cbor` FBL manifests,
    /// or `Indexed` for single-block `raw` and multi-block UnixFS `dag-pb` CARv1 archives.
    pub async fn open_over(inner: Arc<dyn RangeSource>) -> Result<CarLayer, ContentError> {
        let total = inner.length().await.map_err(ContentError::from_fetch)?;
        if total < 16 {
            return Ok(CarLayer::Passthrough(inner));
        }
        let head = inner
            .read_at(0, total.min(4096) as usize)
            .await
            .map_err(ContentError::from_fetch)?;
        let Some(hdr) = read_car_header(&head) else {
            return Ok(CarLayer::Passthrough(inner));
        };
        if hdr.first_root_codec == Some(CODEC_DAG_CBOR) {
            // Direct FBL manifest CAR: pass through for `FblRangeSource`.
            return Ok(CarLayer::Passthrough(inner));
        }
        let extents = Self::index_extents(inner.as_ref(), total, hdr.first_frame_offset)
            .await?
            .ok_or_else(|| {
                ContentError::new(
                    MediaErrorCode::UnsupportedFormat,
                    "The file is stored in a layout this app cannot read",
                )
            })?;
        if extents.is_empty() {
            return Err(ContentError::new(
                MediaErrorCode::UnsupportedFormat,
                "The file is stored in a layout this app cannot read",
            ));
        }
        let last = extents.last().unwrap();
        let length = last.logical + last.length;
        Ok(CarLayer::Indexed(Arc::new(Self {
            inner,
            extents,
            length,
        })))
    }

    pub fn byte_len(&self) -> u64 {
        self.length
    }

    pub fn extents(&self) -> &[CarExtent] {
        &self.extents
    }

    fn extent_index_at(&self, offset: u64) -> usize {
        let mut low = 0usize;
        let mut high = self.extents.len().saturating_sub(1);
        while low < high {
            let mid = (low + high + 1) >> 1;
            if self.extents[mid].logical <= offset {
                low = mid;
            } else {
                high = mid - 1;
            }
        }
        low
    }

    /// Maps a logical byte offset inside the unwrapped file to its physical offset inside the CAR.
    pub fn physical_offset(&self, logical_offset: u64) -> Option<u64> {
        if logical_offset >= self.length || self.extents.is_empty() {
            return None;
        }
        let idx = self.extent_index_at(logical_offset);
        let ext = &self.extents[idx];
        let skip = logical_offset.checked_sub(ext.logical)?;
        if skip >= ext.length {
            return None;
        }
        Some(ext.at + skip)
    }

    async fn frame_at(
        source: &dyn RangeSource,
        total: u64,
        at: u64,
    ) -> Result<Option<foc_core::car::CarFrameHeader>, ContentError> {
        if at >= total {
            return Ok(None);
        }
        let want = (total - at).min(192) as usize;
        let head = source
            .read_at(at, want)
            .await
            .map_err(ContentError::from_fetch)?;
        Ok(read_frame_header_at(&head, at, total))
    }

    async fn index_extents(
        source: &dyn RangeSource,
        total: u64,
        first_frame: u64,
    ) -> Result<Option<Vec<CarExtent>>, ContentError> {
        let Some(first) = Self::frame_at(source, total, first_frame).await? else {
            return Ok(None);
        };
        if first.cid.codec == CODEC_RAW && first.end_offset == total {
            return Ok(Some(vec![CarExtent {
                logical: 0,
                at: first.payload_offset,
                length: first.end_offset - first.payload_offset,
            }]));
        }

        // Tail-window arithmetic fast-path (mirrors `CarSource._index` in `car_source.dart`).
        let available = total.saturating_sub(first_frame);
        let mut window = available.min(1 << 20);
        while window > 0 {
            let tail_start = total - window;
            let tail_bytes = source
                .read_at(tail_start, window as usize)
                .await
                .map_err(ContentError::from_fetch)?;
            let nodes = scan_dag_pb_nodes(&tail_bytes, tail_start);
            let mut any_incomplete = false;

            let mut candidates: Vec<(Vec<u8>, u64)> = Vec::new();
            if first.cid.codec == CODEC_RAW {
                for node in nodes.values() {
                    if node.end == total {
                        candidates.push((node.bytes.clone(), first_frame));
                    }
                }
            }
            if first.cid.codec == CODEC_DAG_PB
                && first.end_offset - first.payload_offset <= (16 << 20)
            {
                let first_payload = source
                    .read_at(
                        first.payload_offset,
                        (first.end_offset - first.payload_offset) as usize,
                    )
                    .await
                    .map_err(ContentError::from_fetch)?;
                candidates.push((first_payload, first.end_offset));
            }

            for (root_bytes, leaves_start) in candidates {
                let (leaves_opt, incomplete) = expand_tail_leaves(&root_bytes, &nodes);
                if incomplete {
                    any_incomplete = true;
                    continue;
                }
                let Some(leaves) = leaves_opt else { continue };
                if leaves.len() < 2 {
                    continue;
                }
                let Some(f0) = Self::frame_at(source, total, leaves_start).await? else {
                    continue;
                };
                if f0.cid.codec != CODEC_RAW || f0.cid.multihash_hex() != leaves[0].hash {
                    continue;
                }
                let Some((extents, last_frame_start)) = compute_arithmetic_extents(
                    leaves_start,
                    total,
                    f0.cid.byte_len as u64,
                    &leaves,
                    &nodes,
                ) else {
                    continue;
                };
                let Some(flast) = Self::frame_at(source, total, last_frame_start).await? else {
                    continue;
                };
                if flast.cid.multihash_hex() == leaves.last().unwrap().hash {
                    return Ok(Some(extents));
                }
            }

            if !any_incomplete || window == available || window >= (32 << 20) {
                break;
            }
            window = available.min(window.saturating_mul(4));
        }

        // Full frame-header walk fallback (`_walk`).
        let mut raw: HashMap<String, CarExtent> = HashMap::new();
        let mut nodes: HashMap<String, ScannedDagNode> = HashMap::new();
        let mut at = first_frame;
        while at < total {
            let Some(frame) = Self::frame_at(source, total, at).await? else {
                return Ok(None);
            };
            let key = frame.cid.multihash_hex();
            let length = frame.end_offset - frame.payload_offset;
            if frame.cid.codec == CODEC_RAW {
                raw.entry(key).or_insert(CarExtent {
                    logical: 0,
                    at: frame.payload_offset,
                    length,
                });
            } else if frame.cid.codec == CODEC_DAG_PB && length <= (16 << 20) {
                if !nodes.contains_key(&key) {
                    let bytes = source
                        .read_at(frame.payload_offset, length as usize)
                        .await
                        .map_err(ContentError::from_fetch)?;
                    nodes.insert(
                        key,
                        ScannedDagNode {
                            bytes,
                            start: at,
                            end: frame.end_offset,
                            payload: frame.payload_offset,
                        },
                    );
                }
            } else {
                return Ok(None);
            }
            at = frame.end_offset;
        }
        Ok(expand_walked_tree(&raw, &nodes))
    }
}

impl RangeSource for CarRangeSource {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        let len = self.length;
        Box::pin(async move { Ok(len) })
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move {
            if offset + len as u64 > self.length {
                return Err(FetchError::Http(format!(
                    "CAR read [{offset}, {}) exceeds length {}",
                    offset + len as u64,
                    self.length
                )));
            }
            if len == 0 {
                return Ok(Vec::new());
            }
            let mut slices: Vec<(usize, u64, usize)> = Vec::new();
            let mut written = 0usize;
            let mut i = self.extent_index_at(offset);
            while written < len && i < self.extents.len() {
                let ext = &self.extents[i];
                let skip = (offset + written as u64).saturating_sub(ext.logical);
                if skip < ext.length {
                    let take = ((len - written) as u64).min(ext.length - skip) as usize;
                    slices.push((written, ext.at + skip, take));
                    written += take;
                }
                i += 1;
            }
            if written != len {
                return Err(FetchError::Http("short CAR extent read".into()));
            }
            if slices.len() == 1 {
                let (_, phys, take) = slices[0];
                return self.inner.read_at(phys, take).await;
            }
            let futs = slices
                .iter()
                .map(|&(_, phys, take)| self.inner.read_at(phys, take));
            let parts = futures_util::future::try_join_all(futs).await?;
            let mut out = vec![0u8; len];
            for ((to, _, take), part) in slices.into_iter().zip(parts) {
                out[to..to + take].copy_from_slice(&part);
            }
            Ok(out)
        })
    }
}

// ---------------- Streaming Multi-Piece FBL RangeSource ----------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FblManifestLeaf {
    pub piece_cid: String,
    pub length: u64,
}

fn looks_like_cid(text: &str) -> bool {
    (32..=128).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_alphanumeric())
}

/// Parses and SHA-256-verifies every block of an FBL manifest CARv1 archive.
/// Mirrors `FblSource.parseManifest` in `webos-openfilebot/lib/content/fbl_source.dart`.
pub fn parse_verified_fbl_manifest(data: &[u8]) -> Result<Vec<FblManifestLeaf>, ContentError> {
    let invalid = || {
        ContentError::new(
            MediaErrorCode::UnsupportedFormat,
            "The large-file manifest is not valid",
        )
    };
    let hdr = read_car_header(data).ok_or_else(invalid)?;
    let root_raw = hdr.roots.first().ok_or_else(invalid)?;
    let root_cid = try_read_cid(root_raw, 0).ok_or_else(invalid)?;
    if root_cid.codec != CODEC_DAG_CBOR {
        return Err(invalid());
    }

    let mut blocks: HashMap<(u64, String), Value> = HashMap::new();
    let mut pieces: Option<Vec<String>> = None;
    let mut at = hdr.first_frame_offset as usize;
    while at < data.len() {
        let (frame_len, frame_end) = read_uvarint_u64(data, at).ok_or_else(invalid)?;
        let end = frame_end
            .checked_add(frame_len as usize)
            .filter(|&e| e <= data.len())
            .ok_or_else(invalid)?;
        let cid = try_read_cid(data, frame_end).ok_or_else(invalid)?;
        if frame_end + cid.byte_len > end {
            return Err(invalid());
        }
        let body = &data[frame_end + cid.byte_len..end];
        let expected_digest = cid.sha256_digest().ok_or_else(invalid)?;
        if Sha256::digest(body).as_slice() != expected_digest {
            return Err(invalid());
        }
        if cid.codec == CODEC_DAG_CBOR {
            let value = cbor::decode(body).map_err(|_| invalid())?;
            if let Value::Map(entries) = &value {
                if let Some((_, Value::List(list))) =
                    entries.iter().find(|(k, _)| k == FBL_INDEX_MARKER)
                {
                    let mut out = Vec::with_capacity(list.len());
                    for item in list {
                        match item {
                            Value::Text(s) => out.push(s.clone()),
                            _ => return Err(invalid()),
                        }
                    }
                    pieces = Some(out);
                }
            }
            blocks.insert((cid.codec, cid.multihash_hex()), value);
        }
        at = end;
    }

    let mut lengths: Vec<u64> = Vec::new();
    fn visit(
        cid: &foc_core::car::ParsedCid,
        declared: Option<u64>,
        depth: usize,
        blocks: &HashMap<(u64, String), Value>,
        lengths: &mut Vec<u64>,
    ) -> Result<(), ()> {
        if depth > MAX_FBL_DEPTH || lengths.len() > MAX_FBL_LEAVES {
            return Err(());
        }
        if cid.codec == CODEC_RAW {
            lengths.push(declared.ok_or(())?);
            return Ok(());
        }
        let Value::List(entries) = blocks.get(&(cid.codec, cid.multihash_hex())).ok_or(())? else {
            return Err(());
        };
        for entry in entries {
            let Value::List(pair) = entry else { return Err(()) };
            if pair.len() != 2 {
                return Err(());
            }
            let Value::Int(len) = pair[0] else { return Err(()) };
            if len < 0 {
                return Err(());
            }
            let Value::Link(ref link_bytes) = pair[1] else {
                return Err(());
            };
            let child = try_read_cid(link_bytes, 0).ok_or(())?;
            visit(&child, Some(len as u64), depth + 1, blocks, lengths)?;
        }
        Ok(())
    }

    visit(&root_cid, None, 0, &blocks, &mut lengths).map_err(|_| invalid())?;
    let pieces = pieces.ok_or_else(invalid)?;
    if pieces.len() != lengths.len()
        || pieces.is_empty()
        || pieces.len() > MAX_FBL_LEAVES
        || !pieces.iter().all(|p| looks_like_cid(p))
    {
        return Err(invalid());
    }
    Ok(pieces
        .into_iter()
        .zip(lengths)
        .map(|(piece_cid, length)| FblManifestLeaf { piece_cid, length })
        .collect())
}

struct OpenedLeaf {
    piece: StreamingPiece,
    car: Option<Arc<CarRangeSource>>,
    source: Arc<dyn RangeSource>,
}

pub enum FblLayer {
    NotFbl(Arc<dyn RangeSource>),
    Fbl(Arc<FblRangeSource>),
}

pub struct FblRangeSource {
    cache: Arc<FocCache>,
    chain: FocChain,
    provider_urls: Vec<String>,
    leaves: Vec<FblManifestLeaf>,
    starts: Vec<u64>,
    total_len: u64,
    open_leaves: Mutex<VecDeque<(usize, Arc<OpenedLeaf>)>>,
    leaf_locks: Mutex<HashMap<usize, Arc<AsyncMutex<()>>>>,
    leaf_streams: Mutex<HashMap<usize, StreamingPiece>>,
}

impl FblRangeSource {
    pub async fn open_over(
        source: Arc<dyn RangeSource>,
        cache: Arc<FocCache>,
        chain: FocChain,
        provider_urls: Vec<String>,
    ) -> Result<FblLayer, ContentError> {
        let total = source.length().await.map_err(ContentError::from_fetch)?;
        if total < 16 {
            return Ok(FblLayer::NotFbl(source));
        }
        let head = source
            .read_at(0, total.min(4096) as usize)
            .await
            .map_err(ContentError::from_fetch)?;
        let Some(hdr) = read_car_header(&head) else {
            return Ok(FblLayer::NotFbl(source));
        };
        if hdr.first_root_codec != Some(CODEC_DAG_CBOR) {
            return Ok(FblLayer::NotFbl(source));
        }
        if total > MAX_FBL_MANIFEST_BYTES {
            return Err(ContentError::new(
                MediaErrorCode::UnsupportedFormat,
                "The large-file manifest is not valid",
            ));
        }
        let manifest_bytes = source
            .read_at(0, total as usize)
            .await
            .map_err(ContentError::from_fetch)?;
        let leaves = parse_verified_fbl_manifest(&manifest_bytes)?;

        let mut starts = Vec::with_capacity(leaves.len());
        let mut total_len = 0u64;
        for leaf in &leaves {
            starts.push(total_len);
            total_len = total_len.saturating_add(leaf.length);
        }
        Ok(FblLayer::Fbl(Arc::new(Self {
            cache,
            chain,
            provider_urls,
            leaves,
            starts,
            total_len,
            open_leaves: Mutex::new(VecDeque::new()),
            leaf_locks: Mutex::new(HashMap::new()),
            leaf_streams: Mutex::new(HashMap::new()),
        })))
    }

    pub fn byte_len(&self) -> u64 {
        self.total_len
    }

    pub fn leaf_index_at(&self, offset: u64) -> usize {
        let mut low = 0usize;
        let mut high = self.starts.len().saturating_sub(1);
        while low < high {
            let mid = (low + high + 1) >> 1;
            if self.starts[mid] <= offset {
                low = mid;
            } else {
                high = mid - 1;
            }
        }
        low
    }

    pub fn leaf_stream(&self, index: usize) -> StreamingPiece {
        let mut map = self.leaf_streams.lock().unwrap();
        if let Some(existing) = map.get(&index) {
            return existing.clone();
        }
        let mut pref = PieceRef::new(
            self.leaves[index].piece_cid.clone(),
            0,
            self.provider_urls.clone(),
        );
        pref.chain = self.chain;
        let stream = StreamingPiece::new(self.cache.clone(), pref);
        stream.set_managed_prefetch(true);
        map.insert(index, stream.clone());
        stream
    }

    fn peek_opened_leaf(&self, index: usize) -> Option<Arc<OpenedLeaf>> {
        self.open_leaves
            .lock()
            .unwrap()
            .iter()
            .find(|(idx, _)| *idx == index)
            .map(|(_, l)| l.clone())
    }

    fn get_cached_leaf(&self, index: usize) -> Option<Arc<OpenedLeaf>> {
        let mut cache = self.open_leaves.lock().unwrap();
        let pos = cache.iter().position(|(idx, _)| *idx == index)?;
        let entry = cache.remove(pos)?;
        let out = entry.1.clone();
        cache.push_back(entry);
        Some(out)
    }

    fn leaf_lock(&self, index: usize) -> Arc<AsyncMutex<()>> {
        self.leaf_locks
            .lock()
            .unwrap()
            .entry(index)
            .or_insert_with(|| Arc::new(AsyncMutex::new(())))
            .clone()
    }

    async fn ensure_leaf(self: &Arc<Self>, index: usize) -> Result<Arc<OpenedLeaf>, FetchError> {
        if let Some(hit) = self.get_cached_leaf(index) {
            return Ok(hit);
        }
        let lock = self.leaf_lock(index);
        let _guard = lock.lock().await;
        if let Some(hit) = self.get_cached_leaf(index) {
            return Ok(hit);
        }
        let piece = self.leaf_stream(index);
        let piece_arc: Arc<dyn RangeSource> = Arc::new(piece.clone());
        let (car, source): (Option<Arc<CarRangeSource>>, Arc<dyn RangeSource>) =
            match CarRangeSource::open_over(piece_arc)
                .await
                .map_err(|e| e.into_fetch())?
            {
                CarLayer::Passthrough(s) => (None, s),
                CarLayer::Indexed(c) => (Some(c.clone()), c),
            };
        let actual_len = source.length().await?;
        let declared_len = self.leaves[index].length;
        if actual_len != declared_len {
            piece.close();
            return Err(FetchError::Integrity(
                "A part of this file has the wrong size".into(),
            ));
        }
        let opened = Arc::new(OpenedLeaf { piece, car, source });
        let mut evicted_streams = Vec::new();
        {
            let mut cache = self.open_leaves.lock().unwrap();
            cache.retain(|(idx, _)| *idx != index);
            cache.push_back((index, opened.clone()));
            while cache.len() > FBL_OPEN_LEAF_CACHE {
                if let Some((old_idx, _)) = cache.pop_front() {
                    evicted_streams.push(old_idx);
                }
            }
        }
        for old_idx in evicted_streams {
            // Release Hot-RAM cursor pin for older leaves while keeping spilled blocks intact.
            self.cache
                .stream_pool()
                .release_cursor(&self.leaves[old_idx].piece_cid);
        }
        Ok(opened)
    }

    /// Non-blocking check whether logical container byte `offset` is backed by a locally
    /// resident sealed block (in `SharedStreamPool`, `SpillCache`, or `DiskStore`).
    pub fn is_container_offset_cached(&self, offset: u64) -> bool {
        if offset >= self.total_len || self.leaves.is_empty() {
            return false;
        }
        let idx = self.leaf_index_at(offset);
        let in_leaf = offset - self.starts[idx];
        let block_size = self.cache.config().logical_block_bytes().max(1);
        if let Some(opened) = self.peek_opened_leaf(idx) {
            let phys = match &opened.car {
                Some(car) => car.physical_offset(in_leaf).unwrap_or(in_leaf),
                None => in_leaf,
            };
            return opened.piece.is_block_cached(phys / block_size);
        }
        let cid = &self.leaves[idx].piece_cid;
        let approx_blk = in_leaf / block_size;
        self.cache.exists(cid)
            || self.cache.stream_pool().contains(cid, approx_blk)
            || self
                .cache
                .spill()
                .map(|s| s.contains(cid, approx_blk))
                .unwrap_or(false)
    }

    /// Maps logical container byte `offset` to `(StreamingPiece, block_idx)` for sealed prefetching.
    pub fn target_block_at(&self, offset: u64) -> Option<(StreamingPiece, u64)> {
        if offset >= self.total_len || self.leaves.is_empty() {
            return None;
        }
        let idx = self.leaf_index_at(offset);
        let in_leaf = offset - self.starts[idx];
        let block_size = self.cache.config().logical_block_bytes().max(1);
        if let Some(opened) = self.peek_opened_leaf(idx) {
            let phys = match &opened.car {
                Some(car) => car.physical_offset(in_leaf).unwrap_or(in_leaf),
                None => in_leaf,
            };
            if let Some(total) = opened.piece.known_total_bytes_fast() {
                if phys >= total {
                    return None;
                }
            }
            return Some((opened.piece.clone(), phys / block_size));
        }
        let stream = self.leaf_stream(idx);
        let blk = in_leaf / block_size;
        if let Some(total) = stream.known_total_bytes_fast() {
            if blk >= stream.block_count(total) {
                return None;
            }
        }
        Some((stream, blk))
    }

    pub fn close_all(&self) {
        self.open_leaves.lock().unwrap().clear();
        for (_, stream) in self.leaf_streams.lock().unwrap().drain() {
            stream.close();
        }
    }
}

#[derive(Clone)]
struct FblRangeHandle(Arc<FblRangeSource>);

impl RangeSource for FblRangeHandle {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        let len = self.0.total_len;
        Box::pin(async move { Ok(len) })
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        let fbl = self.0.clone();
        Box::pin(async move {
            if offset + len as u64 > fbl.total_len {
                return Err(FetchError::Http(format!(
                    "FBL read [{offset}, {}) exceeds length {}",
                    offset + len as u64,
                    fbl.total_len
                )));
            }
            if len == 0 {
                return Ok(Vec::new());
            }
            let mut out = vec![0u8; len];
            let mut written = 0usize;
            let mut i = fbl.leaf_index_at(offset);
            while written < len && i < fbl.leaves.len() {
                let leaf_len = fbl.leaves[i].length;
                let skip = (offset + written as u64) - fbl.starts[i];
                let take = ((len - written) as u64).min(leaf_len - skip) as usize;
                if take > 0 {
                    let opened = fbl.ensure_leaf(i).await?;
                    if i + 1 < fbl.leaves.len()
                        && skip + take as u64 >= leaf_len.saturating_sub(FBL_WARM_LEAD_BYTES)
                    {
                        let fbl_warm = fbl.clone();
                        let next_i = i + 1;
                        tokio::spawn(async move {
                            let _ = fbl_warm.ensure_leaf(next_i).await;
                        });
                    }
                    let slice = opened.source.read_at(skip, take).await?;
                    out[written..written + take].copy_from_slice(&slice);
                    written += take;
                }
                i += 1;
            }
            Ok(out)
        })
    }
}

// ---------------- ContentSession + Two-Zone Paced Sealed Prefetcher ----------------

enum BackingLayout {
    Scoped(Arc<dyn PlaybackSource>),
    Single {
        piece: StreamingPiece,
        car: Option<Arc<CarRangeSource>>,
    },
    Fbl {
        fbl: Arc<FblRangeSource>,
    },
}

struct FgReadGuard<'a> {
    counter: &'a AtomicUsize,
    wake: &'a Notify,
}

impl<'a> FgReadGuard<'a> {
    fn enter(counter: &'a AtomicUsize, wake: &'a Notify) -> Self {
        counter.fetch_add(1, Ordering::SeqCst);
        Self { counter, wake }
    }
}

impl Drop for FgReadGuard<'_> {
    fn drop(&mut self) {
        if self.counter.fetch_sub(1, Ordering::SeqCst) == 1 {
            self.wake.notify_one();
        }
    }
}

pub struct ContentSession {
    cache: Arc<FocCache>,
    mime: String,
    backing: BackingLayout,
    container: Arc<dyn RangeSource>,
    container_len: u64,
    envelope: Mutex<Option<FeeEnvelope>>,
    fee_meta: Mutex<Option<(u64 /* header_len */, Option<u64> /* stream_chunk_size */)>>,
    readable: Mutex<Option<Arc<dyn RangeSource>>>,
    logical_len: AtomicU64,
    cursor: AtomicU64,
    active_fg_reads: AtomicUsize,
    cancelled: AtomicBool,
    cancel_notify: Notify,
    wake_prefetch: Arc<Notify>,
    prefetch_task: Mutex<Option<JoinHandle<()>>>,
}

impl ContentSession {
    /// Native FEE playback for a raw ciphertext CID with known logical size.
    pub async fn prepare_raw(
        cache: Arc<FocCache>,
        content: &RawContentRef,
        policy: RetrievalPolicy,
        gateways: &[LanGateway],
        mime: String,
    ) -> Result<Arc<Self>, ContentError> {
        let source = cache
            .raw_playback(content, policy, gateways)
            .await
            .map_err(ContentError::from_fetch)?;
        Self::prepare_scoped(cache, mime, Arc::new(source)).await
    }

    /// Native sealed playback from an authenticated multipart manifest.
    /// No StreamingPiece, provider size probe or unscoped fallback is created.
    pub async fn prepare_multipart(
        cache: Arc<FocCache>,
        manifest: &RawContentRef,
        root: &[u8],
        policy: RetrievalPolicy,
        gateways: &[LanGateway],
        max_leaf_bytes: usize,
        mime: String,
    ) -> Result<Arc<Self>, ContentError> {
        let source = Arc::new(
            cache
                .open_multipart(manifest, root, policy, gateways, max_leaf_bytes)
                .await
                .map_err(ContentError::from_fetch)?,
        );
        Self::prepare_scoped(cache, mime, source).await
    }

    async fn prepare_scoped<S: PlaybackSource + 'static>(
        cache: Arc<FocCache>,
        mime: String,
        source: Arc<S>,
    ) -> Result<Arc<Self>, ContentError> {
        let backing = BackingLayout::Scoped(source.clone());
        Self::finish_prepare(cache, mime, backing, source.clone(), true, || {
            if source.is_current() {
                Ok(())
            } else {
                Err(ContentError::from_fetch(FetchError::Cancelled))
            }
        })
        .await
    }

    /// Opens a file's layout (`StreamingPiece` -> `CarRangeSource` -> `FblRangeSource` -> `FeeEnvelope` probe).
    pub async fn prepare(
        cache: Arc<FocCache>,
        piece_ref: PieceRef,
        is_sealed: bool,
        mime: String,
        cancel_token: Option<Arc<AtomicBool>>,
    ) -> Result<Arc<Self>, ContentError> {
        let check_cancel = || {
            if cancel_token
                .as_ref()
                .map(|c| c.load(Ordering::SeqCst))
                .unwrap_or(false)
            {
                Err(ContentError::new(
                    MediaErrorCode::Cancelled,
                    "Closed while opening",
                ))
            } else {
                Ok(())
            }
        };
        check_cancel()?;

        let chain = piece_ref.chain;
        let provider_urls = piece_ref.provider_service_urls.clone();
        let root_piece = StreamingPiece::new(cache.clone(), piece_ref);
        root_piece.set_managed_prefetch(true);

        let root_arc: Arc<dyn RangeSource> = Arc::new(root_piece.clone());
        let (root_car, after_car): (Option<Arc<CarRangeSource>>, Arc<dyn RangeSource>) =
            match CarRangeSource::open_over(root_arc).await {
                Ok(CarLayer::Passthrough(s)) => (None, s),
                Ok(CarLayer::Indexed(c)) => (Some(c.clone()), c),
                Err(e) => {
                    root_piece.close();
                    return Err(e);
                }
            };
        check_cancel()?;

        let (backing, container): (BackingLayout, Arc<dyn RangeSource>) =
            match FblRangeSource::open_over(after_car, cache.clone(), chain, provider_urls).await {
                Ok(FblLayer::NotFbl(s)) => (
                    BackingLayout::Single {
                        piece: root_piece.clone(),
                        car: root_car,
                    },
                    s,
                ),
                Ok(FblLayer::Fbl(fbl)) => {
                    // Manifest bytes have been verified and copied; close the manifest stream.
                    root_piece.close();
                    let handle: Arc<dyn RangeSource> = Arc::new(FblRangeHandle(fbl.clone()));
                    (BackingLayout::Fbl { fbl }, handle)
                }
                Err(e) => {
                    root_piece.close();
                    return Err(e);
                }
            };
        check_cancel()?;

        Self::finish_prepare(cache, mime, backing, container, is_sealed, check_cancel).await
    }

    async fn finish_prepare(
        cache: Arc<FocCache>,
        mime: String,
        backing: BackingLayout,
        container: Arc<dyn RangeSource>,
        is_sealed: bool,
        check_cancel: impl Fn() -> Result<(), ContentError>,
    ) -> Result<Arc<Self>, ContentError> {
        let container_len = match container.length().await {
            Ok(n) => n,
            Err(e) => {
                Self::close_backing(&backing);
                return Err(ContentError::from_fetch(e));
            }
        };

        let probe = if matches!(&backing, BackingLayout::Scoped(_)) {
            crate::media::probe_envelope(container.as_ref())
                .await
                .map_err(ContentError::from_fetch)?
        } else {
            envelope_of(container.as_ref()).await
        };
        let envelope = match probe {
            None => None,
            Some(Ok(env)) => Some(env),
            Some(Err(e)) => {
                Self::close_backing(&backing);
                return Err(ContentError::new(
                    MediaErrorCode::from_fee_error(&e),
                    e.to_string(),
                ));
            }
        };
        check_cancel()?;

        if is_sealed != envelope.is_some() {
            Self::close_backing(&backing);
            return Err(ContentError::new(
                MediaErrorCode::UnsupportedFormat,
                if is_sealed {
                    "The file is sealed in a way this app cannot read"
                } else {
                    "The file is sealed, but the index has no key for it"
                },
            ));
        }

        let (initial_logical_len, fee_meta, initial_readable) = match &envelope {
            None => (container_len, None, Some(container.clone())),
            Some(env) => {
                let body_len = container_len.saturating_sub(env.length as u64);
                let chunks = crate::media::compute_chunks(env, body_len).map_err(|e| {
                    Self::close_backing(&backing);
                    ContentError::new(MediaErrorCode::from_fee_error(&e), e.to_string())
                })?;
                let plain_len = body_len.saturating_sub(chunks as u64 * 16);
                let stream_chunk = if env.is_stream {
                    Some(env.chunk_size as u64)
                } else {
                    None
                };
                (plain_len, Some((env.length as u64, stream_chunk)), None)
            }
        };

        Ok(Arc::new(Self {
            cache,
            mime,
            backing,
            container,
            container_len,
            envelope: Mutex::new(envelope),
            fee_meta: Mutex::new(fee_meta),
            readable: Mutex::new(initial_readable),
            logical_len: AtomicU64::new(initial_logical_len),
            cursor: AtomicU64::new(0),
            active_fg_reads: AtomicUsize::new(0),
            cancelled: AtomicBool::new(false),
            cancel_notify: Notify::new(),
            wake_prefetch: Arc::new(Notify::new()),
            prefetch_task: Mutex::new(None),
        }))
    }

    fn close_backing(backing: &BackingLayout) {
        match backing {
            BackingLayout::Scoped(_) => {}
            BackingLayout::Single { piece, .. } => piece.close(),
            BackingLayout::Fbl { fbl } => fbl.close_all(),
        }
    }

    pub fn needs_key(&self) -> bool {
        self.envelope.lock().unwrap().is_some()
    }

    pub fn mime(&self) -> &str {
        &self.mime
    }

    pub fn logical_length(&self) -> u64 {
        self.logical_len.load(Ordering::SeqCst)
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
            || matches!(&self.backing, BackingLayout::Scoped(reader) if !reader.is_current())
    }

    fn ensure_not_cancelled(&self) -> Result<(), ContentError> {
        if self.is_cancelled() {
            Err(ContentError::new(
                MediaErrorCode::Cancelled,
                "The file was closed",
            ))
        } else {
            Ok(())
        }
    }

    /// Unlocks an FEE-encrypted file and verifies chunk 0 immediately so wrong keys fail here.
    pub async fn unlock(&self, key: &[u8]) -> Result<(), ContentError> {
        self.ensure_not_cancelled()?;
        let env = self.envelope.lock().unwrap().clone().ok_or_else(|| {
            ContentError::new(MediaErrorCode::UnsupportedFormat, "File is not encrypted")
        })?;
        let mut fee = FeeRangeSource::from_envelope(self.container.clone(), env, key)
            .await
            .map_err(|e| ContentError::new(MediaErrorCode::from_fee_error(&e), e.to_string()))?;
        if matches!(&self.backing, BackingLayout::Scoped(reader) if reader.remote_only()) {
            fee.disable_retention();
        }
        let plain_len = fee.plaintext_len();
        if plain_len > 0 {
            let _fg = FgReadGuard::enter(&self.active_fg_reads, &self.wake_prefetch);
            tokio::select! {
                _ = self.cancel_notify.notified() => {
                    return Err(ContentError::new(MediaErrorCode::Cancelled, "The file was closed"));
                }
                res = fee.read_at(0, 1) => {
                    res.map_err(ContentError::from_fetch)?;
                }
            }
        }
        // Serialize key installation with close so it cannot restore a closed session.
        let mut readable = self.readable.lock().unwrap();
        self.ensure_not_cancelled()?;
        self.logical_len.store(plain_len, Ordering::SeqCst);
        *readable = Some(Arc::new(fee));
        *self.envelope.lock().unwrap() = None;
        Ok(())
    }

    fn readable_source(&self) -> Result<Arc<dyn RangeSource>, ContentError> {
        self.ensure_not_cancelled()?;
        self.readable.lock().unwrap().clone().ok_or_else(|| {
            ContentError::new(MediaErrorCode::KeyRejected, "Still locked")
        })
    }

    fn is_tail_probe(&self, offset: u64, total: u64) -> bool {
        const PAGE: u64 = 1024 * 1024;
        if total < 8 * PAGE {
            return false;
        }
        let tail_start = total - 2 * PAGE;
        let cur = self.cursor.load(Ordering::SeqCst);
        offset >= tail_start && cur < total - 6 * PAGE
    }

    fn update_cursor(&self, offset: u64, advance_by: u64) {
        let total = self.logical_length();
        if total == 0 || self.is_tail_probe(offset, total) {
            return;
        }
        let next = (offset + advance_by).min(total);
        self.cursor.store(next, Ordering::SeqCst);
        self.wake_prefetch.notify_one();
    }

    /// Maps a logical plaintext byte offset to its approximate container byte offset ($O(1)$).
    fn logical_to_container_offset(&self, logical_offset: u64) -> u64 {
        match *self.fee_meta.lock().unwrap() {
            None => logical_offset.min(self.container_len.saturating_sub(1)),
            Some((hdr_len, None)) => (hdr_len + logical_offset).min(self.container_len.saturating_sub(1)),
            Some((hdr_len, Some(chunk_size))) => {
                let chunk_idx = logical_offset / chunk_size;
                let in_chunk = logical_offset % chunk_size;
                let stride = chunk_size + 16;
                (hdr_len + chunk_idx * stride + in_chunk).min(self.container_len.saturating_sub(1))
            }
        }
    }

    fn is_container_offset_cached(&self, container_offset: u64) -> bool {
        match &self.backing {
            BackingLayout::Single { piece, car } => {
                let phys = match car {
                    Some(c) => c.physical_offset(container_offset).unwrap_or(container_offset),
                    None => container_offset,
                };
                piece.is_block_cached(phys / piece.block_size())
            }
            BackingLayout::Fbl { fbl } => fbl.is_container_offset_cached(container_offset),
            BackingLayout::Scoped(reader) => reader.buffered_end(container_offset) > container_offset,
        }
    }

    fn target_block_for_container_offset(&self, container_offset: u64) -> Option<(StreamingPiece, u64)> {
        if container_offset >= self.container_len {
            return None;
        }
        match &self.backing {
            BackingLayout::Single { piece, car } => {
                let phys = match car {
                    Some(c) => c.physical_offset(container_offset).unwrap_or(container_offset),
                    None => container_offset,
                };
                let blk = phys / piece.block_size();
                if let Some(total) = piece.known_total_bytes_fast() {
                    if blk >= piece.block_count(total) {
                        return None;
                    }
                }
                Some((piece.clone(), blk))
            }
            BackingLayout::Fbl { fbl } => fbl.target_block_at(container_offset),
            BackingLayout::Scoped(_) => None,
        }
    }

    /// 100% non-blocking buffer status (`< 5 µs`, pure in-memory lookups, zero I/O).
    pub fn buffer_status(&self) -> BufferStatus {
        let total = self.logical_length();
        if total == 0 {
            return BufferStatus {
                length: 0,
                cursor: 0,
                buffered_end: 0,
                buffered_ahead: 0,
            };
        }
        let cursor = self.cursor.load(Ordering::SeqCst).min(total);
        if cursor >= total {
            return BufferStatus {
                length: total,
                cursor: total,
                buffered_end: total,
                buffered_ahead: 0,
            };
        }
        if let BackingLayout::Scoped(reader) = &self.backing {
            // Only complete sealed chunks, including their tags, count as buffered.
            let mut end = cursor;
            if !self.is_cancelled() {
                if let Some((header, chunk)) = *self.fee_meta.lock().unwrap() {
                    let chunk = chunk.unwrap_or(total);
                    let stride = chunk + 16;
                    let first = header + (cursor / chunk) * stride;
                    let stop = reader.buffered_end(first);
                    end = if stop == self.container_len {
                        total
                    } else {
                        (((stop - header) / stride) * chunk).max(cursor).min(total)
                    };
                }
            }
            return BufferStatus {
                length: total,
                cursor,
                buffered_end: end,
                buffered_ahead: end - cursor,
            };
        }
        let step = self
            .cache
            .config()
            .logical_block_bytes()
            .min(512 * 1024)
            .max(1);
        let mut probe = cursor;
        let mut end = cursor;
        while probe < total {
            let cont_off = self.logical_to_container_offset(probe);
            if !self.is_container_offset_cached(cont_off) {
                break;
            }
            end = (probe + step).min(total);
            probe = end;
        }
        BufferStatus {
            length: total,
            cursor,
            buffered_end: end,
            buffered_ahead: end.saturating_sub(cursor),
        }
    }

    /// Ensures at least `min_bytes` starting at `offset` (or current `cursor`) are resident and
    /// decryptable, nudges the background sealed prefetcher, and returns the updated `BufferStatus`.
    pub async fn warmup(
        self: &Arc<Self>,
        offset: Option<u64>,
        min_bytes: usize,
        server: Option<Weak<MediaServer>>,
        file_id: i64,
    ) -> Result<BufferStatus, ContentError> {
        let source = self.readable_source()?;
        let total = self.logical_length();
        if total == 0 {
            return Ok(self.buffer_status());
        }
        let start_at = offset
            .unwrap_or_else(|| self.cursor.load(Ordering::SeqCst))
            .min(total);
        self.cursor.store(start_at, Ordering::SeqCst);
        let want = (min_bytes as u64).min(total - start_at) as usize;
        if want > 0 {
            let _fg = FgReadGuard::enter(&self.active_fg_reads, &self.wake_prefetch);
            tokio::select! {
                _ = self.cancel_notify.notified() => {
                    return Err(ContentError::new(MediaErrorCode::Cancelled, "The file was closed"));
                }
                res = source.read_at(start_at, want) => {
                    res.map_err(ContentError::from_fetch)?;
                }
            }
        }
        self.ensure_not_cancelled()?;
        if let Some(srv) = server.as_ref().and_then(|w| w.upgrade()) {
            srv.clear_trouble(file_id);
        }
        self.start_prefetcher(server, file_id);
        self.wake_prefetch.notify_one();
        Ok(self.buffer_status())
    }

    /// Positional foreground read (used by `MediaServer`, `ReadFile`, `ReadAudioTag`).
    pub async fn read_unlocked(&self, offset: u64, len: usize) -> Result<Vec<u8>, FetchError> {
        if self.is_cancelled() {
            return Err(FetchError::Cancelled);
        }
        let source = self.readable_source().map_err(|e| e.into_fetch())?;
        let total = self.logical_length();
        if offset > total || len as u64 > total - offset {
            return Err(FetchError::Http(format!(
                "read at {offset} of {len} bytes exceeds length {total}"
            )));
        }
        if len == 0 {
            return Ok(Vec::new());
        }
        if !self.is_tail_probe(offset, total) {
            self.cursor.store(offset, Ordering::SeqCst);
        }
        let _fg = FgReadGuard::enter(&self.active_fg_reads, &self.wake_prefetch);
        let bytes = tokio::select! {
            _ = self.cancel_notify.notified() => return Err(FetchError::Cancelled),
            res = source.read_at(offset, len) => res?,
        };
        if self.is_cancelled() {
            return Err(FetchError::Cancelled);
        }
        self.update_cursor(offset, bytes.len() as u64);
        Ok(bytes)
    }

    /// Starts the single background Two-Zone Paced Sealed Prefetcher task for this session.
    pub fn start_prefetcher(
        self: &Arc<Self>,
        server: Option<Weak<MediaServer>>,
        file_id: i64,
    ) {
        if self.is_cancelled() {
            return;
        }
        let mut slot = self.prefetch_task.lock().unwrap();
        if slot.as_ref().map(|h| !h.is_finished()).unwrap_or(false) {
            return;
        }
        let weak = Arc::downgrade(self);
        let handle = tokio::spawn(async move {
            Self::prefetch_loop(weak, server, file_id).await;
        });
        *slot = Some(handle);
        self.wake_prefetch.notify_one();
    }

    async fn prefetch_loop(
        weak: Weak<Self>,
        server: Option<Weak<MediaServer>>,
        file_id: i64,
    ) {
        loop {
            let Some(me) = weak.upgrade() else { return };
            if me.is_cancelled() {
                return;
            }
            let total = me.logical_length();
            let cur = me.cursor.load(Ordering::SeqCst).min(total);
            if let BackingLayout::Scoped(reader) = &me.backing {
                if reader.remote_only() || me.needs_key() {
                    return;
                }
                let wake = me.wake_prefetch.clone();
                drop(me);
                wake.notified().await;
                let Some(me) = weak.upgrade() else { return };
                let BackingLayout::Scoped(reader) = &me.backing else { return };
                if !me.is_cancelled() && me.active_fg_reads.load(Ordering::SeqCst) == 0 {
                    let cursor = me.cursor.load(Ordering::SeqCst);
                    if cursor < total {
                        let offset = me.logical_to_container_offset(cursor);
                        let reader = reader.clone();
                        drop(me);
                        reader.look_ahead(offset).await;
                    }
                }
                continue;
            }
            if total == 0 || cur >= total {
                tokio::select! {
                    _ = me.cancel_notify.notified() => return,
                    _ = me.wake_prefetch.notified() => continue,
                }
            }

            let step = me
                .cache
                .config()
                .logical_block_bytes()
                .min(512 * 1024)
                .max(1);

            // ---- Zone 1: Hot RAM Lead (`[cur, cur + ZONE1_RAM_LEAD_BYTES)`) ----
            let zone1_end = total.min(cur.saturating_add(ZONE1_RAM_LEAD_BYTES));
            let mut zone1_missing: Vec<(StreamingPiece, u64)> = Vec::new();
            let mut probe = cur;
            while probe < zone1_end && zone1_missing.len() < ZONE1_BATCH_CONCURRENCY {
                let cont_off = me.logical_to_container_offset(probe);
                if let Some((piece, blk)) = me.target_block_for_container_offset(cont_off) {
                    let already_in_ram = me.cache.stream_pool().contains(piece.piece_cid(), blk)
                        || me.cache.exists(piece.piece_cid());
                    if !already_in_ram
                        && !zone1_missing
                            .iter()
                            .any(|(p, b)| p.piece_cid() == piece.piece_cid() && *b == blk)
                    {
                        zone1_missing.push((piece, blk));
                    }
                }
                probe = probe.saturating_add(step);
            }

            if !zone1_missing.is_empty() {
                // Keep playhead cursor updated on the underlying piece pool.
                if let Some((first_p, first_b)) = me.target_block_for_container_offset(
                    me.logical_to_container_offset(cur),
                ) {
                    if let Some(ptot) = first_p.known_total_bytes_fast() {
                        first_p.set_cursor_byte(first_b * first_p.block_size(), ptot);
                    } else {
                        me.cache.stream_pool().set_cursor(first_p.piece_cid(), first_b);
                    }
                }

                let futs = zone1_missing.into_iter().map(|(p, blk)| async move {
                    p.ensure_block_resident(blk, TransferPriority::Background).await
                });
                let batch_res = tokio::select! {
                    _ = me.cancel_notify.notified() => return,
                    res = futures_util::future::join_all(futs) => res,
                };
                if batch_res.iter().any(|r| r.is_err()) {
                    tokio::select! {
                        _ = me.cancel_notify.notified() => return,
                        _ = me.wake_prefetch.notified() => continue,
                        _ = tokio::time::sleep(std::time::Duration::from_millis(1200)) => continue,
                    }
                }
                continue;
            }

            // ---- Zone 2: Paced Direct-to-Spill Lead (`[zone1_end, cur + spill_lead)`) ----
            let spill_lead = me
                .cache
                .spill()
                .map(|s| (s.cap_bytes() * 3 / 4).min(MAX_ACTIVE_SPILL_LEAD_BYTES))
                .unwrap_or(0);
            let has_trouble = server
                .as_ref()
                .and_then(|w| w.upgrade())
                .and_then(|s| s.trouble_with(file_id))
                .is_some();

            let mut zone2_target: Option<(StreamingPiece, u64)> = None;
            if spill_lead > ZONE1_RAM_LEAD_BYTES
                && me.active_fg_reads.load(Ordering::SeqCst) == 0
                && !has_trouble
            {
                let zone2_end = total.min(cur.saturating_add(spill_lead));
                let mut zprobe = zone1_end;
                while zprobe < zone2_end {
                    let cont_off = me.logical_to_container_offset(zprobe);
                    if let Some((piece, blk)) = me.target_block_for_container_offset(cont_off) {
                        if !piece.is_block_cached(blk) {
                            zone2_target = Some((piece, blk));
                            break;
                        }
                    }
                    zprobe = zprobe.saturating_add(step);
                }
            }

            if let Some((piece, blk)) = zone2_target {
                let res = tokio::select! {
                    _ = me.cancel_notify.notified() => return,
                    r = piece.ensure_block_spilled(blk) => r,
                };
                match res {
                    Ok(true) => {
                        // Gentle inter-block pacing so software Fr32 SHA-256 + Wi-Fi downlink
                        // never starve foreground playback or burn 50% CPU continuously.
                        tokio::select! {
                            _ = me.cancel_notify.notified() => return,
                            _ = me.wake_prefetch.notified() => {},
                            _ = tokio::time::sleep(ZONE2_PACE_DELAY) => {},
                        }
                        continue;
                    }
                    Ok(false) => continue,
                    Err(_) => {
                        tokio::select! {
                            _ = me.cancel_notify.notified() => return,
                            _ = me.wake_prefetch.notified() => continue,
                            _ = tokio::time::sleep(std::time::Duration::from_millis(1500)) => continue,
                        }
                    }
                }
            }

            // Both Zone 1 and Zone 2 are banked (or yielded to active foreground I/O): sleep at 0% CPU!
            drop(me);
            let Some(me_wait) = weak.upgrade() else { return };
            tokio::select! {
                _ = me_wait.cancel_notify.notified() => return,
                _ = me_wait.wake_prefetch.notified() => {},
            }
        }
    }

    /// Cancels all in-flight operations, stops background prefetch, drops keys, and releases stream pins.
    pub fn close(&self) {
        if self.cancelled.swap(true, Ordering::SeqCst) {
            return;
        }
        self.cancel_notify.notify_waiters();
        self.wake_prefetch.notify_waiters();
        if let Some(h) = self.prefetch_task.lock().unwrap().take() {
            h.abort();
        }
        *self.readable.lock().unwrap() = None;
        *self.envelope.lock().unwrap() = None;
        Self::close_backing(&self.backing);
    }
}

impl Drop for ContentSession {
    fn drop(&mut self) {
        if let Ok(Some(task)) = self.prefetch_task.get_mut().map(Option::take) {
            task.abort();
        }
    }
}

impl RangeSource for ContentSession {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        let len = self.logical_length();
        let cancelled = self.is_cancelled();
        Box::pin(async move {
            if cancelled {
                Err(FetchError::Cancelled)
            } else {
                Ok(len)
            }
        })
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move { self.read_unlocked(offset, len).await })
    }
}
