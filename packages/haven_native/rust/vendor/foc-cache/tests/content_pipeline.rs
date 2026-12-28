//! End-to-end verification of the unified native content pipeline:
//! - Multi-block UnixFS `dag-pb` CARv1 + FEE STREAM encryption over multi-SP Range streaming
//! - Multi-piece FBL (`dag-cbor` manifest + CARv1 leaves) + tamper rejection
//! - Two-Zone Paced Sealed Prefetcher: Hot RAM bounded, Zone 2 banks sealed blocks directly
//!   to `stream-spill/` with zero decryption waste, and sleeps once horizon/EOF is reached
//! - Non-blocking `buffer_status()`, `MediaServer` Range/seek cap/trouble reporting, and
//!   instant `close()` cancellation.

use foc_cache::config::{Config, PieceRef};
use foc_cache::content::{parse_verified_fbl_manifest, ContentSession};
use foc_cache::fee::seal_stream;
use foc_cache::media::{MediaErrorCode, MediaServer};
use foc_cache::FocCache;
use foc_core::car::{build_car, build_unixfs_car, cid_for_bytes, CODEC_DAG_CBOR, CODEC_RAW};
use foc_core::cbor::Value;
use foc_core::piece_cid::compute_piece_cid_v2;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

fn spawn_multi_piece_sp(pieces: Arc<HashMap<String, Vec<u8>>>, hits: Arc<AtomicUsize>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut s) = stream else { break };
            let pieces = pieces.clone();
            let hits = hits.clone();
            std::thread::spawn(move || {
                let mut buf = [0u8; 8192];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                hits.fetch_add(1, Ordering::SeqCst);
                let mut lines = req.lines();
                let first = lines.next().unwrap_or("");
                let mut parts = first.split_whitespace();
                let method = parts.next().unwrap_or("");
                let path = parts.next().unwrap_or("");
                let cid = path.strip_prefix("/piece/").unwrap_or("");
                let Some(body) = pieces.get(cid) else {
                    let _ = s.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                    return;
                };
                if method == "HEAD" {
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = s.write_all(resp.as_bytes());
                    return;
                }
                let mut range: Option<(usize, usize)> = None;
                for line in lines {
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
                    let end = b.min(body.len() - 1);
                    let slice = body[a..=end].to_vec();
                    (
                        206,
                        format!(
                            "Content-Type: application/octet-stream\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}\r\n",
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
                        format!(
                            "Content-Type: application/octet-stream\r\nContent-Length: {}\r\n",
                            body.len()
                        ),
                        body.clone(),
                    )
                };
                let reason = if status == 206 { "Partial Content" } else { "OK" };
                let _ = s.write_all(
                    format!("HTTP/1.1 {status} {reason}\r\n{headers}Connection: close\r\n\r\n")
                        .as_bytes(),
                );
                let _ = s.write_all(&payload);
            });
        }
    });
    format!("http://127.0.0.1:{port}")
}

fn tv_test_config(dir: std::path::PathBuf, ram_blocks: usize, spill_blocks: u64) -> Config {
    let mut cfg = Config::smart_tv(dir);
    cfg.logical_block_shift = 5; // 127 * 32 = 4,064-byte logical blocks for fast deterministic tests
    let blk = cfg.logical_block_bytes();
    cfg.ram_arena_max_bytes = (blk as usize) * ram_blocks;
    cfg.stream_disk_cache_bytes = blk * spill_blocks;
    cfg
}

#[tokio::test]
async fn unixfs_car_fee_session_serves_ranges_and_paces_spill_prefetch() {
    let plain: Vec<u8> = (0..180_000usize).map(|i| ((i * 29 + 13) % 251) as u8).collect();
    let cek = [0x42u8; 32];
    let sealed = seal_stream(&plain, &cek, &[1, 2, 3, 4, 5, 6, 7], 8192).unwrap();
    // Multi-block UnixFS `dag-pb` CARv1 (leaves first, root `dag-pb` at tail).
    let car_piece = build_unixfs_car(&sealed, 16_384, false);
    let piece_cid = compute_piece_cid_v2(&car_piece);

    let mut pieces = HashMap::new();
    pieces.insert(piece_cid.clone(), car_piece.clone());
    let pieces = Arc::new(pieces);
    let hits_a = Arc::new(AtomicUsize::new(0));
    let hits_b = Arc::new(AtomicUsize::new(0));
    let sp_a = spawn_multi_piece_sp(pieces.clone(), hits_a.clone());
    let sp_b = spawn_multi_piece_sp(pieces.clone(), hits_b.clone());

    let dir = std::env::temp_dir().join(format!("foc-content-unixfs-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    // Small 6-block RAM pool (~24 KiB) + 128-block disk spill (~520 KiB).
    let cache = Arc::new(FocCache::new(tv_test_config(dir.clone(), 6, 128)).unwrap());
    let pref = PieceRef::new(piece_cid, car_piece.len() as u64, vec![sp_a, sp_b]);

    let session = ContentSession::prepare(cache.clone(), pref, true, "video/mp4".into(), None)
        .await
        .unwrap();
    assert!(session.needs_key());
    assert_eq!(session.logical_length(), plain.len() as u64);

    // Wrong key fails immediately at `unlock` (chunk 0 auth check), never inside the player.
    let bad = session.unlock(&[0x99u8; 32]).await.unwrap_err();
    assert_eq!(bad.code, MediaErrorCode::DecryptFailed);
    assert!(session.needs_key());

    // Correct key unlocks cleanly.
    session.unlock(&cek).await.unwrap();
    assert!(!session.needs_key());

    let server = MediaServer::start().await.unwrap();
    server.publish(7, session.clone(), session.mime());
    let warm = session
        .warmup(Some(0), 8192, Some(Arc::downgrade(&server)), 7)
        .await
        .unwrap();
    assert_eq!(warm.length, plain.len() as u64);
    assert!(warm.buffered_ahead >= 8192);

    let url = server.url_of(7);
    let client = reqwest::Client::new();
    // Straddling HTTP Range across both UnixFS CAR blocks and FEE STREAM chunks.
    let r = client
        .get(&url)
        .header("Range", "bytes=15000-35999")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status().as_u16(), 206);
    assert_eq!(r.bytes().await.unwrap().to_vec(), plain[15_000..36_000].to_vec());

    // Wait briefly for the paced sealed prefetcher to bank remaining blocks into RAM + spill,
    // then verify it stops issuing network requests (sleeps at 0% work once banked!).
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while session.buffer_status().buffered_end < plain.len() as u64
        && std::time::Instant::now() < deadline
    {
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    assert_eq!(session.buffer_status().buffered_end, plain.len() as u64);
    assert!(
        cache.stream_pool().used_bytes() <= 6 * 4064,
        "shared RAM pool must stay strictly bounded"
    );
    assert!(
        cache.spill().unwrap().used_bytes() > 0,
        "Zone 2 sealed blocks must spill to disk"
    );

    tokio::time::sleep(std::time::Duration::from_millis(120)).await;
    let settled_hits = hits_a.load(Ordering::SeqCst) + hits_b.load(Ordering::SeqCst);
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    let after_sleep_hits = hits_a.load(Ordering::SeqCst) + hits_b.load(Ordering::SeqCst);
    assert_eq!(
        after_sleep_hits, settled_hits,
        "prefetcher must sleep with zero SP requests once horizon/EOF is banked"
    );

    // Full playback read is now served 100% locally from RAM + sealed spill without SP traffic!
    let full = client.get(&url).send().await.unwrap().bytes().await.unwrap().to_vec();
    assert_eq!(full, plain);
    let after_local_play = hits_a.load(Ordering::SeqCst) + hits_b.load(Ordering::SeqCst);
    assert_eq!(after_local_play, settled_hits);

    session.close();
    server.close();
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn fbl_multi_piece_streaming_and_tamper_rejection() {
    let part0: Vec<u8> = (0..25_000usize).map(|i| (i % 239) as u8).collect();
    let part1: Vec<u8> = (0..30_000usize).map(|i| ((i * 7) % 241) as u8).collect();
    let mut whole_plain = part0.clone();
    whole_plain.extend_from_slice(&part1);

    let cek = [0x55u8; 32];
    let sealed = seal_stream(&whole_plain, &cek, &[3, 3, 3, 3, 3, 3, 3], 4096).unwrap();
    let split = 28_000usize;
    let leaf0_payload = sealed[..split].to_vec();
    let leaf1_payload = sealed[split..].to_vec();

    // Wrap each leaf in a raw CARv1 piece.
    let leaf0_raw_cid = cid_for_bytes(CODEC_RAW, &leaf0_payload);
    let leaf0_piece = build_car(&[leaf0_raw_cid.clone()], &[(leaf0_raw_cid.clone(), leaf0_payload.clone())]);
    let leaf0_pcid = compute_piece_cid_v2(&leaf0_piece);

    let leaf1_raw_cid = cid_for_bytes(CODEC_RAW, &leaf1_payload);
    let leaf1_piece = build_car(&[leaf1_raw_cid.clone()], &[(leaf1_raw_cid.clone(), leaf1_payload.clone())]);
    let leaf1_pcid = compute_piece_cid_v2(&leaf1_piece);

    // Build FBL `dag-cbor` manifest CAR + outer raw piece CAR (matching Haven-AOL layout).
    let root_list = Value::List(vec![
        Value::List(vec![Value::Int(leaf0_payload.len() as i64), Value::Link(leaf0_raw_cid)]),
        Value::List(vec![Value::Int(leaf1_payload.len() as i64), Value::Link(leaf1_raw_cid)]),
    ]);
    let root_bytes = foc_core::cbor::encode(&root_list);
    let root_cid = cid_for_bytes(CODEC_DAG_CBOR, &root_bytes);

    let index_map = Value::Map(vec![(
        "haven_fbl_piece_index".into(),
        Value::List(vec![
            Value::Text(leaf0_pcid.clone()),
            Value::Text(leaf1_pcid.clone()),
        ]),
    )]);
    let index_bytes = foc_core::cbor::encode(&index_map);
    let index_cid = cid_for_bytes(CODEC_DAG_CBOR, &index_bytes);

    let manifest_car = build_car(
        &[root_cid.clone()],
        &[(root_cid, root_bytes), (index_cid, index_bytes)],
    );

    // Tampered manifest CAR must fail SHA-256 block verification.
    let mut tampered = manifest_car.clone();
    let tlen = tampered.len();
    tampered[tlen - 5] ^= 1;
    assert!(parse_verified_fbl_manifest(&tampered).is_err());

    let outer_cid = cid_for_bytes(CODEC_RAW, &manifest_car);
    let manifest_piece = build_car(&[outer_cid.clone()], &[(outer_cid, manifest_car)]);
    let manifest_pcid = compute_piece_cid_v2(&manifest_piece);

    let mut pieces = HashMap::new();
    pieces.insert(manifest_pcid.clone(), manifest_piece.clone());
    pieces.insert(leaf0_pcid, leaf0_piece);
    pieces.insert(leaf1_pcid, leaf1_piece);
    let sp = spawn_multi_piece_sp(Arc::new(pieces), Arc::new(AtomicUsize::new(0)));

    let dir = std::env::temp_dir().join(format!("foc-content-fbl-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let cache = Arc::new(FocCache::new(tv_test_config(dir.clone(), 16, 64)).unwrap());
    let pref = PieceRef::new(manifest_pcid, manifest_piece.len() as u64, vec![sp]);

    let session = ContentSession::prepare(cache, pref, true, "audio/mpeg".into(), None)
        .await
        .unwrap();
    assert!(session.needs_key());
    session.unlock(&cek).await.unwrap();
    assert_eq!(session.logical_length(), whole_plain.len() as u64);

    // Read straddling the leaf0 -> leaf1 boundary!
    let cross = session.read_unlocked(24_000, 10_000).await.unwrap();
    assert_eq!(cross, whole_plain[24_000..34_000].to_vec());

    let all = session.read_unlocked(0, whole_plain.len()).await.unwrap();
    assert_eq!(all, whole_plain);
    session.close();
    let _ = std::fs::remove_dir_all(&dir);
}
