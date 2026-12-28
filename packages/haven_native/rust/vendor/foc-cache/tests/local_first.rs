use foc_cache::config::{Config, PieceRef};
use foc_cache::FocCache;
use foc_core::piece_cid::compute_piece_cid_v2;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

/// Minimal HTTP/1.1 server: GET /piece/{cid} full + Range, HEAD probe.
fn spawn_server(body: Arc<Vec<u8>>, hits: Arc<AtomicUsize>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut s) = stream else { break };
            let body = body.clone();
            let hits = hits.clone();
            std::thread::spawn(move || {
                let mut buf = [0u8; 8192];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                hits.fetch_add(1, Ordering::SeqCst);
                let is_head = req.starts_with("HEAD");
                let mut range: Option<(usize, usize)> = None;
                for line in req.lines() {
                    if line.to_ascii_lowercase().starts_with("range:") {
                        let v = line.split(':').nth(1).unwrap_or("").trim();
                        if let Some(r) = v.strip_prefix("bytes=") {
                            let mut it = r.split('-');
                            let a: usize = it.next().unwrap_or("0").parse().unwrap_or(0);
                            let b: usize = it.next().unwrap_or("0").parse().unwrap_or(0);
                            range = Some((a, b));
                        }
                    }
                }
                let (status, headers, payload): (u16, String, Vec<u8>) = if is_head {
                    (200, format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()), Vec::new())
                } else if let Some((a, b)) = range {
                    let slice = body[a..=b].to_vec();
                    (206, format!("Content-Type: application/octet-stream\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}", slice.len(), a, b, body.len()), slice)
                } else {
                    (200, format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()), (*body).clone())
                };
                let reason = if status == 206 { "Partial Content" } else { "OK" };
                let resp = format!("HTTP/1.1 {status} {reason}\r\n{headers}\r\nConnection: close\r\n\r\n");
                let _ = s.write_all(resp.as_bytes());
                let _ = s.write_all(&payload);
            });
        }
    });
    format!("http://127.0.0.1:{port}")
}

#[tokio::test]
async fn local_first_and_multi_source() {
    // small piece via single-stream
    let small = vec![42u8; 5000];
    let cid_small = compute_piece_cid_v2(&small);
    let hits = Arc::new(AtomicUsize::new(0));
    let base = spawn_server(Arc::new(small.clone()), hits.clone());
    let dir = std::env::temp_dir().join(format!("foc-it-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let mut cfg = Config::desktop_or_mobile(dir.clone());
    cfg.min_stripe_bytes = 1_040_384;
    let cache = FocCache::new(cfg).unwrap();
    let r = PieceRef::new(cid_small.clone(), small.len() as u64, vec![base.clone()]);
    let got = cache.get(&r).await.unwrap();
    assert_eq!(got, small);
    let h1 = hits.load(Ordering::SeqCst);
    assert!(h1 >= 1);
    // second get is local-first: no new HTTP hits
    let got2 = cache.get(&r).await.unwrap();
    assert_eq!(got2, small);
    assert_eq!(hits.load(Ordering::SeqCst), h1, "cache hit must not hit network");

    // large piece via multi-source striping across 2 servers
    let big: Vec<u8> = (0..300_000usize).map(|i| (i % 251) as u8).collect();
    let cid_big = compute_piece_cid_v2(&big);
    let base2 = spawn_server(Arc::new(big.clone()), Arc::new(AtomicUsize::new(0)));
    let mut cfg2 = Config::desktop_or_mobile(dir.join("big"));
    cfg2.min_stripe_bytes = 1000;
    cfg2.logical_block_shift = 8; // 32512-byte blocks
    let cache2 = FocCache::new(cfg2).unwrap();
    let r2 = PieceRef::new(cid_big, big.len() as u64, vec![base, base2]);
    let got_big = cache2.get(&r2).await.unwrap();
    assert_eq!(got_big, big);
    let _ = std::fs::remove_dir_all(&dir);
}
