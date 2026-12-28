//! Benchmark engine against localhost SPs: solo audit + matrix + Android JSON shape.
use foc_cache::bench::{run_benchmark, BenchParams};
use foc_cache::config::FocChain;
use foc_core::piece_cid::compute_piece_cid_v2;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::Arc;

fn spawn(pieces: Arc<HashMap<String, Vec<u8>>>) -> String {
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
                let cid = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .and_then(|p| p.strip_prefix("/piece/"))
                    .unwrap_or("")
                    .to_string();
                let Some(body) = pieces.get(&cid).cloned() else {
                    let _ = s.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    return;
                };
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
async fn bench_localhost_matrix_and_json_shape() {
    let big: Vec<u8> = (0..300_000usize).map(|i| (i % 251) as u8).collect();
    let cid = compute_piece_cid_v2(&big);
    let sha = {
        let mut h = Sha256::new();
        h.update(&big);
        h.finalize().iter().map(|b| format!("{b:02x}")).collect::<String>()
    };
    let map = Arc::new(HashMap::from([(cid.clone(), big.clone())]));
    let a = spawn(map.clone());
    let b = spawn(map.clone());
    let dead = spawn(Arc::new(HashMap::new())); // 404 for everything

    let params = BenchParams {
        piece_cid: cid.clone(),
        chain: FocChain::Calibration,
        urls: vec![a.clone(), b.clone(), dead.clone()],
        expected_bytes: big.len() as u64,
        expected_sha256: Some(sha.clone()),
        max_providers: 13,
        scenario_counts: vec![1, 2],
    };
    let report = run_benchmark(&params).await.unwrap();
    assert_eq!(report.benchmark, "foc-cache-live-calibration-multi-provider");
    assert_eq!(report.network, "filecoin-calibration");
    assert_eq!(report.chain_id, 314159);
    assert_eq!(report.serving_provider_count, 3);
    assert_eq!(report.piece.car_byte_length, big.len() as u64);
    assert_eq!(report.piece.car_sha256.as_deref(), Some(sha.as_str()));
    assert!(report.piece.verified_piece_cid_v2);

    // solo audit: two ok, dead marked failed
    assert_eq!(report.solo_profiles.len(), 3);
    assert_eq!(report.solo_profiles.iter().filter(|s| s.status == "ok").count(), 2);
    assert_eq!(report.solo_profiles[2].status, "failed_or_timeout");
    assert!(report.solo_profiles[0].goodput_mbps_cap.unwrap() > 0.0);

    // matrix: 1sp + 2sp, speedup baseline is first scenario
    assert_eq!(report.scenarios.len(), 2);
    assert_eq!(report.scenarios[0].candidate_providers, 1);
    assert!(!report.scenarios[0].multi_source_enabled);
    assert_eq!(report.scenarios[0].speedup_vs_endorsed_primary, 1.0);
    assert_eq!(report.scenarios[1].candidate_providers, 2);
    assert!(report.scenarios[1].multi_source_enabled);
    assert!(report.scenarios[1].contributing_providers >= 1);

    // Serialized shape carries the Android field names.
    let json = serde_json::to_string(&report).unwrap();
    for key in [
        "\"benchmark\"",
        "\"recordedAt\"",
        "\"chainId\"",
        "\"pieceCid\"",
        "\"servingProviderCount\"",
        "\"soloProviderProfiles\"",
        "\"serviceUrl\"",
        "\"goodputMBps\"",
        "\"speedupVsEndorsedPrimary\"",
        "\"contributingProviders\"",
    ] {
        assert!(json.contains(key), "missing {key}");
    }
}
