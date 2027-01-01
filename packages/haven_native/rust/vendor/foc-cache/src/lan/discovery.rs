//! Legacy-unicast mDNS: query from an ephemeral port on one approved
//! interface. No system resolver, persistent listener or inventory exchange.
use super::{FetchError, FocCache, LanGateway, LanScope};
use simple_dns::{
    rdata::RData, Name, Packet, PacketFlag, Question, CLASS, OPCODE, QCLASS, QTYPE, RCODE, TYPE,
};
use socket2::{Domain, Socket, Type};
use std::{
    net::{Ipv4Addr, SocketAddr, SocketAddrV4},
    sync::Arc,
    time::Duration,
};
use tokio::{
    net::UdpSocket,
    sync::Mutex,
    time::{timeout_at, Instant},
};

const SERVICE: &str = "_haven-ipfs._tcp.local";
const MDNS: SocketAddrV4 = SocketAddrV4::new(Ipv4Addr::new(224, 0, 0, 251), 5353);

pub(crate) struct Browser {
    scope: LanScope,
    interface: String,
    source: Ipv4Addr,
    destination: SocketAddrV4,
    window: Duration,
    http_timeout: Duration,
    cache: Mutex<Option<(Instant, Vec<LanGateway>)>>,
}

impl FocCache {
    /// Opt in for the current trusted network only. Supply its interface and
    /// assigned private address. Reauthorize after on_network_changed().
    /// No sockets are opened here or on a device hit.
    pub fn enable_lan_discovery(
        &self,
        scope: &LanScope,
        interface: &str,
        source: Ipv4Addr,
        window: Duration,
        http_timeout: Duration,
    ) -> Result<(), FetchError> {
        let mut slot = self.discovery.lock().unwrap();
        if !scope.is_current() || !scope.0.same_channel(&self.lan_scope().0) {
            return Err(FetchError::Cancelled);
        }
        if interface.is_empty()
            || interface.len() >= libc::IFNAMSIZ
            || interface.as_bytes().contains(&0)
            || !(source.is_private() || source.is_loopback())
            || window.is_zero()
            || Instant::now().checked_add(window).is_none()
            || http_timeout.is_zero()
        {
            return Err(FetchError::Unavailable(
                "invalid discovery interface, source or timeout".into(),
            ));
        }
        if slot.is_some() {
            return Err(FetchError::Unavailable(
                "invalidate the previous LAN before replacing it".into(),
            ));
        }
        *slot = Some(Arc::new(Browser {
            scope: scope.clone(),
            interface: interface.into(),
            source,
            destination: if source.is_loopback() {
                SocketAddrV4::new(source, MDNS.port())
            } else {
                MDNS
            },
            window,
            http_timeout,
            cache: Mutex::new(None),
        }));
        Ok(())
    }
}

fn io_error(e: std::io::Error) -> FetchError {
    FetchError::Unavailable(format!("LAN discovery: {e}"))
}

impl Browser {
    pub(super) async fn resolve(&self) -> Result<Vec<LanGateway>, FetchError> {
        let mut epoch = self.scope.0.clone();
        tokio::select! {
            biased;
            _ = epoch.changed() => Err(FetchError::Cancelled),
            result = self.lookup() => if self.scope.is_current() {result} else {Err(FetchError::Cancelled)},
        }
    }

    async fn lookup(&self) -> Result<Vec<LanGateway>, FetchError> {
        let mut cache = self.cache.lock().await;
        if let Some((until, gateways)) = cache.as_ref() {
            if Instant::now() < *until {
                return Ok(gateways.clone());
            }
        }
        let socket = Socket::new(Domain::IPV4, Type::DGRAM, None).map_err(io_error)?;
        socket
            .bind_device(Some(self.interface.as_bytes()))
            .map_err(io_error)?;
        socket
            .bind(&SocketAddrV4::new(self.source, 0).into())
            .map_err(io_error)?;
        socket.set_multicast_if_v4(&self.source).map_err(io_error)?;
        socket.set_multicast_ttl_v4(255).map_err(io_error)?;
        socket.set_nonblocking(true).map_err(io_error)?;
        let socket = UdpSocket::from_std(socket.into()).map_err(io_error)?;
        let id = socket.local_addr().map_err(io_error)?.port();
        let mut query = Packet::new_query(id);
        query.questions.push(Question::new(
            Name::new(SERVICE).unwrap(),
            QTYPE::TYPE(TYPE::PTR),
            QCLASS::CLASS(CLASS::IN),
            false,
        ));
        let bytes = query
            .build_bytes_vec()
            .map_err(|e| FetchError::Http(e.to_string()))?;
        let deadline = Instant::now()
            .checked_add(self.window)
            .ok_or(FetchError::Cancelled)?;
        if !self.scope.is_current() {
            return Err(FetchError::Cancelled);
        }
        socket
            .send_to(&bytes, self.destination)
            .await
            .map_err(io_error)?;
        let mut buf = [0; 9001];
        let mut found = Vec::new();
        let mut expiry = None;
        // Bound socket and HTTP client allocation even on a noisy interface.
        while Instant::now() < deadline && found.len() < 16 {
            let Ok(reply) = timeout_at(deadline, socket.recv_from(&mut buf)).await else {
                break;
            };
            let (n, peer) = reply.map_err(io_error)?;
            let SocketAddr::V4(peer) = peer else { continue };
            if n == buf.len()
                || peer.port() != self.destination.port()
                || self.source.is_loopback() != peer.ip().is_loopback()
            {
                continue;
            }
            let Some((addr, ttl)) = endpoint(&buf[..n], id, *peer.ip()) else {
                continue;
            };
            if found.iter().any(|g: &LanGateway| g.addr == addr) {
                continue;
            }
            let gateway = self
                .scope
                .gateway(&self.interface, addr, self.http_timeout)?;
            let until = Instant::now() + Duration::from_secs(ttl.min(10) as u64);
            expiry = Some(expiry.map_or(until, |prev: Instant| prev.min(until)));
            found.push(gateway);
        }
        let until =
            expiry.unwrap_or_else(|| Instant::now() + self.window.min(Duration::from_secs(1)));
        if until <= Instant::now() {
            found.clear();
        }
        *cache = Some((until, found.clone()));
        Ok(found)
    }
}

// A Vault advertises a self-contained PTR/SRV/TXT/A set. Do not resolve
// targets using public DNS or follow a third-party address in an answer.
fn endpoint(bytes: &[u8], id: u16, peer: Ipv4Addr) -> Option<(SocketAddrV4, u32)> {
    if !(peer.is_private() || peer.is_loopback()) {
        return None;
    }
    // Bound announced record counts before the parser allocates its vectors.
    let records: usize = bytes
        .get(4..12)?
        .chunks_exact(2)
        .map(|pair| usize::from(u16::from_be_bytes([pair[0], pair[1]])))
        .sum();
    if records > 64 {
        return None;
    }
    let packet = Packet::parse(bytes).ok()?;
    if packet.id() != id
        || packet.opcode() != OPCODE::StandardQuery
        || packet.rcode() != RCODE::NoError
        || !packet.has_flags(PacketFlag::RESPONSE)
        || packet.has_flags(PacketFlag::TRUNCATION)
    {
        return None;
    }
    let service = Name::new(SERVICE).ok()?;
    let local = Name::new("local").ok()?;
    let records = packet
        .answers
        .iter()
        .chain(&packet.additional_records)
        .filter(|r| r.class == CLASS::IN && r.ttl > 0);
    for ptr in records.clone() {
        let RData::PTR(instance) = &ptr.rdata else {
            continue;
        };
        if ptr.name != service || !instance.0.is_subdomain_of(&service) {
            continue;
        }
        let Some(txt) = records.clone().find(|r| {
            let RData::TXT(data) = &r.rdata else {
                return false;
            };
            if r.name != instance.0 {
                return false;
            }
            let args = data.attributes();
            [("v", "1"), ("path", "/ipfs/"), ("range", "bytes")]
                .iter()
                .all(|(key, value)| args.get(*key).and_then(|s| s.as_deref()) == Some(*value))
        }) else {
            continue;
        };
        for srv in records.clone().filter(|r| r.name == instance.0) {
            let RData::SRV(target) = &srv.rdata else {
                continue;
            };
            if target.port == 0 || !target.target.is_subdomain_of(&local) {
                continue;
            }
            if let Some(a) = records.clone().find(|r| {
                r.name == target.target
                    && matches!(&r.rdata, RData::A(a) if Ipv4Addr::from(a.address) == peer)
            }) {
                return Some((
                    SocketAddrV4::new(peer, target.port),
                    ptr.ttl.min(txt.ttl).min(srv.ttl).min(a.ttl),
                ));
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        config::Config,
        lan::{RawContentRef, RetrievalPolicy::*},
        media::RangeSource,
    };
    use foc_core::{
        car::{cid_for_bytes, CODEC_RAW},
        fbl::FblCids,
    };
    use simple_dns::{
        rdata::{A, PTR, SRV, TXT},
        ResourceRecord,
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
        time::timeout,
    };

    fn reply(id: u16, port: u16, ttl: u32, capability: &str) -> Vec<u8> {
        let mut p = Packet::new_reply(id);
        let instance = Name::new("vault._haven-ipfs._tcp.local").unwrap();
        let host = Name::new("vault.local").unwrap();
        p.answers.push(ResourceRecord::new(
            Name::new(SERVICE).unwrap(),
            CLASS::IN,
            ttl,
            RData::PTR(PTR(instance.clone())),
        ));
        let mut txt = TXT::new();
        for attr in ["v=1", "path=/ipfs/", capability] {
            txt.add_string(attr).unwrap();
        }
        p.additional_records.push(ResourceRecord::new(
            instance.clone(),
            CLASS::IN,
            10,
            RData::TXT(txt),
        ));
        p.additional_records.push(ResourceRecord::new(
            instance,
            CLASS::IN,
            10,
            RData::SRV(SRV {
                priority: 0,
                weight: 0,
                port,
                target: host.clone(),
            }),
        ));
        p.additional_records.push(ResourceRecord::new(
            host,
            CLASS::IN,
            10,
            RData::A(A {
                address: Ipv4Addr::LOCALHOST.into(),
            }),
        ));
        p.build_bytes_vec_compressed().unwrap()
    }

    #[test]
    fn validates_service_capabilities_origin_and_ttl() {
        let ip = Ipv4Addr::LOCALHOST;
        let bytes = reply(123, 8080, 3, "range=bytes");
        assert_eq!(
            endpoint(&bytes, 123, ip),
            Some((SocketAddrV4::new(ip, 8080), 3))
        );
        assert!(endpoint(&bytes, 124, ip).is_none());
        assert!(endpoint(&bytes, 123, Ipv4Addr::new(127, 0, 0, 2)).is_none());
        assert!(endpoint(&bytes[..bytes.len() - 1], 123, ip).is_none());
        assert!(endpoint(&reply(123, 8080, 0, "range=bytes"), 123, ip).is_none());
        assert!(endpoint(&reply(123, 8080, 1, "range=none"), 123, ip).is_none());
        let mut oversized = bytes.clone();
        oversized[6..8].copy_from_slice(&u16::MAX.to_be_bytes());
        assert!(endpoint(&oversized, 123, ip).is_none());
    }

    #[tokio::test]
    async fn discovery_is_lazy_scoped_and_policy_bound() {
        let ip = Ipv4Addr::LOCALHOST;
        let dns = UdpSocket::bind((ip, 0)).await.unwrap();
        let server = TcpListener::bind((ip, 0)).await.unwrap();
        let port = server.local_addr().unwrap().port();
        let cache = Arc::new(FocCache::new(Config::default()).unwrap());
        let scope = cache.lan_scope();
        let window = Duration::from_millis(250);
        cache
            .enable_lan_discovery(&scope, "lo", ip, window, Duration::from_secs(2))
            .unwrap();
        // Only substitute the destination. Use production UDP, DNS, interface
        // binding, TTL cache, gateway client and reader on loopback.
        {
            let mut slot = cache.discovery.lock().unwrap();
            Arc::get_mut(slot.as_mut().unwrap()).unwrap().destination =
                SocketAddrV4::new(ip, dns.local_addr().unwrap().port());
        }
        let data = b"synthetic!";
        let content = RawContentRef {
            encrypted_root_cid: FblCids::encode(&cid_for_bytes(CODEC_RAW, data)).unwrap(),
            logical_size: data.len() as u64,
            car_piece: None,
        };
        for policy in [DeviceOnly, RemoteOnly] {
            let reader = cache.open_raw_content(&content, policy, &[]).await.unwrap();
            assert!(reader.read_at(0, 2).await.is_err());
        }
        let reader = cache
            .open_raw_content(&content, LocalOnly, &[])
            .await
            .unwrap();
        let device = cache
            .open_raw_content(&content, LocalFirst, &[])
            .await
            .unwrap()
            .with_device(data.as_slice().into())
            .unwrap();
        assert_eq!(device.read_at(0, 2).await.unwrap(), b"sy");
        assert_eq!(reader.length().await.unwrap(), 10);
        let mut buf = [0u8; 1024];
        assert!(timeout(Duration::from_millis(40), dns.recv_from(&mut buf))
            .await
            .is_err());
        let gateway = tokio::spawn(async move {
            let (n, origin) = dns.recv_from(&mut buf).await.unwrap();
            let q = Packet::parse(&buf[..n]).unwrap();
            assert_eq!(q.questions.len(), 1);
            assert_eq!(q.questions[0].qname, Name::new(SERVICE).unwrap());
            assert_eq!(q.questions[0].qtype, QTYPE::TYPE(TYPE::PTR));
            dns.send_to(&reply(q.id(), port, 8, "range=bytes"), origin)
                .await
                .unwrap();
            for _ in 0..2 {
                let (mut stream, _) = server.accept().await.unwrap();
                let mut request = Vec::new();
                while !request.ends_with(b"\r\n\r\n") {
                    request.push(stream.read_u8().await.unwrap());
                }
                assert!(String::from_utf8(request)
                    .unwrap()
                    .to_lowercase()
                    .contains("range: bytes=1-2"));
                stream.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Length: 2\r\nContent-Range: bytes 1-2/10\r\n\r\nyn").await.unwrap();
            }
            assert!(timeout(Duration::from_millis(40), dns.recv_from(&mut buf))
                .await
                .is_err());
        });
        for _ in 0..2 {
            assert_eq!(reader.read_at(1, 2).await.unwrap(), b"yn");
        }
        timeout(Duration::from_secs(2), gateway)
            .await
            .unwrap()
            .unwrap();
        cache.on_network_changed();
        assert!(matches!(
            reader.read_at(1, 2).await,
            Err(FetchError::Cancelled)
        ));
        assert!(cache.discovery.lock().unwrap().is_none());
        assert!(matches!(
            cache.enable_lan_discovery(&scope, "lo", ip, window, window),
            Err(FetchError::Cancelled)
        ));
    }
}
