#![cfg(target_os = "linux")]
use foc_cache::{
    config::Config,
    lan::{RawContentRef, RetrievalPolicy},
    media::RangeSource,
    FocCache,
};
use std::{net::Ipv4Addr, sync::Arc, time::Duration};

// Run this binary from Haven Vault's selected_peer_fill integration test.
// The fixture only supplies content identity, never the gateway port.
#[tokio::test]
#[ignore = "requires the disposable Haven Vault loopback fixture"]
async fn vault_loopback_discovery() {
    let content = RawContentRef {
        encrypted_root_cid: std::env::var("FOC_DISCOVERY_ROOT").unwrap(),
        logical_size: 140001,
        car_piece: None,
    };
    let cache = Arc::new(FocCache::new(Config::default()).unwrap());
    cache
        .enable_lan_discovery(
            &cache.lan_scope(),
            "lo",
            Ipv4Addr::LOCALHOST,
            Duration::from_millis(500),
            Duration::from_secs(3),
        )
        .unwrap();
    let reader = cache
        .open_raw_content(&content, RetrievalPolicy::LocalOnly, &[])
        .await
        .unwrap();
    for (start, len) in [(417usize, 1387usize), (139981, 20), (0, 140001)] {
        let expected: Vec<u8> = (start..start + len).map(|n| (n % 227) as u8).collect();
        assert_eq!(reader.read_at(start as u64, len).await.unwrap(), expected);
    }
}
