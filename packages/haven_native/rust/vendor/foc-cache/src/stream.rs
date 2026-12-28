//! Streaming random access over multiple SPs: demand-driven, multiplexed
//! `Range` reads with a bounded in-memory window.
//!
//! Built for flash- and RAM-limited TVs. Unlike `SeekablePiece`/`FocCache::get`,
//! a read never downloads or materialises the whole piece: only the logical
//! blocks covering the read (plus a small read-ahead) are fetched, each block
//! is requested from a different serving SP where possible, and blocks are
//! evicted LRU once the window exceeds `Config::ram_arena_max_bytes`. Nothing
//! is written to disk here; small fully-cached pieces are served from the
//! existing disk cache, and large pieces leave no file behind.
//!
//! Integrity: every fetched block is header-validated (`206 Content-Range`,
//! no poison `Content-Type`/`Content-Encoding`) and its FRC-0069 aligned
//! subtree hash is recorded. Once every block's subtree hash is known the
//! piece root is reconstructed and compared with the `PieceCIDv2`
//! commitment; a mismatch poisons the stream and fails all further reads.
//! As with `SeekablePiece`, bytes served before the root check completes are
//! not yet whole-piece verified.

use crate::config::PieceRef;
use crate::media::RangeSource;
use crate::remote::FetchError;
use crate::FocCache;
use foc_core::piece_cid::{
    compute_aligned_subtree_root, hash_pair, parse_piece_cid_v2_or_null, zero_tree_hash,
};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use tokio::sync::{Mutex as AsyncMutex, OnceCell};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamOrigin {
    /// Direct SP `/piece/{pieceCid}` (primary FOC path; never the CDN).
    Piece,
    /// SP `/ipfs/{rootCid}` for files published in the clear.
    IpfsRoot { root_cid: String, raw: bool },
}

/// Small bounded disk spill for sealed streaming blocks evicted from RAM.
/// Read-ahead blocks land here instead of being dropped, so a slow SP is not
/// re-asked for bytes the TV already fetched. LRU-evicted at `cap` bytes,
/// keyed per piece; never holds decrypted (FEE plaintext) bytes — callers
/// only spill raw piece blocks.
struct SpillCache {
    dir: std::path::PathBuf,
    cap: u64,
    entries: Mutex<HashMap<String, (u64, u64)>>, // key -> (size, last access tick)
    used: Mutex<u64>,
    tick: Mutex<u64>,
}

impl SpillCache {
    fn open(dir: std::path::PathBuf, cap: u64) -> Option<Arc<Self>> {
        if cap == 0 || std::fs::create_dir_all(&dir).is_err() {
            return None;
        }
        let spill = Arc::new(Self {
            dir,
            cap,
            entries: Mutex::new(HashMap::new()),
            used: Mutex::new(0),
            tick: Mutex::new(0),
        });
        // Re-register blocks a previous run left behind (still bounded).
        if let Ok(read) = std::fs::read_dir(&spill.dir) {
            for entry in read.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if let Ok(meta) = entry.metadata() {
                    if meta.is_file() {
                        *spill.used.lock().unwrap() += meta.len();
                        let tick = spill.next_tick();
                        spill.entries.lock().unwrap().insert(name, (meta.len(), tick));
                    }
                }
            }
        }
        spill.evict(None);
        Some(spill)
    }

    fn next_tick(&self) -> u64 {
        let mut t = self.tick.lock().unwrap();
        *t += 1;
        *t
    }

    fn key(piece: &str, idx: u64) -> String {
        let safe: String = piece.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
        format!("{safe}-{idx}")
    }

    fn get(&self, piece: &str, idx: u64) -> Option<Vec<u8>> {
        let key = Self::key(piece, idx);
        let data = std::fs::read(self.dir.join(&key)).ok()?;
        let tick = self.next_tick();
        if let Some(e) = self.entries.lock().unwrap().get_mut(&key) {
            e.1 = tick;
        }
        Some(data)
    }

    fn put(&self, piece: &str, idx: u64, data: &[u8]) {
        if data.len() as u64 > self.cap {
            return;
        }
        let key = Self::key(piece, idx);
        let tmp = self.dir.join(format!("{key}.tmp-{}", std::process::id()));
        if std::fs::write(&tmp, data).is_err() || std::fs::rename(&tmp, self.dir.join(&key)).is_err() {
            let _ = std::fs::remove_file(&tmp);
            return;
        }
        let tick = self.next_tick();
        let mut entries = self.entries.lock().unwrap();
        let mut used = self.used.lock().unwrap();
        if let Some((old, _)) = entries.insert(key.clone(), (data.len() as u64, tick)) {
            *used -= old;
        }
        *used += data.len() as u64;
        drop(entries);
        drop(used);
        self.evict(Some(&key));
    }

    fn evict(&self, keep: Option<&str>) {
        loop {
            let victim = {
                let entries = self.entries.lock().unwrap();
                if *self.used.lock().unwrap() <= self.cap {
                    return;
                }
                entries
                    .iter()
                    .filter(|(k, _)| Some(k.as_str()) != keep)
                    .min_by_key(|(_, (_, tick))| *tick)
                    .map(|(k, (size, _))| (k.clone(), *size))
            };
            let Some((key, size)) = victim else { return };
            let _ = std::fs::remove_file(self.dir.join(&key));
            self.entries.lock().unwrap().remove(&key);
            *self.used.lock().unwrap() -= size;
        }
    }

    fn remove_piece(&self, piece: &str) {
        let prefix = format!("{}-", Self::key(piece, 0).rsplit_once('-').unwrap().0);
        let keys: Vec<String> = self
            .entries
            .lock()
            .unwrap()
            .keys()
            .filter(|k| k.starts_with(&prefix))
            .cloned()
            .collect();
        for key in keys {
            if let Some((size, _)) = self.entries.lock().unwrap().remove(&key) {
                *self.used.lock().unwrap() -= size;
            }
            let _ = std::fs::remove_file(self.dir.join(&key));
        }
    }

    fn used_bytes(&self) -> u64 {
        *self.used.lock().unwrap()
    }
}

struct Window {
    blocks: HashMap<u64, Vec<u8>>,
    order: VecDeque<u64>,
    bytes: usize,
}

/// Blocks fetched ahead of each demand read, in parallel across SPs.
/// Callers (e.g. the Dart media pump) read strictly sequentially and the
/// FFI read blocks their thread, so this wave is what overlaps SP latency:
/// at the default ~1 MiB block size, 16 blocks keep ~16 Range requests in
/// flight instead of 1-3, at a bounded ~16 MiB of extra window pressure
/// (evicted blocks spill to disk rather than being dropped).
const PREFETCH_BLOCKS: u64 = 16;

struct Inner {
    cache: Arc<FocCache>,
    piece_ref: PieceRef,
    origin: StreamOrigin,
    block_size: u64,
    window_cap: usize,
    window: Mutex<Window>,
    block_locks: Mutex<HashMap<u64, Arc<AsyncMutex<()>>>>,
    prefetching: Mutex<HashSet<u64>>,
    urls: OnceCell<Vec<String>>,
    total: Mutex<Option<u64>>,
    subtree_hashes: Mutex<HashMap<u64, [u8; 32]>>,
    poisoned: Mutex<Option<String>>,
    disk_bytes: OnceCell<Vec<u8>>,
    spill: Option<Arc<SpillCache>>,
}

/// A streaming, multi-SP random-access source. Clones share one window.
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
        let config = cache.config().clone();
        let block_size = config.logical_block_bytes().max(1);
        let total = parse_piece_cid_v2_or_null(&piece_ref.piece_cid)
            .map(|p| p.raw_size)
            .filter(|_| origin == StreamOrigin::Piece)
            .or(if piece_ref.size > 0 { Some(piece_ref.size) } else { None });
        Self {
            inner: Arc::new(Inner {
                cache,
                piece_ref,
                origin,
                block_size,
                window_cap: (config.ram_arena_max_bytes as u64).max(block_size) as usize,
                window: Mutex::new(Window { blocks: HashMap::new(), order: VecDeque::new(), bytes: 0 }),
                block_locks: Mutex::new(HashMap::new()),
                prefetching: Mutex::new(HashSet::new()),
                urls: OnceCell::new(),
                total: Mutex::new(total),
                subtree_hashes: Mutex::new(HashMap::new()),
                poisoned: Mutex::new(None),
                disk_bytes: OnceCell::new(),
                spill: config
                    .cache_dir
                    .as_ref()
                    .and_then(|d| SpillCache::open(d.join("stream-spill"), config.stream_disk_cache_bytes)),
            }),
        }
    }

    fn block_count(&self, total: u64) -> u64 {
        total.div_ceil(self.inner.block_size).max(1)
    }

    fn block_len(&self, total: u64, idx: u64) -> usize {
        let start = idx * self.inner.block_size;
        (total - start).min(self.inner.block_size) as usize
    }

    async fn urls(&self) -> Result<&Vec<String>, FetchError> {
        self.inner
            .urls
            .get_or_try_init(|| async {
                let urls = match &self.inner.origin {
                    StreamOrigin::Piece => self.inner.cache.candidate_urls(&self.inner.piece_ref).await,
                    StreamOrigin::IpfsRoot { .. } => {
                        if !self.inner.piece_ref.provider_service_urls.is_empty() {
                            self.inner.piece_ref.provider_service_urls.clone()
                        } else {
                            self.inner.cache.all_provider_urls(self.inner.piece_ref.chain).await
                        }
                    }
                };
                if urls.is_empty() {
                    Err(FetchError::Unavailable(format!(
                        "no storage providers serve {}",
                        self.inner.piece_ref.piece_cid
                    )))
                } else {
                    Ok(urls)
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

    /// Total length: from the PieceCIDv2 / declared size, else a 1-byte
    /// ranged probe (`Content-Range` total) against the serving SPs.
    pub async fn total_bytes(&self) -> Result<u64, FetchError> {
        if let Some(t) = *self.inner.total.lock().unwrap() {
            return Ok(t);
        }
        let urls = self.urls().await?.clone();
        let mut last: Option<FetchError> = None;
        for base in &urls {
            let url = self.url_for(base);
            match self.inner.cache.remote().fetch_range(&url, &self.inner.piece_ref.piece_cid, 0, 0, None).await {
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

    fn window_get(&self, idx: u64) -> Option<Vec<u8>> {
        let mut w = self.inner.window.lock().unwrap();
        let data = w.blocks.get(&idx)?.clone();
        w.order.retain(|b| *b != idx);
        w.order.push_back(idx);
        Some(data)
    }

    fn window_put(&self, idx: u64, data: Vec<u8>) {
        let mut spilled: Vec<(u64, Vec<u8>)> = Vec::new();
        {
            let mut w = self.inner.window.lock().unwrap();
            if let Some(old) = w.blocks.insert(idx, data.clone()) {
                w.bytes -= old.len();
                w.order.retain(|b| *b != idx);
            }
            w.bytes += data.len();
            w.order.push_back(idx);
            while w.bytes > self.inner.window_cap {
                let Some(oldest) = w.order.pop_front() else { break };
                if oldest == idx {
                    w.order.push_back(oldest);
                    break;
                }
                if let Some(evicted) = w.blocks.remove(&oldest) {
                    w.bytes -= evicted.len();
                    spilled.push((oldest, evicted));
                }
            }
        }
        // RAM overflow spills sealed piece blocks to the small disk cache
        // instead of dropping read-ahead the TV already paid to fetch.
        if self.inner.origin == StreamOrigin::Piece {
            if let Some(spill) = &self.inner.spill {
                for (oldest, evicted) in spilled {
                    spill.put(&self.inner.piece_ref.piece_cid, oldest, &evicted);
                }
            }
        }
    }

    /// Bytes currently held in the on-disk spill cache (0 when disabled).
    pub fn spill_bytes(&self) -> u64 {
        self.inner.spill.as_ref().map(|s| s.used_bytes()).unwrap_or(0)
    }

    /// Bytes currently held in the streaming window (bounded; for tests/ops).
    pub fn window_bytes(&self) -> usize {
        self.inner.window.lock().unwrap().bytes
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

    fn check_poisoned(&self) -> Result<(), FetchError> {
        if let Some(msg) = self.inner.poisoned.lock().unwrap().clone() {
            return Err(FetchError::Integrity(msg));
        }
        Ok(())
    }

    fn record_subtree(&self, total: u64, idx: u64, data: &[u8]) -> Result<(), FetchError> {
        if self.inner.origin != StreamOrigin::Piece {
            return Ok(());
        }
        let Some(parsed) = parse_piece_cid_v2_or_null(&self.inner.piece_ref.piece_cid) else {
            return Ok(());
        };
        let shift = self.inner.cache.config().logical_block_shift as u32;
        let natural = shift + 2;
        let count = self.block_count(total);
        let effective = if count == 1 && parsed.tree_height < natural { parsed.tree_height } else { natural };
        let hash = compute_aligned_subtree_root(data, 0, data.len(), effective);
        let mut hashes = self.inner.subtree_hashes.lock().unwrap();
        hashes.insert(idx, hash);
        if hashes.len() as u64 != count {
            return Ok(());
        }
        // Fold subtree hashes up to the piece root.
        let mut level: Vec<[u8; 32]> = (0..count).map(|i| hashes[&i]).collect();
        let mut height = effective;
        while height < parsed.tree_height {
            let mut next = Vec::with_capacity(level.len().div_ceil(2));
            for pair in level.chunks(2) {
                let right = if pair.len() == 2 { pair[1] } else { zero_tree_hash(height) };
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
            *self.inner.poisoned.lock().unwrap() = Some(msg.clone());
            self.inner.window.lock().unwrap().blocks.clear();
            self.inner.window.lock().unwrap().bytes = 0;
            self.inner.window.lock().unwrap().order.clear();
            Err(FetchError::Integrity(msg))
        }
    }

    async fn ensure_block(&self, idx: u64) -> Result<(), FetchError> {
        if self.window_get(idx).is_some() {
            return Ok(());
        }
        let lock = self.block_lock(idx);
        let _guard = lock.lock().await;
        if self.window_get(idx).is_some() {
            return Ok(());
        }
        self.check_poisoned()?;
        let total = self.total_bytes().await?;
        // Disk spill hit: no network, but re-run subtree accounting so a
        // block spilled by an earlier stream still counts toward the root.
        if let Some(spill) = &self.inner.spill {
            if let Some(data) = spill.get(&self.inner.piece_ref.piece_cid, idx) {
                if data.len() == self.block_len(total, idx) {
                    self.record_subtree(total, idx, &data)?;
                    self.window_put(idx, data);
                    return Ok(());
                }
            }
        }
        let urls = self.urls().await?.clone();
        let start = idx * self.inner.block_size;
        let expected = self.block_len(total, idx);
        let end = start + expected as u64 - 1;
        // Rotate the starting SP per block so concurrent blocks multiplex
        // across providers instead of pinning to the first responder.
        let rotation = (idx as usize) % urls.len();
        let mut last: Option<FetchError> = None;
        for i in 0..urls.len() {
            let base = &urls[(rotation + i) % urls.len()];
            let url = self.url_for(base);
            match self
                .inner
                .cache
                .remote()
                .fetch_range(&url, &self.inner.piece_ref.piece_cid, start, end, Some(total))
                .await
            {
                Ok(f) if f.whole => {
                    // SP ignored Range and sent the whole object: split it
                    // into window blocks rather than failing the stream.
                    if f.bytes.len() as u64 != total {
                        last = Some(FetchError::Http(format!("{url}: whole body size mismatch")));
                        continue;
                    }
                    let n = self.block_count(total);
                    for b in 0..n {
                        let s = (b * self.inner.block_size) as usize;
                        let chunk = f.bytes[s..s + self.block_len(total, b)].to_vec();
                        self.record_subtree(total, b, &chunk)?;
                        self.window_put(b, chunk);
                    }
                    return Ok(());
                }
                Ok(f) if f.bytes.len() == expected => {
                    self.record_subtree(total, idx, &f.bytes)?;
                    self.window_put(idx, f.bytes);
                    return Ok(());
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
            FetchError::Unavailable(format!("block {idx} of {} unavailable", self.inner.piece_ref.piece_cid))
        }))
    }

    fn spawn_prefetch(&self, from: u64, count: u64) {
        let total = *self.inner.total.lock().unwrap();
        let Some(total) = total else { return };
        let n = self.block_count(total);
        // Read-ahead that cannot stay resident only evicts demand blocks
        // (they spill to disk, but a block evicted before its read copies
        // it out fails that read), so never fetch past the window's room.
        let capacity = (self.inner.window_cap as u64 / self.inner.block_size).max(1);
        for idx in from..(from + count).min(n) {
            let resident = self.inner.window.lock().unwrap().blocks.len() as u64;
            let in_flight = self.inner.prefetching.lock().unwrap().len() as u64;
            if resident + in_flight >= capacity {
                break;
            }
            if self.inner.window.lock().unwrap().blocks.contains_key(&idx) {
                continue;
            }
            // Every demand read re-offers the whole wave; without this set,
            // reads arriving while a wave is still fetching would queue a
            // duplicate task per block behind its block lock.
            if !self.inner.prefetching.lock().unwrap().insert(idx) {
                continue;
            }
            let me = self.clone();
            tokio::spawn(async move {
                let _ = me.ensure_block(idx).await;
                me.inner.prefetching.lock().unwrap().remove(&idx);
            });
        }
    }

    /// Positional streaming read. Only the covering blocks are fetched.
    pub async fn read_stream(&self, offset: u64, len: usize) -> Result<Vec<u8>, FetchError> {
        if len == 0 {
            return Ok(Vec::new());
        }
        self.check_poisoned()?;
        // Small pieces already fully on disk stay local-first (no network).
        if self.inner.origin == StreamOrigin::Piece && self.inner.cache.exists(&self.inner.piece_ref.piece_cid) {
            let pref = self.inner.piece_ref.clone();
            let cache = self.inner.cache.clone();
            if let Ok(bytes) = self
                .inner
                .disk_bytes
                .get_or_try_init(|| async move { cache.get(&pref).await })
                .await
            {
                let total = bytes.len() as u64;
                *self.inner.total.lock().unwrap() = Some(total);
                if offset + len as u64 > total {
                    return Err(FetchError::Http(format!("read [{offset}, {}) exceeds length {total}", offset + len as u64)));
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
        let first = offset / self.inner.block_size;
        let last = (offset + len as u64 - 1) / self.inner.block_size;
        // Fetch every covering block concurrently; per-block SP rotation in
        // `ensure_block` spreads those fetches across the serving providers.
        let mut fetches = Vec::new();
        for idx in first..=last {
            let me = self.clone();
            fetches.push(tokio::spawn(async move { me.ensure_block(idx).await }));
        }
        for f in fetches {
            f.await.map_err(|e| FetchError::Http(e.to_string()))??;
        }
        let mut out = vec![0u8; len];
        for idx in first..=last {
            // A concurrent prefetch wave can evict (or, on a Merkle-root
            // mismatch, clear) a block between its demand fetch and this
            // copy-out. Re-check poison, refetch once, and only then fail.
            let block = match self.window_get(idx) {
                Some(b) => b,
                None => {
                    self.check_poisoned()?;
                    self.ensure_block(idx).await?;
                    self.window_get(idx).ok_or_else(|| {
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
        self.spawn_prefetch(last + 1, PREFETCH_BLOCKS);
        Ok(out)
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
