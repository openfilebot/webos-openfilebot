//! On-chain SP discovery. Port of `FilecoinRegistry.kt`.

use crate::config::{Config, FocChain};
use crate::stats::EndpointStats;
use foc_core::abi;
use foc_core::http_validation::validate_piece_response_headers;
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::Mutex;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Provider {
    pub id: u64,
    pub service_url: String,
    pub name: String,
}

struct CachedRegistry {
    providers: Vec<Provider>,
    fetched_at_ms: i64,
}
struct CachedPiece {
    providers: Vec<Provider>,
    fetched_at_ms: i64,
    complete: bool,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Validates + normalizes a service URL from chain data (trim `/`, http(s) only, no localhost).
pub fn normalize_service_url(raw: &str) -> Option<String> {
    let u = raw.trim().trim_end_matches('/');
    if u.is_empty() {
        return None;
    }
    if !(u.starts_with("https://") || u.starts_with("http://")) {
        return None;
    }
    let host = u.split("://").nth(1)?.split('/').next()?;
    let host_only = host.split(':').next().unwrap_or("");
    if host_only == "localhost" || host_only == "127.0.0.1" {
        return None;
    }
    Some(u.to_string())
}

pub struct FilecoinRegistry {
    config: Config,
    stats: Arc<EndpointStats>,
    http: reqwest::Client,
    probe_http: reqwest::Client,
    registry_cache: Mutex<HashMap<FocChain, CachedRegistry>>,
    piece_cache: Mutex<HashMap<String, CachedPiece>>,
    rpc_overrides: Mutex<HashMap<FocChain, String>>,
    registry_overrides: Mutex<HashMap<FocChain, String>>,
}

pub struct LiveDiscovery {
    urls: std::sync::Mutex<Vec<String>>,
    done: std::sync::atomic::AtomicBool,
    notify: tokio::sync::Notify,
}

impl LiveDiscovery {
    pub fn from_static(urls: Vec<String>) -> Arc<Self> {
        Arc::new(Self {
            urls: std::sync::Mutex::new(urls),
            done: std::sync::atomic::AtomicBool::new(true),
            notify: tokio::sync::Notify::new(),
        })
    }

    fn empty_pending() -> Arc<Self> {
        Arc::new(Self {
            urls: std::sync::Mutex::new(Vec::new()),
            done: std::sync::atomic::AtomicBool::new(false),
            notify: tokio::sync::Notify::new(),
        })
    }

    pub fn snapshot(&self) -> (Vec<String>, bool) {
        let urls = self.urls.lock().unwrap().clone();
        let done = self.done.load(std::sync::atomic::Ordering::SeqCst);
        (urls, done)
    }

    /// Waits until at least `min_count` providers have answered `200 OK`, or all probes finish.
    /// Zero-barrier: `min_count = 1` returns at t ~ 100 ms when the fastest SP answers HEAD,
    /// without waiting 8 s for dead SPs to time out.
    pub async fn wait_until_at_least(&self, min_count: usize) -> (Vec<String>, bool) {
        loop {
            let notified = self.notify.notified();
            {
                let urls = self.urls.lock().unwrap();
                let done = self.done.load(std::sync::atomic::Ordering::SeqCst);
                if urls.len() >= min_count || done {
                    return (urls.clone(), done);
                }
            }
            notified.await;
        }
    }
}

impl FilecoinRegistry {
    pub fn new(config: Config, stats: Arc<EndpointStats>) -> Self {
        let http = reqwest::Client::builder()
            .connect_timeout(config.connect_timeout)
            .timeout(config.fetch_timeout)
            .build()
            .unwrap_or_default();
        let probe_http = reqwest::Client::builder()
            .connect_timeout(config.probe_timeout)
            .timeout(config.probe_timeout)
            .build()
            .unwrap_or_default();
        Self {
            config,
            stats,
            http,
            probe_http,
            registry_cache: Mutex::new(HashMap::new()),
            piece_cache: Mutex::new(HashMap::new()),
            rpc_overrides: Mutex::new(HashMap::new()),
            registry_overrides: Mutex::new(HashMap::new()),
        }
    }

    pub async fn set_rpc_override(&self, chain: FocChain, url: String) {
        self.rpc_overrides.lock().await.insert(chain, url);
    }
    pub async fn set_registry_override(&self, chain: FocChain, addr: String) {
        self.registry_overrides.lock().await.insert(chain, addr);
    }

    async fn rpc_url(&self, chain: FocChain) -> String {
        self.rpc_overrides.lock().await.get(&chain).cloned().unwrap_or_else(|| chain.rpc_url().to_string())
    }
    async fn registry_addr(&self, chain: FocChain) -> String {
        self.registry_overrides
            .lock()
            .await
            .get(&chain)
            .cloned()
            .unwrap_or_else(|| chain.registry_address().to_string())
    }

    pub fn on_network_changed(&self) {
        // Keep registry cache (chain data doesn't change with local network); stats reset by caller.
    }

    /// All active PDP providers for `chain` (paginated, 7-day cache, stale-if-error).
    pub async fn all_providers(&self, chain: FocChain) -> Vec<Provider> {
        self.providers_for(chain).await
    }

    async fn providers_for(&self, chain: FocChain) -> Vec<Provider> {
        {
            let cache = self.registry_cache.lock().await;
            if let Some(c) = cache.get(&chain) {
                if now_ms() - c.fetched_at_ms < self.config.registry_cache_ttl.as_millis() as i64 {
                    return c.providers.clone();
                }
            }
        }
        // Try disk snapshot
        if let Some(dir) = &self.config.cache_dir {
            let path = dir.join(format!("registry-{:?}.json", chain).to_lowercase());
            if let Ok(raw) = std::fs::read_to_string(&path) {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                    let fetched = v.get("fetchedAtMs").and_then(|x| x.as_i64()).unwrap_or(0);
                    if now_ms() - fetched < self.config.registry_cache_ttl.as_millis() as i64 {
                        if let Some(list) = v.get("providers").and_then(|x| x.as_array()) {
                            let providers: Vec<Provider> = list
                                .iter()
                                .filter_map(|p| {
                                    Some(Provider {
                                        id: p.get("id")?.as_u64()?,
                                        service_url: p.get("serviceUrl")?.as_str()?.to_string(),
                                        name: p.get("name")?.as_str().unwrap_or("").to_string(),
                                    })
                                })
                                .collect();
                            self.registry_cache.lock().await.insert(
                                chain,
                                CachedRegistry { providers: providers.clone(), fetched_at_ms: fetched },
                            );
                            return providers;
                        }
                    }
                }
            }
        }
        match self.fetch_providers(chain).await {
            Ok(providers) => {
                let fetched = now_ms();
                self.registry_cache.lock().await.insert(chain, CachedRegistry { providers: providers.clone(), fetched_at_ms: fetched });
                if let Some(dir) = &self.config.cache_dir {
                    let _ = std::fs::create_dir_all(dir);
                    let path = dir.join(format!("registry-{:?}.json", chain).to_lowercase());
                    let rows: Vec<serde_json::Value> = providers
                        .iter()
                        .map(|p| serde_json::json!({"id": p.id, "serviceUrl": p.service_url, "name": p.name}))
                        .collect();
                    let doc = serde_json::json!({"fetchedAtMs": fetched, "providers": rows});
                    let _ = std::fs::write(&path, doc.to_string());
                }
                providers
            }
            Err(_) => {
                // stale-if-error
                let cache = self.registry_cache.lock().await;
                cache.get(&chain).map(|c| c.providers.clone()).unwrap_or_default()
            }
        }
    }

    async fn fetch_providers(&self, chain: FocChain) -> Result<Vec<Provider>, String> {
        let mut all: Vec<Provider> = Vec::new();
        let mut offset: u64 = 0;
        let limit: u64 = 50;
        loop {
            let data = abi::encode_get_providers_by_product_type(0, true, offset, limit);
            let result_hex = self.eth_call(chain, &data).await?;
            let page = abi::decode_providers_page(&result_hex).map_err(|e| e.to_string())?;
            for p in page.providers {
                if let Some(url) = normalize_service_url(&p.service_url) {
                    all.push(Provider { id: p.id, service_url: url, name: p.name });
                }
            }
            if !page.has_more {
                break;
            }
            offset += limit;
            if offset > 100_000 {
                break;
            }
        }
        Ok(all)
    }

    async fn eth_call(&self, chain: FocChain, data: &str) -> Result<String, String> {
        let rpc = self.rpc_url(chain).await;
        let to = self.registry_addr(chain).await;
        let body = serde_json::json!({
            "jsonrpc": "2.0", "id": 1, "method": "eth_call",
            "params": [{"to": to, "data": data}, "latest"]
        });
        let resp = self.http.post(&rpc).json(&body).send().await.map_err(|e| e.to_string())?;
        let v: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
        if let Some(err) = v.get("error") {
            return Err(format!("RPC error: {err}"));
        }
        v.get("result")
            .and_then(|r| r.as_str())
            .map(|s| s.to_string())
            .ok_or_else(|| "RPC result missing".to_string())
    }

    fn piece_key(chain: FocChain, piece_cid: &str) -> String {
        format!("{chain:?}:{piece_cid}")
    }

    /// Providers serving `piece_cid` (streaming HEAD fanout, cached).
    /// `target` 1 = availability probe; >=2 = full fanout for striping.
    pub async fn find_providers(&self, chain: FocChain, piece_cid: &str, target: usize) -> Vec<Provider> {
        let key = Self::piece_key(chain, piece_cid);
        {
            let cache = self.piece_cache.lock().await;
            if let Some(c) = cache.get(&key) {
                let ttl = if c.providers.is_empty() {
                    self.config.negative_piece_resolution_ttl
                } else {
                    self.config.piece_resolution_ttl
                };
                let fresh = now_ms() - c.fetched_at_ms < ttl.as_millis() as i64;
                if fresh && (c.complete || target <= 1) {
                    return c.providers.clone();
                }
            }
        }
        let registry = self.providers_for(chain).await;
        if registry.is_empty() {
            return Vec::new();
        }
        // Probe in stats-ranked order
        let urls: Vec<String> = registry.iter().map(|p| p.service_url.clone()).collect();
        let ranked_urls = self.stats.rank_urls(&urls, 1_040_384);
        let by_url: HashMap<String, Provider> =
            registry.into_iter().map(|p| (p.service_url.clone(), p)).collect();
        let ordered: Vec<Provider> = ranked_urls.iter().filter_map(|u| by_url.get(u).cloned()).collect();

        let found = self.probe(ordered, piece_cid, target).await;
        let complete = target > 1 || found.1;
        self.piece_cache.lock().await.insert(
            key,
            CachedPiece { providers: found.0.clone(), fetched_at_ms: now_ms(), complete },
        );
        found.0
    }

    pub async fn find_any_provider(&self, chain: FocChain, piece_cid: &str) -> Option<Provider> {
        self.find_providers(chain, piece_cid, 1).await.into_iter().next()
    }

    /// Zero-barrier streaming SP discovery: emits each validated SP into `LiveDiscovery` the
    /// instant its `HEAD /piece/{cid}` succeeds, while slower SP probes continue in the background.
    pub fn discover_providers_live(self: &Arc<Self>, chain: FocChain, piece_cid: &str) -> Arc<LiveDiscovery> {
        if !self.config.enable_chain_provider_resolution {
            return LiveDiscovery::from_static(Vec::new());
        }
        let live = LiveDiscovery::empty_pending();
        let me = self.clone();
        let cid = piece_cid.to_string();
        let live_c = live.clone();
        tokio::spawn(async move {
            let key = Self::piece_key(chain, &cid);
            {
                let cache = me.piece_cache.lock().await;
                if let Some(c) = cache.get(&key) {
                    let ttl = if c.providers.is_empty() {
                        me.config.negative_piece_resolution_ttl
                    } else {
                        me.config.piece_resolution_ttl
                    };
                    let fresh = now_ms() - c.fetched_at_ms < ttl.as_millis() as i64;
                    if fresh && c.complete {
                        let urls: Vec<String> = c.providers.iter().map(|p| p.service_url.clone()).collect();
                        *live_c.urls.lock().unwrap() = me.stats.rank_urls(&urls, 1_040_384);
                        live_c.done.store(true, std::sync::atomic::Ordering::SeqCst);
                        live_c.notify.notify_waiters();
                        return;
                    }
                }
            }
            let registry = me.providers_for(chain).await;
            if registry.is_empty() {
                live_c.done.store(true, std::sync::atomic::Ordering::SeqCst);
                live_c.notify.notify_waiters();
                return;
            }
            let urls: Vec<String> = registry.iter().map(|p| p.service_url.clone()).collect();
            let ranked_urls = me.stats.rank_urls(&urls, 1_040_384);
            let by_url: HashMap<String, Provider> =
                registry.into_iter().map(|p| (p.service_url.clone(), p)).collect();
            let ordered: Vec<Provider> = ranked_urls.iter().filter_map(|u| by_url.get(u).cloned()).collect();

            let sem = Arc::new(tokio::sync::Semaphore::new(me.config.probe_concurrency.max(1)));
            let found_providers = Arc::new(Mutex::new(Vec::<Provider>::new()));
            let mut handles = Vec::with_capacity(ordered.len());
            for p in ordered {
                let permit_sem = sem.clone();
                let found_c = found_providers.clone();
                let http = me.probe_http.clone();
                let stats = me.stats.clone();
                let cid_c = cid.clone();
                let live_hit = live_c.clone();
                handles.push(tokio::spawn(async move {
                    let _permit = permit_sem.acquire().await.ok();
                    let url = format!("{}/piece/{}", p.service_url.trim_end_matches('/'), cid_c);
                    let start = std::time::Instant::now();
                    match http.head(&url).header("Accept-Encoding", "identity").send().await {
                        Ok(r) => {
                            let code = r.status().as_u16();
                            let ct = r.headers().get("content-type").and_then(|v| v.to_str().ok()).map(|s| s.to_string());
                            let ce = r.headers().get("content-encoding").and_then(|v| v.to_str().ok()).map(|s| s.to_string());
                            let cl: Option<i64> = r.headers().get("content-length").and_then(|v| v.to_str().ok()).and_then(|s| s.parse().ok());
                            if validate_piece_response_headers(code, ct.as_deref(), ce.as_deref(), cl, &cid_c).is_none() {
                                let rtt = start.elapsed().as_millis() as i64;
                                stats.record_header_success(&p.service_url, rtt, None);
                                found_c.lock().await.push(p.clone());
                                {
                                    let mut u = live_hit.urls.lock().unwrap();
                                    if !u.contains(&p.service_url) {
                                        u.push(p.service_url.clone());
                                        *u = stats.rank_urls(&u, 1_040_384);
                                    }
                                }
                                live_hit.notify.notify_waiters();
                            } else if code == 429 {
                                stats.record_rate_limit(&p.service_url, None);
                            } else if code >= 500 {
                                stats.record_transient_failure(&p.service_url);
                            }
                        }
                        Err(_) => {
                            stats.record_transient_failure(&p.service_url);
                        }
                    }
                }));
            }
            futures_util::future::join_all(handles).await;
            let mut final_providers = found_providers.lock().await.clone();
            let final_urls: Vec<String> = final_providers.iter().map(|p| p.service_url.clone()).collect();
            let ranked = me.stats.rank_urls(&final_urls, 1_040_384);
            final_providers.sort_by_key(|p| ranked.iter().position(|u| u == &p.service_url).unwrap_or(usize::MAX));
            me.piece_cache.lock().await.insert(
                key,
                CachedPiece {
                    providers: final_providers,
                    fetched_at_ms: now_ms(),
                    complete: true,
                },
            );
            *live_c.urls.lock().unwrap() = ranked;
            live_c.done.store(true, std::sync::atomic::Ordering::SeqCst);
            live_c.notify.notify_waiters();
        });
        live
    }

    /// HEAD-probe `ordered` providers; returns (serving providers, completed_normally).
    /// Emits early: stops once `target` serving providers found when target == 1.
    async fn probe(&self, ordered: Vec<Provider>, piece_cid: &str, target: usize) -> (Vec<Provider>, bool) {
        use futures_util::future::join_all;
        let sem = Arc::new(tokio::sync::Semaphore::new(self.config.probe_concurrency.max(1)));
        let found = Arc::new(Mutex::new(Vec::<Provider>::new()));
        let mut handles = Vec::new();
        for p in ordered {
            let permit_sem = sem.clone();
            let found_c = found.clone();
            let http = self.probe_http.clone();
            let stats = self.stats.clone();
            let cid = piece_cid.to_string();
            let want_single = target == 1;
            handles.push(tokio::spawn(async move {
                let _permit = permit_sem.acquire().await.ok();
                if want_single {
                    if !found_c.lock().await.is_empty() {
                        return;
                    }
                }
                let url = format!("{}/piece/{}", p.service_url.trim_end_matches('/'), cid);
                let start = std::time::Instant::now();
                let resp = http
                    .head(&url)
                    .header("Accept-Encoding", "identity")
                    .send()
                    .await;
                match resp {
                    Ok(r) => {
                        let code = r.status().as_u16();
                        let ct = r.headers().get("content-type").and_then(|v| v.to_str().ok()).map(|s| s.to_string());
                        let ce = r.headers().get("content-encoding").and_then(|v| v.to_str().ok()).map(|s| s.to_string());
                        let cl: Option<i64> = r.headers().get("content-length").and_then(|v| v.to_str().ok()).and_then(|s| s.parse().ok());
                        let reject = validate_piece_response_headers(code, ct.as_deref(), ce.as_deref(), cl, &cid);
                        if reject.is_none() {
                            let rtt = start.elapsed().as_millis() as i64;
                            stats.record_header_success(&p.service_url, rtt, None);
                            found_c.lock().await.push(p.clone());
                        } else if code == 429 {
                            stats.record_rate_limit(&p.service_url, None);
                        } else if code >= 500 {
                            stats.record_transient_failure(&p.service_url);
                        }
                        // 404/410 silently ignored
                    }
                    Err(_) => {
                        stats.record_transient_failure(&p.service_url);
                    }
                }
            }));
        }
        join_all(handles).await;
        let mut f = found.lock().await.clone();
        // re-rank serving set by stats
        let urls: Vec<String> = f.iter().map(|p| p.service_url.clone()).collect();
        let ranked = self.stats.rank_urls(&urls, 1_040_384);
        f.sort_by_key(|p| ranked.iter().position(|u| u == &p.service_url).unwrap_or(usize::MAX));
        (f, true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_normalization() {
        assert_eq!(normalize_service_url("https://sp.example/").as_deref(), Some("https://sp.example"));
        assert_eq!(normalize_service_url("  https://sp.example/path/ ").as_deref(), Some("https://sp.example/path"));
        assert!(normalize_service_url("ftp://sp.example").is_none());
        assert!(normalize_service_url("http://localhost:8080").is_none());
        assert!(normalize_service_url("http://127.0.0.1/x").is_none());
        assert!(normalize_service_url("").is_none());
    }
}
