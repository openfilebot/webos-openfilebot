//! Loopback media data plane (webOS Mode B). Port of `media_server.dart`.
//!
//! `127.0.0.1:0` server with a random per-start secret path segment; published
//! `RangeSource`s (memory / SeekablePiece / FblSession / FEE-decrypted) are
//! served with HTTP Range support in 256 KiB steps. Decrypted bytes pass
//! through memory only, never disk.

use crate::fee::{aes256_gcm_open, chunk_nonce, FeeEnvelope, FeeError};
use crate::fbl_session::FblSession;
use crate::remote::FetchError;
use crate::seekable::SeekablePiece;
use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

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

/// FEE-decrypting source over another source: only touched chunks are fetched/opened.
pub struct FeeRangeSource {
    inner: Arc<dyn RangeSource>,
    envelope: FeeEnvelope,
    content_key: Vec<u8>,
    body_len: u64,
    chunks: usize,
    opened: Mutex<HashMap<usize, Vec<u8>>>,
}

impl FeeRangeSource {
    pub async fn open(inner: Arc<dyn RangeSource>, key: &[u8]) -> Result<Self, FeeError> {
        let envelope = envelope_of(inner.as_ref())
            .await
            .ok_or_else(|| FeeError::NotEnvelope("source is not FEE-encrypted".into()))??;
        let content_key = envelope.content_key(key)?;
        let total = inner.length().await.map_err(|e| FeeError::DecryptFailed(e.to_string()))?;
        let body_len = total.saturating_sub(envelope.length as u64);
        let chunks = compute_chunks(&envelope, body_len)?;
        Ok(Self { inner, envelope, content_key, body_len, chunks, opened: Mutex::new(HashMap::new()) })
    }

    pub fn envelope(&self) -> &FeeEnvelope {
        &self.envelope
    }

    async fn open_chunk(&self, index: usize) -> Result<Vec<u8>, FetchError> {
        if let Some(hit) = self.opened.lock().unwrap().get(&index).cloned() {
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
        let plain = aes256_gcm_open(&self.content_key, &nonce, &self.envelope.aad, &sealed)
            .map_err(|e| FetchError::Http(format!("Part {} failed its check: {e}", index + 1)))?;
        let mut cache = self.opened.lock().unwrap();
        while cache.len() >= 6 {
            if let Some(k) = cache.keys().next().copied() {
                cache.remove(&k);
            } else {
                break;
            }
        }
        cache.insert(index, plain.clone());
        Ok(plain)
    }
}

fn compute_chunks(envelope: &FeeEnvelope, body_len: u64) -> Result<usize, FeeError> {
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
    let chunks = ((body_len + stride - 1) / stride) as usize;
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
    let total = source.length().await.ok()?;
    let mut size: u64 = 4096;
    loop {
        let count = size.min(total).min(crate::fee::MAX_ENVELOPE_LEN as u64) as usize;
        let head = match source.read_at(0, count).await {
            Ok(h) => h,
            Err(_) => return None,
        };
        match FeeEnvelope::parse(&head) {
            Ok(env) => return Some(Ok(env)),
            Err(FeeError::NotEnvelope(msg)) => {
                let truncated = msg.contains("truncated");
                if truncated && (count as u64) < total && (count as u64) < crate::fee::MAX_ENVELOPE_LEN as u64 {
                    size *= 4;
                    continue;
                }
                return None;
            }
            Err(e) => return Some(Err(e)),
        }
    }
}

impl RangeSource for FeeRangeSource {
    fn length(&self) -> BoxFut<'_, Result<u64, FetchError>> {
        let n = self.body_len - self.chunks as u64 * 16;
        Box::pin(async move { Ok(n) })
    }
    fn read_at(&self, offset: u64, len: usize) -> BoxFut<'_, Result<Vec<u8>, FetchError>> {
        Box::pin(async move {
            let total = self.body_len - self.chunks as u64 * 16;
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
                    return Err(FetchError::Http("short chunk".into()));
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
    let whole = ParsedRange { start: 0, end: length, is_partial: false };
    let Some(h) = header else { return Some(whole) };
    let h = h.trim();
    let Some(rest) = h.strip_prefix("bytes=") else { return Some(whole) };
    let Some((a, b)) = rest.split_once('-') else { return Some(whole) };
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
            Some(ParsedRange { start: length.saturating_sub(suffix), end: length, is_partial: true })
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
            Some(ParsedRange { start: f, end, is_partial: true })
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

struct Served {
    source: Arc<dyn RangeSource>,
    mime: String,
}

pub struct MediaServer {
    port: u16,
    secret: String,
    files: Arc<Mutex<HashMap<i64, Served>>>,
    task: Mutex<Option<tokio::task::JoinHandle<()>>>,
    shutdown: Arc<AtomicBool>,
}

const STEP: usize = 256 * 1024;

fn random_secret() -> String {
    let mut bytes = [0u8; 16];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        use std::io::Read;
        let _ = f.read_exact(&mut bytes);
    } else {
        let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
        bytes[..8].copy_from_slice(&t.as_nanos().to_le_bytes()[..8]);
        bytes[8..].copy_from_slice(&std::process::id().to_le_bytes()[..4].repeat(2)[..8]);
    }
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

impl MediaServer {
    pub async fn start() -> Result<Arc<Self>, String> {
        let listener = TcpListener::bind("127.0.0.1:0").await.map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let server = Arc::new(Self {
            port,
            secret: random_secret(),
            files: Arc::new(Mutex::new(HashMap::new())),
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
        self.files.lock().unwrap().insert(file, Served { source, mime: mime.to_string() });
    }

    pub fn withdraw(&self, file: i64) {
        self.files.lock().unwrap().remove(&file);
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
        self.files.lock().unwrap().clear();
    }
}

async fn handle_conn(mut stream: tokio::net::TcpStream, server: Arc<MediaServer>) -> Result<(), String> {
    // Read request head (cap 16 KiB).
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

    // Path: /{secret}/{file}/media.{ext}
    let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let file_id: Option<i64> = if segs.len() == 3 && segs[0] == server.secret {
        segs[1].parse().ok()
    } else {
        None
    };
    let served = file_id.and_then(|id| {
        server.files.lock().unwrap().get(&id).map(|s| (s.mime.clone(), s.source.clone()))
    });
    let Some((mime, source)) = served else {
        let _ = stream.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
        return Ok(());
    };
    if method != "GET" && method != "HEAD" {
        let _ = stream.write_all(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
        return Ok(());
    }
    let length = match source.length().await {
        Ok(n) => n,
        Err(_) => {
            let _ = stream.write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await;
            return Ok(());
        }
    };
    let Some(range) = parse_range(range_header.as_deref(), length) else {
        let resp = format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{length}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        let _ = stream.write_all(resp.as_bytes()).await;
        return Ok(());
    };
    let mut headers = format!(
        "Accept-Ranges: bytes\r\nCache-Control: no-store\r\nContent-Type: {mime}\r\nContent-Length: {}\r\nConnection: close\r\n",
        range.end - range.start
    );
    let status = if range.is_partial {
        headers.push_str(&format!("Content-Range: bytes {}-{}/{}\r\n", range.start, range.end - 1, length));
        "206 Partial Content"
    } else {
        "200 OK"
    };
    let resp_head = format!("HTTP/1.1 {status}\r\n{headers}\r\n");
    stream.write_all(resp_head.as_bytes()).await.map_err(|e| e.to_string())?;
    if method == "HEAD" {
        return Ok(());
    }
    let mut at = range.start;
    while at < range.end {
        let want = ((range.end - at) as usize).min(STEP);
        match source.read_at(at, want).await {
            Ok(bytes) => {
                if bytes.is_empty() {
                    break;
                }
                stream.write_all(&bytes).await.map_err(|e| e.to_string())?;
                at += bytes.len() as u64;
            }
            Err(_) => break,
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn range_parsing() {
        assert_eq!(parse_range(None, 100), Some(ParsedRange { start: 0, end: 100, is_partial: false }));
        assert_eq!(parse_range(Some("bytes=10-19"), 100), Some(ParsedRange { start: 10, end: 20, is_partial: true }));
        assert_eq!(parse_range(Some("bytes=-25"), 100), Some(ParsedRange { start: 75, end: 100, is_partial: true }));
        assert_eq!(parse_range(Some("bytes=90-"), 100), Some(ParsedRange { start: 90, end: 100, is_partial: true }));
        assert_eq!(parse_range(Some("bytes=0-9999"), 100), Some(ParsedRange { start: 0, end: 100, is_partial: true }));
        assert_eq!(parse_range(Some("bytes=100-"), 100), None);
        assert_eq!(parse_range(Some("bytes=-0"), 100), None);
        assert_eq!(parse_range(Some("garbage"), 100), Some(ParsedRange { start: 0, end: 100, is_partial: false }));
    }
}
