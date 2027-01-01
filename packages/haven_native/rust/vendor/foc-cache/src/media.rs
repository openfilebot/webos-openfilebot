//! Loopback media data plane (webOS unified native pipeline).
//!
//! `127.0.0.1:0` server with a random per-start secret path segment; published
//! `RangeSource`s (memory / `SeekablePiece` / `FblSession` / `ContentSession` /
//! FEE-decrypted) are served with HTTP Range support in 256 KiB steps over
//! `TCP_NODELAY` sockets.
//!
//! Hardened to match and exceed `media_server.dart` + `fee_source.dart`:
//! - Capped at 3 active connections per file (`MAX_STREAMS_PER_FILE = 3`);
//!   older seek connections are aborted immediately when a player opens a new
//!   Range connection, and all connections abort immediately on `withdraw`.
//! - Structured `MediaTrouble` tracking distinguishes source/network/integrity
//!   errors from normal client socket disconnects on seek.
//! - `FeeRangeSource` uses a byte- and count-bounded zero-copy `Arc<[u8]>` LRU
//!   (`<= 6` chunks and `<= 16 MiB`), deduplicates concurrent opens per chunk,
//!   offloads >= 64 KiB AES-256-GCM decryption to `spawn_blocking`, and
//!   zeroizes `content_key` on drop.

use crate::fbl_session::FblSession;
use crate::fee::{aes256_gcm_open, chunk_nonce, FeeEnvelope, FeeError};
use crate::remote::FetchError;
use crate::seekable::SeekablePiece;
use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::Mutex as AsyncMutex;
use zeroize::Zeroize;

pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Structured error codes shared across `MediaServer`, `ContentSession`, and C FFI.
/// Maps 1-to-1 onto `webos-openfilebot`'s `HavenErrorCode`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum MediaErrorCode {
    None = 0,
    Network = 1,
    RateLimited = 2,
    BadResponse = 3,
    KeyRejected = 4,
    PieceUnavailable = 5,
    DecryptFailed = 6,
    UnsupportedFormat = 7,
    Cancelled = 8,
}

impl MediaErrorCode {
    pub fn from_fetch_error(err: &FetchError) -> Self {
        match err {
            FetchError::Cancelled => Self::Cancelled,
            FetchError::RateLimited => Self::RateLimited,
            FetchError::Unavailable(_) => Self::PieceUnavailable,
            FetchError::Integrity(_) => Self::DecryptFailed,
            FetchError::Http(msg) => {
                let lower = msg.to_ascii_lowercase();
                if lower.contains("failed its check") || lower.contains("aes-gcm") || lower.contains("merkle") {
                    Self::DecryptFailed
                } else if lower.contains("layout") || lower.contains("manifest") || lower.contains("format") {
                    Self::UnsupportedFormat
                } else {
                    Self::PieceUnavailable
                }
            }
        }
    }

    pub fn from_fee_error(err: &FeeError) -> Self {
        match err {
            FeeError::KeyRejected => Self::KeyRejected,
            FeeError::DecryptFailed(_) => Self::DecryptFailed,
            FeeError::NotEnvelope(_) => Self::UnsupportedFormat,
            FeeError::OutOfBounds { .. } => Self::BadResponse,
        }
    }
}

#[derive(Debug, Clone)]
pub struct MediaTrouble {
    pub code: MediaErrorCode,
    pub detail: String,
}

/// Random-access byte source served by `MediaServer`.
pub trait RangeSource: Send + Sync {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>>;
    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>>;
}

pub struct MemorySource(pub Vec<u8>);
impl RangeSource for MemorySource {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        let n = self.0.len() as u64;
        Box::pin(async move { Ok(n) })
    }
    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        let data = self.0.clone();
        Box::pin(async move {
            if offset as usize + len > data.len() {
                return Err(FetchError::Http("out of bounds".into()));
            }
            Ok(data[offset as usize..offset as usize + len].to_vec())
        })
    }
}

impl RangeSource for SeekablePiece {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        Box::pin(async move { self.await_total_bytes().await })
    }
    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move { self.read_at(offset, len).await })
    }
}

impl RangeSource for FblSession {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        Box::pin(async move { self.size().await })
    }
    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move { self.read_at(offset, len).await })
    }
}

const FEE_MAX_KEPT_CHUNKS: usize = 6;
const FEE_MAX_KEPT_BYTES: usize = 16 << 20;

struct FeeChunkCache {
    order: VecDeque<(usize, Arc<[u8]>)>,
    bytes: usize,
}

/// FEE-decrypting source over another source: only touched chunks are fetched/opened.
pub struct FeeRangeSource {
    inner: Arc<dyn RangeSource>,
    envelope: FeeEnvelope,
    content_key: Vec<u8>,
    body_len: u64,
    chunks: usize,
    max_chunks: usize,
    opened: Mutex<FeeChunkCache>,
    chunk_locks: Mutex<HashMap<usize, Arc<AsyncMutex<()>>>>,
}

impl Drop for FeeRangeSource {
    fn drop(&mut self) {
        self.content_key.zeroize();
    }
}

impl FeeRangeSource {
    pub async fn open(inner: Arc<dyn RangeSource>, key: &[u8]) -> Result<Self, FeeError> {
        let envelope = envelope_of(inner.as_ref())
            .await
            .ok_or_else(|| FeeError::NotEnvelope("source is not FEE-encrypted".into()))??;
        Self::from_envelope(inner, envelope, key).await
    }

    pub async fn from_envelope(
        inner: Arc<dyn RangeSource>,
        envelope: FeeEnvelope,
        key: &[u8],
    ) -> Result<Self, FeeError> {
        let content_key = envelope.content_key(key)?;
        let total = inner.length().await.map_err(|e| FeeError::DecryptFailed(e.to_string()))?;
        if total < envelope.length as u64 {
            return Err(FeeError::DecryptFailed("The encrypted file is incomplete or damaged".into()));
        }
        let body_len = total - envelope.length as u64;
        let chunks = compute_chunks(&envelope, body_len)?;
        let max_chunks = if envelope.is_stream && envelope.chunk_size > 0 {
            (FEE_MAX_KEPT_BYTES / envelope.chunk_size)
                .min(FEE_MAX_KEPT_CHUNKS)
                .max(2)
        } else {
            1
        };
        Ok(Self {
            inner,
            envelope,
            content_key,
            body_len,
            chunks,
            max_chunks,
            opened: Mutex::new(FeeChunkCache {
                order: VecDeque::new(),
                bytes: 0,
            }),
            chunk_locks: Mutex::new(HashMap::new()),
        })
    }

    pub fn envelope(&self) -> &FeeEnvelope {
        &self.envelope
    }

    pub fn plaintext_len(&self) -> u64 {
        self.body_len - self.chunks as u64 * 16
    }

    pub(crate) fn disable_retention(&mut self) {
        self.max_chunks = 0;
    }

    fn cache_get(&self, index: usize) -> Option<Arc<[u8]>> {
        let mut cache = self.opened.lock().unwrap();
        let pos = cache.order.iter().position(|(idx, _)| *idx == index)?;
        let entry = cache.order.remove(pos)?;
        let out = entry.1.clone();
        cache.order.push_back(entry);
        Some(out)
    }

    fn cache_put(&self, index: usize, plain: Arc<[u8]>) {
        if self.max_chunks == 0 {
            return;
        }
        let mut cache = self.opened.lock().unwrap();
        if let Some(pos) = cache.order.iter().position(|(idx, _)| *idx == index) {
            if let Some((_, old)) = cache.order.remove(pos) {
                cache.bytes = cache.bytes.saturating_sub(old.len());
            }
        }
        cache.bytes += plain.len();
        cache.order.push_back((index, plain));
        while cache.order.len() > self.max_chunks
            || (cache.order.len() > 1 && cache.bytes > FEE_MAX_KEPT_BYTES)
        {
            if let Some((_, evicted)) = cache.order.pop_front() {
                cache.bytes = cache.bytes.saturating_sub(evicted.len());
            } else {
                break;
            }
        }
    }

    fn chunk_lock(&self, index: usize) -> Arc<AsyncMutex<()>> {
        self.chunk_locks
            .lock()
            .unwrap()
            .entry(index)
            .or_insert_with(|| Arc::new(AsyncMutex::new(())))
            .clone()
    }

    async fn open_chunk(&self, index: usize) -> Result<Arc<[u8]>, FetchError> {
        if let Some(hit) = self.cache_get(index) {
            return Ok(hit);
        }
        let lock = self.chunk_lock(index);
        let _guard = lock.lock().await;
        if let Some(hit) = self.cache_get(index) {
            return Ok(hit);
        }
        let is_last = index == self.chunks - 1;
        let stride = if self.envelope.is_stream {
            (self.envelope.chunk_size + 16) as u64
        } else {
            self.body_len
        };
        let start = index as u64 * stride;
        let sealed_len = if is_last { self.body_len - start } else { stride } as usize;
        let sealed = self
            .inner
            .read_at(self.envelope.length as u64 + start, sealed_len)
            .await?;
        let nonce = if self.envelope.is_stream {
            chunk_nonce(&self.envelope.nonce, index as u32, is_last)
        } else {
            let mut n = [0u8; 12];
            n.copy_from_slice(&self.envelope.nonce[..12]);
            n
        };
        let plain_vec = if sealed.len() >= 64 * 1024 {
            let key = self.content_key.clone();
            let aad = self.envelope.aad.clone();
            tokio::task::spawn_blocking(move || {
                let mut key_copy = key;
                let res = aes256_gcm_open(&key_copy, &nonce, &aad, &sealed);
                key_copy.zeroize();
                res
            })
            .await
            .map_err(|e| FetchError::Http(e.to_string()))?
            .map_err(|e| FetchError::Integrity(format!("Part {} failed its check: {e}", index + 1)))?
        } else {
            aes256_gcm_open(&self.content_key, &nonce, &self.envelope.aad, &sealed)
                .map_err(|e| FetchError::Integrity(format!("Part {} failed its check: {e}", index + 1)))?
        };
        let plain: Arc<[u8]> = Arc::from(plain_vec.into_boxed_slice());
        self.cache_put(index, plain.clone());
        Ok(plain)
    }
}

pub fn compute_chunks(envelope: &FeeEnvelope, body_len: u64) -> Result<usize, FeeError> {
    if !envelope.is_stream {
        if body_len < 16 || body_len > (32 << 20) + 16 {
            return Err(FeeError::DecryptFailed("The encrypted file is incomplete or damaged".into()));
        }
        if let Some(d) = envelope.plaintext_length {
            if d != body_len - 16 {
                return Err(FeeError::DecryptFailed("The encrypted file is incomplete or damaged".into()));
            }
        }
        return Ok(1);
    }
    let stride = envelope.chunk_size as u64 + 16;
    if body_len == 0 {
        return Err(FeeError::DecryptFailed("empty stream body".into()));
    }
    let chunks = body_len.div_ceil(stride) as usize;
    let last = body_len - (chunks as u64 - 1) * stride;
    if last < 16 || (last == 16 && chunks > 1) {
        return Err(FeeError::DecryptFailed("The encrypted file is incomplete or damaged".into()));
    }
    if let Some(d) = envelope.plaintext_length {
        if d != body_len - chunks as u64 * 16 {
            return Err(FeeError::DecryptFailed("The encrypted file is incomplete or damaged".into()));
        }
    }
    Ok(chunks)
}

/// Reads the envelope head with growing windows, like Dart `FeeSource.envelopeOf`.
pub async fn envelope_of(source: &dyn RangeSource) -> Option<Result<FeeEnvelope, FeeError>> {
    probe_envelope(source).await.ok().flatten()
}

/// Scoped playback must distinguish missing ciphertext from a non-FEE file.
pub(crate) async fn probe_envelope(
    source: &dyn RangeSource,
) -> Result<Option<Result<FeeEnvelope, FeeError>>, FetchError> {
    let total = source.length().await?;
    let mut size: u64 = 4096;
    loop {
        let count = size.min(total).min(crate::fee::MAX_ENVELOPE_LEN as u64) as usize;
        if count == 0 {
            return Ok(None);
        }
        let head = source.read_at(0, count).await?;
        match FeeEnvelope::parse(&head) {
            Ok(env) => return Ok(Some(Ok(env))),
            Err(FeeError::NotEnvelope(msg)) => {
                let truncated = msg.contains("truncated");
                if truncated
                    && (count as u64) < total
                    && (count as u64) < crate::fee::MAX_ENVELOPE_LEN as u64
                {
                    size *= 4;
                    continue;
                }
                return Ok(None);
            }
            Err(e) => return Ok(Some(Err(e))),
        }
    }
}

impl RangeSource for FeeRangeSource {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        let n = self.plaintext_len();
        Box::pin(async move { Ok(n) })
    }
    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move {
            let total = self.plaintext_len();
            if offset + len as u64 > total {
                return Err(FetchError::Http("out of bounds".into()));
            }
            if len == 0 {
                return Ok(Vec::new());
            }
            if !self.envelope.is_stream {
                let chunk = self.open_chunk(0).await?;
                return Ok(chunk[offset as usize..offset as usize + len].to_vec());
            }
            let size = self.envelope.chunk_size as u64;
            let mut out = vec![0u8; len];
            let mut written = 0usize;
            while written < len {
                let at = offset + written as u64;
                let chunk = self.open_chunk((at / size) as usize).await?;
                let skip = (at % size) as usize;
                if skip >= chunk.len() {
                    return Err(FetchError::Integrity("short chunk".into()));
                }
                let take = (len - written).min(chunk.len() - skip);
                out[written..written + take].copy_from_slice(&chunk[skip..skip + take]);
                written += take;
            }
            Ok(out)
        })
    }
}

// ---------------- Range parsing (port of MediaServer.parseRange) ----------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedRange {
    pub start: u64,
    pub end: u64, // exclusive
    pub is_partial: bool,
}

/// Bytes to send, or None when unsatisfiable (416). Unreadable headers are ignored (whole file).
pub fn parse_range(header: Option<&str>, length: u64) -> Option<ParsedRange> {
    let whole = ParsedRange {
        start: 0,
        end: length,
        is_partial: false,
    };
    let Some(h) = header else { return Some(whole) };
    let h = h.trim();
    let Some(rest) = h.strip_prefix("bytes=") else {
        return Some(whole);
    };
    let Some((a, b)) = rest.split_once('-') else {
        return Some(whole);
    };
    let first: Option<u64> = if a.is_empty() { None } else { a.parse().ok() };
    let last: Option<u64> = if b.is_empty() { None } else { b.parse().ok() };
    if a.is_empty() && b.is_empty() {
        return Some(whole);
    }
    if first.is_none() && !a.is_empty() {
        return Some(whole);
    }
    if last.is_none() && !b.is_empty() {
        return Some(whole);
    }
    match first {
        None => {
            let suffix = last.unwrap_or(0);
            if suffix == 0 || length == 0 {
                return None;
            }
            Some(ParsedRange {
                start: length.saturating_sub(suffix),
                end: length,
                is_partial: true,
            })
        }
        Some(f) => {
            if let Some(l) = last {
                if l < f {
                    return Some(whole);
                }
            }
            if f >= length {
                return None;
            }
            let end = match last {
                Some(l) => (l + 1).min(length),
                None => length,
            };
            Some(ParsedRange {
                start: f,
                end,
                is_partial: true,
            })
        }
    }
}

pub fn extension_for_mime(mime: &str) -> &'static str {
    match mime {
        "video/mp4" => "mp4",
        "video/webm" => "webm",
        "video/quicktime" => "mov",
        "video/x-matroska" => "mkv",
        "audio/mpeg" => "mp3",
        "audio/wav" => "wav",
        "audio/ogg" => "ogg",
        "audio/flac" => "flac",
        "audio/mp4" => "m4a",
        "audio/aac" => "aac",
        _ => "bin",
    }
}

const STEP: usize = 256 * 1024;
/// A player opens a new connection to seek; older abandoned ones are stopped immediately.
const MAX_STREAMS_PER_FILE: usize = 3;

struct ActiveConn {
    id: u64,
    cancelled: Arc<AtomicBool>,
}

struct Served {
    source: Arc<dyn RangeSource>,
    mime: String,
    trouble: Option<MediaTrouble>,
    conns: Vec<ActiveConn>,
}

pub struct MediaServer {
    port: u16,
    secret: String,
    files: Arc<Mutex<HashMap<i64, Served>>>,
    next_conn_id: AtomicU64,
    task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    shutdown: Arc<AtomicBool>,
}

fn random_secret() -> String {
    let mut bytes = [0u8; 16];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        use std::io::Read;
        let _ = f.read_exact(&mut bytes);
    } else {
        let t = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default();
        bytes[..8].copy_from_slice(&t.as_nanos().to_le_bytes()[..8]);
        bytes[8..].copy_from_slice(&std::process::id().to_le_bytes()[..4].repeat(2)[..8]);
    }
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

impl MediaServer {
    pub async fn start() -> Result<Arc<Self>, String> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let server = Arc::new(Self {
            port,
            secret: random_secret(),
            files: Arc::new(Mutex::new(HashMap::new())),
            next_conn_id: AtomicU64::new(1),
            task: Mutex::new(None),
            shutdown: Arc::new(AtomicBool::new(false)),
        });
        let srv = server.clone();
        let handle = tokio::spawn(async move {
            loop {
                if srv.shutdown.load(Ordering::SeqCst) {
                    break;
                }
                match listener.accept().await {
                    Ok((stream, _)) => {
                        let _ = stream.set_nodelay(true);
                        let s2 = srv.clone();
                        tokio::spawn(async move {
                            let _ = handle_conn(stream, s2).await;
                        });
                    }
                    Err(_) => break,
                }
            }
        });
        *server.task.lock().unwrap() = Some(handle);
        Ok(server)
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn publish(&self, file: i64, source: Arc<dyn RangeSource>, mime: &str) {
        let mut map = self.files.lock().unwrap();
        if let Some(prev) = map.remove(&file) {
            for c in prev.conns {
                c.cancelled.store(true, Ordering::SeqCst);
            }
        }
        map.insert(
            file,
            Served {
                source,
                mime: mime.to_string(),
                trouble: None,
                conns: Vec::new(),
            },
        );
    }

    pub fn withdraw(&self, file: i64) {
        if let Some(removed) = self.files.lock().unwrap().remove(&file) {
            for c in removed.conns {
                c.cancelled.store(true, Ordering::SeqCst);
            }
        }
    }

    pub fn trouble_with(&self, file: i64) -> Option<MediaTrouble> {
        self.files
            .lock()
            .unwrap()
            .get(&file)
            .and_then(|s| s.trouble.clone())
    }

    pub fn clear_trouble(&self, file: i64) {
        if let Some(s) = self.files.lock().unwrap().get_mut(&file) {
            s.trouble = None;
        }
    }

    fn record_trouble(&self, file: i64, err: &FetchError) {
        let code = MediaErrorCode::from_fetch_error(err);
        if code == MediaErrorCode::Cancelled {
            return;
        }
        if let Some(s) = self.files.lock().unwrap().get_mut(&file) {
            s.trouble = Some(MediaTrouble {
                code,
                detail: err.to_string(),
            });
        }
    }

    fn register_conn(&self, file: i64) -> Option<(u64, Arc<AtomicBool>)> {
        let mut map = self.files.lock().unwrap();
        let served = map.get_mut(&file)?;
        let id = self.next_conn_id.fetch_add(1, Ordering::SeqCst);
        let cancelled = Arc::new(AtomicBool::new(false));
        served.conns.push(ActiveConn {
            id,
            cancelled: cancelled.clone(),
        });
        while served.conns.len() > MAX_STREAMS_PER_FILE {
            let old = served.conns.remove(0);
            old.cancelled.store(true, Ordering::SeqCst);
        }
        Some((id, cancelled))
    }

    fn unregister_conn(&self, file: i64, conn_id: u64) {
        if let Some(served) = self.files.lock().unwrap().get_mut(&file) {
            served.conns.retain(|c| c.id != conn_id);
        }
    }

    pub fn url_of(&self, file: i64) -> String {
        let ext = self
            .files
            .lock()
            .unwrap()
            .get(&file)
            .map(|s| extension_for_mime(&s.mime))
            .unwrap_or("bin");
        format!("http://127.0.0.1:{}/{}/{}/media.{}", self.port, self.secret, file, ext)
    }

    pub fn close(&self) {
        self.shutdown.store(true, Ordering::SeqCst);
        if let Some(h) = self.task.lock().unwrap().take() {
            h.abort();
        }
        let mut map = self.files.lock().unwrap();
        for (_, served) in map.drain() {
            for c in served.conns {
                c.cancelled.store(true, Ordering::SeqCst);
            }
        }
    }
}

async fn handle_conn(mut stream: tokio::net::TcpStream, server: Arc<MediaServer>) -> Result<(), String> {
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let n = stream.read(&mut chunk).await.map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        if buf.windows(4).any(|w| w == b"\r\n\r\n") || buf.len() > 16 * 1024 {
            break;
        }
    }
    let head = String::from_utf8_lossy(&buf).to_string();
    let mut lines = head.lines();
    let request_line = lines.next().unwrap_or("").to_string();
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let path = parts.next().unwrap_or("").to_string();
    let mut range_header: Option<String> = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("range") {
                range_header = Some(v.trim().to_string());
            }
        }
    }

    let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let file_id: Option<i64> = if segs.len() == 3 && segs[0] == server.secret {
        segs[1].parse().ok()
    } else {
        None
    };
    let served = file_id.and_then(|id| {
        server
            .files
            .lock()
            .unwrap()
            .get(&id)
            .map(|s| (id, s.mime.clone(), s.source.clone()))
    });
    let Some((fid, mime, source)) = served else {
        let _ = stream
            .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await;
        return Ok(());
    };
    if method != "GET" && method != "HEAD" {
        let _ = stream
            .write_all(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await;
        return Ok(());
    }
    let length = match source.length().await {
        Ok(n) => n,
        Err(e) => {
            server.record_trouble(fid, &e);
            let _ = stream
                .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await;
            return Ok(());
        }
    };
    let Some(range) = parse_range(range_header.as_deref(), length) else {
        let resp = format!(
            "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{length}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        );
        let _ = stream.write_all(resp.as_bytes()).await;
        return Ok(());
    };
    let mut headers = format!(
        "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nContent-Type: {mime}\r\nContent-Length: {}\r\nConnection: close\r\n",
        range.end - range.start
    );
    let status = if range.is_partial {
        headers.push_str(&format!(
            "Content-Range: bytes {}-{}/{}\r\n",
            range.start,
            range.end - 1,
            length
        ));
        "206 Partial Content"
    } else {
        "200 OK"
    };
    let resp_head = format!("HTTP/1.1 {status}\r\n{headers}\r\n");
    if stream.write_all(resp_head.as_bytes()).await.is_err() {
        return Ok(());
    }
    if method == "HEAD" {
        return Ok(());
    }

    let Some((conn_id, cancelled)) = server.register_conn(fid) else {
        return Ok(());
    };
    let mut at = range.start;
    while at < range.end && !cancelled.load(Ordering::SeqCst) {
        let want = ((range.end - at) as usize).min(STEP);
        match source.read_at(at, want).await {
            Ok(bytes) => {
                if bytes.is_empty() || cancelled.load(Ordering::SeqCst) {
                    break;
                }
                server.clear_trouble(fid);
                if stream.write_all(&bytes).await.is_err() || stream.flush().await.is_err() {
                    // Client closed socket (normal on every player seek).
                    break;
                }
                at += bytes.len() as u64;
            }
            Err(e) => {
                if !cancelled.load(Ordering::SeqCst) {
                    server.record_trouble(fid, &e);
                }
                break;
            }
        }
    }
    server.unregister_conn(fid, conn_id);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn range_parsing() {
        assert_eq!(
            parse_range(None, 100),
            Some(ParsedRange { start: 0, end: 100, is_partial: false })
        );
        assert_eq!(
            parse_range(Some("bytes=0-"), 100),
            Some(ParsedRange { start: 0, end: 100, is_partial: true })
        );
        assert_eq!(
            parse_range(Some("bytes=10-19"), 100),
            Some(ParsedRange { start: 10, end: 20, is_partial: true })
        );
        assert_eq!(
            parse_range(Some("bytes=-25"), 100),
            Some(ParsedRange { start: 75, end: 100, is_partial: true })
        );
        assert_eq!(
            parse_range(Some("bytes=90-"), 100),
            Some(ParsedRange { start: 90, end: 100, is_partial: true })
        );
        assert_eq!(
            parse_range(Some("bytes=0-9999"), 100),
            Some(ParsedRange { start: 0, end: 100, is_partial: true })
        );
        assert_eq!(parse_range(Some("bytes=100-"), 100), None);
        assert_eq!(parse_range(Some("bytes=-0"), 100), None);
        assert_eq!(
            parse_range(Some("bytes=0-1,5-6"), 100),
            Some(ParsedRange { start: 0, end: 100, is_partial: false })
        );
        assert_eq!(
            parse_range(Some("garbage"), 100),
            Some(ParsedRange { start: 0, end: 100, is_partial: false })
        );
    }
}
