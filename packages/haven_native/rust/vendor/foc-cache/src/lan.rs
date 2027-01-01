//! Logical raw ciphertext reads. Partial ranges are provisional: feed them to
//! FeeRangeSource, never install them as a verified block or a Filecoin piece.
use crate::media::{BoxFut, RangeSource};
use crate::remote::FetchError;
use crate::{config::PieceRef, scheduler::TransferPriority, FocCache};
use foc_core::fbl::FblCids;
use foc_core::http_validation::is_rejected_piece_content_type;
use foc_core::{car, piece_cid};
use futures_util::future::{BoxFuture, FutureExt, WeakShared};
use reqwest::{header, Client, StatusCode};
use sha2::{Digest, Sha256};
use std::{collections::HashMap, sync::Mutex};
use std::{
    net::SocketAddrV4,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::sync::watch;

#[cfg(target_os = "linux")]
pub(crate) mod discovery;

/// Capture before starting platform DNS-SD, not when its callback arrives.
/// A late result cannot become a trusted endpoint on a different network.
#[derive(Clone)]
pub struct LanScope(watch::Receiver<()>);

impl LanScope {
    pub fn is_current(&self) -> bool {
        matches!(self.0.has_changed(), Ok(false))
    }

    /// For a trusted interface and a numeric address resolved on that interface.
    #[cfg(any(
        target_os = "linux",
        target_os = "android",
        target_os = "macos",
        target_os = "ios"
    ))]
    pub fn gateway(
        &self,
        interface: &str,
        addr: SocketAddrV4,
        timeout: Duration,
    ) -> Result<LanGateway, FetchError> {
        if !self.is_current() {
            return Err(FetchError::Cancelled);
        }
        if interface.is_empty() || interface.as_bytes().contains(&0) {
            return Err(FetchError::Unavailable("invalid LAN interface".into()));
        }
        let gateway = LanGateway::build(addr, timeout, Client::builder().interface(interface))?;
        gateway.bind(self.clone())?;
        Ok(gateway)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RetrievalPolicy {
    DeviceOnly,
    LocalOnly,
    LocalFirst,
    RemoteOnly,
}

/// Offline metadata for a raw encrypted block. The optional provider piece
/// wraps that block in a single-frame CARv1; its size includes the framing.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct RawContentRef {
    pub encrypted_root_cid: String,
    pub logical_size: u64,
    pub car_piece: Option<PieceRef>,
}

struct VerifiedCar {
    bytes: Vec<u8>,
    payload: usize,
}

/// A scoped ciphertext source suitable for FeeRangeSource. A leaf is never
/// sliced until its entire raw block has passed CID verification.
pub struct MultipartReader {
    cache: Arc<FocCache>,
    scope: LanScope,
    policy: RetrievalPolicy,
    gateways: Vec<LanGateway>,
    extents: Vec<(u64, MultipartBlock)>,
    recent: Mutex<std::collections::VecDeque<(usize, LeafSlot)>>,
    size: u64,
}

type LeafSlot = Arc<tokio::sync::OnceCell<Vec<u8>>>;

enum MultipartBlock {
    Inline(Vec<u8>),
    Leaf(RawContentRef),
}

impl FocCache {
    /// `manifest` authenticates the entire inner CAR, including its detached
    /// piece index. `root` is the expected DAG-CBOR file root, not the CAR CID.
    pub async fn open_multipart(
        self: &Arc<Self>,
        manifest: &RawContentRef,
        root: &[u8],
        policy: RetrievalPolicy,
        gateways: &[LanGateway],
        max_leaf_bytes: usize,
    ) -> Result<MultipartReader, FetchError> {
        use foc_core::fbl::{self, FblError, Segment};
        let invalid = || FetchError::Integrity("invalid multipart manifest or extent".into());
        if !(1..=crate::fbl_session::DEFAULT_MAX_MANIFEST_BYTES).contains(&manifest.logical_size)
            || !FblCids::is_fbl_root_candidate_bytes(root)
        {
            return Err(invalid());
        }
        let mut source = MultipartReader {
            cache: self.clone(),
            scope: self.lan_scope(),
            policy,
            gateways: gateways.to_vec(),
            extents: Vec::new(),
            recent: Default::default(),
            size: 0,
        };
        let bytes = source.block(manifest).await?;
        let file = car::parse(&bytes).map_err(|_| invalid())?;
        if file.roots.len() != 1 || file.root() != root {
            return Err(invalid());
        }
        let mut pieces = fbl::extract_piece_index(&file.blocks)
            .ok_or_else(invalid)?
            .into_iter();
        let segments = fbl::flatten(root, &mut |cid| {
            let data = file
                .blocks
                .get(&foc_core::cbor::to_hex_key(cid))
                .ok_or_else(|| FblError::InvalidNode("missing DAG node".into()))?;
            if car::cid_for_bytes(car::CODEC_DAG_CBOR, data) != cid {
                return Err(FblError::InvalidNode("incorrect DAG node CID".into()));
            }
            Ok(data.clone())
        })
        .map_err(|_| invalid())?;
        for segment in segments {
            let length = segment.length().ok_or_else(invalid)?;
            if length == 0 || length > max_leaf_bytes as u64 {
                return Err(invalid());
            }
            let block = match segment {
                Segment::Inline { bytes } => MultipartBlock::Inline(bytes),
                Segment::Leaf { cid, .. } => {
                    let piece_cid = pieces.next().ok_or_else(invalid)?;
                    let car_piece = manifest.car_piece.as_ref().map(|parent| PieceRef {
                        piece_cid,
                        size: 0,
                        ipfs_indexed: false,
                        unix_fs_root: None,
                        ..parent.clone()
                    });
                    MultipartBlock::Leaf(RawContentRef {
                        encrypted_root_cid: FblCids::encode(&cid).map_err(|_| invalid())?,
                        logical_size: length,
                        car_piece,
                    })
                }
            };
            source.size = source.size.checked_add(length).ok_or_else(invalid)?;
            source.extents.push((source.size, block));
        }
        if pieces.next().is_some() || source.extents.is_empty() {
            return Err(invalid());
        }
        source.check_scope()?;
        Ok(source)
    }
}

/// Playback owns a fixed policy and network epoch, including while FEE
/// satisfies reads from already authenticated plaintext.
pub(crate) trait PlaybackSource: RangeSource {
    fn is_current(&self) -> bool;
    fn remote_only(&self) -> bool;
    fn buffered_end(&self, offset: u64) -> u64;
    fn look_ahead(&self, offset: u64) -> BoxFut<'_, ()>;
}

pub(crate) struct RawPlayback {
    reader: RawContentReader,
    scope: LanScope,
}

impl FocCache {
    pub(crate) async fn raw_playback(
        self: &Arc<Self>,
        content: &RawContentRef,
        policy: RetrievalPolicy,
        gateways: &[LanGateway],
    ) -> Result<RawPlayback, FetchError> {
        let scope = self.lan_scope();
        let reader = self.open_raw_content(content, policy, gateways).await?;
        Ok(RawPlayback { reader, scope })
    }
}

impl PlaybackSource for RawPlayback {
    fn is_current(&self) -> bool {
        self.reader.policy == RetrievalPolicy::DeviceOnly || self.scope.is_current()
    }

    fn remote_only(&self) -> bool {
        self.reader.policy == RetrievalPolicy::RemoteOnly
    }

    fn buffered_end(&self, offset: u64) -> u64 {
        let verified = self.reader.device_car.is_some()
            || self
                .reader
                .provider_car
                .as_ref()
                .is_some_and(|p| p.verified.get().is_some());
        if verified && self.is_current() && !self.remote_only() {
            self.reader.size
        } else {
            offset
        }
    }

    fn look_ahead(&self, _: u64) -> BoxFut<'_, ()> {
        // Partial raw LAN ranges are provisional. Never bank them as verified.
        Box::pin(async {})
    }
}

impl RangeSource for RawPlayback {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        self.reader.length()
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move {
            if !self.is_current() {
                return Err(FetchError::Cancelled);
            }
            let mut epoch = self.scope.0.clone();
            let read = async {
                if self.remote_only() {
                    // Each independent verification bypasses even the reader-local CAR.
                    if let Some(provider) = &self.reader.provider_car {
                        let fresh = ProviderCar {
                            cache: provider.cache.clone(),
                            piece: provider.piece.clone(),
                            root: provider.root.clone(),
                            size: provider.size,
                            verified: Default::default(),
                        };
                        if offset > fresh.size || len as u64 > fresh.size - offset {
                            return Err(FetchError::Unavailable(
                                "outside ciphertext bounds".into(),
                            ));
                        }
                        return fresh.read_at(offset, len).await;
                    }
                }
                self.reader.read_at(offset, len).await
            };
            tokio::select! {
                biased;
                _ = epoch.changed(), if self.reader.policy != RetrievalPolicy::DeviceOnly => Err(FetchError::Cancelled),
                result = read => result,
            }
        })
    }
}

impl PlaybackSource for MultipartReader {
    fn is_current(&self) -> bool {
        self.check_scope().is_ok()
    }

    fn remote_only(&self) -> bool {
        self.policy == RetrievalPolicy::RemoteOnly
    }

    /// Contiguous verified ciphertext only. Never count an in-flight slot.
    fn buffered_end(&self, offset: u64) -> u64 {
        if !self.is_current() || self.remote_only() {
            return offset;
        }
        let first = self.extents.partition_point(|(stop, _)| *stop <= offset);
        let recent = self.recent.lock().unwrap();
        let mut end = offset;
        for (i, (stop, block)) in self.extents.iter().enumerate().skip(first) {
            if matches!(block, MultipartBlock::Leaf(_))
                && !recent
                    .iter()
                    .any(|(idx, slot)| *idx == i && slot.get().is_some())
            {
                break;
            }
            end = *stop;
        }
        end
    }

    fn look_ahead(&self, offset: u64) -> BoxFut<'_, ()> {
        Box::pin(self.prefetch_next(offset))
    }
}

impl MultipartReader {
    async fn prefetch_next(&self, offset: u64) {
        if self.remote_only() || !self.is_current() {
            return;
        }
        let first = self.extents.partition_point(|(stop, _)| *stop <= offset);
        let Some((stop, _)) = self.extents.get(first) else {
            return;
        };
        // Warm at most one missing leaf, never cycle through the entire file.
        let target = if self.buffered_end(offset) >= *stop {
            *stop
        } else {
            offset
        };
        if target < self.size {
            // A miss stays retryable by the next foreground read.
            let _ = self.prefetch_at(target).await;
        }
    }

    /// Warm the verified leaf containing a ciphertext offset. This is caller
    /// paced: dropping the future stops work unless another read needs it.
    pub async fn prefetch_at(&self, offset: u64) -> Result<(), FetchError> {
        self.check_scope()?;
        let index = self.extents.partition_point(|(stop, _)| *stop <= offset);
        let (_, block) = self
            .extents
            .get(index)
            .ok_or_else(|| FetchError::Unavailable("outside multipart bounds".into()))?;
        if self.policy != RetrievalPolicy::RemoteOnly {
            if let MultipartBlock::Leaf(content) = block {
                self.leaf(index, content).await?;
            }
        }
        Ok(())
    }

    async fn leaf(&self, index: usize, content: &RawContentRef) -> Result<LeafSlot, FetchError> {
        self.check_scope()?;
        let slot = if self.policy == RetrievalPolicy::RemoteOnly {
            Arc::new(tokio::sync::OnceCell::new())
        } else {
            let mut recent = self.recent.lock().unwrap();
            let slot = recent
                .iter()
                .position(|(i, _)| *i == index)
                .and_then(|pos| recent.remove(pos))
                .map(|(_, slot)| slot)
                .unwrap_or_default();
            recent.push_front((index, slot.clone()));
            recent.truncate(crate::fbl_session::MAX_CACHED_LEAVES);
            slot
        };
        slot.get_or_try_init(|| self.block(content)).await?;
        self.check_scope()?;
        Ok(slot)
    }

    fn check_scope(&self) -> Result<(), FetchError> {
        if self.policy != RetrievalPolicy::DeviceOnly && !self.scope.is_current() {
            return Err(FetchError::Cancelled);
        }
        Ok(())
    }

    async fn block(&self, content: &RawContentRef) -> Result<Vec<u8>, FetchError> {
        self.check_scope()?;
        let read = async {
            let reader = self
                .cache
                .open_raw_content(content, self.policy, &self.gateways)
                .await?;
            self.check_scope()?;
            reader.read_at(0, content.logical_size as usize).await
        };
        let mut epoch = self.scope.0.clone();
        let bytes = tokio::select! {
            biased;
            _ = epoch.changed(), if self.policy != RetrievalPolicy::DeviceOnly => return Err(FetchError::Cancelled),
            result = read => result?,
        };
        self.check_scope()?;
        Ok(bytes)
    }
}

impl RangeSource for MultipartReader {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        Box::pin(async move { Ok(self.size) })
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move {
            self.check_scope()?;
            let end = offset
                .checked_add(len as u64)
                .filter(|n| *n <= self.size)
                .ok_or_else(|| FetchError::Integrity("invalid multipart range".into()))?;
            let mut result = Vec::new();
            let first = self.extents.partition_point(|(stop, _)| *stop <= offset);
            let mut start = if first == 0 {
                0
            } else {
                self.extents[first - 1].0
            };
            for (index, (stop, block)) in self.extents.iter().enumerate().skip(first) {
                if start >= end || len == 0 {
                    break;
                }
                let fetched;
                let bytes = match block {
                    MultipartBlock::Inline(bytes) => bytes,
                    MultipartBlock::Leaf(content) => {
                        fetched = self.leaf(index, content).await?;
                        fetched.get().expect("initialized verified leaf")
                    }
                };
                let lo = offset.saturating_sub(start) as usize;
                let hi = (end.min(*stop) - start) as usize;
                result.extend_from_slice(
                    bytes
                        .get(lo..hi)
                        .ok_or_else(|| FetchError::Integrity("short multipart leaf".into()))?,
                );
                start = *stop;
            }
            self.check_scope()?;
            Ok(result)
        })
    }
}

impl VerifiedCar {
    fn parse(bytes: Vec<u8>, piece: &PieceRef, root: &[u8], size: u64) -> Result<Self, FetchError> {
        let invalid =
            || FetchError::Integrity("single-block CAR does not match content metadata".into());
        let total = bytes.len() as u64;
        if piece.size != 0 && piece.size != total {
            return Err(invalid());
        }
        piece_cid::verify_bytes(&piece.piece_cid, &bytes).map_err(|_| invalid())?;
        let header = car::read_car_header(&bytes).ok_or_else(invalid)?;
        if header.roots.len() != 1 || header.roots[0] != root {
            return Err(invalid());
        }
        let first = header.first_frame_offset;
        let frame = car::read_frame_header_at(&bytes[first as usize..], first, total)
            .ok_or_else(invalid)?;
        let payload = frame.payload_offset as usize;
        if frame.end_offset != total
            || total - frame.payload_offset != size
            || frame.cid.byte_len != root.len()
            || &bytes[payload - root.len()..payload] != root
            || Sha256::digest(&bytes[payload..])[..] != root[4..]
        {
            return Err(invalid());
        }
        Ok(Self { bytes, payload })
    }

    fn range(&self, offset: u64, len: usize) -> Vec<u8> {
        // Called only after RawContentReader validates the logical interval.
        let at = self.payload + offset as usize;
        self.bytes[at..at + len].to_vec()
    }
}

/// Lazy per-reader acquisition. Never call FocCache::get here: that would
/// let a RemoteOnly verification silently reuse local bytes.
struct ProviderCar {
    cache: Arc<FocCache>,
    piece: PieceRef,
    root: Vec<u8>,
    size: u64,
    verified: tokio::sync::OnceCell<VerifiedCar>,
}

impl RangeSource for ProviderCar {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        Box::pin(async { Ok(self.size) })
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move {
            let car = self
                .verified
                .get_or_try_init(|| async {
                    let bytes = self
                        .cache
                        .remote()
                        .fetch_piece(&self.piece, TransferPriority::Foreground)
                        .await?;
                    let (piece, root, size) = (self.piece.clone(), self.root.clone(), self.size);
                    tokio::task::spawn_blocking(move || {
                        VerifiedCar::parse(bytes, &piece, &root, size)
                    })
                    .await
                    .map_err(|e| FetchError::Http(e.to_string()))?
                })
                .await?;
            Ok(car.range(offset, len))
        })
    }
}

impl FocCache {
    pub fn lan_scope(&self) -> LanScope {
        LanScope(self.lan_epoch.subscribe())
    }

    /// Build a ciphertext RangeSource for FeeRangeSource::open. No provider
    /// discovery, size probe or gateway I/O is performed during preparation.
    pub async fn open_raw_content(
        self: &Arc<Self>,
        content: &RawContentRef,
        policy: RetrievalPolicy,
        gateways: &[LanGateway],
    ) -> Result<RawContentReader, FetchError> {
        let mut reader =
            RawContentReader::new(&content.encrypted_root_cid, content.logical_size, policy)?;
        let scope = self.lan_scope();
        let attach = |reader: &mut RawContentReader| -> Result<(), FetchError> {
            if matches!(
                policy,
                RetrievalPolicy::LocalOnly | RetrievalPolicy::LocalFirst
            ) {
                for gateway in gateways {
                    gateway.bind(scope.clone())?;
                    reader.gateways.push(gateway.clone());
                }
                #[cfg(target_os = "linux")]
                {
                    reader.discovery = self.discovery.lock().unwrap().clone();
                    if !scope.is_current() {
                        return Err(FetchError::Cancelled);
                    }
                }
            }
            Ok(())
        };
        let Some(piece) = content.car_piece.clone() else {
            attach(&mut reader)?;
            return Ok(reader);
        };
        let root =
            FblCids::decode(&reader.root).map_err(|e| FetchError::Integrity(e.to_string()))?;
        let size = reader.size;
        if policy != RetrievalPolicy::RemoteOnly && self.disk.is_some() {
            let (cache, reference, expected) = (self.clone(), piece.clone(), root.clone());
            let cached = tokio::task::spawn_blocking(move || {
                let bytes = cache.disk.as_ref()?.get(&reference.piece_cid)?;
                Some(VerifiedCar::parse(bytes, &reference, &expected, size))
            })
            .await
            .map_err(|e| FetchError::Http(e.to_string()))?;
            match cached {
                Some(Ok(car)) => {
                    reader.device_car = Some(car);
                    return Ok(reader);
                }
                Some(Err(e)) => reader.local_error = Some(e.to_string()),
                None => {}
            }
        }
        attach(&mut reader)?;
        if matches!(
            policy,
            RetrievalPolicy::LocalFirst | RetrievalPolicy::RemoteOnly
        ) {
            reader.provider_car = Some(ProviderCar {
                cache: self.clone(),
                piece,
                root,
                size,
                verified: Default::default(),
            });
        }
        Ok(reader)
    }
}

// A gateway and its clones share only active raw HTTP acquisitions. The
// endpoint and network scope are fixed by the gateway, never by the waiter.
type RangeKey = (String, u64, u64, usize);
type Pending = WeakShared<BoxFuture<'static, Result<Vec<u8>, FetchError>>>;

/// One explicitly configured trusted gateway. No hostnames, proxies or redirects.
#[derive(Clone)]
pub struct LanGateway {
    addr: SocketAddrV4,
    client: Client,
    scope: Arc<OnceLock<LanScope>>,
    active: Arc<Mutex<HashMap<RangeKey, Pending>>>,
}

fn http(err: reqwest::Error) -> FetchError {
    FetchError::Http(err.without_url().to_string())
}

impl LanGateway {
    pub fn new(addr: SocketAddrV4, timeout: Duration) -> Result<Self, FetchError> {
        Self::build(addr, timeout, Client::builder())
    }

    fn bind(&self, scope: LanScope) -> Result<(), FetchError> {
        let bound = self.scope.get_or_init(|| scope.clone());
        if !bound.0.same_channel(&scope.0) || !bound.is_current() {
            return Err(FetchError::Cancelled);
        }
        Ok(())
    }

    fn build(
        addr: SocketAddrV4,
        timeout: Duration,
        builder: reqwest::ClientBuilder,
    ) -> Result<Self, FetchError> {
        if !(addr.ip().is_private() || addr.ip().is_loopback())
            || addr.port() == 0
            || timeout.is_zero()
        {
            return Err(FetchError::Unavailable(
                "invalid LAN endpoint or timeout".into(),
            ));
        }
        let client = builder
            .pool_max_idle_per_host(0)
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(timeout)
            .build()
            .map_err(http)?;
        Ok(Self {
            addr,
            client,
            scope: Default::default(),
            active: Default::default(),
        })
    }

    async fn fetch(
        &self,
        root: &str,
        size: u64,
        start: u64,
        len: usize,
    ) -> Result<Vec<u8>, FetchError> {
        let shared = {
            let key = (root.to_owned(), size, start, len);
            let mut active = self.active.lock().unwrap();
            active.retain(|_, pending| pending.upgrade().is_some());
            if let Some(pending) = active.get(&key).and_then(WeakShared::upgrade) {
                pending
            } else {
                let gateway = self.clone();
                let cid = root.to_owned();
                let pending = async move { gateway.request(&cid, size, start, len).await }
                    .boxed()
                    .shared();
                active.insert(key, pending.downgrade().expect("unpolled request"));
                pending
            }
        };
        // Only readers own strong handles. Cancelling the last waiter drops
        // the HTTP future; a single cancelled waiter cannot abort a peer.
        let Some(scope) = self.scope.get() else {
            return shared.await;
        };
        let mut epoch = scope.0.clone();
        tokio::select! {
            biased;
            _ = epoch.changed() => Err(FetchError::Cancelled),
            result = shared => {
                if scope.is_current() { result } else { Err(FetchError::Cancelled) }
            }
        }
    }

    async fn request(
        &self,
        root: &str,
        size: u64,
        start: u64,
        len: usize,
    ) -> Result<Vec<u8>, FetchError> {
        // The caller checked the half-open interval, including overflow and empty reads.
        let last = start + len as u64 - 1;
        let mut response = self
            .client
            .get(format!("http://{}/ipfs/{root}?format=raw", self.addr))
            .header(header::ACCEPT, "application/vnd.ipld.raw")
            .header(header::RANGE, format!("bytes={start}-{last}"))
            .header(header::ACCEPT_ENCODING, "identity")
            .send()
            .await
            .map_err(http)?;
        let headers = response.headers();
        match response.status() {
            StatusCode::NOT_FOUND => {
                return Err(FetchError::Unavailable("LAN block absent".into()))
            }
            StatusCode::PARTIAL_CONTENT => {
                let expected = format!("bytes {start}-{last}/{size}");
                if headers.get_all(header::CONTENT_RANGE).iter().count() != 1
                    || !headers[header::CONTENT_RANGE]
                        .as_bytes()
                        .eq_ignore_ascii_case(expected.as_bytes())
                {
                    return Err(FetchError::Integrity("incorrect LAN Content-Range".into()));
                }
            }
            StatusCode::OK
                if start == 0
                    && len as u64 == size
                    && !headers.contains_key(header::CONTENT_RANGE) => {}
            status => {
                return Err(FetchError::Http(format!(
                    "unexpected LAN response {status}"
                )))
            }
        }
        if headers
            .get_all(header::CONTENT_ENCODING)
            .iter()
            .any(|v| !v.as_bytes().eq_ignore_ascii_case(b"identity"))
            || headers.get_all(header::CONTENT_TYPE).iter().any(|v| {
                v.to_str()
                    .map_or(true, |s| is_rejected_piece_content_type(Some(s)))
            })
            || response.content_length().is_some_and(|n| n != len as u64)
        {
            return Err(FetchError::Integrity("invalid LAN representation".into()));
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(http)? {
            if chunk.len() > len - bytes.len() {
                return Err(FetchError::Integrity("oversized LAN range".into()));
            }
            bytes.extend_from_slice(&chunk);
        }
        if bytes.len() != len {
            return Err(FetchError::Integrity("truncated LAN range".into()));
        }
        Ok(bytes)
    }
}

/// Only raw CIDv1 SHA-256 roots. Size comes from trusted offline metadata.
pub struct RawContentReader {
    root: String,
    digest: [u8; 32],
    size: u64,
    policy: RetrievalPolicy,
    device: Option<Arc<[u8]>>,
    device_car: Option<VerifiedCar>,
    provider_car: Option<ProviderCar>,
    local_error: Option<String>,
    gateways: Vec<LanGateway>,
    #[cfg(target_os = "linux")]
    discovery: Option<Arc<discovery::Browser>>,
    remote: Option<Arc<dyn RangeSource>>,
}

impl RawContentReader {
    pub fn new(root: &str, size: u64, policy: RetrievalPolicy) -> Result<Self, FetchError> {
        let invalid = || FetchError::Integrity("expected canonical raw SHA-256 CIDv1".into());
        if root.len() != 59 {
            return Err(invalid());
        }
        let cid = FblCids::decode(root).map_err(|_| invalid())?;
        if !cid.starts_with(&[1, 0x55, 0x12, 32])
            || FblCids::encode(&cid).map_err(|_| invalid())? != root
        {
            return Err(invalid());
        }
        let digest = cid[4..].try_into().map_err(|_| invalid())?;
        Ok(Self {
            root: root.into(),
            digest,
            size,
            policy,
            device: None,
            device_car: None,
            provider_car: None,
            local_error: None,
            gateways: Vec::new(),
            #[cfg(target_os = "linux")]
            discovery: None,
            remote: None,
        })
    }

    pub fn with_device(mut self, bytes: Arc<[u8]>) -> Result<Self, FetchError> {
        if self.policy != RetrievalPolicy::RemoteOnly {
            self.check(&bytes, self.size)?;
            self.device = Some(bytes);
        }
        Ok(self)
    }

    pub fn with_gateway(mut self, gateway: LanGateway) -> Self {
        self.gateways.push(gateway);
        self
    }

    /// Supply a lazy, remote-only logical ciphertext source, never a CAR source.
    pub fn with_remote(mut self, remote: Arc<dyn RangeSource>) -> Self {
        if matches!(
            self.policy,
            RetrievalPolicy::LocalFirst | RetrievalPolicy::RemoteOnly
        ) {
            self.remote = Some(remote);
            self.provider_car = None;
        }
        self
    }

    fn check(&self, bytes: &[u8], expected: u64) -> Result<(), FetchError> {
        if bytes.len() as u64 != expected {
            return Err(FetchError::Integrity("wrong ciphertext length".into()));
        }
        if expected == self.size && Sha256::digest(bytes)[..] != self.digest {
            return Err(FetchError::Integrity("raw block CID mismatch".into()));
        }
        Ok(())
    }

    async fn try_gateways(
        &self,
        gateways: &[LanGateway],
        start: u64,
        len: usize,
        last: &mut FetchError,
    ) -> Result<Option<Vec<u8>>, FetchError> {
        for gateway in gateways {
            match gateway.fetch(&self.root, self.size, start, len).await {
                Ok(bytes) => match self.check(&bytes, len as u64) {
                    Ok(()) => return Ok(Some(bytes)),
                    Err(e) => *last = e,
                },
                Err(FetchError::Cancelled) => return Err(FetchError::Cancelled),
                Err(e) if !matches!(last, FetchError::Integrity(_)) => *last = e,
                Err(_) => {}
            }
        }
        Ok(None)
    }

    async fn read(&self, start: u64, len: usize) -> Result<Vec<u8>, FetchError> {
        if start > self.size || len as u64 > self.size - start {
            return Err(FetchError::Unavailable("outside ciphertext bounds".into()));
        }
        if len == 0 {
            return Ok(Vec::new());
        }
        if let Some(local) = &self.device {
            return Ok(local[start as usize..start as usize + len].to_vec());
        }
        if let Some(car) = &self.device_car {
            return Ok(car.range(start, len));
        }
        if let Some(car) = self.provider_car.as_ref().and_then(|p| p.verified.get()) {
            return Ok(car.range(start, len));
        }
        let mut last = match &self.local_error {
            Some(detail) => FetchError::Integrity(detail.clone()),
            None => FetchError::Unavailable("no eligible source has this range".into()),
        };
        if matches!(
            self.policy,
            RetrievalPolicy::LocalOnly | RetrievalPolicy::LocalFirst
        ) {
            // Resolve only after all configured gateways miss. Discovery and
            // the result cache are shared across readers on this network.
            if let Some(bytes) = self
                .try_gateways(&self.gateways, start, len, &mut last)
                .await?
            {
                return Ok(bytes);
            }
            #[cfg(target_os = "linux")]
            if let Some(browser) = &self.discovery {
                match browser.resolve().await {
                    Ok(mut found) => {
                        found.retain(|candidate| {
                            !self.gateways.iter().any(|g| g.addr == candidate.addr)
                        });
                        if let Some(bytes) =
                            self.try_gateways(&found, start, len, &mut last).await?
                        {
                            return Ok(bytes);
                        }
                    }
                    Err(FetchError::Cancelled) => return Err(FetchError::Cancelled),
                    Err(e) if !matches!(last, FetchError::Integrity(_)) => last = e,
                    Err(_) => {}
                }
            }
        }
        if let Some(provider) = &self.provider_car {
            return provider.read_at(start, len).await;
        }
        if let Some(remote) = &self.remote {
            let bytes = remote.read_at(start, len).await?;
            self.check(&bytes, len as u64)?;
            return Ok(bytes);
        }
        Err(last)
    }
}

impl RangeSource for RawContentReader {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        Box::pin(async { Ok(self.size) })
    }

    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(self.read(offset, len))
    }
}
