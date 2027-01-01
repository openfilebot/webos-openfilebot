//! Chaos + SeekablePiece + FblSession integration tests against local adversarial servers.
use foc_cache::config::{Config, PieceRef};
use foc_cache::fbl_session::FblResidency;
use foc_cache::FocCache;
use foc_core::car::{build_car, cid_for_bytes};
use foc_core::cbor::Value;
use foc_core::piece_cid::compute_piece_cid_v2;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::Arc;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Good,
    Corrupt,  // flip a byte in every body
    Poison,   // 200 text/html for everything
    Range200, // ignore Range, always 200 full body
    Slow,     // 1200ms delay, then Good
}

fn spawn(pieces: Arc<HashMap<String, Vec<u8>>>, mode: Mode) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut s) = stream else { break };
            let pieces = pieces.clone();
            std::thread::spawn(move || {
                let mut buf = [0u8; 16384];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                if mode == Mode::Slow {
                    std::thread::sleep(std::time::Duration::from_millis(1200));
                }
                // path /piece/{cid}
                let cid = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .and_then(|p| p.strip_prefix("/piece/"))
                    .unwrap_or("")
                    .to_string();
                let Some(mut body) = pieces.get(&cid).cloned() else {
                    let _ = s.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return;
                };
                if mode == Mode::Corrupt && !body.is_empty() {
                    let mid = body.len() / 2;
                    body[mid] ^= 0xFF;
                }
                let is_head = req.starts_with("HEAD");
                if mode == Mode::Poison {
                    let html = b"<html>parked</html>";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        html.len()
                    );
                    let _ = s.write_all(resp.as_bytes());
                    if !is_head {
                        let _ = s.write_all(html);
                    }
                    return;
                }
                let mut range: Option<(usize, usize)> = None;
                if mode != Mode::Range200 {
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
                }
                let (status, headers, payload): (u16, String, Vec<u8>) = if is_head {
                    (200, format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()), Vec::new())
                } else if let Some((a, b)) = range {
                    let slice = body[a..=b].to_vec();
                    (206, format!("Content-Type: application/octet-stream\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}", slice.len(), a, b, body.len()), slice)
                } else {
                    (200, format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()), body)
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

fn tmpdir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("foc-chaos-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn one_piece_map(cid: &str, bytes: Vec<u8>) -> Arc<HashMap<String, Vec<u8>>> {
    Arc::new(HashMap::from([(cid.to_string(), bytes)]))
}

#[tokio::test]
async fn seekable_reads_bounds_and_demand() {
    let data: Vec<u8> = (0..50_000usize).map(|i| (i % 253) as u8).collect();
    let cid = compute_piece_cid_v2(&data);
    let base = spawn(one_piece_map(&cid, data.clone()), Mode::Good);
    let cache = Arc::new(FocCache::new(Config::desktop_or_mobile(tmpdir("seek"))).unwrap());
    let pref = PieceRef::new(cid, data.len() as u64, vec![base]);
    let seek = cache.clone().open_seekable(pref.clone());
    assert_eq!(seek.await_total_bytes().await.unwrap(), 50_000);
    // tail read (moov-style seek) + straddle + head
    assert_eq!(seek.read_at(49_000, 1000).await.unwrap(), data[49_000..50_000].to_vec());
    assert_eq!(seek.read_at(123, 777).await.unwrap(), data[123..900].to_vec());
    assert!(seek.control().snapshot_demands().await.iter().any(|(s, _)| *s == 49_000));
    // out of bounds fails closed; zero-length is empty
    assert!(seek.read_at(49_999, 2).await.is_err());
    assert_eq!(seek.read_at(10, 0).await.unwrap().len(), 0);
    assert!(seek.is_complete());
    seek.close();
}

struct FblFixture {
    manifest_ref_cid: String,
    root_cid: Vec<u8>,
    original: Vec<u8>,
    leaf_piece_cids: Vec<String>,
    pieces: HashMap<String, Vec<u8>>,
}

fn build_fbl(leaf_payloads: &[Vec<u8>]) -> FblFixture {
    let mut pieces: HashMap<String, Vec<u8>> = HashMap::new();
    let mut entries: Vec<Value> = Vec::new();
    let mut leaf_piece_cids = Vec::new();
    let mut original = Vec::new();
    for payload in leaf_payloads {
        original.extend_from_slice(payload);
        let leaf_cid = cid_for_bytes(0x55, payload);
        let leaf_car = build_car(std::slice::from_ref(&leaf_cid), &[(leaf_cid.clone(), payload.clone())]);
        let leaf_piece_cid = compute_piece_cid_v2(&leaf_car);
        pieces.insert(leaf_piece_cid.clone(), leaf_car);
        leaf_piece_cids.push(leaf_piece_cid);
        entries.push(Value::List(vec![
            Value::Int(payload.len() as i64),
            Value::Link(leaf_cid),
        ]));
    }
    let root_block = foc_core::cbor::encode(&Value::List(entries));
    let root_cid = cid_for_bytes(0x71, &root_block);
    let index_block = foc_core::cbor::encode(&Value::Map(vec![(
        "haven_fbl_piece_index".to_string(),
        Value::List(leaf_piece_cids.iter().map(|c| Value::Text(c.clone())).collect()),
    )]));
    let index_cid = cid_for_bytes(0x71, &index_block);
    let manifest_car = build_car(
        std::slice::from_ref(&root_cid),
        &[(root_cid.clone(), root_block), (index_cid, index_block)],
    );
    let manifest_cid = compute_piece_cid_v2(&manifest_car);
    pieces.insert(manifest_cid.clone(), manifest_car);
    FblFixture { manifest_ref_cid: manifest_cid, root_cid, original, leaf_piece_cids, pieces }
}

#[tokio::test]
async fn native_scoped_playback_prefetches_only_verified_lan_leaves() {
    use foc_cache::content::ContentSession;
    use foc_cache::fee::seal_stream;
    use foc_cache::lan::{LanGateway, RawContentRef, RetrievalPolicy::*};
    use foc_cache::media::RangeSource;
    use foc_cache::store::DiskStore;
    use foc_core::fbl::FblCids;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::time::timeout;

    let key = [31; 32];
    let plain: Vec<u8> = (0..9203).map(|n| (n % 211) as u8).collect();
    let sealed = seal_stream(&plain, &key, &[1, 2, 3, 4, 5, 6, 7], 4096).unwrap();
    let leaves = vec![sealed[..5000].to_vec(), sealed[5000..].to_vec()];
    let fx = build_fbl(&leaves);
    let inner = &fx.pieces[&fx.manifest_ref_cid];
    let raw = cid_for_bytes(0x55, inner);
    let outer = build_car(std::slice::from_ref(&raw), &[(raw.clone(), inner.clone())]);
    let id = compute_piece_cid_v2(&outer);
    let provider = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = match listener.local_addr().unwrap() {
        std::net::SocketAddr::V4(addr) => addr,
        _ => unreachable!(),
    };
    let wait = Duration::from_secs(3);
    let gateways = [LanGateway::new(addr, wait).unwrap()];
    let manifest = RawContentRef {
        encrypted_root_cid: FblCids::encode(&raw).unwrap(),
        logical_size: inner.len() as u64,
        car_piece: Some(PieceRef::new(
            id.clone(),
            outer.len() as u64,
            vec![format!("http://{}", provider.local_addr().unwrap())],
        )),
    };
    let dir = tmpdir("native-scoped");
    {
        let disk = DiskStore::open(&dir, 1024 * 1024, Duration::ZERO).unwrap();
        disk.put(&id, &outer).unwrap();
        let first = &fx.leaf_piece_cids[0];
        disk.put(first, &fx.pieces[first]).unwrap();
    }
    let mut config = Config::desktop_or_mobile(dir);
    config.enable_provider_lookup = false;
    let cache = Arc::new(FocCache::new(config).unwrap());
    let prepare = |policy| {
        ContentSession::prepare_multipart(
            cache.clone(),
            &manifest,
            &fx.root_cid,
            policy,
            &gateways,
            8192,
            "audio/test".into(),
        )
    };
    let offline = prepare(DeviceOnly).await.unwrap();
    offline.unlock(&key).await.unwrap();
    assert!(offline.read_at(4095, 2).await.is_err());
    offline.close();
    assert!(timeout(Duration::from_millis(50), listener.accept())
        .await
        .is_err());

    let session = prepare(LocalOnly).await.unwrap();
    assert!(session.needs_key());
    assert!(session.read_at(0, 1).await.is_err());
    assert!(session.unlock(&[0; 32]).await.is_err());
    session.unlock(&key).await.unwrap();
    assert_eq!(session.logical_length(), plain.len() as u64);
    assert_eq!(session.buffer_status().buffered_end, 4096);
    session.warmup(Some(0), 100, None, 1).await.unwrap();
    let (mut socket, _) = timeout(wait, listener.accept()).await.unwrap().unwrap();
    let mut request = Vec::new();
    while !request.ends_with(b"\r\n\r\n") {
        request.push(socket.read_u8().await.unwrap());
        assert!(request.len() < 8192);
    }
    let cid = FblCids::encode(&cid_for_bytes(0x55, &leaves[1])).unwrap();
    assert!(request.starts_with(format!("GET /ipfs/{cid}?format=raw ").as_bytes()));
    assert_eq!(session.buffer_status().buffered_end, 4096);
    socket
        .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        .await
        .unwrap();
    drop(socket);
    // A failed prefetch cannot poison the slot or upgrade the caller's policy.
    let foreground = session.clone();
    let retry = tokio::spawn(async move { foreground.read_at(4095, 4098).await });
    let (mut socket, _) = timeout(wait, listener.accept()).await.unwrap().unwrap();
    let mut second = Vec::new();
    while !second.ends_with(b"\r\n\r\n") {
        second.push(socket.read_u8().await.unwrap());
        assert!(second.len() < 8192);
    }
    assert!(second.starts_with(format!("GET /ipfs/{cid}?format=raw ").as_bytes()));
    assert_eq!(session.buffer_status().buffered_end, 4096);
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        leaves[1].len()
    );
    socket.write_all(header.as_bytes()).await.unwrap();
    socket.write_all(&leaves[1]).await.unwrap();
    assert_eq!(
        timeout(wait, retry).await.unwrap().unwrap().unwrap(),
        plain[4095..8193]
    );
    assert_eq!(session.buffer_status().buffered_end, plain.len() as u64);
    let server = foc_cache::media::MediaServer::start().await.unwrap();
    server.publish(1, session.clone(), "audio/mpeg");
    let response = reqwest::Client::builder()
        .no_proxy()
        .timeout(wait)
        .build()
        .unwrap()
        .get(server.url_of(1))
        .header("Range", "bytes=4090-8199")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status().as_u16(), 206);
    assert_eq!(response.headers()["content-range"], "bytes 4090-8199/9203");
    assert_eq!(&response.bytes().await.unwrap()[..], &plain[4090..8200]);
    server.withdraw(1);
    server.close();
    assert!(session.read_at(u64::MAX, 2).await.is_err());
    cache.on_network_changed();
    assert!(session.read_at(0, 1).await.is_err());
    assert_eq!(session.buffer_status().buffered_ahead, 0);
    session.close();
    assert!(timeout(Duration::from_millis(50), provider.accept())
        .await
        .is_err());
    assert!(!cache.exists(&fx.leaf_piece_cids[1]));
}

#[tokio::test]
async fn scoped_multipart_lan_fee_seeks_and_corruption() {
    use foc_cache::fee::seal_stream;
    use foc_cache::lan::{LanGateway, RawContentRef, RetrievalPolicy::LocalOnly};
    use foc_cache::media::{FeeRangeSource, RangeSource};
    use foc_core::fbl::FblCids;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let key = [19; 32];
    let plain: Vec<u8> = (0..9203).map(|i| (i % 239) as u8).collect();
    let sealed = seal_stream(&plain, &key, &[1, 2, 3, 4, 5, 6, 7], 4096).unwrap();
    let leaves = vec![sealed[..4050].to_vec(), sealed[4050..].to_vec()];
    let fx = build_fbl(&leaves);
    let inner = fx.pieces[&fx.manifest_ref_cid].clone();
    let cid = |bytes: &[u8]| FblCids::encode(&cid_for_bytes(0x55, bytes)).unwrap();
    let manifest = RawContentRef {
        encrypted_root_cid: cid(&inner),
        logical_size: inner.len() as u64,
        car_piece: None,
    };
    for corrupt in [false, true] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = match listener.local_addr().unwrap() {
            std::net::SocketAddr::V4(addr) => addr,
            _ => unreachable!(),
        };
        let mut responses = vec![inner.clone(), leaves[0].clone(), leaves[1].clone()];
        let roots: Vec<_> = responses.iter().map(|body| cid(body)).collect();
        if corrupt {
            // Corrupt a byte outside the requested slice.
            *responses[2].last_mut().unwrap() ^= 1;
        }
        let server = tokio::spawn(async move {
            for (root, body) in roots.into_iter().zip(responses) {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                while !request.ends_with(b"\r\n\r\n") {
                    request.push(socket.read_u8().await.unwrap());
                    assert!(request.len() < 8192);
                }
                let request = String::from_utf8(request).unwrap().to_lowercase();
                assert!(request.starts_with(&format!("get /ipfs/{root}?format=raw ")));
                assert!(!request.contains("authorization:"));
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                socket.write_all(header.as_bytes()).await.unwrap();
                socket.write_all(&body).await.unwrap();
            }
        });
        let gateway = LanGateway::new(addr, Duration::from_secs(2)).unwrap();
        let cache = Arc::new(FocCache::new(Config::desktop_or_mobile(tmpdir("fee-lan"))).unwrap());
        let source = cache
            .open_multipart(&manifest, &fx.root_cid, LocalOnly, &[gateway], 8192)
            .await
            .unwrap();
        source.prefetch_at(0).await.unwrap();
        if corrupt {
            assert!(source.read_at(4049, 2).await.is_err());
        } else {
            let fee = FeeRangeSource::open(Arc::new(source), &key).await.unwrap();
            for (offset, length) in [(3970, 200), (8190, 40), (0, 9203)] {
                assert_eq!(
                    fee.read_at(offset as u64, length).await.unwrap(),
                    plain[offset..offset + length]
                );
            }
        }
        tokio::time::timeout(Duration::from_secs(3), server)
            .await
            .unwrap()
            .unwrap();
        assert!(fx.leaf_piece_cids.iter().all(|id| !cache.exists(id)));
    }
}

#[tokio::test]
async fn scoped_multipart_seeks_verify_leaves_and_enforce_policy() {
    use foc_cache::lan::{RawContentRef, RetrievalPolicy::*};
    use foc_cache::media::RangeSource;
    use foc_cache::store::DiskStore;
    use foc_core::fbl::FblCids;
    use std::time::Duration;

    let fx = build_fbl(&[b"abcdef".to_vec(), b"ghij".to_vec()]);
    let inner = &fx.pieces[&fx.manifest_ref_cid];
    let raw = cid_for_bytes(0x55, inner);
    let outer = build_car(std::slice::from_ref(&raw), &[(raw.clone(), inner.clone())]);
    let id = compute_piece_cid_v2(&outer);
    let dir = tmpdir("scoped-fbl");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let mut manifest = RawContentRef {
        encrypted_root_cid: FblCids::encode(&raw).unwrap(),
        logical_size: inner.len() as u64,
        car_piece: Some(PieceRef::new(id.clone(), outer.len() as u64, vec![base])),
    };
    {
        let disk = DiskStore::open(&dir, 1024 * 1024, Duration::ZERO).unwrap();
        disk.put(&id, &outer).unwrap();
        for leaf in &fx.leaf_piece_cids {
            disk.put(leaf, &fx.pieces[leaf]).unwrap();
        }
    }
    let cache = Arc::new(FocCache::new(Config::desktop_or_mobile(dir)).unwrap());
    let reader = cache
        .open_multipart(&manifest, &fx.root_cid, LocalOnly, &[], 10)
        .await
        .unwrap();
    assert_eq!(reader.length().await.unwrap(), 10);
    assert_eq!(reader.read_at(4, 5).await.unwrap(), b"efghi");
    assert!(reader.read_at(u64::MAX, 2).await.is_err());
    assert!(cache
        .open_multipart(&manifest, &fx.root_cid, LocalOnly, &[], 5)
        .await
        .is_err());
    cache.on_network_changed();
    assert!(reader.read_at(0, 1).await.is_err());
    cache.remove(&fx.leaf_piece_cids[1]);
    for policy in [LocalOnly, DeviceOnly] {
        let reader = cache
            .open_multipart(&manifest, &fx.root_cid, policy, &[], 10)
            .await
            .unwrap();
        assert!(reader.read_at(5, 2).await.is_err());
    }
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    let mut pieces = fx.pieces.clone();
    pieces.insert(id, outer);
    let mut incomplete = pieces.clone();
    incomplete.remove(&fx.leaf_piece_cids[0]);
    manifest.car_piece.as_mut().unwrap().provider_service_urls =
        vec![spawn(Arc::new(incomplete), Mode::Good)];
    let remote = cache
        .open_multipart(&manifest, &fx.root_cid, RemoteOnly, &[], 10)
        .await
        .unwrap();
    assert!(cache.exists(&fx.leaf_piece_cids[0]));
    assert!(remote.read_at(0, 1).await.is_err());
    manifest.car_piece.as_mut().unwrap().provider_service_urls =
        vec![spawn(Arc::new(pieces), Mode::Good)];
    let remote = cache
        .open_multipart(&manifest, &fx.root_cid, RemoteOnly, &[], 10)
        .await
        .unwrap();
    assert_eq!(remote.read_at(0, 10).await.unwrap(), fx.original);
    assert!(!cache.exists(&fx.leaf_piece_cids[1]));
}

#[tokio::test]
async fn fbl_session_reads_residency_and_streams() {
    let leaves: Vec<Vec<u8>> = vec![
        (0..1000).map(|i| (i % 251) as u8).collect(),
        (0..2000).map(|i| ((i * 3) % 251) as u8).collect(),
        (0..500).map(|i| ((i * 7) % 251) as u8).collect(),
    ];
    let fx = build_fbl(&leaves);
    let base = spawn(Arc::new(fx.pieces.clone()), Mode::Good);
    let dir = tmpdir("fbl");
    let cache = Arc::new(FocCache::new(Config::desktop_or_mobile(dir)).unwrap());
    let mref = PieceRef::new(fx.manifest_ref_cid.clone(), 0, vec![base]);

    // or_null opens real manifests; residency starts manifest-only after manifest fetch
    let session = cache
        .clone()
        .open_fbl_session_or_null(mref.clone(), 8 * 1024 * 1024, false)
        .await
        .expect("manifest should open");
    assert_eq!(session.root_cid(), fx.root_cid.as_slice());
    assert_eq!(session.leaf_piece_cids(), fx.leaf_piece_cids);
    assert_eq!(session.size().await.unwrap(), 3500);
    assert_eq!(cache.fbl_residency(&fx.manifest_ref_cid), Some(FblResidency::ManifestOnly));
    assert_eq!(cache.declared_fbl_size(&fx.manifest_ref_cid), Some(3500));
    assert!(!cache.has_complete_content(&fx.manifest_ref_cid));

    // reads: whole, leaf-straddling, tail
    assert_eq!(session.read_at(0, 3500).await.unwrap(), fx.original);
    assert_eq!(session.read_at(900, 400).await.unwrap(), fx.original[900..1300].to_vec());
    assert_eq!(session.read_at(3400, 100).await.unwrap(), fx.original[3400..3500].to_vec());
    assert!(session.read_at(3499, 2).await.is_err());

    // after reads every leaf is resident
    assert_eq!(cache.fbl_residency(&fx.manifest_ref_cid), Some(FblResidency::Complete));
    assert!(cache.has_complete_content(&fx.manifest_ref_cid));
    assert!(session.is_complete());

    // streaming reassembles identical bytes
    let joined: Vec<u8> = session.stream_chunks(700).await.unwrap().concat();
    assert_eq!(joined, fx.original);
    session.close();

    // non-manifest piece -> None
    let plain = vec![9u8; 4000];
    let plain_cid = compute_piece_cid_v2(&plain);
    let base2 = spawn(one_piece_map(&plain_cid, plain), Mode::Good);
    let pref = PieceRef::new(plain_cid, 4000, vec![base2]);
    assert!(cache.clone().open_fbl_session_or_null(pref, 8 * 1024 * 1024, false).await.is_none());
}

#[tokio::test]
async fn fbl_corrupt_leaf_fails_sha_and_evicts() {
    // Honest PieceCIDv2 over a CAR whose payload does NOT match the FBL leaf CID.
    let good_payload: Vec<u8> = (0..800).map(|i| (i % 251) as u8).collect();
    let leaf_cid = cid_for_bytes(0x55, &good_payload);
    let tampered = vec![0xEEu8; 800];
    let bad_car = build_car(std::slice::from_ref(&leaf_cid), &[(leaf_cid.clone(), tampered)]);
    let bad_leaf_piece = compute_piece_cid_v2(&bad_car);

    let root_block = foc_core::cbor::encode(&Value::List(vec![Value::List(vec![
        Value::Int(800),
        Value::Link(leaf_cid.clone()),
    ])]));
    let root_cid = cid_for_bytes(0x71, &root_block);
    let index_block = foc_core::cbor::encode(&Value::Map(vec![(
        "haven_fbl_piece_index".to_string(),
        Value::List(vec![Value::Text(bad_leaf_piece.clone())]),
    )]));
    let index_cid = cid_for_bytes(0x71, &index_block);
    let manifest_car = build_car(
        std::slice::from_ref(&root_cid),
        &[(root_cid.clone(), root_block), (index_cid, index_block)],
    );
    let manifest_cid = compute_piece_cid_v2(&manifest_car);
    let pieces = Arc::new(HashMap::from([
        (manifest_cid.clone(), manifest_car),
        (bad_leaf_piece.clone(), bad_car),
    ]));
    let base = spawn(pieces, Mode::Good);
    let cache = Arc::new(FocCache::new(Config::desktop_or_mobile(tmpdir("fblbad"))).unwrap());
    let mref = PieceRef::new(manifest_cid, 0, vec![base]);
    let session = FocCache::open_fbl_session(cache.clone(), None, mref, false).await.unwrap();
    let err = session.read_at(0, 800).await.unwrap_err();
    assert!(format!("{err}").contains("SHA-256"), "err={err}");
    assert!(!cache.exists(&bad_leaf_piece), "poisoned leaf must be evicted");
    session.close();
}

#[tokio::test]
async fn chaos_corrupt_stripe_recovers_solo() {
    let big: Vec<u8> = (0..300_000usize).map(|i| (i % 251) as u8).collect();
    let cid = compute_piece_cid_v2(&big);
    let good = spawn(one_piece_map(&cid, big.clone()), Mode::Good);
    let corrupt = spawn(one_piece_map(&cid, big.clone()), Mode::Corrupt);
    let mut cfg = Config::desktop_or_mobile(tmpdir("chaos1"));
    cfg.min_stripe_bytes = 1000;
    cfg.logical_block_shift = 8;
    let cache = FocCache::new(cfg).unwrap();
    let pref = PieceRef::new(cid, big.len() as u64, vec![corrupt.clone(), good.clone()]);
    let got = cache.get(&pref).await.unwrap();
    assert_eq!(got, big);
    // Unattributed multi-source mismatch: both contributors marked suspect,
    // neither falsely banned as solo-corrupt (honest-first solo recovery may
    // succeed before the corrupt origin is ever solo-tried).
    assert!(cache.stats().snapshot(&corrupt).suspect_multi_source_count >= 1, "corrupt must be marked suspect");
    assert_eq!(cache.stats().snapshot(&good).solo_corruption_count, 0);

    // Attributable case: corrupt-only small piece fails solo verification and
    // the sole origin is probationed as solo-corrupt.
    let small = vec![5u8; 4000];
    let small_cid = compute_piece_cid_v2(&small);
    let corrupt_small = spawn(one_piece_map(&small_cid, small.clone()), Mode::Corrupt);
    let cache2 = FocCache::new(Config::desktop_or_mobile(tmpdir("chaos1b"))).unwrap();
    let pref2 = PieceRef::new(small_cid, small.len() as u64, vec![corrupt_small.clone()]);
    assert!(cache2.get(&pref2).await.is_err(), "corrupt bytes must fail verification");
    assert!(cache2.stats().snapshot(&corrupt_small).solo_corruption_count >= 1, "solo corrupt must be isolated");
}

#[tokio::test]
async fn chaos_poison_rejected_and_range200_falls_back() {
    // poison SP first, good second (small piece, single-stream)
    let small = vec![7u8; 6000];
    let cid = compute_piece_cid_v2(&small);
    let poison = spawn(one_piece_map(&cid, small.clone()), Mode::Poison);
    let good = spawn(one_piece_map(&cid, small.clone()), Mode::Good);
    let cache = FocCache::new(Config::desktop_or_mobile(tmpdir("chaos2"))).unwrap();
    let pref = PieceRef::new(cid.clone(), small.len() as u64, vec![poison, good]);
    assert_eq!(cache.get(&pref).await.unwrap(), small);

    // Range200-only SPs: striping must bail to verified full-body download
    let big: Vec<u8> = (0..200_000usize).map(|i| (i % 251) as u8).collect();
    let cid2 = compute_piece_cid_v2(&big);
    let r200a = spawn(one_piece_map(&cid2, big.clone()), Mode::Range200);
    let r200b = spawn(one_piece_map(&cid2, big.clone()), Mode::Range200);
    let mut cfg = Config::desktop_or_mobile(tmpdir("chaos3"));
    cfg.min_stripe_bytes = 1000;
    cfg.logical_block_shift = 8;
    let cache2 = FocCache::new(cfg).unwrap();
    let pref2 = PieceRef::new(cid2, big.len() as u64, vec![r200a.clone(), r200b]);
    assert_eq!(cache2.get(&pref2).await.unwrap(), big);
    assert_eq!(
        cache2.stats().snapshot(&r200a).range_capability,
        foc_cache::stats::RangeCapability::Unsupported200
    );
}

#[tokio::test]
async fn chaos_slow_sp_still_verified() {
    let data = vec![3u8; 8000];
    let cid = compute_piece_cid_v2(&data);
    let slow = spawn(one_piece_map(&cid, data.clone()), Mode::Slow);
    let cache = FocCache::new(Config::desktop_or_mobile(tmpdir("chaos4"))).unwrap();
    let pref = PieceRef::new(cid, data.len() as u64, vec![slow]);
    assert_eq!(cache.get(&pref).await.unwrap(), data);
}
