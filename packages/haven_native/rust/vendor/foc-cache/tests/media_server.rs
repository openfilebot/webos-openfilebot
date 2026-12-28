//! Mode B loopback server: Range/HEAD/416/404 + FEE-decrypted streaming over HTTP.
use foc_cache::config::{Config, PieceRef};
use foc_cache::fee::seal_stream;
use foc_cache::media::{FeeRangeSource, MediaServer, MemorySource};
use foc_cache::FocCache;
use foc_core::piece_cid::compute_piece_cid_v2;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::Arc;

fn spawn_piece(cid: &str, body: Vec<u8>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let cid = cid.to_string();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut s) = stream else { break };
            let body = body.clone();
            let cid = cid.clone();
            std::thread::spawn(move || {
                let mut buf = [0u8; 8192];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                if !req.contains(&cid) {
                    let _ = s.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return;
                }
                let is_head = req.starts_with("HEAD");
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
                let (status, headers, payload): (u16, String, Vec<u8>) = if is_head {
                    (200, format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()), Vec::new())
                } else if let Some((a, b)) = range {
                    let slice = body[a..=b].to_vec();
                    (206, format!("Content-Type: application/octet-stream\r\nContent-Length: {}\r\nContent-Range: bytes {}-{}/{}", slice.len(), a, b, body.len()), slice)
                } else {
                    (200, format!("Content-Type: application/octet-stream\r\nContent-Length: {}", body.len()), body)
                };
                let resp = format!("HTTP/1.1 {status} X\r\n{headers}\r\nConnection: close\r\n\r\n");
                let _ = s.write_all(resp.as_bytes());
                let _ = s.write_all(&payload);
            });
        }
    });
    format!("http://127.0.0.1:{port}")
}

#[tokio::test]
async fn media_server_ranges_fee_and_seekable() {
    let server = MediaServer::start().await.unwrap();
    let client = reqwest::Client::new();

    // Plain memory source
    let plain: Vec<u8> = (0..100_000usize).map(|i| (i % 251) as u8).collect();
    server.publish(1, Arc::new(MemorySource(plain.clone())), "video/mp4");
    let url1 = server.url_of(1);
    assert!(url1.ends_with("/media.mp4"), "url={url1}");
    assert!(url1.contains("127.0.0.1"));

    let full = client.get(&url1).send().await.unwrap();
    assert_eq!(full.status().as_u16(), 200);
    assert_eq!(full.bytes().await.unwrap().to_vec(), plain);

    let ranged = client.get(&url1).header("Range", "bytes=1000-1999").send().await.unwrap();
    assert_eq!(ranged.status().as_u16(), 206);
    assert_eq!(
        ranged.headers().get("content-range").unwrap().to_str().unwrap(),
        "bytes 1000-1999/100000"
    );
    assert_eq!(ranged.bytes().await.unwrap().to_vec(), plain[1000..2000].to_vec());

    let suffix = client.get(&url1).header("Range", "bytes=-500").send().await.unwrap();
    assert_eq!(suffix.bytes().await.unwrap().to_vec(), plain[99_500..].to_vec());

    let head = client.head(&url1).send().await.unwrap();
    assert_eq!(head.headers().get("content-length").unwrap().to_str().unwrap(), "100000");

    let unsat = client.get(&url1).header("Range", "bytes=100000-").send().await.unwrap();
    assert_eq!(unsat.status().as_u16(), 416);

    // Wrong secret -> 404
    let bad = url1.replace(&url1.split('/').nth(3).unwrap().to_string(), "00000000000000000000000000000000");
    // rebuild: scheme://host/secret/file/media.mp4 ; nth(3) on split('/') is host, so do manual:
    let bad = {
        let mut parts: Vec<&str> = url1.split('/').collect();
        // ["http:", "", "127.0.0.1:port", secret, "1", "media.mp4"]
        parts[3] = "00000000000000000000000000000000";
        parts.join("/")
    };
    let _ = bad;
    assert_eq!(client.get(&bad).send().await.unwrap().status().as_u16(), 404);

    // FEE-encrypted source: player receives plaintext, incl. straddling Range
    let cek = [11u8; 32];
    let secret_plain: Vec<u8> = (0..9000usize).map(|i| ((i * 5) % 251) as u8).collect();
    let blob = seal_stream(&secret_plain, &cek, &[9, 8, 7, 6, 5, 4, 3], 4096).unwrap();
    let fee = FeeRangeSource::open(Arc::new(MemorySource(blob)), &cek).await.unwrap();
    server.publish(2, Arc::new(fee), "video/mp4");
    let url2 = server.url_of(2);
    let got = client.get(&url2).header("Range", "bytes=4000-5000").send().await.unwrap();
    assert_eq!(got.status().as_u16(), 206);
    assert_eq!(got.bytes().await.unwrap().to_vec(), secret_plain[4000..5001].to_vec());
    let whole = client.get(&url2).send().await.unwrap().bytes().await.unwrap().to_vec();
    assert_eq!(whole, secret_plain);

    // Seekable piece source fetched from a local SP
    let piece: Vec<u8> = (0..60_000usize).map(|i| (i % 253) as u8).collect();
    let cid = compute_piece_cid_v2(&piece);
    let sp = spawn_piece(&cid, piece.clone());
    let dir = std::env::temp_dir().join(format!("foc-media-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let cache = Arc::new(FocCache::new(Config::desktop_or_mobile(dir.clone())).unwrap());
    let pref = PieceRef::new(cid, piece.len() as u64, vec![sp]);
    let seek = cache.clone().open_seekable(pref);
    server.publish(3, Arc::new(seek), "video/webm");
    let url3 = server.url_of(3);
    assert!(url3.ends_with("/media.webm"));
    let tail = client.get(&url3).header("Range", "bytes=59000-59999").send().await.unwrap();
    assert_eq!(tail.bytes().await.unwrap().to_vec(), piece[59_000..60_000].to_vec());

    server.withdraw(1);
    assert_eq!(client.get(&url1).send().await.unwrap().status().as_u16(), 404);
    server.close();
    let _ = std::fs::remove_dir_all(&dir);
}
