//! Panic-safe C ABI for Dart/Flutter (`dart:ffi`), Swift/iOS and other hosts.
//! Mirrors docs/04: opaque `u64` handles, caller-allocated buffers where possible,
//! `catch_unwind` guards, thread-local `foc_last_error`. Links into `haven_native`
//! (`panic = "unwind"` required, see workspace Cargo.toml).

use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

struct CacheHandle {
    cache: std::sync::Arc<foc_cache::FocCache>,
    runtime: tokio::runtime::Runtime,
}

struct ServerHandle {
    server: std::sync::Arc<foc_cache::media::MediaServer>,
    cache: std::sync::Arc<foc_cache::FocCache>,
    runtime: std::sync::Arc<tokio::runtime::Runtime>,
}

struct StreamHandle {
    stream: std::sync::Arc<foc_cache::stream::StreamingPiece>,
    runtime: tokio::runtime::Runtime,
}

static HANDLES: Mutex<Option<HashMap<u64, CacheHandle>>> = Mutex::new(None);
static SERVERS: Mutex<Option<HashMap<u64, ServerHandle>>> = Mutex::new(None);
static STREAMS: Mutex<Option<HashMap<u64, StreamHandle>>> = Mutex::new(None);

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::new("").unwrap());
}

fn set_error(msg: &str) {
    LAST_ERROR.with(|e| {
        *e.borrow_mut() = CString::new(msg).unwrap_or_else(|_| CString::new("error").unwrap());
    });
}

fn guard<T, F: FnOnce() -> Result<T, String>>(f: F) -> Result<T, String> {
    match std::panic::catch_unwind(AssertUnwindSafe(f)) {
        Ok(r) => r,
        Err(_) => Err("panic caught at FFI boundary".to_string()),
    }
}

fn build_piece_ref(cid: &str, size: u64, chain: u32, urls_csv: Option<&str>) -> foc_cache::config::PieceRef {
    let urls: Vec<String> = urls_csv
        .map(|s| s.split(',').map(|u| u.trim().to_string()).filter(|u| !u.is_empty()).collect())
        .unwrap_or_default();
    let mut pref = foc_cache::config::PieceRef::new(cid.to_string(), size, urls);
    if chain == 1 {
        pref.chain = foc_cache::config::FocChain::Calibration;
    }
    pref
}

fn opt_cstr(ptr: *const c_char) -> Result<Option<String>, String> {
    if ptr.is_null() {
        return Ok(None);
    }
    Ok(Some(unsafe { CStr::from_ptr(ptr) }.to_str().map_err(|e| e.to_string())?.to_string()))
}

fn with_cache<R, F: FnOnce(&mut CacheHandle) -> Result<R, String>>(handle: u64, f: F) -> Result<R, String> {
    let mut g = HANDLES.lock().map_err(|_| "handle registry poisoned".to_string())?;
    let map = g.as_mut().ok_or("no caches created")?;
    let h = map.get_mut(&handle).ok_or(format!("unknown handle {handle}"))?;
    f(h)
}

/// Create a cache. `cache_dir_utf8` may be NULL for RAM-only mode.
/// Returns handle (>0) or 0 on error (see `foc_last_error`).
#[no_mangle]
pub extern "C" fn foc_cache_new(cache_dir_utf8: *const c_char, smart_tv: c_int) -> u64 {
    match guard(|| {
        let dir: Option<std::path::PathBuf> = if cache_dir_utf8.is_null() {
            None
        } else {
            let s = unsafe { CStr::from_ptr(cache_dir_utf8) }.to_str().map_err(|e| e.to_string())?;
            Some(std::path::PathBuf::from(s))
        };
        let cfg = match (dir.clone(), smart_tv != 0) {
            (Some(d), true) => foc_cache::config::Config::smart_tv(d),
            (Some(d), false) => foc_cache::config::Config::desktop_or_mobile(d),
            (None, _) => foc_cache::config::Config::default(),
        };
        let cache = foc_cache::FocCache::new(cfg).map_err(|e| e.to_string().clone())?;
        let runtime = tokio::runtime::Runtime::new().map_err(|e| e.to_string())?;
        let id = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
        let mut g = HANDLES.lock().map_err(|_| "poisoned".to_string())?;
        g.get_or_insert_with(HashMap::new).insert(id, CacheHandle { cache: std::sync::Arc::new(cache), runtime });
        Ok(id)
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

/// Fetch a piece into a newly allocated buffer.
/// On success returns byte length (>=0) and sets `*out_ptr`; caller frees with `foc_free_bytes`.
/// On error returns -1 and sets thread-local error.
#[no_mangle]
pub extern "C" fn foc_cache_get(
    handle: u64,
    piece_cid_utf8: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| {
        if piece_cid_utf8.is_null() || out_ptr.is_null() || out_len.is_null() {
            return Err("null argument".to_string());
        }
        let cid = unsafe { CStr::from_ptr(piece_cid_utf8) }.to_str().map_err(|e| e.to_string())?.to_string();
        let bytes = with_cache(handle, |h| {
            let pref = foc_cache::config::PieceRef::new(cid.clone(), 0, vec![]);
            h.runtime.block_on(h.cache.get(&pref)).map_err(|e| e.to_string())
        })?;
        let mut boxed = bytes.into_boxed_slice();
        let ptr = boxed.as_mut_ptr();
        let len = boxed.len();
        std::mem::forget(boxed);
        unsafe {
            *out_ptr = ptr;
            *out_len = len;
        }
        Ok(len as c_int)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Extended fetch: explicit size, chain (0 mainnet / 1 calibration) and
/// comma-separated provider service URLs (NULL = on-chain discovery).
#[no_mangle]
pub extern "C" fn foc_cache_get_ex(
    handle: u64,
    piece_cid_utf8: *const c_char,
    size: u64,
    chain: u32,
    urls_csv_utf8: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| {
        if piece_cid_utf8.is_null() || out_ptr.is_null() || out_len.is_null() {
            return Err("null argument".to_string());
        }
        let cid = unsafe { CStr::from_ptr(piece_cid_utf8) }.to_str().map_err(|e| e.to_string())?.to_string();
        let urls = opt_cstr(urls_csv_utf8)?;
        let bytes = with_cache(handle, |h| {
            let pref = build_piece_ref(&cid, size, chain, urls.as_deref());
            h.runtime.block_on(h.cache.get(&pref)).map_err(|e| e.to_string())
        })?;
        set_out_bytes(bytes, out_ptr, out_len)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Free a buffer returned by `foc_cache_get`.
#[no_mangle]
pub extern "C" fn foc_free_bytes(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    let _ = guard(|| unsafe {
        let _ = Box::from_raw(std::slice::from_raw_parts_mut(ptr, len));
        Ok::<(), String>(())
    });
}

/// Thread-local last error message (NUL-terminated, valid until next FFI call on this thread).
#[no_mangle]
pub extern "C" fn foc_last_error() -> *const c_char {
    LAST_ERROR.with(|e| e.borrow().as_ptr())
}

/// Destroy a cache handle.
#[no_mangle]
pub extern "C" fn foc_cache_free(handle: u64) -> c_int {
    match guard(|| {
        let mut g = HANDLES.lock().map_err(|_| "poisoned".to_string())?;
        if let Some(map) = g.as_mut() {
            map.remove(&handle);
        }
        Ok(0)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// The cache's sealed stream-spill budget in bytes (0 for an unknown
/// handle). Hosts size their read-ahead horizon against this, so pages
/// fetched past the RAM window land in a spill that can actually hold
/// them instead of being evicted before the playhead arrives.
#[no_mangle]
pub extern "C" fn foc_cache_stream_spill_bytes(handle: u64) -> u64 {
    match guard(|| with_cache(handle, |h| Ok(h.cache.config().stream_disk_cache_bytes))) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

/// FFI ABI version.
#[no_mangle]
pub extern "C" fn foc_abi_version() -> c_int {
    1
}

// ---------------- Mode B: loopback media server ----------------

fn set_out_bytes(bytes: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) -> Result<c_int, String> {
    if out_ptr.is_null() || out_len.is_null() {
        return Err("null out argument".into());
    }
    let mut boxed = bytes.into_boxed_slice();
    let ptr = boxed.as_mut_ptr();
    let len = boxed.len();
    std::mem::forget(boxed);
    unsafe {
        *out_ptr = ptr;
        *out_len = len;
    }
    Ok(len as c_int)
}

fn cstr(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null argument".into());
    }
    Ok(unsafe { CStr::from_ptr(ptr) }.to_str().map_err(|e| e.to_string())?.to_string())
}

/// Start a loopback media server bound to a cache handle. Returns server handle or 0.
#[no_mangle]
pub extern "C" fn foc_media_server_new(cache_handle: u64) -> u64 {
    match guard(|| {
        let (cache, runtime) = {
            let mut g = HANDLES.lock().map_err(|_| "poisoned".to_string())?;
            let map = g.as_mut().ok_or("no caches created")?;
            let h = map.get_mut(&cache_handle).ok_or(format!("unknown handle {cache_handle}"))?;
            // Share the cache Arc; server tasks run on a dedicated runtime so the
            // cache handle's runtime stays free for foc_cache_get calls.
            (h.cache.clone(), std::sync::Arc::new(tokio::runtime::Runtime::new().map_err(|e| e.to_string())?))
        };
        let server = runtime
            .block_on(foc_cache::media::MediaServer::start())
            .map_err(|e| e.to_string())?;
        let id = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
        let mut g = SERVERS.lock().map_err(|_| "poisoned".to_string())?;
        g.get_or_insert_with(HashMap::new)
            .insert(id, ServerHandle { server, cache, runtime });
        Ok(id)
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

fn with_server<R, F: FnOnce(&mut ServerHandle) -> Result<R, String>>(handle: u64, f: F) -> Result<R, String> {
    let mut g = SERVERS.lock().map_err(|_| "server registry poisoned".to_string())?;
    let map = g.as_mut().ok_or("no servers created")?;
    let h = map.get_mut(&handle).ok_or(format!("unknown server handle {handle}"))?;
    f(h)
}

fn publish_url(
    server_handle: u64,
    file: i64,
    piece_cid: &str,
    mime: &str,
    fee_key: Option<Vec<u8>>,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> Result<c_int, String> {
    publish_url_ex(server_handle, file, piece_cid, 0, 0, None, mime, fee_key, out_ptr, out_len)
}

#[allow(clippy::too_many_arguments)]
fn publish_url_ex(
    server_handle: u64,
    file: i64,
    piece_cid: &str,
    size: u64,
    chain: u32,
    urls_csv: Option<&str>,
    mime: &str,
    fee_key: Option<Vec<u8>>,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> Result<c_int, String> {
    let url = with_server(server_handle, |h| {
        let pref = build_piece_ref(piece_cid, size, chain, urls_csv);
        // Streaming source: multi-SP Range reads in a bounded RAM window
        // (plus small disk spill); the whole piece is never materialised.
        let seekable: std::sync::Arc<foc_cache::stream::StreamingPiece> =
            std::sync::Arc::new(foc_cache::stream::StreamingPiece::new(h.cache.clone(), pref));
        let source: std::sync::Arc<dyn foc_cache::media::RangeSource> = match fee_key {
            None => seekable,
            Some(key) => {
                let fee = h
                    .runtime
                    .block_on(foc_cache::media::FeeRangeSource::open(seekable, &key))
                    .map_err(|e| e.to_string())?;
                std::sync::Arc::new(fee)
            }
        };
        h.server.publish(file, source, mime);
        Ok(h.server.url_of(file))
    })?;
    set_out_bytes(url.into_bytes(), out_ptr, out_len)
}

/// Publish a cached/fetchable piece; returns the loopback URL via out params
/// (free with `foc_free_bytes`). 0 on success... returns byte length, -1 on error.
#[no_mangle]
pub extern "C" fn foc_media_publish_piece(
    server: u64,
    file: i64,
    piece_cid_utf8: *const c_char,
    mime_utf8: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| publish_url(server, file, &cstr(piece_cid_utf8)?, &cstr(mime_utf8)?, None, out_ptr, out_len)) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Extended publish: explicit size, chain (0 mainnet / 1 calibration) and
/// comma-separated provider service URLs (NULL = on-chain discovery).
#[no_mangle]
pub extern "C" fn foc_media_publish_piece_ex(
    server: u64,
    file: i64,
    piece_cid_utf8: *const c_char,
    size: u64,
    chain: u32,
    urls_csv_utf8: *const c_char,
    mime_utf8: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| {
        let urls = opt_cstr(urls_csv_utf8)?;
        publish_url_ex(
            server,
            file,
            &cstr(piece_cid_utf8)?,
            size,
            chain,
            urls.as_deref(),
            &cstr(mime_utf8)?,
            None,
            out_ptr,
            out_len,
        )
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Publish an FEE-encrypted piece; `key32` points to 32 bytes (CEK, or KEK for tag-96).
#[no_mangle]
pub extern "C" fn foc_media_publish_fee_piece(
    server: u64,
    file: i64,
    piece_cid_utf8: *const c_char,
    mime_utf8: *const c_char,
    key32: *const u8,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| {
        if key32.is_null() {
            return Err("null key".to_string());
        }
        let key = unsafe { std::slice::from_raw_parts(key32, 32) }.to_vec();
        publish_url(server, file, &cstr(piece_cid_utf8)?, &cstr(mime_utf8)?, Some(key), out_ptr, out_len)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Withdraw a published file.
#[no_mangle]
pub extern "C" fn foc_media_withdraw(server: u64, file: i64) -> c_int {
    match guard(|| with_server(server, |h| {
        h.server.withdraw(file);
        Ok(0)
    })) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

// ---------------- Streaming random access (TV data path) ----------------
//
// A stream is a bounded-window, multi-SP `Range` reader: `foc_stream_read`
// fetches only the blocks covering the requested slice (concurrently, from
// different SPs), holds them in a small RAM window with a bounded sealed-
// block disk spill, and never downloads the whole piece or writes large
// content to flash. No FilBeam/CDN URL is ever built on this path
// (`build_piece_ref` leaves `cdn_enabled` false, and `smart_tv` caches set
// `CdnPolicy::Disabled`).

fn with_stream<R, F: FnOnce(&mut StreamHandle) -> Result<R, String>>(handle: u64, f: F) -> Result<R, String> {
    let mut g = STREAMS.lock().map_err(|_| "stream registry poisoned".to_string())?;
    let map = g.as_mut().ok_or("no streams created")?;
    let h = map.get_mut(&handle).ok_or(format!("unknown stream handle {handle}"))?;
    f(h)
}

fn open_stream(stream: foc_cache::stream::StreamingPiece) -> Result<u64, String> {
    let runtime = tokio::runtime::Runtime::new().map_err(|e| e.to_string())?;
    let id = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
    let mut g = STREAMS.lock().map_err(|_| "poisoned".to_string())?;
    g.get_or_insert_with(HashMap::new)
        .insert(id, StreamHandle { stream: std::sync::Arc::new(stream), runtime });
    Ok(id)
}

/// Open a streaming reader for a piece. Provider URLs are comma-separated
/// SP bases (NULL/empty = on-chain discovery + HEAD probing inside Rust).
/// Returns stream handle (>0) or 0 on error.
#[no_mangle]
pub extern "C" fn foc_stream_open_piece(
    cache_handle: u64,
    piece_cid_utf8: *const c_char,
    size: u64,
    chain: u32,
    urls_csv_utf8: *const c_char,
) -> u64 {
    match guard(|| {
        let cid = cstr(piece_cid_utf8)?;
        let urls = opt_cstr(urls_csv_utf8)?;
        with_cache(cache_handle, |h| {
            let pref = build_piece_ref(&cid, size, chain, urls.as_deref());
            open_stream(foc_cache::stream::StreamingPiece::new(h.cache.clone(), pref))
        })
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

/// Open a streaming reader for a clear `/ipfs/{rootCid}` object on the SPs.
/// `raw` != 0 requests `?format=raw`. Provider URLs as in `foc_stream_open_piece`.
#[no_mangle]
pub extern "C" fn foc_stream_open_ipfs(
    cache_handle: u64,
    root_cid_utf8: *const c_char,
    raw: c_int,
    chain: u32,
    urls_csv_utf8: *const c_char,
) -> u64 {
    match guard(|| {
        let root = cstr(root_cid_utf8)?;
        let urls = opt_cstr(urls_csv_utf8)?;
        with_cache(cache_handle, |h| {
            let urls: Vec<String> = urls
                .map(|s| s.split(',').map(|u| u.trim().to_string()).filter(|u| !u.is_empty()).collect())
                .unwrap_or_default();
            let foc_chain = if chain == 1 {
                foc_cache::config::FocChain::Calibration
            } else {
                foc_cache::config::FocChain::Mainnet
            };
            open_stream(foc_cache::stream::StreamingPiece::ipfs(h.cache.clone(), root, raw != 0, urls, foc_chain))
        })
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

/// Total stream length in bytes via `*out_len`. 0 ok, -1 error.
#[no_mangle]
pub extern "C" fn foc_stream_length(handle: u64, out_len: *mut u64) -> c_int {
    match guard(|| {
        if out_len.is_null() {
            return Err("null argument".to_string());
        }
        let len = with_stream(handle, |h| {
            let stream = h.stream.clone();
            h.runtime.block_on(stream.total_bytes()).map_err(|e| e.to_string())
        })?;
        unsafe {
            *out_len = len;
        }
        Ok(0)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Read exactly `len` bytes at `offset` into a heap buffer (free with
/// `foc_free_bytes`). Returns byte count, or -1 on error.
#[no_mangle]
pub extern "C" fn foc_stream_read(
    handle: u64,
    offset: u64,
    len: u64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| {
        if out_ptr.is_null() || out_len.is_null() {
            return Err("null argument".to_string());
        }
        let bytes = with_stream(handle, |h| {
            let stream = h.stream.clone();
            h.runtime
                .block_on(stream.read_stream(offset, len as usize))
                .map_err(|e| e.to_string())
        })?;
        set_out_bytes(bytes, out_ptr, out_len)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Close a stream and release its window/spill handles.
#[no_mangle]
pub extern "C" fn foc_stream_close(handle: u64) -> c_int {
    match guard(|| {
        let mut g = STREAMS.lock().map_err(|_| "poisoned".to_string())?;
        if let Some(map) = g.as_mut() {
            map.remove(&handle);
        }
        Ok(0)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Stop a media server and release its published sources.
#[no_mangle]
pub extern "C" fn foc_media_server_free(server: u64) -> c_int {
    match guard(|| {
        let mut g = SERVERS.lock().map_err(|_| "poisoned".to_string())?;
        if let Some(map) = g.as_mut() {
            if let Some(h) = map.remove(&server) {
                h.server.close();
            }
        }
        Ok(0)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn cache_lifecycle() {
        let dir = std::env::temp_dir().join(format!("foc-ffi-test-{}", std::process::id()));
        let cdir = CString::new(dir.to_str().unwrap()).unwrap();
        let h = foc_cache_new(cdir.as_ptr(), 0);
        assert!(h > 0);
        assert_eq!(foc_cache_free(h), 0);
        // unknown handle errors cleanly
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let cid = CString::new("bafkzcibtest").unwrap();
        let rc = foc_cache_get(99999, cid.as_ptr(), &mut ptr, &mut len);
        assert_eq!(rc, -1);
        assert!(!foc_last_error().is_null());
    }

    #[test]
    fn cache_reports_its_spill_budget() {
        let dir = std::env::temp_dir().join(format!("foc-ffi-spill-{}", std::process::id()));
        let cdir = CString::new(dir.to_str().unwrap()).unwrap();
        let h = foc_cache_new(cdir.as_ptr(), 1);
        assert!(h > 0);
        // The desktop default is 32 MiB; a smart-TV cache reports whatever
        // its free-space sizing chose, but never above the 4 GiB cap.
        let spill = foc_cache_stream_spill_bytes(h);
        assert!(spill <= 4 * 1024 * 1024 * 1024, "spill={spill}");
        assert_eq!(foc_cache_free(h), 0);
        assert_eq!(foc_cache_stream_spill_bytes(99999), 0);
    }

    #[test]
    fn stream_lifecycle_errors_cleanly() {
        let mut len: u64 = 0;
        assert_eq!(foc_stream_length(99999, &mut len), -1);
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut out_len: usize = 0;
        assert_eq!(foc_stream_read(99999, 0, 10, &mut ptr, &mut out_len), -1);
        assert_eq!(foc_stream_close(99999), 0); // closing unknown stream is a no-op
    }

    #[test]
    fn media_server_lifecycle() {
        let dir = std::env::temp_dir().join(format!("foc-ffi-media-{}", std::process::id()));
        let cdir = CString::new(dir.to_str().unwrap()).unwrap();
        let h = foc_cache_new(cdir.as_ptr(), 0);
        assert!(h > 0);
        let srv = foc_media_server_new(h);
        assert!(srv > 0, "server must start");
        // Publishing an unknown piece still yields a URL (fetch happens per-request).
        let cid = CString::new("bafkzcibcoybiok2fcxvqmnlpb6v3fzwynlr2dujxxauxcn4herw5vyquu3dtaci").unwrap();
        let mime = CString::new("video/mp4").unwrap();
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let n = foc_media_publish_piece(srv, 1, cid.as_ptr(), mime.as_ptr(), &mut ptr, &mut len);
        assert!(n > 0 && len > 0 && !ptr.is_null());
        let url = unsafe { std::str::from_utf8(std::slice::from_raw_parts(ptr, len)).unwrap().to_string() };
        assert!(url.starts_with("http://127.0.0.1:"), "url={url}");
        assert!(url.ends_with("/media.mp4"), "url={url}");
        foc_free_bytes(ptr, len);
        assert_eq!(foc_media_withdraw(srv, 1), 0);
        assert_eq!(foc_media_server_free(srv), 0);
        assert_eq!(foc_cache_free(h), 0);
    }
}
