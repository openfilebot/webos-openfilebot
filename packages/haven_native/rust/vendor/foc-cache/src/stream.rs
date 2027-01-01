//! Streaming random access over multiple SPs: demand-driven, multiplexed
//! `Range` reads with a global shared zero-copy RAM block pool and a shared
//! cursor-aware sealed-block disk spill.
//!
//! Built for flash- and RAM-limited TVs (`armv7-unknown-linux-gnueabi`):
//! - Zero-barrier SP startup (`LiveDiscovery`): begins streaming as soon as
//!   the fastest SP passes `HEAD` validation (~100 ms) while slower SP probes
//!   continue joining the active stripe pool in the background.
//! - Global `SharedStreamPool`: caps RAM across ALL open pieces and FBL leaves
//!   at `Config::ram_arena_max_bytes`, stores `Arc<[u8]>` so sub-block reads
//!   never clone `1.04 MiB` `Vec<u8>` buffers, and evicts cursor-aware (closed
//!   streams & blocks behind `cursor` first, then blocks furthest ahead of the
//!   hot playhead window — never thrashing blocks right in front of `cursor`).
//! - Shared `SpillCache`: one index across `FocCache`, $O(1)$ in-memory hit
//!   checks, `spawn_blocking` flash I/O, and Direct-to-Spill background writes
//!   so Zone 2 read-ahead banks sealed blocks on flash with zero RAM growth
//!   and zero Hot-RAM eviction.
//! - Non-blocking integrity: Fr32 subtree hashing runs on `spawn_blocking` for
//!   production block sizes so software SHA-256 on 32-bit ARMv7 never stalls
//!   Tokio's loopback HTTP media server or network sockets.

use crate::config::PieceRef;
use crate::media::RangeSource;
use crate::registry::LiveDiscovery;
use crate::remote::FetchError;
use crate::scheduler::TransferPriority;
use crate::FocCache;
use foc_core::piece_cid::{
    compute_aligned_subtree_root, hash_pair, parse_piece_cid_v2_or_null, zero_tree_hash,
};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::{Mutex as AsyncMutex, OnceCell};
use tokio::task::JoinHandle;

/// Hot RAM read-ahead blocks protected ahead of the playhead cursor (~25 MiB at default 1.04 MiB blocks).
pub const HOT_RAM_AHEAD_BLOCKS: u64 = 24;
const HOT_RAM_BEHIND_BLOCKS: u64 = 3;
/// Standalone `StreamingPiece::read_stream` read-ahead wave (used when not managed by `ContentSession`).
const STANDALONE_PREFETCH_BLOCKS: u64 = 16;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamOrigin {
    /// Direct SP `/piece/{pieceCid}` (primary FOC path; never the CDN).
    Piece,
    /// SP `/ipfs/{rootCid}` for files published in the clear.
    IpfsRoot { root_cid: String, raw: bool },
}

#[derive(Clone)]
struct SpillEntry {
    piece: String,
    idx: u64,
    size: u64,
    tick: u64,
}

struct SpillState {
    entries: HashMap<String, SpillEntry>,
    used: u64,
    tick: u64,
    /// Active playhead protection windows: `piece_cid -> (min_block, max_block)`.
    protected: HashMap<String, (u64, u64)>,
}

/// Bounded disk spill for sealed streaming blocks evicted from RAM or banked by
/// Zone 2 background prefetch. Shared across the whole `FocCache`.
/// Never holds decrypted (FEE plaintext) bytes — callers only spill raw piece blocks.
pub struct SpillCache {
    dir: std::path::PathBuf,
    cap: u64,
    state: Mutex<SpillState>,
}

impl SpillCache {
    pub fn open(dir: std::path::PathBuf, cap: u64) -> Option<Arc<Self>> {
        if cap == 0 || std::fs::create_dir_all(&dir).is_err() {
            return None;
        }
        let mut state = SpillState {
            entries: HashMap::new(),
            used: 0,
            tick: 0,
            protected: HashMap::new(),
        };
        if let Ok(read) = std::fs::read_dir(&dir) {
            for entry in read.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if name.contains(".tmp-") {
                    let _ = std::fs::remove_file(entry.path());
                    continue;
                }
                if let Ok(meta) = entry.metadata() {
                    if meta.is_file() {
                        state.tick += 1;
                        let (piece, idx) = match name.rsplit_once('-') {
                            Some((p, i)) => (p.to_string(), i.parse::<u64>().unwrap_or(0)),
                            None => (name.clone(), 0),
                        };
                        state.used += meta.len();
                        state.entries.insert(
                            name,
                            SpillEntry {
                                piece,
                                idx,
                                size: meta.len(),
                                tick: state.tick,
                            },
                        );
                    }
                }
            }
        }
        let spill = Arc::new(Self {
            dir,
            cap,
            state: Mutex::new(state),
        });
        spill.evict_sync(None);
        Some(spill)
    }

    pub fn cap_bytes(&self) -> u64 {
        self.cap
    }

    fn safe_piece(piece: &str) -> String {
        piece
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
            .collect()
    }

    fn key(piece: &str, idx: u64) -> (String, String) {
        let safe = Self::safe_piece(piece);
        let key = format!("{safe}-{idx}");
        (safe, key)
    }

    /// $O(1)$ non-blocking check whether `(piece, idx)` is currently on disk in the spill.
    pub fn contains(&self, piece: &str, idx: u64) -> bool {
        let (_, key) = Self::key(piece, idx);
        self.state.lock().unwrap().entries.contains_key(&key)
    }

    pub fn set_protected_window(&self, piece: &str, min_block: u64, max_block: u64) {
        let safe = Self::safe_piece(piece);
        self.state
            .lock()
            .unwrap()
            .protected
            .insert(safe, (min_block, max_block));
    }

    pub fn clear_protected_window(&self, piece: &str) {
        let safe = Self::safe_piece(piece);
        self.state.lock().unwrap().protected.remove(&safe);
    }

    pub fn get_sync(&self, piece: &str, idx: u64) -> Option<Arc<[u8]>> {
        let (_, key) = Self::key(piece, idx);
        {
            let st = self.state.lock().unwrap();
            if !st.entries.contains_key(&key) {
                return None;
            }
        }
        match std::fs::read(self.dir.join(&key)) {
            Ok(bytes) => {
                let mut st = self.state.lock().unwrap();
                st.tick += 1;
                let tick = st.tick;
                if let Some(e) = st.entries.get_mut(&key) {
                    e.tick = tick;
                }
                Some(Arc::from(bytes.into_boxed_slice()))
            }
            Err(_) => {
                let mut st = self.state.lock().unwrap();
                if let Some(removed) = st.entries.remove(&key) {
                    st.used = st.used.saturating_sub(removed.size);
                }
                None
            }
        }
    }

    pub async fn get_async(self: &Arc<Self>, piece: &str, idx: u64) -> Option<Arc<[u8]>> {
        if !self.contains(piece, idx) {
            return None;
        }
        let me = self.clone();
        let piece_s = piece.to_string();
        tokio::task::spawn_blocking(move || me.get_sync(&piece_s, idx))
            .await
            .ok()
            .flatten()
    }

    pub fn put_sync(&self, piece: &str, idx: u64, data: &[u8]) {
        if data.len() as u64 > self.cap {
            return;
        }
        let (safe, key) = Self::key(piece, idx);
        {
            let mut st = self.state.lock().unwrap();
            let state = &mut *st;
            if let Some(existing) = state.entries.get_mut(&key) {
                if existing.size == data.len() as u64 {
                    state.tick += 1;
                    existing.tick = state.tick;
                    return;
                }
            }
        }
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let tmp = self.dir.join(format!("{key}.tmp-{}-{nonce}", std::process::id()));
        if std::fs::write(&tmp, data).is_err() || std::fs::rename(&tmp, self.dir.join(&key)).is_err() {
            let _ = std::fs::remove_file(&tmp);
            return;
        }
        {
            let mut st = self.state.lock().unwrap();
            st.tick += 1;
            let tick = st.tick;
            if let Some(old) = st.entries.insert(
                key.clone(),
                SpillEntry {
                    piece: safe,
                    idx,
                    size: data.len() as u64,
                    tick,
                },
            ) {
                st.used = st.used.saturating_sub(old.size);
            }
            st.used += data.len() as u64;
        }
        self.evict_sync(Some(&key));
    }

    pub async fn put_async(self: &Arc<Self>, piece: &str, idx: u64, data: Arc<[u8]>) {
        if data.len() as u64 > self.cap || self.contains(piece, idx) {
            return;
        }
        let me = self.clone();
        let piece_s = piece.to_string();
        let _ = tokio::task::spawn_blocking(move || me.put_sync(&piece_s, idx, &data)).await;
    }

    fn evict_sync(&self, keep: Option<&str>) {
        loop {
            let victim = {
                let st = self.state.lock().unwrap();
                if st.used <= self.cap {
                    return;
                }
                st.entries
                    .iter()
                    .filter(|(k, _)| Some(k.as_str()) != keep)
                    .min_by_key(|(_, e)| {
                        // Tier 0: unprotected pieces or blocks behind min_block.
                        // Tier 1: blocks beyond max_block (furthest ahead first).
                        // Tier 2: protected blocks ahead of playhead (last resort, furthest ahead first).
                        match st.protected.get(&e.piece) {
                            None => (0u8, e.tick),
                            Some(&(min_b, _)) if e.idx < min_b => (0u8, e.tick),
                            Some(&(_min_b, max_b)) if e.idx > max_b => (1u8, u64::MAX - e.idx),
                            Some(_) => (2u8, u64::MAX - e.idx),
                        }
                    })
                    .map(|(k, e)| (k.clone(), e.size))
            };
            let Some((key, size)) = victim else { return };
            let _ = std::fs::remove_file(self.dir.join(&key));
            let mut st = self.state.lock().unwrap();
            if st.entries.remove(&key).is_some() {
                st.used = st.used.saturating_sub(size);
            } else {
                let _ = size;
            }
        }
    }

    pub fn remove_piece(&self, piece: &str) {
        let safe = Self::safe_piece(piece);
        let prefix = format!("{safe}-");
        let keys: Vec<String> = {
            let mut st = self.state.lock().unwrap();
            st.protected.remove(&safe);
            st.entries
                .keys()
                .filter(|k| k.starts_with(&prefix))
                .cloned()
                .collect()
        };
        for key in keys {
            let _ = std::fs::remove_file(self.dir.join(&key));
            let mut st = self.state.lock().unwrap();
            if let Some(removed) = st.entries.remove(&key) {
                st.used = st.used.saturating_sub(removed.size);
            }
        }
    }

    pub fn used_bytes(&self) -> u64 {
        self.state.lock().unwrap().used
    }
}

struct PoolState {
    blocks: HashMap<(String, u64), (Arc<[u8]>, u64)>,
    bytes: usize,
    tick: u64,
    /// Active playhead block cursors per piece CID.
    cursors: HashMap<String, u64>,
}

/// Global zero-copy RAM block pool shared across all `StreamingPiece`s in a `FocCache`.
pub struct SharedStreamPool {
    cap_bytes: usize,
    state: Mutex<PoolState>,
}

impl SharedStreamPool {
    pub fn new(cap_bytes: usize) -> Arc<Self> {
        Arc::new(Self {
            cap_bytes,
            state: Mutex::new(PoolState {
                blocks: HashMap::new(),
                bytes: 0,
                tick: 0,
                cursors: HashMap::new(),
            }),
        })
    }

    pub fn cap_bytes(&self) -> usize {
        self.cap_bytes
    }

    pub fn used_bytes(&self) -> usize {
        self.state.lock().unwrap().bytes
    }

    pub fn piece_bytes(&self, piece: &str) -> usize {
        self.state
            .lock()
            .unwrap()
            .blocks
            .iter()
            .filter(|((p, _), _)| p == piece)
            .map(|(_, (b, _))| b.len())
            .sum()
    }

    pub fn piece_block_count(&self, piece: &str) -> u64 {
        self.state
            .lock()
            .unwrap()
            .blocks
            .keys()
            .filter(|(p, _)| p == piece)
            .count() as u64
    }

    pub fn contains(&self, piece: &str, idx: u64) -> bool {
        self.state
            .lock()
            .unwrap()
            .blocks
            .contains_key(&(piece.to_string(), idx))
    }

    pub fn set_cursor(&self, piece: &str, block: u64) {
        self.state
            .lock()
            .unwrap()
            .cursors
            .insert(piece.to_string(), block);
    }

    pub fn release_cursor(&self, piece: &str) {
        self.state.lock().unwrap().cursors.remove(piece);
    }

    pub fn get(&self, piece: &str, idx: u64) -> Option<Arc<[u8]>> {
        let mut st = self.state.lock().unwrap();
        let key = (piece.to_string(), idx);
        if !st.blocks.contains_key(&key) {
            return None;
        }
        st.tick += 1;
        let tick = st.tick;
        let entry = st.blocks.get_mut(&key)?;
        entry.1 = tick;
        Some(entry.0.clone())
    }

    /// Inserts `(piece, idx)` into the shared pool and returns any evicted blocks so callers
    /// can spill sealed piece blocks to disk.
    pub fn put(&self, piece: &str, idx: u64, data: Arc<[u8]>) -> Vec<(String, u64, Arc<[u8]>)> {
        let mut evicted = Vec::new();
        let effective_cap = self.cap_bytes.max(data.len());
        let mut st = self.state.lock().unwrap();
        st.tick += 1;
        let tick = st.tick;
        let key = (piece.to_string(), idx);
        if let Some((old, _)) = st.blocks.insert(key.clone(), (data.clone(), tick)) {
            st.bytes = st.bytes.saturating_sub(old.len());
        }
        st.bytes += data.len();

        while st.bytes > effective_cap {
            let victim_key = st
                .blocks
                .iter()
                .filter(|(k, _)| **k != key)
                .min_by_key(|((vp, vi), (_, vtick))| match st.cursors.get(vp) {
                    // Closed / inactive stream: evict first, oldest tick first.
                    None => (0u8, *vtick),
                    // Behind playhead window: evict second, oldest tick first.
                    Some(&cur) if *vi + HOT_RAM_BEHIND_BLOCKS < cur => (1u8, *vtick),
                    // Beyond Hot RAM lead: evict furthest in the future first!
                    Some(&cur) if *vi > cur + HOT_RAM_AHEAD_BLOCKS => (2u8, u64::MAX - *vi),
                    // Inside Hot RAM window (only hit when cap_bytes < HOT_RAM_AHEAD_BLOCKS):
                    // spare exact cursor block if possible, otherwise oldest tick.
                    Some(&cur) if *vi != cur => (3u8, *vtick),
                    Some(_) => (4u8, *vtick),
                })
                .map(|(k, _)| k.clone());

            let Some(vk) = victim_key else { break };
            if let Some((vdata, _)) = st.blocks.remove(&vk) {
                st.bytes = st.bytes.saturating_sub(vdata.len());
                evicted.push((vk.0, vk.1, vdata));
            }
        }
        evicted
    }

    pub fn remove_piece(&self, piece: &str) {
        let mut st = self.state.lock().unwrap();
        st.cursors.remove(piece);
        let keys: Vec<(String, u64)> = st
            .blocks
            .keys()
            .filter(|(p, _)| p == piece)
            .cloned()
            .collect();
        for k in keys {
            if let Some((b, _)) = st.blocks.remove(&k) {
                st.bytes = st.bytes.saturating_sub(b.len());
            }
        }
    }
}

struct Inner {
    cache: Arc<FocCache>,
    piece_ref: PieceRef,
    origin: StreamOrigin,
    block_size: u64,
    pool: Arc<SharedStreamPool>,
    spill: Option<Arc<SpillCache>>,
    block_locks: Mutex<HashMap<u64, Arc<AsyncMutex<()>>>>,
    prefetching: Mutex<HashMap<u64, JoinHandle<()>>>,
    discovery: OnceCell<Arc<LiveDiscovery>>,
    total: Mutex<Option<u64>>,
    subtree_hashes: Mutex<HashMap<u64, [u8; 32]>>,
    poisoned: Mutex<Option<String>>,
    disk_bytes: OnceCell<Arc<[u8]>>,
    cursor_block: AtomicU64,
    managed_prefetch: AtomicBool,
    closed: AtomicBool,
}

/// A streaming, multi-SP random-access source. Clones share one state and the cache's global
/// `SharedStreamPool` + `SpillCache`.
#[derive(Clone)]
pub struct StreamingPiece {
    inner: Arc<Inner>,
}

impl StreamingPiece {
    pub fn new(cache: Arc<FocCache>, piece_ref: PieceRef) -> Self {
        Self::with_origin(cache, piece_ref, StreamOrigin::Piece)
    }

    pub fn ipfs(
        cache: Arc<FocCache>,
        root_cid: String,
        raw: bool,
        chain_urls: Vec<String>,
        chain: crate::config::FocChain,
    ) -> Self {
        let mut piece_ref = PieceRef::new(root_cid.clone(), 0, chain_urls);
        piece_ref.chain = chain;
        piece_ref.unix_fs_root = Some(root_cid.clone());
        Self::with_origin(cache, piece_ref, StreamOrigin::IpfsRoot { root_cid, raw })
    }

    fn with_origin(cache: Arc<FocCache>, piece_ref: PieceRef, origin: StreamOrigin) -> Self {
        let config = cache.config();
        let block_size = config.logical_block_bytes().max(1);
        let total = parse_piece_cid_v2_or_null(&piece_ref.piece_cid)
            .map(|p| p.raw_size)
            .filter(|_| origin == StreamOrigin::Piece)
            .or(if piece_ref.size > 0 { Some(piece_ref.size) } else { None });
        let pool = cache.stream_pool().clone();
        let spill = cache.spill().cloned();
        pool.set_cursor(&piece_ref.piece_cid, 0);
        Self {
            inner: Arc::new(Inner {
                cache,
                piece_ref,
                origin,
                block_size,
                pool,
                spill,
                block_locks: Mutex::new(HashMap::new()),
                prefetching: Mutex::new(HashMap::new()),
                discovery: OnceCell::new(),
                total: Mutex::new(total),
                subtree_hashes: Mutex::new(HashMap::new()),
                poisoned: Mutex::new(None),
                disk_bytes: OnceCell::new(),
                cursor_block: AtomicU64::new(0),
                managed_prefetch: AtomicBool::new(false),
                closed: AtomicBool::new(false),
            }),
        }
    }

    pub fn piece_cid(&self) -> &str {
        &self.inner.piece_ref.piece_cid
    }

    pub fn block_size(&self) -> u64 {
        self.inner.block_size
    }

    /// Disables standalone fire-and-forget waves when `ContentSession`'s cancellable Two-Zone
    /// Paced Prefetcher owns read-ahead for this stream.
    pub fn set_managed_prefetch(&self, managed: bool) {
        self.inner.managed_prefetch.store(managed, Ordering::SeqCst);
    }

    /// Fast non-blocking total length when already known (from `PieceCIDv2`, declared size, or probe).
    pub fn known_total_bytes_fast(&self) -> Option<u64> {
        *self.inner.total.lock().unwrap()
    }

    /// $O(1)$ non-blocking check whether block `idx` is already resident locally (RAM pool,
    /// disk spill, or full-piece local `DiskStore`). Never touches network or disk.
    pub fn is_block_cached(&self, idx: u64) -> bool {
        let cid = &self.inner.piece_ref.piece_cid;
        if self.inner.disk_bytes.get().is_some() {
            return true;
        }
        if self.inner.origin == StreamOrigin::Piece && self.inner.cache.exists(cid) {
            return true;
        }
        if self.inner.pool.contains(cid, idx) {
            return true;
        }
        if self.inner.origin == StreamOrigin::Piece {
            if let Some(spill) = &self.inner.spill {
                if spill.contains(cid, idx) {
                    return true;
                }
            }
        }
        false
    }

    pub fn block_count(&self, total: u64) -> u64 {
        total.div_ceil(self.inner.block_size).max(1)
    }

    fn block_len(&self, total: u64, idx: u64) -> usize {
        let start = idx * self.inner.block_size;
        (total - start).min(self.inner.block_size) as usize
    }

    async fn discovery(&self) -> Result<&Arc<LiveDiscovery>, FetchError> {
        self.inner
            .discovery
            .get_or_try_init(|| async {
                let live = match &self.inner.origin {
                    StreamOrigin::Piece => {
                        if !self.inner.piece_ref.provider_service_urls.is_empty() {
                            let ranked = self
                                .inner
                                .cache
                                .stats()
                                .rank_urls(&self.inner.piece_ref.provider_service_urls, 1_040_384);
                            LiveDiscovery::from_static(ranked)
                        } else {
                            self.inner.cache.registry().discover_providers_live(
                                self.inner.piece_ref.chain,
                                &self.inner.piece_ref.piece_cid,
                            )
                        }
                    }
                    StreamOrigin::IpfsRoot { .. } => {
                        let urls = if !self.inner.piece_ref.provider_service_urls.is_empty() {
                            self.inner.piece_ref.provider_service_urls.clone()
                        } else {
                            self.inner.cache.all_provider_urls(self.inner.piece_ref.chain).await
                        };
                        LiveDiscovery::from_static(urls)
                    }
                };
                let (urls, _) = live.wait_until_at_least(1).await;
                if urls.is_empty() {
                    Err(FetchError::Unavailable(format!(
                        "no storage providers serve {}",
                        self.inner.piece_ref.piece_cid
                    )))
                } else {
                    Ok(live)
                }
            })
            .await
    }

    fn url_for(&self, base: &str) -> String {
        let base = base.trim_end_matches('/');
        match &self.inner.origin {
            StreamOrigin::Piece => format!("{base}/piece/{}", self.inner.piece_ref.piece_cid),
            StreamOrigin::IpfsRoot { root_cid, raw } => {
                if *raw {
                    format!("{base}/ipfs/{root_cid}?format=raw")
                } else {
                    format!("{base}/ipfs/{root_cid}")
                }
            }
        }
    }

    /// Total length: from the `PieceCIDv2` / declared size, else a 1-byte
    /// ranged probe (`Content-Range` total) against the serving SPs.
    pub async fn total_bytes(&self) -> Result<u64, FetchError> {
        if self.inner.closed.load(Ordering::SeqCst) {
            return Err(FetchError::Cancelled);
        }
        if let Some(t) = *self.inner.total.lock().unwrap() {
            return Ok(t);
        }
        let disc = self.discovery().await?.clone();
        let mut tried = HashSet::new();
        let mut last: Option<FetchError> = None;
        loop {
            let (urls, done) = disc.wait_until_at_least(tried.len() + 1).await;
            let next_base = urls.iter().find(|u| !tried.contains(*u)).cloned();
            let Some(base) = next_base else {
                if done {
                    break;
                }
                continue;
            };
            tried.insert(base.clone());
            let url = self.url_for(&base);
            match self
                .inner
                .cache
                .remote()
                .fetch_range(&url, &self.inner.piece_ref.piece_cid, 0, 0, None)
                .await
            {
                Ok(f) => {
                    if let Some(t) = f.total {
                        *self.inner.total.lock().unwrap() = Some(t);
                        return Ok(t);
                    }
                    last = Some(FetchError::Http(format!("{url}: ranged probe named no total")));
                }
                Err(e) => last = Some(e),
            }
        }
        Err(last.unwrap_or_else(|| FetchError::Unavailable("could not learn stream length".into())))
    }

    fn pool_get(&self, idx: u64) -> Option<Arc<[u8]>> {
        self.inner.pool.get(&self.inner.piece_ref.piece_cid, idx)
    }

    async fn pool_put(&self, idx: u64, data: Arc<[u8]>) {
        let evicted = self
            .inner
            .pool
            .put(&self.inner.piece_ref.piece_cid, idx, data);
        if self.inner.origin == StreamOrigin::Piece {
            if let Some(spill) = &self.inner.spill {
                for (ev_piece, ev_idx, ev_data) in evicted {
                    spill.put_async(&ev_piece, ev_idx, ev_data).await;
                }
            }
        }
    }

    /// Bytes currently held in the on-disk spill cache (0 when disabled).
    pub fn spill_bytes(&self) -> u64 {
        self.inner.spill.as_ref().map(|s| s.used_bytes()).unwrap_or(0)
    }

    /// Bytes currently held in the shared RAM window for this piece (bounded by `ram_arena_max_bytes`).
    pub fn window_bytes(&self) -> usize {
        self.inner.pool.piece_bytes(&self.inner.piece_ref.piece_cid)
    }

    fn block_lock(&self, idx: u64) -> Arc<AsyncMutex<()>> {
        self.inner
            .block_locks
            .lock()
            .unwrap()
            .entry(idx)
            .or_insert_with(|| Arc::new(AsyncMutex::new(())))
            .clone()
    }

    fn check_healthy(&self) -> Result<(), FetchError> {
        if self.inner.closed.load(Ordering::SeqCst) {
            return Err(FetchError::Cancelled);
        }
        if let Some(msg) = self.inner.poisoned.lock().unwrap().clone() {
            return Err(FetchError::Integrity(msg));
        }
        Ok(())
    }

    async fn record_subtree(&self, total: u64, idx: u64, data: &Arc<[u8]>) -> Result<(), FetchError> {
        if self.inner.origin != StreamOrigin::Piece {
            return Ok(());
        }
        if self.inner.subtree_hashes.lock().unwrap().contains_key(&idx) {
            return Ok(());
        }
        let Some(parsed) = parse_piece_cid_v2_or_null(&self.inner.piece_ref.piece_cid) else {
            return Ok(());
        };
        let shift = self.inner.cache.config().logical_block_shift as u32;
        let natural = shift + 2;
        let count = self.block_count(total);
        let effective = if count == 1 && parsed.tree_height < natural {
            parsed.tree_height
        } else {
            natural
        };
        let hash = if data.len() >= 32 * 1024 {
            let buf = data.clone();
            tokio::task::spawn_blocking(move || compute_aligned_subtree_root(&buf, 0, buf.len(), effective))
                .await
                .map_err(|e| FetchError::Http(e.to_string()))?
        } else {
            compute_aligned_subtree_root(data, 0, data.len(), effective)
        };
        let all_hashes: Option<Vec<[u8; 32]>> = {
            let mut hashes = self.inner.subtree_hashes.lock().unwrap();
            hashes.insert(idx, hash);
            if hashes.len() as u64 == count {
                Some((0..count).map(|i| hashes[&i]).collect())
            } else {
                None
            }
        };
        let Some(mut level) = all_hashes else {
            return Ok(());
        };
        let mut height = effective;
        while height < parsed.tree_height {
            let mut next = Vec::with_capacity(level.len().div_ceil(2));
            for pair in level.chunks(2) {
                let right = if pair.len() == 2 {
                    pair[1]
                } else {
                    zero_tree_hash(height)
                };
                next.push(hash_pair(&pair[0], &right));
            }
            level = next;
            height += 1;
        }
        if level.len() == 1 && level[0] == parsed.expected_root {
            Ok(())
        } else {
            let msg = format!("PieceCIDv2 Merkle root mismatch for {}", parsed.cid);
            if let Some(spill) = &self.inner.spill {
                spill.remove_piece(&self.inner.piece_ref.piece_cid);
            }
            self.inner.pool.remove_piece(&self.inner.piece_ref.piece_cid);
            *self.inner.poisoned.lock().unwrap() = Some(msg.clone());
            Err(FetchError::Integrity(msg))
        }
    }

    async fn fetch_block_from_sps(
        &self,
        total: u64,
        idx: u64,
        priority: TransferPriority,
    ) -> Result<(Option<Arc<[u8]>>, Option<Vec<u8>>), FetchError> {
        let disc = self.discovery().await?.clone();
        let start = idx * self.inner.block_size;
        let expected = self.block_len(total, idx);
        let end = start + expected as u64 - 1;
        let _permit = self.inner.cache.scheduler().acquire(priority).await;
        self.check_healthy()?;

        let mut tried = HashSet::new();
        let mut last: Option<FetchError> = None;
        loop {
            self.check_healthy()?;
            let (urls, done) = disc.wait_until_at_least(tried.len() + 1).await;
            if urls.is_empty() && done {
                break;
            }
            let base = if !urls.is_empty() {
                let rotation = (idx as usize) % urls.len();
                (0..urls.len())
                    .map(|i| &urls[(rotation + i) % urls.len()])
                    .find(|u| !tried.contains(*u))
                    .cloned()
            } else {
                None
            };
            let Some(base) = base else {
                if done {
                    break;
                }
                continue;
            };
            tried.insert(base.clone());
            let url = self.url_for(&base);
            match self
                .inner
                .cache
                .remote()
                .fetch_range(&url, &self.inner.piece_ref.piece_cid, start, end, Some(total))
                .await
            {
                Ok(f) if f.whole => {
                    if f.bytes.len() as u64 != total {
                        last = Some(FetchError::Http(format!("{url}: whole body size mismatch")));
                        continue;
                    }
                    return Ok((None, Some(f.bytes)));
                }
                Ok(f) if f.bytes.len() == expected => {
                    return Ok((Some(Arc::from(f.bytes.into_boxed_slice())), None));
                }
                Ok(f) => {
                    last = Some(FetchError::Http(format!(
                        "{url}: range body {} bytes, expected {expected}",
                        f.bytes.len()
                    )));
                }
                Err(e) => last = Some(e),
            }
        }
        Err(last.unwrap_or_else(|| {
            FetchError::Unavailable(format!(
                "block {idx} of {} unavailable",
                self.inner.piece_ref.piece_cid
            ))
        }))
    }

    /// Ensures block `idx` is resident in the Hot RAM `SharedStreamPool` (reading back from
    /// `SpillCache` if previously spilled, otherwise fetching from SPs).
    pub async fn ensure_block_resident(
        &self,
        idx: u64,
        priority: TransferPriority,
    ) -> Result<(), FetchError> {
        self.check_healthy()?;
        if self.pool_get(idx).is_some() {
            return Ok(());
        }
        let lock = self.block_lock(idx);
        let _guard = lock.lock().await;
        self.check_healthy()?;
        if self.pool_get(idx).is_some() {
            return Ok(());
        }
        let total = self.total_bytes().await?;
        if let Some(spill) = &self.inner.spill {
            if let Some(data) = spill.get_async(&self.inner.piece_ref.piece_cid, idx).await {
                if data.len() == self.block_len(total, idx) {
                    self.record_subtree(total, idx, &data).await?;
                    self.pool_put(idx, data).await;
                    return Ok(());
                }
            }
        }
        let (single, whole) = self.fetch_block_from_sps(total, idx, priority).await?;
        if let Some(all) = whole {
            let n = self.block_count(total);
            for b in 0..n {
                let s = (b * self.inner.block_size) as usize;
                let chunk: Arc<[u8]> =
                    Arc::from(all[s..s + self.block_len(total, b)].to_vec().into_boxed_slice());
                self.record_subtree(total, b, &chunk).await?;
                self.pool_put(b, chunk).await;
            }
            return Ok(());
        }
        if let Some(block) = single {
            self.record_subtree(total, idx, &block).await?;
            self.pool_put(idx, block).await;
        }
        Ok(())
    }

    /// Zone 2 Direct-to-Spill fetch: ensures block `idx` is stored locally (either already in
    /// RAM/spill, or fetched with `Background` priority and written **directly** to `SpillCache`
    /// without inserting into or evicting from `SharedStreamPool` Hot RAM!).
    /// Returns `Ok(true)` if network I/O was performed, `Ok(false)` if already cached.
    pub async fn ensure_block_spilled(&self, idx: u64) -> Result<bool, FetchError> {
        self.check_healthy()?;
        if self.is_block_cached(idx) {
            return Ok(false);
        }
        let Some(spill) = self.inner.spill.clone() else {
            return Ok(false);
        };
        if self.inner.origin != StreamOrigin::Piece {
            return Ok(false);
        }
        let lock = self.block_lock(idx);
        let _guard = lock.lock().await;
        self.check_healthy()?;
        if self.is_block_cached(idx) {
            return Ok(false);
        }
        let total = self.total_bytes().await?;
        if idx >= self.block_count(total) {
            return Ok(false);
        }
        let (single, whole) = self
            .fetch_block_from_sps(total, idx, TransferPriority::Background)
            .await?;
        if let Some(all) = whole {
            let n = self.block_count(total);
            for b in 0..n {
                let s = (b * self.inner.block_size) as usize;
                let chunk: Arc<[u8]> =
                    Arc::from(all[s..s + self.block_len(total, b)].to_vec().into_boxed_slice());
                self.record_subtree(total, b, &chunk).await?;
                spill.put_async(&self.inner.piece_ref.piece_cid, b, chunk).await;
            }
            return Ok(true);
        }
        if let Some(block) = single {
            self.record_subtree(total, idx, &block).await?;
            spill.put_async(&self.inner.piece_ref.piece_cid, idx, block).await;
            return Ok(true);
        }
        Ok(false)
    }

    pub fn set_cursor_byte(&self, offset: u64, total: u64) {
        let nblocks = self.block_count(total);
        let blk = (offset / self.inner.block_size).min(nblocks.saturating_sub(1));
        let cur = self.inner.cursor_block.load(Ordering::SeqCst);
        // Ignore tail metadata probes (MP4 `moov`, MKV `Cues`, CAR tail `dag-pb` scan).
        let is_tail_probe = nblocks >= 8 && blk >= nblocks.saturating_sub(2) && cur < nblocks.saturating_sub(6);
        if !is_tail_probe {
            self.inner.cursor_block.store(blk, Ordering::SeqCst);
            self.inner.pool.set_cursor(&self.inner.piece_ref.piece_cid, blk);
            if let Some(spill) = &self.inner.spill {
                let max_lead_blocks = (256 * 1024 * 1024u64).div_ceil(self.inner.block_size);
                spill.set_protected_window(
                    &self.inner.piece_ref.piece_cid,
                    blk.saturating_sub(HOT_RAM_BEHIND_BLOCKS),
                    (blk + max_lead_blocks).min(nblocks),
                );
            }
        }
    }

    fn spawn_standalone_prefetch(&self, from: u64, count: u64) {
        if self.inner.managed_prefetch.load(Ordering::SeqCst) || self.inner.closed.load(Ordering::SeqCst) {
            return;
        }
        let Some(total) = *self.inner.total.lock().unwrap() else { return };
        let n = self.block_count(total);
        let capacity = ((self.inner.pool.cap_bytes() as u64) / self.inner.block_size).max(1);
        if capacity <= 1 {
            return;
        }
        let max_resident_and_inflight = capacity.saturating_sub(1).max(1);
        let wave = count.min(max_resident_and_inflight);
        for idx in from..(from + wave).min(n) {
            if self.inner.closed.load(Ordering::SeqCst) {
                break;
            }
            let resident = self.inner.pool.piece_block_count(&self.inner.piece_ref.piece_cid);
            let mut pf = self.inner.prefetching.lock().unwrap();
            pf.retain(|_, h| !h.is_finished());
            if resident + pf.len() as u64 >= capacity {
                break;
            }
            if pf.contains_key(&idx) || self.inner.pool.contains(&self.inner.piece_ref.piece_cid, idx) {
                continue;
            }
            let me = self.clone();
            let handle = tokio::spawn(async move {
                let _ = me.ensure_block_resident(idx, TransferPriority::Background).await;
                me.inner.prefetching.lock().unwrap().remove(&idx);
            });
            pf.insert(idx, handle);
        }
    }

    /// Positional streaming read. Only the covering blocks are fetched, and slice copy-out is zero-clone.
    pub async fn read_stream(&self, offset: u64, len: usize) -> Result<Vec<u8>, FetchError> {
        if len == 0 {
            return Ok(Vec::new());
        }
        self.check_healthy()?;
        // Small pieces already fully in persistent DiskStore stay local-first (no network).
        if self.inner.origin == StreamOrigin::Piece && self.inner.cache.exists(&self.inner.piece_ref.piece_cid) {
            let pref = self.inner.piece_ref.clone();
            let cache = self.inner.cache.clone();
            if let Ok(bytes) = self
                .inner
                .disk_bytes
                .get_or_try_init(|| async move {
                    cache
                        .get(&pref)
                        .await
                        .map(|v| Arc::<[u8]>::from(v.into_boxed_slice()))
                })
                .await
            {
                let total = bytes.len() as u64;
                *self.inner.total.lock().unwrap() = Some(total);
                if offset + len as u64 > total {
                    return Err(FetchError::Http(format!(
                        "read [{offset}, {}) exceeds length {total}",
                        offset + len as u64
                    )));
                }
                return Ok(bytes[offset as usize..offset as usize + len].to_vec());
            }
        }
        let total = self.total_bytes().await?;
        if offset + len as u64 > total {
            return Err(FetchError::Http(format!(
                "read [{offset}, {}) exceeds length {total}",
                offset + len as u64
            )));
        }
        self.set_cursor_byte(offset, total);
        let first = offset / self.inner.block_size;
        let last = (offset + len as u64 - 1) / self.inner.block_size;

        if first == last {
            self.ensure_block_resident(first, TransferPriority::Foreground).await?;
        } else {
            let mut fetches = Vec::with_capacity((last - first + 1) as usize);
            for idx in first..=last {
                let me = self.clone();
                fetches.push(tokio::spawn(async move {
                    me.ensure_block_resident(idx, TransferPriority::Foreground).await
                }));
            }
            for f in fetches {
                f.await.map_err(|e| FetchError::Http(e.to_string()))??;
            }
        }

        let mut out = vec![0u8; len];
        for idx in first..=last {
            let block = match self.pool_get(idx) {
                Some(b) => b,
                None => {
                    self.check_healthy()?;
                    self.ensure_block_resident(idx, TransferPriority::Foreground).await?;
                    self.pool_get(idx).ok_or_else(|| {
                        FetchError::Http(format!("streaming block {idx} evicted before use"))
                    })?
                }
            };
            let block_start = idx * self.inner.block_size;
            let from = offset.max(block_start);
            let to = (offset + len as u64).min(block_start + block.len() as u64);
            if to > from {
                out[(from - offset) as usize..(to - offset) as usize]
                    .copy_from_slice(&block[(from - block_start) as usize..(to - block_start) as usize]);
            }
        }
        self.set_cursor_byte((offset + len as u64).min(total.saturating_sub(1)), total);
        self.spawn_standalone_prefetch(last + 1, STANDALONE_PREFETCH_BLOCKS);
        Ok(out)
    }

    pub fn close(&self) {
        if self.inner.closed.swap(true, Ordering::SeqCst) {
            return;
        }
        for (_, h) in self.inner.prefetching.lock().unwrap().drain() {
            h.abort();
        }
        self.inner.pool.release_cursor(&self.inner.piece_ref.piece_cid);
        if let Some(spill) = &self.inner.spill {
            spill.clear_protected_window(&self.inner.piece_ref.piece_cid);
        }
    }
}

impl RangeSource for StreamingPiece {
    fn length(&self) -> crate::media::BoxFut<'_, Result<u64, FetchError>> {
        Box::pin(async move { self.total_bytes().await })
    }
    fn read_at(&self, offset: u64, len: usize) -> crate::media::BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move { self.read_stream(offset, len).await })
    }
}
