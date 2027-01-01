use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::time::Duration;

use foc_core::eip55::to_checksum_address;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CdnPolicy {
    Disabled,
    FallbackOnly,
    LatencyAssist,
    BulkAllowed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PieceVerificationMode {
    Strict,
    WhenPieceCidV2,
    Off,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum FocChain {
    Mainnet,
    Calibration,
}

impl FocChain {
    pub fn registry_address(&self) -> &'static str {
        match self {
            FocChain::Mainnet => "0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB",
            FocChain::Calibration => "0x839e5c9988e4e9977d40708d0094103c0839Ac9D",
        }
    }
    pub fn rpc_url(&self) -> &'static str {
        match self {
            FocChain::Mainnet => "https://api.node.glif.io/rpc/v1",
            FocChain::Calibration => "https://api.calibration.node.glif.io/rpc/v1",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PieceRef {
    pub piece_cid: String,
    pub size: u64,
    pub provider_service_urls: Vec<String>,
    pub wallet_address: Option<String>,
    #[serde(default)]
    pub cdn_enabled: bool,
    #[serde(default = "default_chain")]
    pub chain: FocChain,
    #[serde(default)]
    pub ipfs_indexed: bool,
    pub unix_fs_root: Option<String>,
    #[serde(default = "default_gateways")]
    pub trustless_gateways: Vec<String>,
}

fn default_chain() -> FocChain {
    FocChain::Mainnet
}
fn default_gateways() -> Vec<String> {
    vec![
        "https://trustless-gateway.link".to_string(),
        "https://ipfs.io".to_string(),
    ]
}

impl PieceRef {
    pub fn new(piece_cid: String, size: u64, provider_service_urls: Vec<String>) -> Self {
        Self {
            piece_cid,
            size,
            provider_service_urls,
            wallet_address: None,
            cdn_enabled: false,
            chain: FocChain::Mainnet,
            ipfs_indexed: false,
            unix_fs_root: None,
            trustless_gateways: default_gateways(),
        }
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.piece_cid.trim().is_empty() {
            return Err("pieceCid must not be blank".into());
        }
        if self.cdn_enabled && self.wallet_address.as_deref().unwrap_or("").trim().is_empty() {
            return Err("cdnEnabled requires walletAddress to build the FilBeam per-account subdomain".into());
        }
        Ok(())
    }

    /// Full FilBeam URL, or None if CDN disabled / wallet missing.
    pub fn fil_beam_url(&self) -> Option<String> {
        if !self.cdn_enabled {
            return None;
        }
        let addr = to_checksum_address(self.wallet_address.as_deref()?).ok()?;
        let host = match self.chain {
            FocChain::Mainnet => format!("{addr}.filbeam.io"),
            FocChain::Calibration => format!("{addr}.calibration.filbeam.io"),
        };
        Some(format!("https://{host}/{}", self.piece_cid))
    }

    /// Test seam: override FilBeam base URL (mirrors Kotlin `FilBeamEndpoints`).
    pub fn fil_beam_url_with_override(&self, override_base: Option<&str>) -> Option<String> {
        if !self.cdn_enabled {
            return None;
        }
        if let Some(base) = override_base {
            return Some(format!("{}/{}", base.trim_end_matches('/'), self.piece_cid));
        }
        self.fil_beam_url()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StoragePolicy {
    DiskFirst,
    Hybrid { max_disk_piece_bytes: u64 },
    MemoryOnly,
}

#[derive(Debug, Clone, Copy)]
pub struct AutoQuota {
    pub min_bytes: u64,
    pub max_bytes: u64,
}

impl AutoQuota {
    /// `1/2 free + used`, clamped to `[min_bytes, max_bytes]` (mirrors Android AutoQuota).
    pub fn resolve(&self, free_bytes: u64, used_bytes: u64) -> u64 {
        let target = free_bytes / 2 + used_bytes;
        target.clamp(self.min_bytes, self.max_bytes)
    }
}

#[derive(Debug, Clone)]
pub struct Config {
    pub cache_dir: Option<PathBuf>,
    pub storage_policy: StoragePolicy,
    pub disk_quota_bytes: u64,
    pub auto_quota: Option<AutoQuota>,
    pub ram_arena_max_bytes: usize,
    /// Bounded on-disk spill for streamed blocks evicted from the RAM window
    /// (prefetch read-ahead on TVs). 0 disables spill. Sealed piece blocks
    /// only; decrypted plaintext is never written here.
    pub stream_disk_cache_bytes: u64,
    pub block_ttl: Duration,
    pub chunk_size: usize,
    pub connect_timeout: Duration,
    pub read_idle_timeout: Duration,
    pub fetch_timeout: Duration,
    pub max_parallel_fetches: usize,
    pub hedge_delay: Duration,
    pub enable_provider_lookup: bool,
    pub routing_endpoint: String,
    pub routing_timeout: Duration,
    pub enable_chain_provider_resolution: bool,
    pub registry_cache_ttl: Duration,
    pub probe_timeout: Duration,
    pub probe_concurrency: usize,
    pub piece_resolution_ttl: Duration,
    pub negative_piece_resolution_ttl: Duration,
    pub verification_mode: PieceVerificationMode,
    pub cdn_policy: CdnPolicy,
    pub cdn_latency_assist_delay: Duration,
    pub max_global_streams: usize,
    pub reserved_foreground_streams: usize,
    pub enable_multi_source: bool,
    pub min_stripe_bytes: u64,
    pub logical_block_shift: u8,
    pub initial_active_streams: usize,
    pub max_streams_per_piece: usize,
    pub max_streams_per_provider: usize,
    pub split_benefit_margin: Duration,
    pub stall_timeout: Duration,
    pub max_duplicate_byte_fraction: f64,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            cache_dir: None,
            storage_policy: StoragePolicy::DiskFirst,
            disk_quota_bytes: 20 * 1024 * 1024 * 1024,
            auto_quota: None,
            ram_arena_max_bytes: 64 * 1024 * 1024,
            stream_disk_cache_bytes: 32 * 1024 * 1024,
            block_ttl: Duration::from_secs(30 * 24 * 3600),
            chunk_size: 64 * 1024,
            connect_timeout: Duration::from_secs(12),
            read_idle_timeout: Duration::from_secs(20),
            fetch_timeout: Duration::from_secs(30),
            max_parallel_fetches: 3,
            hedge_delay: Duration::from_millis(200),
            enable_provider_lookup: true,
            routing_endpoint: "https://delegated-ipfs.dev".to_string(),
            routing_timeout: Duration::from_secs(10),
            enable_chain_provider_resolution: true,
            registry_cache_ttl: Duration::from_secs(7 * 24 * 3600),
            probe_timeout: Duration::from_secs(8),
            probe_concurrency: 16,
            piece_resolution_ttl: Duration::from_secs(5 * 60),
            negative_piece_resolution_ttl: Duration::from_secs(30),
            verification_mode: PieceVerificationMode::Strict,
            cdn_policy: CdnPolicy::FallbackOnly,
            cdn_latency_assist_delay: Duration::from_millis(500),
            max_global_streams: 12,
            reserved_foreground_streams: 2,
            enable_multi_source: true,
            min_stripe_bytes: 1_040_384,
            logical_block_shift: 13,
            initial_active_streams: 4,
            max_streams_per_piece: 12,
            max_streams_per_provider: 3,
            split_benefit_margin: Duration::from_millis(100),
            stall_timeout: Duration::from_secs(2),
            max_duplicate_byte_fraction: 0.05,
        }
    }
}

impl Config {
    pub fn desktop_or_mobile(cache_dir: PathBuf) -> Self {
        Self {
            cache_dir: Some(cache_dir),
            storage_policy: StoragePolicy::DiskFirst,
            disk_quota_bytes: 20 * 1024 * 1024 * 1024,
            max_global_streams: 12,
            verification_mode: PieceVerificationMode::Strict,
            cdn_policy: CdnPolicy::FallbackOnly,
            ..Default::default()
        }
    }

    pub fn smart_tv(cache_dir: PathBuf) -> Self {
        // Current TVs have storage to spare: the sealed spill gets a quarter
        // of the free space (capped), so a slow connection can bank a long
        // playback lead on flash. Without a free-space reading, assume a
        // capable TV rather than a constrained one.
        let stream_disk_cache_bytes = free_bytes_at(&cache_dir)
            .map(stream_spill_bytes_for_free)
            .unwrap_or(2 * 1024 * 1024 * 1024);
        Self {
            cache_dir: Some(cache_dir),
            storage_policy: StoragePolicy::Hybrid { max_disk_piece_bytes: 16 * 1024 * 1024 },
            disk_quota_bytes: 256 * 1024 * 1024,
            // Global shared block pool across all open streams/FBL leaves (no Dart double-buffer).
            ram_arena_max_bytes: 64 * 1024 * 1024,
            stream_disk_cache_bytes,
            verification_mode: PieceVerificationMode::WhenPieceCidV2,
            // TVs never use the metered FilBeam CDN: direct SPs only.
            cdn_policy: CdnPolicy::Disabled,
            max_global_streams: 8,
            max_streams_per_piece: 8,
            ..Default::default()
        }
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.disk_quota_bytes == 0 {
            return Err("disk_quota_bytes must be > 0".into());
        }
        if self.chunk_size == 0 {
            return Err("chunkSize must be > 0".into());
        }
        if self.max_parallel_fetches < 1 {
            return Err("maxParallelFetches must be >= 1".into());
        }
        if self.probe_concurrency < 1 {
            return Err("probeConcurrency must be >= 1".into());
        }
        if self.max_global_streams < 1 {
            return Err("maxGlobalStreams must be >= 1".into());
        }
        if self.reserved_foreground_streams >= self.max_global_streams {
            return Err(format!(
                "reservedForegroundStreams ({}) must be in 0..maxGlobalStreams ({})",
                self.reserved_foreground_streams, self.max_global_streams
            ));
        }
        if self.min_stripe_bytes < 1 {
            return Err("minStripeBytes must be >= 1".into());
        }
        if self.logical_block_shift > 14 {
            return Err(format!("logicalBlockShift ({}) must be in 0..=14", self.logical_block_shift));
        }
        if self.initial_active_streams < 1 || self.max_streams_per_piece < 1 || self.max_streams_per_provider < 1 {
            return Err("stream counts must be >= 1".into());
        }
        if self.stall_timeout.is_zero() {
            return Err("stallTimeout must be > 0".into());
        }
        if !(0.0..=1.0).contains(&self.max_duplicate_byte_fraction) {
            return Err(format!(
                "maxDuplicateByteFraction ({}) must be in 0.0..=1.0",
                self.max_duplicate_byte_fraction
            ));
        }
        Ok(())
    }

    pub fn logical_block_bytes(&self) -> u64 {
        127u64 * (1u64 << self.logical_block_shift)
    }
}

/// How much sealed stream spill a TV with `free_bytes` of free storage
/// gets: a quarter of what is free, capped at 4 GiB. The spill is temporary
/// and LRU-evicted, so this never fills the disk — but it must stay well
/// clear of full, because the TV needs room of its own.
fn stream_spill_bytes_for_free(free_bytes: u64) -> u64 {
    const MAX_SPILL: u64 = 4 * 1024 * 1024 * 1024;
    (free_bytes / 4).min(MAX_SPILL)
}

/// Free bytes on the filesystem holding `path`, walking up to the nearest
/// existing ancestor because the cache directory may not exist yet.
#[cfg(unix)]
fn free_bytes_at(path: &std::path::Path) -> Option<u64> {
    let mut dir = if path.exists() { Some(path) } else { path.ancestors().find(|a| a.exists()) };
    while let Some(d) = dir {
        if let Ok(c) = std::ffi::CString::new(d.as_os_str().as_encoded_bytes()) {
            let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
            if unsafe { libc::statvfs(c.as_ptr(), &mut stat) } == 0 {
                // Both fields can be 32-bit on embedded Linux. Widen before multiplying.
                return Some((stat.f_bavail as u64).saturating_mul(stat.f_frsize as u64));
            }
        }
        dir = d.parent();
    }
    None
}

#[cfg(not(unix))]
fn free_bytes_at(_path: &std::path::Path) -> Option<u64> {
    None
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpaceInfo {
    pub total_pieces: u64,
    pub quota_max_bytes: u64,
    pub quota_used_bytes: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn beam_url_checksums() {
        let mut r = PieceRef::new("bafkzcibtest".into(), 10, vec![]);
        assert!(r.fil_beam_url().is_none());
        r.cdn_enabled = true;
        r.wallet_address = Some("0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed".into());
        let url = r.fil_beam_url().unwrap();
        assert!(url.contains("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"), "url={url}");
        assert!(url.ends_with("/bafkzcibtest"));
        r.chain = FocChain::Calibration;
        assert!(r.fil_beam_url().unwrap().contains(".calibration.filbeam.io"));
    }

    #[test]
    fn config_validation() {
        Config::default().validate().unwrap();
        Config::desktop_or_mobile(PathBuf::from("/tmp/x")).validate().unwrap();
        Config::smart_tv(PathBuf::from("/tmp/x")).validate().unwrap();
        let mut bad = Config::default();
        bad.logical_block_shift = 20;
        assert!(bad.validate().is_err());
    }

    #[test]
    fn smart_tv_spill_scales_with_free_space() {
        let mib = 1024 * 1024;
        let gib = 1024 * mib;
        assert_eq!(stream_spill_bytes_for_free(0), 0);
        assert_eq!(stream_spill_bytes_for_free(gib), 256 * mib);
        assert_eq!(stream_spill_bytes_for_free(8 * gib), 2 * gib);
        assert_eq!(stream_spill_bytes_for_free(128 * gib), 4 * gib);
    }

    #[test]
    fn smart_tv_profile_is_sized_for_current_tvs() {
        let cfg = Config::smart_tv(PathBuf::from("/tmp/x"));
        assert_eq!(cfg.ram_arena_max_bytes, 64 * 1024 * 1024);
        assert_eq!(cfg.disk_quota_bytes, 256 * 1024 * 1024);
        cfg.validate().unwrap();
    }

    #[test]
    fn auto_quota_clamps() {
        let q = AutoQuota { min_bytes: 100, max_bytes: 1000 };
        assert_eq!(q.resolve(0, 0), 100);
        assert_eq!(q.resolve(10_000, 0), 1000);
        assert_eq!(q.resolve(400, 100), 300);
    }
}
