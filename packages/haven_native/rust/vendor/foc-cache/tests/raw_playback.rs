use foc_cache::{
    config::{Config, PieceRef},
    content::ContentSession,
    fee::seal_stream,
    lan::{LanGateway, RawContentRef, RetrievalPolicy::*},
    media::{FeeRangeSource, RangeSource},
    remote::FetchError,
    store::DiskStore,
    FocCache,
};
use foc_core::{
    car::{build_car, cid_for_bytes, CODEC_RAW},
    fbl::FblCids,
    piece_cid::compute_piece_cid_v2,
};
use std::{path::PathBuf, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

struct Fixture {
    dir: PathBuf,
    plain: Vec<u8>,
    sealed: Vec<u8>,
    car: Vec<u8>,
    content: RawContentRef,
}

const KEY: [u8; 32] = [19; 32];

#[cfg(target_os = "linux")]
#[tokio::test]
async fn network_change_revokes_inflight_and_late_gateways_without_fallback() {
    let mut f = Fixture::new();
    let provider = TcpListener::bind("127.0.0.1:0").await.unwrap();
    f.content.car_piece.as_mut().unwrap().provider_service_urls =
        vec![format!("http://{}", provider.local_addr().unwrap())];
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string().parse().unwrap();
    let cache = f.cache(false);
    let old = cache.lan_scope();
    let timeout = Duration::from_secs(20);
    let gateway = old.gateway("lo", addr, timeout).unwrap();
    let reader = cache
        .open_raw_content(&f.content, LocalFirst, std::slice::from_ref(&gateway))
        .await
        .unwrap();
    let task = tokio::spawn(async move { reader.read_at(0, 2).await });
    let (mut socket, _) = tokio::time::timeout(Duration::from_secs(3), listener.accept())
        .await
        .unwrap()
        .unwrap();
    let mut buf = [0; 1024];
    assert!(socket.read(&mut buf).await.unwrap() > 0);
    cache.on_network_changed();
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .unwrap()
            .unwrap(),
        Err(FetchError::Cancelled)
    ));
    assert!(!old.is_current());
    assert!(matches!(
        old.gateway("lo", addr, timeout),
        Err(FetchError::Cancelled)
    ));
    assert!(matches!(
        cache
            .open_raw_content(&f.content, LocalOnly, &[gateway])
            .await,
        Err(FetchError::Cancelled)
    ));
    assert!(
        tokio::time::timeout(Duration::from_millis(80), provider.accept())
            .await
            .is_err()
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(80), listener.accept())
            .await
            .is_err()
    );

    // Same numeric address is eligible only after fresh authorization.
    let new = cache.lan_scope().gateway("lo", addr, timeout).unwrap();
    let reader = cache
        .open_raw_content(&f.content, LocalOnly, &[new])
        .await
        .unwrap();
    let task = tokio::spawn(async move { reader.read_at(0, 2).await });
    let (mut fresh, _) = tokio::time::timeout(Duration::from_secs(3), listener.accept())
        .await
        .unwrap()
        .unwrap();
    assert!(fresh.read(&mut buf).await.unwrap() > 0);
    fresh.write_all(format!("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/{}\r\nContent-Length: 2\r\n\r\n", f.sealed.len()).as_bytes()).await.unwrap();
    fresh.write_all(&f.sealed[..2]).await.unwrap();
    assert_eq!(task.await.unwrap().unwrap(), f.sealed[..2]);
}

#[tokio::test]
async fn native_raw_probe_preserves_unavailable_and_device_scope() {
    let mut f = Fixture::new();
    let trap = TcpListener::bind("127.0.0.1:0").await.unwrap();
    f.content.car_piece.as_mut().unwrap().provider_service_urls =
        vec![format!("http://{}", trap.local_addr().unwrap())];
    let missing = f.cache(false);
    let failure = ContentSession::prepare_raw(
        missing.clone(),
        &f.content,
        LocalOnly,
        &[],
        "video/test".into(),
    )
    .await
    .err()
    .unwrap();
    assert_eq!(
        failure.code,
        foc_cache::media::MediaErrorCode::PieceUnavailable
    );
    drop(missing);

    let cache = f.cache(true);
    let session = ContentSession::prepare_raw(
        cache.clone(),
        &f.content,
        DeviceOnly,
        &[],
        "video/test".into(),
    )
    .await
    .unwrap();
    session.unlock(&KEY).await.unwrap();
    cache.on_network_changed();
    assert_eq!(session.buffer_status().buffered_end, f.plain.len() as u64);
    assert_eq!(
        session.read_at(4090, 16).await.unwrap(),
        f.plain[4090..4106]
    );
    session.close();
    assert!(session.read_at(0, 1).await.is_err());
    assert!(
        tokio::time::timeout(Duration::from_millis(50), trap.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn native_remote_only_rechecks_provider_even_for_decrypted_chunks() {
    let mut f = Fixture::new();
    let provider = TcpListener::bind("127.0.0.1:0").await.unwrap();
    f.content.car_piece.as_mut().unwrap().provider_service_urls =
        vec![format!("http://{}", provider.local_addr().unwrap())];
    let cache = f.cache(true);
    let car = f.car.clone();
    let server = tokio::spawn(async move {
        // Envelope, unlock, first read, repeated read. Only the last fails.
        for n in 0..4 {
            let (mut socket, _) = provider.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                request.push(socket.read_u8().await.unwrap());
                assert!(request.len() < 8192);
            }
            assert!(request.starts_with(b"GET /piece/"));
            let mut response = car.clone();
            if n == 3 {
                *response.last_mut().unwrap() ^= 1;
            }
            let header = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                response.len()
            );
            socket.write_all(header.as_bytes()).await.unwrap();
            socket.write_all(&response).await.unwrap();
        }
    });
    tokio::time::timeout(Duration::from_secs(5), async {
        let session =
            ContentSession::prepare_raw(cache, &f.content, RemoteOnly, &[], "audio/test".into())
                .await
                .unwrap();
        session.unlock(&KEY).await.unwrap();
        assert_eq!(session.read_at(0, 5).await.unwrap(), f.plain[..5]);
        assert_eq!(session.buffer_status().buffered_ahead, 0);
        assert!(session.read_at(0, 5).await.is_err());
        session.close();
        server.await.unwrap();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn network_change_preserves_verified_device_hits() {
    let f = Fixture::new();
    let cache = f.cache(true);
    let gateway = LanGateway::new("127.0.0.1:1".parse().unwrap(), Duration::from_secs(1)).unwrap();
    let mut missing = f.content.clone();
    missing.car_piece = None;
    let old = cache
        .open_raw_content(&missing, LocalOnly, std::slice::from_ref(&gateway))
        .await
        .unwrap();
    cache.on_network_changed();
    assert!(matches!(
        old.read_at(0, 1).await,
        Err(FetchError::Cancelled)
    ));
    let reader = cache
        .open_raw_content(&f.content, LocalOnly, &[gateway])
        .await
        .unwrap();
    cache.on_network_changed();
    assert_eq!(reader.read_at(0, 8).await.unwrap(), f.sealed[..8]);
}

impl Fixture {
    fn new() -> Self {
        static ID: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!(
            "raw-foc-{}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        std::fs::create_dir(&dir).unwrap();
        let plain: Vec<_> = (0..9203).map(|i| (i % 239) as u8).collect();
        let sealed = seal_stream(&plain, &KEY, &[1, 2, 3, 4, 5, 6, 7], 4096).unwrap();
        let cid = cid_for_bytes(CODEC_RAW, &sealed);
        let car = build_car(&[cid.clone()], &[(cid.clone(), sealed.clone())]);
        let content = RawContentRef {
            encrypted_root_cid: FblCids::encode(&cid).unwrap(),
            logical_size: sealed.len() as u64,
            car_piece: Some(PieceRef::new(
                compute_piece_cid_v2(&car),
                car.len() as u64,
                vec![],
            )),
        };
        Self {
            dir,
            plain,
            sealed,
            car,
            content,
        }
    }

    fn cache(&self, install: bool) -> Arc<FocCache> {
        if install {
            let disk = DiskStore::open(&self.dir, 1024 * 1024, Duration::ZERO).unwrap();
            disk.put(
                &self.content.car_piece.as_ref().unwrap().piece_cid,
                &self.car,
            )
            .unwrap();
        }
        Arc::new(FocCache::new(Config::desktop_or_mobile(self.dir.clone())).unwrap())
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[tokio::test]
async fn device_car_offline_metadata_and_fee_boundaries() {
    let f = Fixture::new();
    let cache = f.cache(true);
    let metadata = serde_json::from_slice(&serde_json::to_vec(&f.content).unwrap()).unwrap();
    let raw = cache
        .open_raw_content(&metadata, DeviceOnly, &[])
        .await
        .unwrap();
    assert_eq!(raw.read_at(0, 17).await.unwrap(), f.sealed[..17]);
    let fee = FeeRangeSource::open(Arc::new(raw), &KEY).await.unwrap();
    for (at, n) in [(8190, 1013), (4080, 120), (0, 1), (0, 9203)] {
        assert_eq!(
            fee.read_at(at as u64, n).await.unwrap(),
            f.plain[at..at + n]
        );
    }
}

#[tokio::test]
async fn wrong_root_size_and_transformed_piece_fail_closed() {
    let mut f = Fixture::new();
    let cache = f.cache(true);
    let mut wrong = f.content.clone();
    wrong.encrypted_root_cid = FblCids::encode(&cid_for_bytes(CODEC_RAW, b"wrong")).unwrap();
    let mut shorter = f.content.clone();
    shorter.logical_size -= 1;
    for invalid in [wrong, shorter] {
        let raw = cache
            .open_raw_content(&invalid, DeviceOnly, &[])
            .await
            .unwrap();
        assert!(matches!(
            raw.read_at(0, 1).await,
            Err(FetchError::Integrity(_))
        ));
    }
    drop(cache);
    f.car = f.sealed.clone();
    let cache = f.cache(true);
    let raw = cache
        .open_raw_content(&f.content, DeviceOnly, &[])
        .await
        .unwrap();
    assert!(matches!(
        raw.read_at(0, 1).await,
        Err(FetchError::Integrity(_))
    ));
}

#[tokio::test]
async fn remote_only_bypasses_disk_and_local_first_uses_provider_after_lan_miss() {
    for policy in [RemoteOnly, LocalFirst] {
        let mut f = Fixture::new();
        let provider = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let lan = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let gateway = LanGateway::new(
            lan.local_addr().unwrap().to_string().parse().unwrap(),
            Duration::from_secs(2),
        )
        .unwrap();
        let piece = f.content.car_piece.as_mut().unwrap();
        piece.provider_service_urls = vec![format!("http://{}", provider.local_addr().unwrap())];
        let cid = piece.piece_cid.clone();
        let car = f.car.clone();
        let cache = f.cache(policy == RemoteOnly);
        let reader = cache
            .open_raw_content(&f.content, policy, &[gateway])
            .await
            .unwrap();
        let task = tokio::spawn(async move {
            if policy == LocalFirst {
                let (mut s, _) = lan.accept().await.unwrap();
                let mut buf = [0; 4096];
                assert!(s.read(&mut buf).await.unwrap() > 0);
                s.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
                    .await
                    .unwrap();
            }
            let (mut s, _) = provider.accept().await.unwrap();
            let mut buf = Vec::new();
            while !buf.ends_with(b"\r\n\r\n") {
                buf.push(s.read_u8().await.unwrap());
            }
            assert!(String::from_utf8(buf)
                .unwrap()
                .starts_with(&format!("GET /piece/{cid} ")));
            s.write_all(
                format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", car.len()).as_bytes(),
            )
            .await
            .unwrap();
            s.write_all(&car).await.unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(50), lan.accept())
                    .await
                    .is_err()
            );
        });
        tokio::time::timeout(Duration::from_secs(5), async {
            if policy == RemoteOnly {
                let (a, b) = tokio::join!(reader.read_at(100, 20), reader.read_at(200, 30));
                assert_eq!(a.unwrap(), f.sealed[100..120]);
                assert_eq!(b.unwrap(), f.sealed[200..230]);
            } else {
                assert_eq!(reader.read_at(100, 20).await.unwrap(), f.sealed[100..120]);
                assert_eq!(reader.read_at(200, 30).await.unwrap(), f.sealed[200..230]);
            }
            task.await.unwrap();
        })
        .await
        .unwrap();
    }
}

#[tokio::test]
async fn lan_sealed_ranges_authenticate_before_plaintext() {
    for corrupt in [false, true] {
        let mut f = Fixture::new();
        let cache = f.cache(false);
        f.content.car_piece = None;
        let lan = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let gateway = LanGateway::new(
            lan.local_addr().unwrap().to_string().parse().unwrap(),
            Duration::from_secs(2),
        )
        .unwrap();
        let reader = cache
            .open_raw_content(&f.content, LocalOnly, std::slice::from_ref(&gateway))
            .await
            .unwrap();
        let mut body = f.sealed.clone();
        if corrupt {
            *body.last_mut().unwrap() ^= 1;
        }
        let task = tokio::spawn(async move {
            loop {
                let (mut s, _) = lan.accept().await.unwrap();
                let mut buf = Vec::new();
                while !buf.ends_with(b"\r\n\r\n") {
                    buf.push(s.read_u8().await.unwrap());
                }
                let request = String::from_utf8(buf).unwrap().to_lowercase();
                let (a, b) = request
                    .lines()
                    .find_map(|l| l.strip_prefix("range: bytes="))
                    .unwrap()
                    .split_once('-')
                    .unwrap();
                let (a, b) = (a.parse::<usize>().unwrap(), b.parse::<usize>().unwrap());
                assert!(b - a + 1 < body.len());
                s.write_all(format!("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {a}-{b}/{}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len(),b-a+1).as_bytes()).await.unwrap();
                s.write_all(&body[a..=b]).await.unwrap();
            }
        });
        let fee = FeeRangeSource::open(Arc::new(reader), &KEY).await.unwrap();
        let result = fee.read_at(8188, 20).await;
        if corrupt {
            assert!(matches!(result, Err(FetchError::Integrity(_))));
        } else {
            assert_eq!(result.unwrap(), f.plain[8188..8208]);
        }
        let session = ContentSession::prepare_raw(
            cache.clone(), &f.content, LocalOnly, &[gateway], "video/test".into(),
        ).await.unwrap();
        session.unlock(&KEY).await.unwrap();
        let native = session.read_unlocked(8188, 20).await;
        if corrupt {
            assert!(matches!(native, Err(FetchError::Integrity(_))));
        } else {
            assert_eq!(native.unwrap(), f.plain[8188..8208]);
        }
        // Authenticated plaintext does not promote provisional raw ranges.
        assert_eq!(session.buffer_status().buffered_ahead, 0);
        cache.on_network_changed();
        assert!(session.read_unlocked(0, 1).await.is_err());
        session.close();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
    }
}
