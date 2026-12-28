//! Per-origin profiler. Port of `EndpointStats.kt`.

use std::collections::HashMap;
use std::sync::Mutex;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RangeCapability {
    Unknown,
    Verified206,
    Unsupported200,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProtocolHint {
    Unknown,
    Http1_1,
    Http2Plus,
}

pub const DEFAULT_COLD_HEADER_MS: f64 = 220.0;
pub const DEFAULT_WARM_HEADER_MS: f64 = 75.0;
pub const DEFAULT_GOODPUT_BPS: f64 = 2.0 * 1024.0 * 1024.0;
pub const MIN_GOODPUT_BPS: f64 = 8.0 * 1024.0;
pub const MAX_GOODPUT_BPS: f64 = 512.0 * 1024.0 * 1024.0;

const HEADER_EWMA_ALPHA: f64 = 0.35;
const GOODPUT_EWMA_ALPHA: f64 = 0.40;
const GOODPUT_FULL_WEIGHT_BYTES: f64 = 128.0 * 1024.0;
const GOODPUT_DECAY_TAU_SEC: f64 = 120.0;
const WARM_IDLE_WINDOW_MS: i64 = 30_000;
const INITIAL_BACKOFF_MS: i64 = 400;
const MAX_TRANSIENT_BACKOFF_MS: i64 = 20_000;
const MAX_BACKOFF_MS: i64 = 60_000;
const SOLO_CORRUPTION_PROBATION_MS: i64 = 120_000;
const RANGE_UNSUPPORTED_TTL_MS: i64 = 600_000;

#[derive(Debug, Clone)]
struct Entry {
    cold_header_ms: f64,
    warm_header_ms: f64,
    has_warm_sample: bool,
    goodput_bps: f64,
    last_goodput_update_ms: i64,
    last_success_ms: i64,
    range_capability: RangeCapability,
    range_unsupported_until_ms: i64,
    protocol_hint: ProtocolHint,
    active_streams: i32,
    consecutive_failures: i32,
    backoff_until_ms: i64,
    suspect_multi_source_count: i32,
    solo_corruption_count: i32,
}

impl Default for Entry {
    fn default() -> Self {
        Self {
            cold_header_ms: DEFAULT_COLD_HEADER_MS,
            warm_header_ms: DEFAULT_WARM_HEADER_MS,
            has_warm_sample: false,
            goodput_bps: DEFAULT_GOODPUT_BPS,
            last_goodput_update_ms: 0,
            last_success_ms: 0,
            range_capability: RangeCapability::Unknown,
            range_unsupported_until_ms: 0,
            protocol_hint: ProtocolHint::Unknown,
            active_streams: 0,
            consecutive_failures: 0,
            backoff_until_ms: 0,
            suspect_multi_source_count: 0,
            solo_corruption_count: 0,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Snapshot {
    pub origin: String,
    pub predicted_start_latency_ms: f64,
    pub predicted_goodput_bps: f64,
    pub has_goodput_sample: bool,
    pub range_capability: RangeCapability,
    pub protocol_hint: ProtocolHint,
    pub active_streams: i32,
    pub in_backoff: bool,
    pub backoff_remaining_ms: i64,
    pub consecutive_failures: i32,
    pub solo_corruption_count: i32,
    pub suspect_multi_source_count: i32,
}

impl Snapshot {
    pub fn predicted_time_ms(&self, bytes: u64, include_startup: bool) -> f64 {
        let start = if include_startup { self.predicted_start_latency_ms } else { 0.0 };
        let transfer = (bytes as f64 * 1000.0) / self.predicted_goodput_bps.max(MIN_GOODPUT_BPS);
        start + transfer
    }
}

pub struct EndpointStats {
    entries: Mutex<HashMap<String, Entry>>,
    clock: Box<dyn Fn() -> i64 + Send + Sync>,
}

impl Default for EndpointStats {
    fn default() -> Self {
        Self::new()
    }
}

impl EndpointStats {
    pub fn new() -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            clock: Box::new(|| {
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0)
            }),
        }
    }

    pub fn with_clock(clock: Box<dyn Fn() -> i64 + Send + Sync>) -> Self {
        Self { entries: Mutex::new(HashMap::new()), clock }
    }

    fn now(&self) -> i64 {
        (self.clock)()
    }

    pub fn origin_key(url: &str) -> String {
        // scheme://host[:non_default_port]
        let trimmed = url.trim_end_matches('/');
        if let Some(rest) = trimmed.split("://").nth(1) {
            let scheme = trimmed.split("://").next().unwrap_or("");
            let host_port = rest.split('/').next().unwrap_or("");
            let default_port = if scheme == "https" { 443 } else { 80 };
            if let Some((host, port)) = host_port.rsplit_once(':') {
                if let Ok(p) = port.parse::<u32>() {
                    if p == default_port {
                        return format!("{scheme}://{host}");
                    }
                    return format!("{scheme}://{host_port}");
                }
            }
            return format!("{scheme}://{host_port}");
        }
        trimmed.to_string()
    }

    fn entry_for(&self, url: &str) -> String {
        Self::origin_key(url)
    }

    pub fn on_network_changed(&self) {
        let mut map = self.entries.lock().unwrap();
        for e in map.values_mut() {
            e.cold_header_ms = DEFAULT_COLD_HEADER_MS;
            e.warm_header_ms = DEFAULT_WARM_HEADER_MS;
            e.has_warm_sample = false;
            e.goodput_bps = DEFAULT_GOODPUT_BPS;
            e.last_goodput_update_ms = 0;
            e.last_success_ms = 0;
            if e.solo_corruption_count == 0 {
                e.consecutive_failures = 0;
                e.backoff_until_ms = 0;
            }
        }
    }

    pub fn record_header_success(&self, url: &str, header_rtt_ms: i64, http2_plus: Option<bool>) {
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        if let Some(h2) = http2_plus {
            e.protocol_hint = if h2 { ProtocolHint::Http2Plus } else { ProtocolHint::Http1_1 };
        }
        let sample = (header_rtt_ms.max(1)) as f64;
        if is_warm(e, now) {
            e.warm_header_ms = ewma(e.warm_header_ms, sample, HEADER_EWMA_ALPHA);
            e.has_warm_sample = true;
        } else {
            e.cold_header_ms = ewma(e.cold_header_ms, sample, HEADER_EWMA_ALPHA);
            if !e.has_warm_sample {
                e.warm_header_ms = (sample * 0.45).max(5.0);
            }
        }
        e.last_success_ms = now;
        e.consecutive_failures = 0;
        e.backoff_until_ms = 0;
    }

    pub fn record_transfer_success(
        &self,
        url: &str,
        bytes: u64,
        header_rtt_ms: i64,
        body_duration_ms: i64,
        http2_plus: Option<bool>,
        was_range_206: bool,
    ) {
        self.record_header_success(url, header_rtt_ms, http2_plus);
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        if was_range_206 {
            e.range_capability = RangeCapability::Verified206;
            e.range_unsupported_until_ms = 0;
        }
        if bytes > 0 {
            let dur = (body_duration_ms.max(1)) as f64;
            let instant = (bytes as f64 * 1000.0 / dur).clamp(MIN_GOODPUT_BPS, MAX_GOODPUT_BPS);
            let decayed = decayed_goodput(e, now);
            let weight = (bytes as f64 / GOODPUT_FULL_WEIGHT_BYTES).clamp(0.08, 1.0);
            let alpha = GOODPUT_EWMA_ALPHA * weight;
            e.goodput_bps = ewma(decayed, instant, alpha);
            e.last_goodput_update_ms = now;
        }
        e.last_success_ms = now;
    }

    /// Goodput + 206 capability from a completed Range body (no header sample taken).
    pub fn record_range_success(&self, url: &str, bytes: u64, body_duration_ms: i64) {
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        e.range_capability = RangeCapability::Verified206;
        e.range_unsupported_until_ms = 0;
        if bytes > 0 {
            let dur = (body_duration_ms.max(1)) as f64;
            let instant = (bytes as f64 * 1000.0 / dur).clamp(MIN_GOODPUT_BPS, MAX_GOODPUT_BPS);
            let decayed = decayed_goodput(e, now);
            let weight = (bytes as f64 / GOODPUT_FULL_WEIGHT_BYTES).clamp(0.08, 1.0);
            let alpha = GOODPUT_EWMA_ALPHA * weight;
            e.goodput_bps = ewma(decayed, instant, alpha);
            e.last_goodput_update_ms = now;
        }
        e.last_success_ms = now;
        e.consecutive_failures = 0;
        e.backoff_until_ms = 0;
    }

    pub fn record_range_supported(&self, url: &str) {
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        e.range_capability = RangeCapability::Verified206;
        e.range_unsupported_until_ms = 0;
    }

    pub fn record_range_unsupported(&self, url: &str) {
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        e.range_capability = RangeCapability::Unsupported200;
        e.range_unsupported_until_ms = now + RANGE_UNSUPPORTED_TTL_MS;
    }

    pub fn record_rate_limit(&self, url: &str, retry_after_ms: Option<i64>) {
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        e.consecutive_failures += 1;
        let shift = (e.consecutive_failures - 1).clamp(0, 6);
        let computed = retry_after_ms
            .map(|r| r.clamp(250, MAX_BACKOFF_MS))
            .unwrap_or_else(|| (1000i64 << shift).min(MAX_BACKOFF_MS));
        e.backoff_until_ms = e.backoff_until_ms.max(now + computed);
    }

    pub fn record_transient_failure(&self, url: &str) {
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        e.consecutive_failures += 1;
        let shift = (e.consecutive_failures - 1).clamp(0, 6);
        let backoff = (INITIAL_BACKOFF_MS << shift).min(MAX_TRANSIENT_BACKOFF_MS);
        e.backoff_until_ms = e.backoff_until_ms.max(now + backoff);
    }

    pub fn record_solo_corruption(&self, url: &str) {
        let now = self.now();
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        let e = map.entry(key).or_default();
        e.solo_corruption_count += 1;
        e.consecutive_failures += 1;
        e.backoff_until_ms = e.backoff_until_ms.max(now + SOLO_CORRUPTION_PROBATION_MS);
    }

    pub fn record_multi_source_suspect(&self, url: &str) {
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        map.entry(key).or_default().suspect_multi_source_count += 1;
    }

    pub fn stream_acquired(&self, url: &str) {
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        map.entry(key).or_default().active_streams += 1;
    }
    pub fn stream_released(&self, url: &str) {
        let key = self.entry_for(url);
        let mut map = self.entries.lock().unwrap();
        if let Some(e) = map.get_mut(&key) {
            e.active_streams = (e.active_streams - 1).max(0);
        }
    }
    pub fn active_streams(&self, url: &str) -> i32 {
        let key = Self::origin_key(url);
        self.entries.lock().unwrap().get(&key).map(|e| e.active_streams).unwrap_or(0)
    }

    pub fn snapshot(&self, url: &str) -> Snapshot {
        let now = self.now();
        let origin = Self::origin_key(url);
        let mut map = self.entries.lock().unwrap();
        match map.get_mut(&origin) {
            None => Snapshot {
                origin,
                predicted_start_latency_ms: DEFAULT_COLD_HEADER_MS,
                predicted_goodput_bps: DEFAULT_GOODPUT_BPS,
                has_goodput_sample: false,
                range_capability: RangeCapability::Unknown,
                protocol_hint: ProtocolHint::Unknown,
                active_streams: 0,
                in_backoff: false,
                backoff_remaining_ms: 0,
                consecutive_failures: 0,
                solo_corruption_count: 0,
                suspect_multi_source_count: 0,
            },
            Some(e) => {
                let range_cap = if e.range_capability == RangeCapability::Unsupported200 && now >= e.range_unsupported_until_ms {
                    e.range_capability = RangeCapability::Unknown;
                    RangeCapability::Unknown
                } else {
                    e.range_capability
                };
                let start = if is_warm(e, now) { e.warm_header_ms } else { e.cold_header_ms };
                let backoff_rem = (e.backoff_until_ms - now).max(0);
                Snapshot {
                    origin,
                    predicted_start_latency_ms: start,
                    predicted_goodput_bps: decayed_goodput(e, now),
                    has_goodput_sample: e.last_goodput_update_ms > 0,
                    range_capability: range_cap,
                    protocol_hint: e.protocol_hint,
                    active_streams: e.active_streams,
                    in_backoff: backoff_rem > 0,
                    backoff_remaining_ms: backoff_rem,
                    consecutive_failures: e.consecutive_failures,
                    solo_corruption_count: e.solo_corruption_count,
                    suspect_multi_source_count: e.suspect_multi_source_count,
                }
            }
        }
    }

    pub fn selection_score(&self, url: &str, reference_bytes: u64) -> f64 {
        let s = self.snapshot(url);
        let mut score = s.predicted_time_ms(reference_bytes, true);
        if s.in_backoff {
            score += 60_000.0 + s.backoff_remaining_ms as f64;
        }
        score += s.consecutive_failures as f64 * 500.0;
        score += s.suspect_multi_source_count as f64 * 1_500.0;
        score += s.solo_corruption_count as f64 * 50_000.0;
        score
    }

    pub fn rank_urls(&self, urls: &[String], reference_bytes: u64) -> Vec<String> {
        let mut v = urls.to_vec();
        v.sort_by(|a, b| {
            self.selection_score(a, reference_bytes)
                .partial_cmp(&self.selection_score(b, reference_bytes))
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        v
    }
}

fn is_warm(e: &Entry, now: i64) -> bool {
    if e.active_streams > 0 && e.protocol_hint == ProtocolHint::Http2Plus {
        return true;
    }
    if e.active_streams == 0 && e.last_success_ms > 0 && now - e.last_success_ms <= WARM_IDLE_WINDOW_MS {
        return true;
    }
    false
}

fn decayed_goodput(e: &Entry, now: i64) -> f64 {
    if e.last_goodput_update_ms <= 0 {
        return e.goodput_bps;
    }
    let elapsed = ((now - e.last_goodput_update_ms).max(0)) as f64 / 1000.0;
    if elapsed <= 1.0 {
        return e.goodput_bps;
    }
    let retention = (-elapsed / GOODPUT_DECAY_TAU_SEC).exp();
    DEFAULT_GOODPUT_BPS + (e.goodput_bps - DEFAULT_GOODPUT_BPS) * retention
}

fn ewma(current: f64, sample: f64, alpha: f64) -> f64 {
    current * (1.0 - alpha) + sample * alpha
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicI64, Ordering};

    #[test]
    fn ranking_prefers_fast_clean() {
        let stats = EndpointStats::new();
        stats.record_transfer_success("https://slow.example", 1_040_384, 500, 2000, None, true);
        stats.record_transfer_success("https://fast.example", 1_040_384, 20, 100, None, true);
        let ranked = stats.rank_urls(
            &["https://slow.example".into(), "https://fast.example".into()],
            1_040_384,
        );
        assert_eq!(ranked[0], "https://fast.example");
    }

    #[test]
    fn backoff_penalized() {
        let stats = EndpointStats::new();
        stats.record_transient_failure("https://bad.example");
        let s = stats.snapshot("https://bad.example");
        assert!(s.in_backoff);
        assert_eq!(s.consecutive_failures, 1);
    }

    #[test]
    fn decay_toward_prior() {
        let now = std::sync::Arc::new(AtomicI64::new(1_000_000));
        let n2 = now.clone();
        let stats = EndpointStats::with_clock(Box::new(move || n2.load(Ordering::SeqCst)));
        stats.record_transfer_success("https://a.example", 10 * 1024 * 1024, 50, 1000, None, false);
        let fast = stats.snapshot("https://a.example").predicted_goodput_bps;
        now.fetch_add(10 * 60 * 1000, Ordering::SeqCst); // +10 min
        let decayed = stats.snapshot("https://a.example").predicted_goodput_bps;
        assert!(decayed < fast);
        assert!(decayed > DEFAULT_GOODPUT_BPS * 0.9);
    }
}
