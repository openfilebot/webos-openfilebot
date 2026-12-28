//! TV streaming path: multiplexed multi-SP Range reads, bounded RAM window,
//! sealed-block disk spill, and PieceCIDv2 root verification — no whole piece.
use foc_cache::config::{CdnPolicy, Config, PieceRef};
use foc_cache::stream::StreamingPiece;
use foc_cache::FocCache;
use foc_core::piece_cid::compute_piece_cid_v2;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

/// Range-capable SP double. Counts requests.
fn spawn_sp(body: Arc<Vec<u8>>, hits: Arc<AtomicUsize>) -> String {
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
                let mut range: Option<(usize, usize)> = None;
                for line in req.lines() {
                    if line.to_ascii_lowercase().starts_with("range:") {
                        let v = line.split(':').nth(1).unwrap_or("").trim();
                        if let Some(r) = v.strip_prefix("bytes=") {
                            let mut it = r.split('-');
                            range = Some((
                                it.next().unwrap_or("0").parse().unwrap_or(0),
                                it.next().unwrap_or("0").parse().unwrap_or(0),
                            ));
                        }
                    }
                }
                let (status, headers, payload) = if let Some((a, b)) = range {
                    let slice = body[a..=b.min(body.len() - 1)].to_vec();
                    (
                        206,
                        format!(
                            "Content-Type: application/octet-stream\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}",
                            slice.len(),
                            a,
                            a + slice.len() - 1,
                            body.len()
                        ),
                        slice,
                    )
                } else {
                    (
                        200,
                        format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()),
                        (*body).clone(),
                    )
                };
                let reason = if status == 206 { "Partial Content" } else { "OK" };
                let _ = s.write_all(format!("HTTP/1.1 {status} {reason}\r\n{headers}\r\nConnection: close\r\n\r\n").as_bytes());
                let _ = s.write_all(&payload);
            });
        }
    });
    format!("http://127.0.0.1:{port}")
}

/// Slow SP double: holds each request for `delay` and tracks peak overlap,
/// so a test can prove read-ahead is fetched in parallel, not one by one.
fn spawn_sp_slow(
    body: Arc<Vec<u8>>,
    delay: std::time::Duration,
    in_flight: Arc<AtomicUsize>,
    peak: Arc<AtomicUsize>,
) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut s) = stream else { break };
            let body = body.clone();
            let in_flight = in_flight.clone();
            let peak = peak.clone();
            std::thread::spawn(move || {
                let now = in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                peak.fetch_max(now, Ordering::SeqCst);
                let mut buf = [0u8; 8192];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                let mut range: Option<(usize, usize)> = None;
                for line in req.lines() {
                    if line.to_ascii_lowercase().starts_with("range:") {
                        let v = line.split(':').nth(1).unwrap_or("").trim();
                        if let Some(r) = v.strip_prefix("bytes=") {
                            let mut it = r.split('-');
                            range = Some((
                                it.next().unwrap_or("0").parse().unwrap_or(0),
                                it.next().unwrap_or("0").parse().unwrap_or(0),
                            ));
                        }
                    }
                }
                std::thread::sleep(delay);
                let payload = match range {
                    Some((a, b)) => body[a..=b.min(body.len() - 1)].to_vec(),
                    None => (*body).clone(),
                };
                let headers = match range {
                    Some((a, _)) => format!(
                        "Content-Type: application/octet-stream\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}",
                        payload.len(),
                        a,
                        a + payload.len() - 1,
                        body.len()
                    ),
                    None => format!(
                        "Content-Type: application/octet-stream\r\nContent-Length: {}",
                        payload.len()
                    ),
                };
                let status = if range.is_some() { 206 } else { 200 };
                let reason = if status == 206 { "Partial Content" } else { "OK" };
                let _ = s.write_all(format!("HTTP/1.1 {status} {reason}\r\n{headers}\r\nConnection: close\r\n\r\n").as_bytes());
                let _ = s.write_all(&payload);
                in_flight.fetch_sub(1, Ordering::SeqCst);
            });
        }
    });
    format!("http://127.0.0.1:{port}")
}

fn tv_config(dir: std::path::PathBuf, ram_blocks: usize, spill_bytes: u64) -> Config {
    let mut cfg = Config::smart_tv(dir);
    cfg.logical_block_shift = 0; // 127-byte blocks for tests
    cfg.ram_arena_max_bytes = 127 * ram_blocks;
    cfg.stream_disk_cache_bytes = spill_bytes;
    cfg
}

fn data(n: usize) -> Vec<u8> {
    (0..n).map(|i| ((i * 31 + 7) % 251) as u8).collect()
}

#[tokio::test]
async fn streams_multiplexed_bounded_and_spills_to_small_disk_cache() {
    let piece = data(127 * 20);
    let cid = compute_piece_cid_v2(&piece);
    let hits_a = Arc::new(AtomicUsize::new(0));
    let hits_b = Arc::new(AtomicUsize::new(0));
    let sp_a = spawn_sp(Arc::new(piece.clone()), hits_a.clone());
    let sp_b = spawn_sp(Arc::new(piece.clone()), hits_b.clone());
    let dir = std::env::temp_dir().join(format!("foc-stream-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let cache = Arc::new(FocCache::new(tv_config(dir.clone(), 2, 127 * 64)).unwrap());
    let stream = StreamingPiece::new(cache, PieceRef::new(cid, piece.len() as u64, vec![sp_a, sp_b]));

    assert_eq!(stream.total_bytes().await.unwrap(), piece.len() as u64);
    // Read the whole piece in block-sized steps, as the media server would.
    for block in 0..20u64 {
        let off = block * 127;
        let got = stream.read_stream(off, 127).await.unwrap();
        assert_eq!(got, piece[off as usize..off as usize + 127], "block {block}");
        assert!(stream.window_bytes() <= 127 * 2, "RAM window must stay bounded, got {}", stream.window_bytes());
    }
    // Multiplexed: both SPs served range requests.
    assert!(hits_a.load(Ordering::SeqCst) > 0, "SP A never used");
    assert!(hits_b.load(Ordering::SeqCst) > 0, "SP B never used");
    // Evicted read-ahead spilled to the small disk cache, not dropped.
    assert!(stream.spill_bytes() > 0, "expected blocks in disk spill");
    assert!(stream.spill_bytes() <= 127 * 64);
    assert!(!dir.join("pieces").exists() || std::fs::read_dir(dir.join("pieces")).map(|mut d| d.next().is_none()).unwrap_or(true),
        "streaming must not write whole pieces to disk");

    // Re-reading an evicted early block is a spill hit: no new SP requests.
    // Give fire-and-forget prefetch a moment to settle first.
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    let before = hits_a.load(Ordering::SeqCst) + hits_b.load(Ordering::SeqCst);
    let got = stream.read_stream(0, 127).await.unwrap();
    assert_eq!(got, piece[..127]);
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    let after = hits_a.load(Ordering::SeqCst) + hits_b.load(Ordering::SeqCst);
    assert_eq!(after, before, "spill hit must not re-ask an SP");
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn prefetch_fetches_many_blocks_ahead_concurrently() {
    let piece = data(127 * 40);
    let cid = compute_piece_cid_v2(&piece);
    let in_flight = Arc::new(AtomicUsize::new(0));
    let peak = Arc::new(AtomicUsize::new(0));
    let delay = std::time::Duration::from_millis(60);
    let sp_a = spawn_sp_slow(Arc::new(piece.clone()), delay, in_flight.clone(), peak.clone());
    let sp_b = spawn_sp_slow(Arc::new(piece.clone()), delay, in_flight.clone(), peak.clone());
    let dir = std::env::temp_dir().join(format!("foc-stream-prefetch-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let cache = Arc::new(FocCache::new(tv_config(dir.clone(), 64, 0)).unwrap());
    let stream = StreamingPiece::new(cache, PieceRef::new(cid, piece.len() as u64, vec![sp_a, sp_b]));

    // One demand read must set off a parallel read-ahead wave, so the
    // sequential reads that follow are served from the window, not the SPs.
    let got = stream.read_stream(0, 127).await.unwrap();
    assert_eq!(got, piece[..127]);
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while stream.window_bytes() < 127 * 8 && std::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert!(
        stream.window_bytes() >= 127 * 8,
        "read-ahead must fill well past the demand block, got {} bytes",
        stream.window_bytes()
    );
    assert!(
        peak.load(Ordering::SeqCst) >= 4,
        "read-ahead must overlap SP requests, peak in-flight was {}",
        peak.load(Ordering::SeqCst)
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn corrupt_sp_fails_closed_on_root_verification() {
    let piece = data(127 * 8);
    let cid = compute_piece_cid_v2(&piece);
    let mut bad = piece.clone();
    bad[300] ^= 0xFF;
    let sp = spawn_sp(Arc::new(bad), Arc::new(AtomicUsize::new(0)));
    let dir = std::env::temp_dir().join(format!("foc-stream-corrupt-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let cache = Arc::new(FocCache::new(tv_config(dir.clone(), 64, 0)).unwrap());
    let stream = StreamingPiece::new(cache, PieceRef::new(cid, piece.len() as u64, vec![sp]));
    let mut err = None;
    for block in 0..8u64 {
        if let Err(e) = stream.read_stream(block * 127, 127).await {
            err = Some(e);
            break;
        }
    }
    let err = err.expect("corrupt bytes must fail once the root is reconstructable");
    assert!(err.to_string().contains("Merkle root mismatch"), "err={err}");
    // And it stays failed.
    assert!(stream.read_stream(0, 10).await.is_err());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn smart_tv_never_uses_cdn() {
    let cfg = Config::smart_tv(std::path::PathBuf::from("/tmp/tv"));
    assert_eq!(cfg.cdn_policy, CdnPolicy::Disabled);
    // The sealed spill is sized from free storage for current TVs,
    // never above the 4 GiB cap (its exact size depends on the machine).
    assert!(cfg.stream_disk_cache_bytes <= 4 * 1024 * 1024 * 1024);
}
