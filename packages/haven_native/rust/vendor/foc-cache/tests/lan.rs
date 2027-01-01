use foc_cache::{
    lan::{LanGateway, RawContentReader, RetrievalPolicy::*},
    media::{MemorySource, RangeSource},
    remote::FetchError,
};
use foc_core::{
    car::{cid_for_bytes, CODEC_RAW},
    fbl::FblCids,
};
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

const DATA: &[u8] = b"synthetic!";
fn root() -> String {
    FblCids::encode(&cid_for_bytes(CODEC_RAW, DATA)).unwrap()
}

async fn endpoint() -> (TcpListener, LanGateway) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string().parse().unwrap();
    (
        listener,
        LanGateway::new(addr, Duration::from_secs(3)).unwrap(),
    )
}

async fn serve(response: &'static str) -> (LanGateway, tokio::task::JoinHandle<String>) {
    let (listener, gateway) = endpoint().await;
    let task = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.ends_with(b"\r\n\r\n") {
            assert!(request.len() < 8192);
            request.push(socket.read_u8().await.unwrap());
        }
        socket.write_all(response.as_bytes()).await.unwrap();
        String::from_utf8(request).unwrap()
    });
    (gateway, task)
}

#[tokio::test]
async fn shared_lan_read_survives_cancellation_and_does_not_cache_ranges() {
    let (listener, gateway) = endpoint().await;
    let reader = RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_gateway(gateway.clone());
    let peer = RawContentReader::new(&root(), 10, LocalFirst)
        .unwrap()
        .with_gateway(gateway);
    let mut first = reader.read_at(2, 4);
    let mut socket = tokio::select! {
        _ = &mut first => panic!("first reader finished before a response"),
        stream = async {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert!(stream.read(&mut buf).await.unwrap() > 0);
            stream
        } => stream,
    };
    let mut next = peer.read_at(2, 4);
    assert!(futures_util::poll!(&mut next).is_pending());
    drop(first);
    socket.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-5/10\r\nContent-Length: 4\r\n\r\nnthe").await.unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(1), next)
            .await
            .unwrap()
            .unwrap(),
        b"nthe"
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(50), listener.accept())
            .await
            .is_err()
    );
    drop(listener);
    assert!(reader.read_at(2, 4).await.is_err());
}

#[tokio::test]
async fn shared_gateway_miss_does_not_share_provider_fallback() {
    let (gateway, task) = serve("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").await;
    let remote = Arc::new(MemorySource(DATA.to_vec()));
    let local = RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_gateway(gateway.clone())
        .with_remote(remote.clone());
    let normal = RawContentReader::new(&root(), 10, LocalFirst)
        .unwrap()
        .with_gateway(gateway)
        .with_remote(remote);
    let (a, b) = tokio::join!(local.read_at(0, 3), normal.read_at(0, 3));
    assert!(matches!(a, Err(FetchError::Unavailable(_))));
    assert_eq!(b.unwrap(), b"syn");
    task.await.unwrap();
}

#[tokio::test]
async fn exact_seek_and_known_length() {
    let (gateway, task) = serve("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-5/10\r\nContent-Length: 4\r\n\r\nnthe").await;
    let reader = RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_gateway(gateway);
    assert_eq!(reader.length().await.unwrap(), 10);
    assert!(reader.read_at(u64::MAX, 2).await.is_err());
    assert!(reader.read_at(10, 0).await.unwrap().is_empty());
    assert_eq!(reader.read_at(2, 4).await.unwrap(), &DATA[2..6]);
    let req = task.await.unwrap();
    assert!(req.starts_with(&format!("GET /ipfs/{}?format=raw HTTP/1.1\r\n", root())));
    assert!(req.to_lowercase().contains("\r\nrange: bytes=2-5\r\n"));
}

#[tokio::test]
async fn policy_precedes_network_and_remote_only_bypasses_device() {
    let (listener, gateway) = endpoint().await;
    let remote = Arc::new(MemorySource(b"0123456789".to_vec()));
    for policy in [DeviceOnly, LocalOnly, LocalFirst, RemoteOnly] {
        let reader = RawContentReader::new(&root(), 10, policy)
            .unwrap()
            .with_device(DATA.into())
            .unwrap()
            .with_gateway(gateway.clone())
            .with_remote(remote.clone());
        let expected = if policy == RemoteOnly { b"23" } else { b"nt" };
        assert_eq!(reader.read_at(2, 2).await.unwrap(), expected);
    }
    let miss = RawContentReader::new(&root(), 10, DeviceOnly)
        .unwrap()
        .with_gateway(gateway)
        .with_remote(remote);
    assert!(matches!(
        miss.read_at(1, 1).await,
        Err(FetchError::Unavailable(_))
    ));
    assert!(
        tokio::time::timeout(Duration::from_millis(50), listener.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn only_local_first_escalates_after_miss() {
    for policy in [LocalOnly, LocalFirst] {
        let (gateway, task) = serve("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n").await;
        let reader = RawContentReader::new(&root(), 10, policy)
            .unwrap()
            .with_gateway(gateway)
            .with_remote(Arc::new(MemorySource(DATA.to_vec())));
        let result = reader.read_at(1, 2).await;
        if policy == LocalFirst {
            assert_eq!(result.unwrap(), b"yn");
        } else {
            assert!(matches!(result, Err(FetchError::Unavailable(_))));
        }
        task.await.unwrap();
    }
}

#[tokio::test]
async fn reject_malformed_ranges_and_redirects() {
    for response in [
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 1-2/10\r\n\r\nsy",
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/11\r\n\r\nsy",
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/10\r\n\r\ns",
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/10\r\n\r\nsyn",
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/10\r\nContent-Encoding: gzip\r\n\r\nsy",
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nsynthetic!",
        "HTTP/1.1 302 Found\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n",
    ] {
        let (gateway, task) = serve(response).await;
        let reader = RawContentReader::new(&root(), 10, LocalOnly).unwrap().with_gateway(gateway);
        assert!(reader.read_at(0, 2).await.is_err());
        task.await.unwrap();
    }
}

#[tokio::test]
async fn whole_block_requires_matching_digest() {
    let (bad, bad_task) = serve("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nsynthetic?").await;
    let reader = RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_gateway(bad);
    assert!(matches!(
        reader.read_at(0, 10).await,
        Err(FetchError::Integrity(_))
    ));
    bad_task.await.unwrap();
    let (good, good_task) = serve("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nsynthetic!").await;
    let reader = RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_gateway(good);
    assert_eq!(reader.read_at(0, 10).await.unwrap(), DATA);
    good_task.await.unwrap();
}

#[test]
fn reject_nonlocal_endpoint_and_invalid_root() {
    assert!(LanGateway::new("203.0.113.1:8080".parse().unwrap(), Duration::from_secs(1)).is_err());
    assert!(RawContentReader::new("../other", 10, LocalOnly).is_err());
    assert!(RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_device(Arc::from(&b"synthetic?"[..]))
        .is_err());
}

#[tokio::test]
#[ignore = "requires a disposable offline Kubo gateway seeded with synthetic!"]
async fn offline_kubo_raw_ranges() {
    let port: u16 = std::env::var("FOC_TEST_KUBO_PORT")
        .unwrap()
        .parse()
        .unwrap();
    let gateway = LanGateway::new(
        std::net::SocketAddrV4::new(std::net::Ipv4Addr::LOCALHOST, port),
        Duration::from_secs(5),
    )
    .unwrap();
    let reader = RawContentReader::new(&root(), 10, LocalOnly)
        .unwrap()
        .with_gateway(gateway.clone());
    for (start, len) in [(5usize, 5usize), (0, 4), (2, 6), (0, 10)] {
        assert_eq!(
            reader.read_at(start as u64, len).await.unwrap(),
            &DATA[start..start + len]
        );
    }
    let absent = FblCids::encode(&cid_for_bytes(CODEC_RAW, b"absent")).unwrap();
    assert!(RawContentReader::new(&absent, 6, LocalOnly)
        .unwrap()
        .with_gateway(gateway)
        .read_at(0, 1)
        .await
        .is_err());
}
