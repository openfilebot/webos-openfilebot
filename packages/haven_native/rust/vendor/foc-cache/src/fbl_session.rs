//! Lifecycle-managed handle over a multi-piece FBL file. Port of `FblSession.kt`.
//!
//! 2-leaf MRU unwrapped-payload cache, per-leaf SHA-256 CID verification,
//! cursor-following background leaf prefetch, and completion notification.

use crate::config::PieceRef;
use crate::remote::FetchError;
use crate::FocCache;
use foc_core::car;
use foc_core::fbl::{FblError, FblLeaf};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::Notify;

pub const MAX_CACHED_LEAVES: usize = 2;
pub const DEFAULT_MAX_MANIFEST_BYTES: u64 = 8 * 1024 * 1024;
const MANIFEST_PREFIX_PROBE_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FblResidency {
    ManifestOnly,
    Partial,
    Complete,
}

/// Resolve `(root_cid, leaves)` from raw manifest-piece bytes.
/// Handles both a direct FBL CAR and a single-block raw CAR wrapping one.
pub fn resolve_manifest(piece_bytes: &[u8]) -> Option<(Vec<u8>, Vec<FblLeaf>)> {
    let direct = car::parse(piece_bytes).ok()?;
    if let Some(leaves) = foc_core::fbl::leaf_pieces_from_manifest(direct.root(), &direct.blocks) {
        return Some((direct.root().to_vec(), leaves));
    }
    // Single-block raw CAR wrapping an inner CAR?
    if car::cid_codec(direct.root()).ok()? == 0x55 {
        let inner_bytes = car::unwrap_payload(piece_bytes).ok()?;
        let inner = car::parse(&inner_bytes).ok()?;
        let leaves = foc_core::fbl::leaf_pieces_from_manifest(inner.root(), &inner.blocks)?;
        return Some((inner.root().to_vec(), leaves));
    }
    None
}

/// Verify `payload` against a raw CIDv1 sha2-256 leaf CID; evict on mismatch (caller side).
pub fn verify_raw_leaf_sha256(cid: &[u8], payload: &[u8]) -> Result<(), FblError> {
    if cid.len() < 32 {
        return Err(FblError::InvalidNode("malformed FBL leaf CID".into()));
    }
    let mut h = Sha256::new();
    h.update(payload);
    let actual = h.finalize();
    let off = cid.len() - 32;
    if actual.as_slice() != &cid[off..] {
        return Err(FblError::InvalidNode(format!(
            "FBL leaf {} failed SHA-256 integrity check",
            foc_core::fbl::FblCids::encode(cid).unwrap_or_else(|_| "?".into())
        )));
    }
    Ok(())
}

type CompleteListener = Box<dyn Fn() + Send + Sync>;

pub struct FblSession {
    cache: Arc<FocCache>,
    pub manifest_ref: PieceRef,
    root_cid: Vec<u8>,
    leaves: Vec<FblLeaf>,
    leaf_end_offsets: Vec<u64>,
    mru: Mutex<Vec<(String, Vec<u8>)>>, // front = most recent, capped at MAX_CACHED_LEAVES
    fetched_lengths: Mutex<HashMap<usize, u64>>, // resolved lengths for length==0 leaves
    demand_leaf: AtomicI64,
    closed: AtomicBool,
    completed_fired: AtomicBool,
    listeners: Mutex<Vec<CompleteListener>>,
    pub completed_notify: Arc<Notify>,
    prefetch: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl FblSession {
    pub async fn open(
        cache: Arc<FocCache>,
        root_cid: Option<Vec<u8>>,
        manifest_ref: PieceRef,
        prefetch_in_background: bool,
    ) -> Result<Arc<Self>, FetchError> {
        let manifest_bytes = cache.get(&manifest_ref).await?;
        let (resolved_root, leaves) = resolve_manifest(&manifest_bytes)
            .ok_or_else(|| FetchError::Http("not an FBL manifest".into()))?;
        if let Some(expected) = &root_cid {
            if *expected != resolved_root {
                return Err(FetchError::Integrity("FBL root CID mismatch".into()));
            }
        }
        let mut ends = Vec::with_capacity(leaves.len());
        let mut acc: u64 = 0;
        for leaf in &leaves {
            acc += leaf.length;
            ends.push(acc);
        }
        let session = Arc::new(Self {
            cache: cache.clone(),
            manifest_ref,
            root_cid: resolved_root,
            leaves,
            leaf_end_offsets: ends,
            mru: Mutex::new(Vec::new()),
            fetched_lengths: Mutex::new(HashMap::new()),
            demand_leaf: AtomicI64::new(0),
            closed: AtomicBool::new(false),
            completed_fired: AtomicBool::new(false),
            listeners: Mutex::new(Vec::new()),
            completed_notify: Arc::new(Notify::new()),
            prefetch: Mutex::new(None),
        });
        session.check_and_notify_completion();
        if prefetch_in_background && !session.is_complete() {
            let weak = Arc::downgrade(&session);
            let handle = tokio::spawn(async move {
                // Session keeps itself alive via cache residency loop using strong upgrade per leaf.
                while let Some(s) = weak.upgrade() {
                    if s.closed.load(Ordering::SeqCst) || s.is_complete() {
                        break;
                    }
                    match s.prefetch_next_missing().await {
                        Ok(true) => continue,
                        Ok(false) => break, // complete or nothing to do
                        Err(_) => break,    // stop on error; foreground reads retry
                    }
                }
            });
            *session.prefetch.lock().unwrap() = Some(handle);
        }
        Ok(session)
    }

    pub fn root_cid(&self) -> &[u8] {
        &self.root_cid
    }
    pub fn manifest_piece_cid(&self) -> &str {
        &self.manifest_ref.piece_cid
    }
    pub fn leaves(&self) -> &[FblLeaf] {
        &self.leaves
    }
    pub fn leaf_piece_cids(&self) -> Vec<String> {
        self.leaves.iter().map(|l| l.piece_cid.clone()).collect()
    }

    fn cached_leaf_len(&self, index: usize) -> Option<u64> {
        self.fetched_lengths.lock().unwrap().get(&index).copied()
    }

    fn leaf_ref_for(&self, leaf: &FblLeaf) -> PieceRef {
        PieceRef {
            piece_cid: leaf.piece_cid.clone(),
            size: 0,
            provider_service_urls: self.manifest_ref.provider_service_urls.clone(),
            wallet_address: self.manifest_ref.wallet_address.clone(),
            cdn_enabled: self.manifest_ref.cdn_enabled,
            chain: self.manifest_ref.chain,
            ipfs_indexed: false,
            unix_fs_root: None,
            trustless_gateways: self.manifest_ref.trustless_gateways.clone(),
        }
    }

    fn ensure_open(&self) -> Result<(), FetchError> {
        if self.closed.load(Ordering::SeqCst) {
            return Err(FetchError::Cancelled);
        }
        Ok(())
    }

    /// Declared total (hints verified per leaf on read; unknown lengths resolved by fetching).
    pub async fn size(&self) -> Result<u64, FetchError> {
        let mut total: u64 = 0;
        for (i, leaf) in self.leaves.iter().enumerate() {
            if leaf.length > 0 {
                total += leaf.length;
            } else if let Some(n) = self.cached_leaf_len(i) {
                total += n;
            } else {
                let payload = self.load_leaf_payload(i).await?;
                total += payload.len() as u64;
            }
        }
        Ok(total)
    }

    pub fn notify_read_offset(&self, offset: u64) {
        for (i, &end) in self.leaf_end_offsets.iter().enumerate() {
            if offset < end {
                self.demand_leaf.store(i as i64, Ordering::SeqCst);
                return;
            }
        }
        if let Some(last) = self.leaf_end_offsets.len().checked_sub(1) {
            self.demand_leaf.store(last as i64, Ordering::SeqCst);
        }
    }

    async fn load_leaf_payload(&self, index: usize) -> Result<Vec<u8>, FetchError> {
        self.ensure_open()?;
        let leaf = self.leaves[index].clone();
        let hex = foc_core::cbor::to_hex_key(&leaf.cid);
        {
            let mut mru = self.mru.lock().unwrap();
            if let Some(pos) = mru.iter().position(|(k, _)| *k == hex) {
                let (_, v) = mru.remove(pos);
                let out = v.clone();
                mru.insert(0, (hex, v));
                return Ok(out);
            }
        }
        let piece_bytes = self.cache.get(&self.leaf_ref_for(&leaf)).await?;
        let payload = car::unwrap_payload(&piece_bytes).map_err(FetchError::Http)?;
        if let Err(e) = verify_raw_leaf_sha256(&leaf.cid, &payload) {
            // Fail-closed: drop the poisoned cached leaf piece.
            self.cache.remove(&leaf.piece_cid);
            return Err(FetchError::Integrity(e.to_string()));
        }
        if leaf.length > 0 && payload.len() as u64 != leaf.length {
            return Err(FetchError::Integrity(format!(
                "FBL leaf length {} != declared {}",
                payload.len(),
                leaf.length
            )));
        }
        self.fetched_lengths.lock().unwrap().insert(index, payload.len() as u64);
        {
            let mut mru = self.mru.lock().unwrap();
            mru.retain(|(k, _)| *k != hex);
            mru.insert(0, (hex, payload.clone()));
            while mru.len() > MAX_CACHED_LEAVES {
                mru.pop();
            }
        }
        self.check_and_notify_completion();
        Ok(payload)
    }

    /// Positional read across the FBL tree.
    pub async fn read_at(&self, offset: u64, length: usize) -> Result<Vec<u8>, FetchError> {
        self.ensure_open()?;
        if length == 0 {
            return Ok(Vec::new());
        }
        self.notify_read_offset(offset);
        let total = self.size().await?;
        if offset + length as u64 > total {
            return Err(FetchError::Http(format!(
                "read [{offset}, {}) exceeds size {total}",
                offset + length as u64
            )));
        }
        let mut out = vec![0u8; length];
        let mut written = 0usize;
        let mut pos: u64 = 0;
        let end = offset + length as u64;
        for i in 0..self.leaves.len() {
            let seg_len = if self.leaves[i].length > 0 {
                self.leaves[i].length
            } else {
                self.cached_leaf_len(i).unwrap_or(0)
            };
            // Unknown-length leaf: fetch to learn its length before deciding overlap.
            let (payload, seg_len) = if seg_len == 0 {
                let p = self.load_leaf_payload(i).await?;
                let n = p.len() as u64;
                (Some(p), n)
            } else {
                (None, seg_len)
            };
            let seg_end = pos + seg_len;
            if seg_end <= offset {
                pos = seg_end;
                continue;
            }
            if pos >= end {
                break;
            }
            let lo = offset.saturating_sub(pos) as usize;
            let hi = (end - pos).min(seg_len) as usize;
            let payload = match payload {
                Some(p) => p,
                None => self.load_leaf_payload(i).await?,
            };
            out[written..written + (hi - lo)].copy_from_slice(&payload[lo..hi]);
            written += hi - lo;
            pos = seg_end;
        }
        if written != length {
            return Err(FetchError::Integrity(format!("short read: wanted {length}, got {written}")));
        }
        Ok(out)
    }

    /// Sequential stored bytes in `chunk`-sized pieces (verified leaf by leaf).
    pub async fn stream_chunks(&self, chunk: usize) -> Result<Vec<Vec<u8>>, FetchError> {
        let total = self.size().await?;
        let mut out = Vec::new();
        let mut off: u64 = 0;
        while off < total {
            let n = (chunk as u64).min(total - off) as usize;
            out.push(self.read_at(off, n).await?);
            off += n as u64;
        }
        Ok(out)
    }

    pub fn is_complete(&self) -> bool {
        self.cache.exists(&self.manifest_ref.piece_cid)
            && self.leaves.iter().all(|l| self.cache.exists(&l.piece_cid))
    }

    fn find_next_missing(&self) -> Option<usize> {
        let anchor = (self.demand_leaf.load(Ordering::SeqCst).max(0) as usize).min(self.leaves.len().saturating_sub(1));
        for i in anchor..self.leaves.len() {
            if !self.cache.exists(&self.leaves[i].piece_cid) {
                return Some(i);
            }
        }
        for i in 0..anchor {
            if !self.cache.exists(&self.leaves[i].piece_cid) {
                return Some(i);
            }
        }
        None
    }

    /// Prefetch one missing leaf. Ok(true) = progress, Ok(false) = nothing missing.
    pub async fn prefetch_next_missing(&self) -> Result<bool, FetchError> {
        let Some(idx) = self.find_next_missing() else {
            self.check_and_notify_completion();
            return Ok(false);
        };
        let leaf = self.leaves[idx].clone();
        self.cache.fetch(&self.leaf_ref_for(&leaf)).await?;
        // Verify on disk payload without polluting the foreground MRU.
        let piece_bytes = self.cache.get(&self.leaf_ref_for(&leaf)).await?;
        let payload = car::unwrap_payload(&piece_bytes).map_err(FetchError::Http)?;
        verify_raw_leaf_sha256(&leaf.cid, &payload).map_err(|e| FetchError::Integrity(e.to_string()))?;
        self.check_and_notify_completion();
        Ok(true)
    }

    pub fn on_verified_complete(&self, listener: CompleteListener) {
        self.check_and_notify_completion();
        if self.completed_fired.load(Ordering::SeqCst) && self.is_complete() {
            listener();
            return;
        }
        if !self.closed.load(Ordering::SeqCst) {
            self.listeners.lock().unwrap().push(listener);
        }
    }

    fn check_and_notify_completion(&self) {
        if self.closed.load(Ordering::SeqCst) || !self.is_complete() {
            return;
        }
        if self.completed_fired.swap(true, Ordering::SeqCst) {
            return;
        }
        self.completed_notify.notify_waiters();
        let listeners = std::mem::take(&mut *self.listeners.lock().unwrap());
        for l in listeners {
            l();
        }
    }

    pub fn close(&self) {
        if self.closed.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Some(h) = self.prefetch.lock().unwrap().take() {
            h.abort();
        }
        self.mru.lock().unwrap().clear();
        self.listeners.lock().unwrap().clear();
    }
}
