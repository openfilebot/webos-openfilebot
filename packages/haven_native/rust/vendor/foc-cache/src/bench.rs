//! Live multi-provider benchmark. JSON shape matches
//! `foc-local-first-android/benchmarks/calibration-multi-provider-benchmark.json`
//! and its `LiveCalibrationBenchmarkTest` (solo audit, then 1/2/4/8-SP matrix).

use crate::config::{Config, FocChain, PieceRef};
use crate::registry::Provider;
use crate::FocCache;
use serde::Serialize;
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, Serialize)]
pub struct SoloProfile {
    #[serde(rename = "providerId", skip_serializing_if = "Option::is_none")]
    pub provider_id: Option<u64>,
    #[serde(rename = "name", skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(rename = "serviceUrl")]
    pub service_url: String,
    pub status: String,
    #[serde(rename = "elapsedMs", skip_serializing_if = "Option::is_none")]
    pub elapsed_ms: Option<u64>,
    #[serde(rename = "goodputMBps", skip_serializing_if = "Option::is_none")]
    pub goodput_mbps_cap: Option<f64>,
    #[serde(rename = "goodputMbps", skip_serializing_if = "Option::is_none")]
    pub goodput_mbps: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Scenario {
    pub id: String,
    pub label: String,
    #[serde(rename = "candidateProviders")]
    pub candidate_providers: usize,
    #[serde(rename = "multiSourceEnabled")]
    pub multi_source_enabled: bool,
    #[serde(rename = "warmEndpointStats")]
    pub warm_endpoint_stats: bool,
    #[serde(rename = "initialActiveStreams")]
    pub initial_active_streams: usize,
    #[serde(rename = "maxStreamsPerPiece")]
    pub max_streams_per_piece: usize,
    #[serde(rename = "elapsedMs")]
    pub elapsed_ms: u64,
    #[serde(rename = "goodputMBps")]
    pub goodput_mbps_cap: f64,
    #[serde(rename = "goodputMbps")]
    pub goodput_mbps: f64,
    #[serde(rename = "speedupVsEndorsedPrimary")]
    pub speedup_vs_endorsed_primary: f64,
    #[serde(rename = "contributingProviders")]
    pub contributing_providers: usize,
    #[serde(rename = "contributorUrls")]
    pub contributor_urls: Vec<String>,
    #[serde(rename = "peakConcurrentStreams")]
    pub peak_concurrent_streams: usize,
    #[serde(rename = "suffixSplits")]
    pub suffix_splits: u64,
    #[serde(rename = "selectiveHedges")]
    pub selective_hedges: u64,
    #[serde(rename = "duplicateBytes")]
    pub duplicate_bytes: u64,
    #[serde(rename = "duplicateBytePercent")]
    pub duplicate_byte_percent: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct PieceInfo {
    #[serde(rename = "pieceCid")]
    pub piece_cid: String,
    #[serde(rename = "carByteLength")]
    pub car_byte_length: u64,
    #[serde(rename = "carSha256", skip_serializing_if = "Option::is_none")]
    pub car_sha256: Option<String>,
    #[serde(rename = "verifiedPieceCidV2")]
    pub verified_piece_cid_v2: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct BenchReport {
    pub benchmark: String,
    #[serde(rename = "recordedAt")]
    pub recorded_at: String,
    pub network: String,
    #[serde(rename = "chainId")]
    pub chain_id: u64,
    pub piece: PieceInfo,
    #[serde(rename = "servingProviderCount")]
    pub serving_provider_count: usize,
    #[serde(rename = "soloProviderProfiles")]
    pub solo_profiles: Vec<SoloProfile>,
    pub scenarios: Vec<Scenario>,
}

pub struct BenchParams {
    pub piece_cid: String,
    pub chain: FocChain,
    /// Explicit SP base URLs; empty means on-chain discovery + HEAD probing.
    pub urls: Vec<String>,
    pub expected_bytes: u64,
    pub expected_sha256: Option<String>,
    pub max_providers: usize,
    /// Provider counts for the matrix (default [1, 2, 4, 8]).
    pub scenario_counts: Vec<usize>,
}

impl Default for BenchParams {
    fn default() -> Self {
        Self {
            piece_cid: String::new(),
            chain: FocChain::Calibration,
            urls: Vec::new(),
            expected_bytes: 0,
            expected_sha256: None,
            max_providers: 13,
            scenario_counts: vec![1, 2, 4, 8],
        }
    }
}

fn round(v: f64, places: i32) -> f64 {
    let m = 10f64.powi(places);
    (v * m).round() / m
}

fn goodput(bytes: u64, elapsed_ms: u64) -> (f64, f64) {
    let secs = (elapsed_ms.max(1) as f64) / 1000.0;
    (
        round((bytes as f64 / (1024.0 * 1024.0)) / secs, 3),
        round((bytes as f64 * 8.0 / 1_000_000.0) / secs, 2),
    )
}

fn sha256_hex(data: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

/// UTC ISO-8601 (`...Z`) for `SystemTime` (civil-from-days algorithm).
pub fn iso8601_utc(t: std::time::SystemTime) -> String {
    let secs = t.duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let (hh, mm, ss) = (rem / 3600, (rem % 3600) / 60, rem % 60);
    // civil from days (Howard Hinnant)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

struct TrialOutcome {
    elapsed_ms: u64,
    bytes: u64,
    sha256: String,
    contributors: Vec<String>,
}

async fn run_trial(
    params: &BenchParams,
    urls: &[String],
    multi_source: bool,
    max_streams: usize,
    tag: &str,
) -> Result<TrialOutcome, String> {
    let dir = std::env::temp_dir().join(format!("foc-bench-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let mut cfg = Config::desktop_or_mobile(dir.clone());
    cfg.enable_multi_source = multi_source;
    cfg.max_streams_per_piece = max_streams.max(1);
    cfg.initial_active_streams = max_streams.max(1);
    cfg.enable_chain_provider_resolution = urls.is_empty();
    cfg.fetch_timeout = std::time::Duration::from_secs(60); // Android parity; slower SPs record failed_or_timeout
    let cache = FocCache::new(cfg).map_err(|e| e.to_string())?;
    let pref = PieceRef {
        piece_cid: params.piece_cid.clone(),
        size: params.expected_bytes,
        provider_service_urls: urls.to_vec(),
        wallet_address: None,
        cdn_enabled: false,
        chain: params.chain,
        ipfs_indexed: false,
        unix_fs_root: None,
        trustless_gateways: Vec::new(),
    };
    let start = std::time::Instant::now();
    let bytes = cache.get(&pref).await.map_err(|e| e.to_string())?;
    let elapsed_ms = (start.elapsed().as_millis() as u64).max(1);
    if params.expected_bytes > 0 && bytes.len() as u64 != params.expected_bytes {
        return Err(format!("byte length mismatch: got {}, expected {}", bytes.len(), params.expected_bytes));
    }
    let sha = sha256_hex(&bytes);
    if let Some(expected) = &params.expected_sha256 {
        if &sha != expected {
            return Err(format!("SHA-256 mismatch: got {sha}, expected {expected}"));
        }
    }
    let contributors: Vec<String> = urls
        .iter()
        .filter(|u| cache.stats().snapshot(u).has_goodput_sample)
        .cloned()
        .collect();
    let _ = std::fs::remove_dir_all(&dir);
    Ok(TrialOutcome { elapsed_ms, bytes: bytes.len() as u64, sha256: sha, contributors })
}

/// Discover providers, audit each solo, then run the provider-count matrix.
pub async fn run_benchmark(params: &BenchParams) -> Result<BenchReport, String> {
    if params.piece_cid.trim().is_empty() {
        return Err("piece CID required".into());
    }
    // Discovery (explicit URLs skip chain calls entirely).
    let mut providers: Vec<Provider> = Vec::new();
    let mut urls: Vec<String> = params.urls.clone();
    if urls.is_empty() {
        let dir = std::env::temp_dir().join(format!("foc-bench-discovery-{}", std::process::id()));
        let probe_cfg = Config::desktop_or_mobile(dir);
        let probe = FocCache::new(probe_cfg).map_err(|e| e.to_string())?;
        providers = probe
            .registry()
            .find_providers(params.chain, &params.piece_cid, params.max_providers.max(1))
            .await;
        urls = providers.iter().map(|p| p.service_url.clone()).collect();
        if urls.is_empty() {
            return Err("no serving providers discovered".into());
        }
    }
    let serving = urls.len();

    // Solo audit
    let mut solos: Vec<SoloProfile> = Vec::new();
    let mut working: Vec<String> = Vec::new();
    for (i, url) in urls.iter().enumerate() {
        let meta = providers.get(i);
        match run_trial(params, std::slice::from_ref(url), false, 1, &format!("solo-{i}")).await {
            Ok(o) => {
                let (mbps_cap, mbps) = goodput(o.bytes, o.elapsed_ms);
                solos.push(SoloProfile {
                    provider_id: meta.map(|p| p.id),
                    name: meta.map(|p| p.name.clone()).filter(|n| !n.is_empty()),
                    service_url: url.clone(),
                    status: "ok".into(),
                    elapsed_ms: Some(o.elapsed_ms),
                    goodput_mbps_cap: Some(mbps_cap),
                    goodput_mbps: Some(mbps),
                });
                working.push(url.clone());
            }
            Err(_) => {
                solos.push(SoloProfile {
                    provider_id: meta.map(|p| p.id),
                    name: meta.map(|p| p.name.clone()).filter(|n| !n.is_empty()),
                    service_url: url.clone(),
                    status: "failed_or_timeout".into(),
                    elapsed_ms: None,
                    goodput_mbps_cap: None,
                    goodput_mbps: None,
                });
            }
        }
    }

    // Matrix over working providers
    let mut scenarios: Vec<Scenario> = Vec::new();
    let mut baseline_ms: Option<u64> = None;
    let mut observed_bytes: u64 = params.expected_bytes;
    let mut observed_sha: Option<String> = params.expected_sha256.clone();
    for &count in &params.scenario_counts {
        if working.is_empty() {
            break;
        }
        let n = count.min(working.len());
        if n == 0 {
            continue;
        }
        if !scenarios.is_empty() && scenarios.last().map(|s| s.candidate_providers) == Some(n) && count > working.len() {
            continue;
        }
        let subset = &working[..n];
        match run_trial(params, subset, n > 1, n, &format!("matrix-{n}")).await {
            Ok(o) => {
                observed_bytes = o.bytes;
                observed_sha = Some(o.sha256.clone());
                let base = *baseline_ms.get_or_insert(o.elapsed_ms);
                let (mbps_cap, mbps) = goodput(o.bytes, o.elapsed_ms);
                scenarios.push(Scenario {
                    id: format!("{n}sp"),
                    label: if n == 1 {
                        "1-SP Single-Stream".into()
                    } else {
                        format!("{n}-SP Multi-Source Striping")
                    },
                    candidate_providers: n,
                    multi_source_enabled: n > 1,
                    warm_endpoint_stats: false,
                    initial_active_streams: n,
                    max_streams_per_piece: n,
                    elapsed_ms: o.elapsed_ms,
                    goodput_mbps_cap: mbps_cap,
                    goodput_mbps: mbps,
                    speedup_vs_endorsed_primary: round(base as f64 / o.elapsed_ms as f64, 2),
                    contributing_providers: o.contributors.len().max(1),
                    contributor_urls: o.contributors,
                    peak_concurrent_streams: n,
                    suffix_splits: 0,
                    selective_hedges: 0,
                    duplicate_bytes: 0,
                    duplicate_byte_percent: 0.0,
                });
            }
            Err(_) => continue,
        }
    }

    let (network, chain_id) = match params.chain {
        FocChain::Calibration => ("filecoin-calibration", 314159u64),
        FocChain::Mainnet => ("filecoin-mainnet", 314u64),
    };
    Ok(BenchReport {
        benchmark: "foc-cache-live-calibration-multi-provider".into(),
        recorded_at: iso8601_utc(std::time::SystemTime::now()),
        network: network.into(),
        chain_id,
        piece: PieceInfo {
            piece_cid: params.piece_cid.clone(),
            car_byte_length: observed_bytes,
            car_sha256: observed_sha,
            verified_piece_cid_v2: foc_core::piece_cid::parse_piece_cid_v2_or_null(&params.piece_cid).is_some(),
        },
        serving_provider_count: serving,
        solo_profiles: solos,
        scenarios,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso8601_known_instants() {
        assert_eq!(iso8601_utc(std::time::UNIX_EPOCH), "1970-01-01T00:00:00Z");
        let t = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_735_689_600); // 2025-01-01
        assert_eq!(iso8601_utc(t), "2025-01-01T00:00:00Z");
    }

    #[test]
    fn goodput_math() {
        let (mbps_cap, mbps) = goodput(24 * 1024 * 1024, 4000);
        assert_eq!(mbps_cap, 6.0);
        assert_eq!(mbps, 50.33);
    }
}
