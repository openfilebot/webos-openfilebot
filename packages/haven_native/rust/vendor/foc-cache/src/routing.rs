//! IPFS Delegated Routing v1 helpers. Port of ProviderResolver multiaddr parsing.

/// Extract HTTP(S) origin from a multiaddr like `/dns4/host/tcp/443/https` or `/ip4/1.2.3.4/tcp/8080/http`.
pub fn origin_from_multiaddr(addr: &str) -> Option<String> {
    let parts: Vec<&str> = addr.split('/').filter(|s| !s.is_empty()).collect();
    // pairs of proto/value
    let mut host: Option<String> = None;
    let mut port: Option<u32> = None;
    let mut tls = false;
    let mut i = 0;
    while i + 1 < parts.len() + 1 && i < parts.len() {
        match parts[i] {
            "dns4" | "dns6" | "dns" | "ip4" | "ip6" => {
                if i + 1 < parts.len() {
                    host = Some(parts[i + 1].to_string());
                }
                i += 2;
            }
            "tcp" => {
                if i + 1 < parts.len() {
                    port = parts[i + 1].parse().ok();
                }
                i += 2;
            }
            "https" | "tls" | "wss" => {
                tls = true;
                i += 1;
            }
            "http" | "ws" => {
                i += 1;
            }
            _ => {
                i += 1;
            }
        }
    }
    // Require a TCP transport; UDP/QUIC-only multiaddrs are not HTTP gateway origins.
    if port.is_none() && !tls {
        // /dns4/host/https (no explicit tcp) is still valid; bare host without any
        // transport marker only passes when an http/https component was seen.
        let has_web = addr.contains("/https") || addr.contains("/http");
        if !has_web {
            return None;
        }
    }
    if addr.contains("/udp/") && !addr.contains("/tcp/") {
        return None;
    }
    let host = host?;
    let scheme = if tls { "https" } else { "http" };
    let default_port = if tls { 443 } else { 80 };
    match port {
        Some(p) if p != default_port => Some(format!("{scheme}://{host}:{p}")),
        _ => Some(format!("{scheme}://{host}")),
    }
}

/// Parse Delegated Routing response (JSON object with `Providers`, or NDJSON lines)
/// into gateway origins. Each provider entry may carry `Addrs` (multiaddrs) and `Protocols`.
pub fn origins_from_routing_json(body: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut push = |o: String, out: &mut Vec<String>| {
        if !out.contains(&o) {
            out.push(o);
        }
    };
    // NDJSON: try line-by-line first if body has multiple lines with objects
    let trimmed = body.trim();
    if trimmed.starts_with('{') && !trimmed.contains("\"Providers\"") {
        // NDJSON lines
        for line in body.lines() {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(line.trim()) {
                collect(&v, &mut out);
            }
        }
        return out;
    }
    if let Ok(v) = serde_json::from_str::<serde_json::Value>(body) {
        if let Some(providers) = v.get("Providers").and_then(|p| p.as_array()) {
            for p in providers {
                collect(p, &mut out);
            }
        } else {
            collect(&v, &mut out);
        }
    }
    let _ = &mut push;
    out
}

fn collect(v: &serde_json::Value, out: &mut Vec<String>) {
    // protocol filter: keep transport-ipfs-gateway-http / transport-http when present
    if let Some(protos) = v.get("Protocols").and_then(|p| p.as_array()) {
        let names: Vec<&str> = protos.iter().filter_map(|p| p.as_str()).collect();
        if !names.is_empty()
            && !names.iter().any(|n| *n == "transport-ipfs-gateway-http" || *n == "transport-http")
        {
            return;
        }
    }
    if let Some(addrs) = v.get("Addrs").and_then(|a| a.as_array()) {
        for a in addrs {
            if let Some(s) = a.as_str() {
                if let Some(o) = origin_from_multiaddr(s) {
                    if !out.contains(&o) {
                        out.push(o);
                    }
                }
            }
        }
    }
    if let Some(schema) = v.get("Schema").and_then(|s| s.as_str()) {
        let _ = schema;
    }
    // Some gateways encode origin directly
    if let Some(o) = v.get("origin").and_then(|s| s.as_str()) {
        if (o.starts_with("http://") || o.starts_with("https://")) && !out.contains(&o.to_string()) {
            out.push(o.trim_end_matches('/').to_string());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn multiaddr_parsing() {
        assert_eq!(
            origin_from_multiaddr("/dns4/example.com/tcp/443/https").unwrap(),
            "https://example.com"
        );
        assert_eq!(
            origin_from_multiaddr("/ip4/1.2.3.4/tcp/8080/http").unwrap(),
            "http://1.2.3.4:8080"
        );
        assert!(origin_from_multiaddr("/ip4/1.2.3.4/udp/4001/quic").is_none());
    }

    #[test]
    fn routing_json_and_ndjson() {
        let body = r#"{"Providers":[{"Protocols":["transport-ipfs-gateway-http"],"Addrs":["/dns4/gw.example/tcp/443/https"]}]}"#;
        assert_eq!(origins_from_routing_json(body), vec!["https://gw.example".to_string()]);
        let nd = "{\"Protocols\":[\"transport-http\"],\"Addrs\":[\"/ip4/5.6.7.8/tcp/80/http\"]}\n";
        assert_eq!(origins_from_routing_json(nd), vec!["http://5.6.7.8".to_string()]);
    }
}
