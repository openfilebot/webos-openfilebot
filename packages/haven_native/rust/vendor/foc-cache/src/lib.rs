pub mod bench;
pub mod block_map;
pub mod config;
pub mod content;
pub mod fbl_session;
pub mod fee;
pub mod lan;
pub mod media;
pub mod seekable;
pub mod registry;
pub mod remote;
pub mod routing;
pub mod scheduler;
pub mod stats;
pub mod store;
pub mod stream;

use config::{Config, PieceRef, SpaceInfo, StoragePolicy};
use registry::FilecoinRegistry;
use remote::{FetchError, RemoteStore};
use scheduler::{TransferControl, TransferScheduler};
use stats::EndpointStats;
use std::sync::Arc;
use store::{DiskStore, SparseArenaStore};

// Re-export priority under config path used by docs
pub use scheduler::TransferPriority;

pub struct FocCache {
    #[cfg(target_os = "linux")]
    discovery: std::sync::Mutex<Option<Arc<lan::discovery::Browser>>>,
    lan_epoch: tokio::sync::watch::Sender<()>,
    config: Config,
    stats: Arc<EndpointStats>,
    registry: Arc<FilecoinRegistry>,
    scheduler: Arc<TransferScheduler>,
    remote: RemoteStore,
    disk: Option<DiskStore>,
    arena: Arc<SparseArenaStore>,
    stream_pool: Arc<stream::SharedStreamPool>,
    spill: Option<Arc<stream::SpillCache>>,
}

impl FocCache {
    pub fn new(config: Config) -> Result<Self, String> {
        config.validate()?;
        let stats = Arc::new(EndpointStats::new());
        let registry = Arc::new(FilecoinRegistry::new(config.clone(), stats.clone()));
        let scheduler = Arc::new(TransferScheduler::new(config.max_global_streams, config.reserved_foreground_streams)?);
        let remote = RemoteStore::new(config.clone(), stats.clone(), registry.clone(), scheduler.clone());
        let disk = match (&config.cache_dir, config.storage_policy) {
            (_, StoragePolicy::MemoryOnly) => None,
            (Some(dir), _) => Some(DiskStore::open(dir, config.disk_quota_bytes, config.block_ttl)?),
            (None, _) => None,
        };
        let arena = Arc::new(SparseArenaStore::new(config.ram_arena_max_bytes));
        let stream_pool = stream::SharedStreamPool::new(config.ram_arena_max_bytes);
        let spill = config
            .cache_dir
            .as_ref()
            .and_then(|d| stream::SpillCache::open(d.join("stream-spill"), config.stream_disk_cache_bytes));
        Ok(Self {
            #[cfg(target_os = "linux")]
            discovery: Default::default(),
            lan_epoch: tokio::sync::watch::channel(()).0,
            config,
            stats,
            registry,
            scheduler,
            remote,
            disk,
            arena,
            stream_pool,
            spill,
        })
    }

    pub fn config(&self) -> &Config {
        &self.config
    }
    pub fn remote(&self) -> &RemoteStore {
        &self.remote
    }
    pub fn scheduler(&self) -> &Arc<TransferScheduler> {
        &self.scheduler
    }
    pub fn stream_pool(&self) -> &Arc<stream::SharedStreamPool> {
        &self.stream_pool
    }
    pub fn spill(&self) -> Option<&Arc<stream::SpillCache>> {
        self.spill.as_ref()
    }
    /// Ranked serving SP base URLs for a piece (explicit, else on-chain probe).
    pub async fn candidate_urls(&self, piece_ref: &PieceRef) -> Vec<String> {
        self.remote.candidate_urls(piece_ref).await
    }
    /// Every registered SP base URL (for `/ipfs/{root}` streaming, where no
    /// piece probe exists); range fetches fail over across the list.
    pub async fn all_provider_urls(&self, chain: config::FocChain) -> Vec<String> {
        self.registry
            .all_providers(chain)
            .await
            .into_iter()
            .map(|p| p.service_url)
            .collect()
    }
    pub fn stats(&self) -> &Arc<EndpointStats> {
        &self.stats
    }
    pub fn registry(&self) -> &Arc<FilecoinRegistry> {
        &self.registry
    }

    fn use_arena_for(&self, size: u64) -> bool {
        match self.config.storage_policy {
            StoragePolicy::MemoryOnly => true,
            StoragePolicy::Hybrid { max_disk_piece_bytes } => size > max_disk_piece_bytes || self.disk.is_none(),
            StoragePolicy::DiskFirst => self.disk.is_none(),
        }
    }

    pub fn exists(&self, piece_cid: &str) -> bool {
        self.disk.as_ref().map(|d| d.has_block(piece_cid)).unwrap_or(false)
    }

    pub fn cached_piece_cids(&self) -> Vec<String> {
        self.disk.as_ref().map(|d| d.cached_cids()).unwrap_or_default()
    }

    pub fn space(&self) -> SpaceInfo {
        self.disk
            .as_ref()
            .map(|d| d.space())
            .unwrap_or(SpaceInfo { total_pieces: 0, quota_max_bytes: self.config.disk_quota_bytes, quota_used_bytes: 0 })
    }

    pub fn remove(&self, piece_cid: &str) -> bool {
        self.arena.remove(piece_cid);
        self.disk.as_ref().map(|d| d.remove(piece_cid)).unwrap_or(false)
    }

    pub fn clear(&self) {
        if let Some(d) = &self.disk {
            d.clear();
        }
    }

    pub fn on_network_changed(&self) {
        #[cfg(target_os = "linux")]
        let mut discovery = self.discovery.lock().unwrap();
        self.lan_epoch.send_replace(());
        #[cfg(target_os = "linux")]
        {
            *discovery = None;
            drop(discovery);
        }
        self.stats.on_network_changed();
        self.registry.on_network_changed();
    }

    /// Local-only FBL residency, or None when not cached / not an FBL manifest.
    pub fn fbl_residency(&self, piece_cid: &str) -> Option<fbl_session::FblResidency> {
        let leaves = self.inspect_cached_manifest(piece_cid)?.1;
        let present = leaves.iter().filter(|l| self.exists(&l.piece_cid)).count();
        Some(if present == 0 {
            fbl_session::FblResidency::ManifestOnly
        } else if present == leaves.len() {
            fbl_session::FblResidency::Complete
        } else {
            fbl_session::FblResidency::Partial
        })
    }

    /// Declared FBL total from a cached manifest (hint only; never quota/accounting).
    pub fn declared_fbl_size(&self, piece_cid: &str) -> Option<u64> {
        let leaves = self.inspect_cached_manifest(piece_cid)?.1;
        Some(leaves.iter().map(|l| l.length).sum())
    }

    fn inspect_cached_manifest(
        &self,
        piece_cid: &str,
    ) -> Option<(Vec<u8>, Vec<foc_core::fbl::FblLeaf>)> {
        let bytes = self.disk.as_ref()?.peek_bytes(piece_cid)?;
        fbl_session::resolve_manifest(&bytes)
    }

    /// True when fully resident: single piece present, or FBL manifest + all leaves.
    pub fn has_complete_content(&self, piece_cid: &str) -> bool {
        if !self.exists(piece_cid) {
            return false;
        }
        match self.fbl_residency(piece_cid) {
            None | Some(fbl_session::FblResidency::Complete) => true,
            Some(_) => false,
        }
    }

    pub fn open_seekable(self: Arc<Self>, piece_ref: PieceRef) -> seekable::SeekablePiece {
        seekable::SeekablePiece::new(self, piece_ref)
    }

    pub async fn open_fbl_session(
        self: Arc<Self>,
        root_cid: Option<Vec<u8>>,
        manifest_ref: PieceRef,
        prefetch_in_background: bool,
    ) -> Result<Arc<fbl_session::FblSession>, FetchError> {
        fbl_session::FblSession::open(self, root_cid, manifest_ref, prefetch_in_background).await
    }

    /// Probe-and-open: None for legacy non-manifest pieces (cached manifest reused,
    /// oversized manifests rejected before parsing).
    pub async fn open_fbl_session_or_null(
        self: Arc<Self>,
        manifest_ref: PieceRef,
        max_manifest_bytes: u64,
        prefetch_in_background: bool,
    ) -> Option<Arc<fbl_session::FblSession>> {
        if manifest_ref.size > max_manifest_bytes && manifest_ref.size != 0 {
            return None;
        }
        // Cached-manifest fast path (no network beyond local-first get).
        let bytes = if self.exists(&manifest_ref.piece_cid) {
            match self.get(&manifest_ref).await {
                Ok(b) => b,
                Err(_) => return None,
            }
        } else {
            match self.get(&manifest_ref).await {
                Ok(b) => b,
                Err(_) => return None,
            }
        };
        if bytes.is_empty() || bytes.len() as u64 > max_manifest_bytes {
            return None;
        }
        let probe = &bytes[..bytes.len().min(64 * 1024)];
        if !foc_core::car::is_fbl_manifest_candidate_prefix(probe) && fbl_session::resolve_manifest(&bytes).is_none() {
            return None;
        }
        if fbl_session::resolve_manifest(&bytes).is_none() {
            return None;
        }
        fbl_session::FblSession::open(self, None, manifest_ref, prefetch_in_background)
            .await
            .ok()
    }

    /// Local-first get: disk hit returns immediately; otherwise fetch, verify, install.
    pub async fn get(&self, piece_ref: &PieceRef) -> Result<Vec<u8>, FetchError> {
        self.get_with_priority(piece_ref, TransferPriority::Foreground).await
    }

    /// Background warm-up (same path, Background priority).
    pub async fn fetch(&self, piece_ref: &PieceRef) -> Result<(), FetchError> {
        let _ = self.get_with_priority(piece_ref, TransferPriority::Background).await?;
        Ok(())
    }

    async fn get_with_priority(
        &self,
        piece_ref: &PieceRef,
        priority: TransferPriority,
    ) -> Result<Vec<u8>, FetchError> {
        // Local-first
        if let Some(disk) = &self.disk {
            if !self.use_arena_for(piece_ref.size) {
                if let Some(bytes) = disk.get(&piece_ref.piece_cid) {
                    // Verify cached bytes when required (fail-closed: corrupt cache is dropped)
                    if self.verify_cached(piece_ref, &bytes) {
                        return Ok(bytes);
                    } else {
                        disk.remove(&piece_ref.piece_cid);
                    }
                }
            }
        }
        let bytes = self.remote.fetch_piece(piece_ref, priority).await?;
        // Install
        if self.use_arena_for(bytes.len() as u64) {
            let block_size = self.config.logical_block_bytes() as usize;
            let nblocks = (bytes.len() + block_size - 1) / block_size.max(1);
            for i in 0..nblocks {
                let off = i * block_size;
                let end = (off + block_size).min(bytes.len());
                let _ = self.arena.put_block(&piece_ref.piece_cid, i, bytes[off..end].to_vec());
            }
        } else if let Some(disk) = &self.disk {
            disk.put(&piece_ref.piece_cid, &bytes).map_err(|e| FetchError::Http(e))?;
        }
        Ok(bytes)
    }

    fn verify_cached(&self, piece_ref: &PieceRef, bytes: &[u8]) -> bool {
        use config::PieceVerificationMode::*;
        match self.config.verification_mode {
            Off => true,
            Strict | WhenPieceCidV2 => match foc_core::piece_cid::parse_piece_cid_v2_or_null(&piece_ref.piece_cid) {
                Some(_) => foc_core::piece_cid::verify_bytes(&piece_ref.piece_cid, bytes).is_ok(),
                None => self.config.verification_mode == WhenPieceCidV2,
            },
        }
    }

    /// Positional read over local cache (SeekablePiece equivalent for cached pieces).
    pub async fn read_at(&self, piece_ref: &PieceRef, offset: u64, len: usize) -> Result<Vec<u8>, FetchError> {
        let all = self.get(piece_ref).await?;
        if offset as usize + len > all.len() {
            return Err(FetchError::Http(format!(
                "RangeOutOfBounds offset={offset} len={len} size={}",
                all.len()
            )));
        }
        Ok(all[offset as usize..offset as usize + len].to_vec())
    }

    /// Availability probe without downloading the body.
    pub async fn is_available(&self, piece_ref: &PieceRef) -> bool {
        if self.exists(&piece_ref.piece_cid) {
            return true;
        }
        if !piece_ref.provider_service_urls.is_empty() {
            return true;
        }
        self.registry
            .find_any_provider(piece_ref.chain, &piece_ref.piece_cid)
            .await
            .is_some()
    }

    pub fn new_control(&self, priority: TransferPriority) -> Arc<TransferControl> {
        TransferControl::new(priority)
    }
}
