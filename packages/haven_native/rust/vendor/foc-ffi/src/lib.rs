//! Panic-safe C ABI for Dart/Flutter (`dart:ffi`), Swift/iOS and other hosts.
//! Mirrors docs/04: opaque `u64` handles, `catch_unwind` guards, thread-local
//! `foc_last_error` + structured `foc_last_error_code`. Links into `haven_native`
//! (`panic = "unwind"` required, see workspace Cargo.toml).
//!
//! Concurrency & Memory Rules:
//! - **One shared Tokio runtime** per `FocCache` (`2` worker threads on `smart_tv`
//!   to bound thread stacks and glibc per-thread malloc arenas). Every stream,
//!   media server, and file session shares that `Arc<Runtime>`.
//! - **Never hold registry mutexes across `runtime.block_on(...)`**: handle maps
//!   are locked only for nanosecond `Arc` clones/removals so `foc_file_close`,
//!   `foc_file_buffer_status`, `foc_file_trouble`, and concurrent isolate calls
//!   never contend with in-flight network I/O.

use foc_cache::content::{ContentError, ContentSession};
use foc_cache::media::{MediaErrorCode, MediaServer};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use zeroize::Zeroize;

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

struct CacheHandle {
    cache: Arc<foc_cache::FocCache>,
    runtime: Arc<tokio::runtime::Runtime>,
    media_server: Option<Arc<MediaServer>>,
}

struct ServerHandle {
    server: Arc<MediaServer>,
    cache: Arc<foc_cache::FocCache>,
    runtime: Arc<tokio::runtime::Runtime>,
}

struct StreamHandle {
    stream: Arc<foc_cache::stream::StreamingPiece>,
    runtime: Arc<tokio::runtime::Runtime>,
}

struct FileHandle {
    cache_handle: u64,
    cache: Arc<foc_cache::FocCache>,
    runtime: Arc<tokio::runtime::Runtime>,
    cancel_token: Arc<AtomicBool>,
    session: Option<Arc<ContentSession>>,
    server: Option<Arc<MediaServer>>,
}

static HANDLES: Mutex<Option<HashMap<u64, CacheHandle>>> = Mutex::new(None);
static SERVERS: Mutex<Option<HashMap<u64, ServerHandle>>> = Mutex::new(None);
static STREAMS: Mutex<Option<HashMap<u64, StreamHandle>>> = Mutex::new(None);
static FILES: Mutex<Option<HashMap<u64, FileHandle>>> = Mutex::new(None);

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::new("").unwrap());
    static LAST_ERROR_CODE: Cell<c_int> = const { Cell::new(0) };
}

fn set_error_with_code(code: MediaErrorCode, msg: &str) {
    LAST_ERROR_CODE.with(|c| c.set(code as c_int));
    LAST_ERROR.with(|e| {
        *e.borrow_mut() = CString::new(msg).unwrap_or_else(|_| CString::new("error").unwrap());
    });
}

fn set_error(msg: &str) {
    set_error_with_code(MediaErrorCode::BadResponse, msg);
}

struct FfiError {
    code: MediaErrorCode,
    msg: String,
}

impl From<String> for FfiError {
    fn from(msg: String) -> Self {
        Self {
            code: MediaErrorCode::BadResponse,
            msg,
        }
    }
}

impl From<&str> for FfiError {
    fn from(msg: &str) -> Self {
        Self {
            code: MediaErrorCode::BadResponse,
            msg: msg.to_string(),
        }
    }
}

impl From<ContentError> for FfiError {
    fn from(err: ContentError) -> Self {
        Self {
            code: err.code,
            msg: err.detail,
        }
    }
}

fn guard_coded<T, F: FnOnce() -> Result<T, FfiError>>(f: F) -> Result<T, FfiError> {
    match std::panic::catch_unwind(AssertUnwindSafe(f)) {
        Ok(r) => r,
        Err(_) => Err(FfiError {
            code: MediaErrorCode::BadResponse,
            msg: "panic caught at FFI boundary".to_string(),
        }),
    }
}

fn guard<T, F: FnOnce() -> Result<T, String>>(f: F) -> Result<T, String> {
    match std::panic::catch_unwind(AssertUnwindSafe(f)) {
        Ok(r) => r,
        Err(_) => Err("panic caught at FFI boundary".to_string()),
    }
}

fn build_piece_ref(cid: &str, size: u64, chain: u32, urls_csv: Option<&str>) -> foc_cache::config::PieceRef {
    let urls: Vec<String> = urls_csv
        .map(|s| {
            s.split(',')
                .map(|u| u.trim().to_string())
                .filter(|u| !u.is_empty())
                .collect()
        })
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
    Ok(Some(
        unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .map_err(|e| e.to_string())?
            .to_string(),
    ))
}

fn clone_cache_and_runtime(
    handle: u64,
) -> Result<(Arc<foc_cache::FocCache>, Arc<tokio::runtime::Runtime>), String> {
    let g = HANDLES.lock().map_err(|_| "handle registry poisoned".to_string())?;
    let map = g.as_ref().ok_or("no caches created")?;
    let h = map.get(&handle).ok_or_else(|| format!("unknown handle {handle}"))?;
    Ok((h.cache.clone(), h.runtime.clone()))
}

fn ensure_cache_media_server(handle: u64) -> Result<Arc<MediaServer>, String> {
    {
        let g = HANDLES.lock().map_err(|_| "handle registry poisoned".to_string())?;
        let map = g.as_ref().ok_or("no caches created")?;
        let h = map.get(&handle).ok_or_else(|| format!("unknown handle {handle}"))?;
        if let Some(srv) = &h.media_server {
            return Ok(srv.clone());
        }
    }
    let (_, runtime) = clone_cache_and_runtime(handle)?;
    let started = runtime.block_on(MediaServer::start())?;
    let mut g = HANDLES.lock().map_err(|_| "handle registry poisoned".to_string())?;
    let map = g.as_mut().ok_or("no caches created")?;
    let h = map.get_mut(&handle).ok_or_else(|| format!("unknown handle {handle}"))?;
    if let Some(existing) = &h.media_server {
        started.close();
        return Ok(existing.clone());
    }
    h.media_server = Some(started.clone());
    Ok(started)
}

/// Create a cache. `cache_dir_utf8` may be NULL for RAM-only mode.
/// Returns handle (>0) or 0 on error (see `foc_last_error`).
#[no_mangle]
pub extern "C" fn foc_cache_new(cache_dir_utf8: *const c_char, smart_tv: c_int) -> u64 {
    match guard(|| {
        let dir: Option<std::path::PathBuf> = if cache_dir_utf8.is_null() {
            None
        } else {
            let s = unsafe { CStr::from_ptr(cache_dir_utf8) }
                .to_str()
                .map_err(|e| e.to_string())?;
            Some(std::path::PathBuf::from(s))
        };
        let is_tv = smart_tv != 0;
        let cfg = match (dir, is_tv) {
            (Some(d), true) => foc_cache::config::Config::smart_tv(d),
            (Some(d), false) => foc_cache::config::Config::desktop_or_mobile(d),
            (None, _) => foc_cache::config::Config::default(),
        };
        let cache = foc_cache::FocCache::new(cfg)?;
        let runtime = if is_tv {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .max_blocking_threads(4)
                .enable_all()
                .build()
                .map_err(|e| e.to_string())?
        } else {
            tokio::runtime::Runtime::new().map_err(|e| e.to_string())?
        };
        let id = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
        let mut g = HANDLES.lock().map_err(|_| "poisoned".to_string())?;
        g.get_or_insert_with(HashMap::new).insert(
            id,
            CacheHandle {
                cache: Arc::new(cache),
                runtime: Arc::new(runtime),
                media_server: None,
            },
        );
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
        let cid = unsafe { CStr::from_ptr(piece_cid_utf8) }
            .to_str()
            .map_err(|e| e.to_string())?
            .to_string();
        let (cache, runtime) = clone_cache_and_runtime(handle)?;
        let pref = foc_cache::config::PieceRef::new(cid, 0, vec![]);
        let bytes = runtime.block_on(cache.get(&pref)).map_err(|e| e.to_string())?;
        set_out_bytes(bytes, out_ptr, out_len)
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
        let cid = unsafe { CStr::from_ptr(piece_cid_utf8) }
            .to_str()
            .map_err(|e| e.to_string())?
            .to_string();
        let urls = opt_cstr(urls_csv_utf8)?;
        let (cache, runtime) = clone_cache_and_runtime(handle)?;
        let pref = build_piece_ref(&cid, size, chain, urls.as_deref());
        let bytes = runtime.block_on(cache.get(&pref)).map_err(|e| e.to_string())?;
        set_out_bytes(bytes, out_ptr, out_len)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

/// Free a buffer returned by `foc_*`.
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

/// Thread-local structured error code (`MediaErrorCode`, valid until next FFI call on this thread).
#[no_mangle]
pub extern "C" fn foc_last_error_code() -> c_int {
    LAST_ERROR_CODE.with(|c| c.get())
}

/// Destroy a cache handle and any open file sessions / built-in media server bound to it.
#[no_mangle]
pub extern "C" fn foc_cache_free(handle: u64) -> c_int {
    match guard(|| {
        let file_entries: Vec<FileHandle> = {
            let mut fg = FILES.lock().map_err(|_| "poisoned".to_string())?;
            if let Some(fmap) = fg.as_mut() {
                let ids: Vec<u64> = fmap
                    .iter()
                    .filter(|(_, f)| f.cache_handle == handle)
                    .map(|(k, _)| *k)
                    .collect();
                ids.into_iter().filter_map(|id| fmap.remove(&id)).collect()
            } else {
                Vec::new()
            }
        };
        for entry in file_entries {
            entry.cancel_token.store(true, Ordering::SeqCst);
            if let Some(s) = entry.session {
                s.close();
            }
        }
        let removed = {
            let mut g = HANDLES.lock().map_err(|_| "poisoned".to_string())?;
            g.as_mut().and_then(|map| map.remove(&handle))
        };
        if let Some(h) = removed {
            if let Some(srv) = h.media_server {
                srv.close();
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

/// The cache's sealed stream-spill budget in bytes (0 for an unknown handle).
#[no_mangle]
pub extern "C" fn foc_cache_stream_spill_bytes(handle: u64) -> u64 {
    match guard(|| {
        let (cache, _) = clone_cache_and_runtime(handle)?;
        Ok(cache.config().stream_disk_cache_bytes)
    }) {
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

// ---------------- Mode B: standalone loopback media server ----------------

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
    Ok(unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|e| e.to_string())?
        .to_string())
}

/// Start a loopback media server bound to a cache handle (sharing its Tokio runtime).
#[no_mangle]
pub extern "C" fn foc_media_server_new(cache_handle: u64) -> u64 {
    match guard(|| {
        let (cache, runtime) = clone_cache_and_runtime(cache_handle)?;
        let server = runtime.block_on(MediaServer::start())?;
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

fn clone_server(
    handle: u64,
) -> Result<(Arc<MediaServer>, Arc<foc_cache::FocCache>, Arc<tokio::runtime::Runtime>), String> {
    let g = SERVERS.lock().map_err(|_| "server registry poisoned".to_string())?;
    let map = g.as_ref().ok_or("no servers created")?;
    let h = map
        .get(&handle)
        .ok_or_else(|| format!("unknown server handle {handle}"))?;
    Ok((h.server.clone(), h.cache.clone(), h.runtime.clone()))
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
    let (server, cache, runtime) = clone_server(server_handle)?;
    let pref = build_piece_ref(piece_cid, size, chain, urls_csv);
    let seekable: Arc<foc_cache::stream::StreamingPiece> =
        Arc::new(foc_cache::stream::StreamingPiece::new(cache, pref));
    let source: Arc<dyn foc_cache::media::RangeSource> = match fee_key {
        None => seekable,
        Some(mut key) => {
            let fee_res = runtime.block_on(foc_cache::media::FeeRangeSource::open(seekable, &key));
            key.zeroize();
            let fee = fee_res.map_err(|e| e.to_string())?;
            Arc::new(fee)
        }
    };
    server.publish(file, source, mime);
    let url = server.url_of(file);
    set_out_bytes(url.into_bytes(), out_ptr, out_len)
}

#[no_mangle]
pub extern "C" fn foc_media_publish_piece(
    server: u64,
    file: i64,
    piece_cid_utf8: *const c_char,
    mime_utf8: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard(|| {
        publish_url(
            server,
            file,
            &cstr(piece_cid_utf8)?,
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
        publish_url(
            server,
            file,
            &cstr(piece_cid_utf8)?,
            &cstr(mime_utf8)?,
            Some(key),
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

#[no_mangle]
pub extern "C" fn foc_media_withdraw(server: u64, file: i64) -> c_int {
    match guard(|| {
        let (srv, _, _) = clone_server(server)?;
        srv.withdraw(file);
        Ok(0)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn foc_media_server_free(server: u64) -> c_int {
    match guard(|| {
        let removed = {
            let mut g = SERVERS.lock().map_err(|_| "poisoned".to_string())?;
            g.as_mut().and_then(|map| map.remove(&server))
        };
        if let Some(h) = removed {
            h.server.close();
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

// ---------------- Unified Native File Session API (TV primary path) ----------------

/// Reserve a cancellable file handle on `cache_handle` (< 1 µs, non-blocking).
/// Calling `foc_file_close(file_handle)` at any point — even while `foc_file_prepare`
/// is running on another isolate/thread — immediately cancels the session.
#[no_mangle]
pub extern "C" fn foc_file_reserve(cache_handle: u64) -> u64 {
    match guard(|| {
        let (cache, runtime) = clone_cache_and_runtime(cache_handle)?;
        let id = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
        let mut g = FILES.lock().map_err(|_| "poisoned".to_string())?;
        g.get_or_insert_with(HashMap::new).insert(
            id,
            FileHandle {
                cache_handle,
                cache,
                runtime,
                cancel_token: Arc::new(AtomicBool::new(false)),
                session: None,
                server: None,
            },
        );
        Ok(id)
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

/// Prepare a reserved file handle (`StreamingPiece` -> `CarRangeSource` -> `FblRangeSource` -> `FeeEnvelope`).
/// Sets `*out_needs_key` to 1 if FEE-sealed, 0 if clear. Returns 0 on success, -1 on error.
#[no_mangle]
pub extern "C" fn foc_file_prepare(
    file_handle: u64,
    piece_cid_utf8: *const c_char,
    size: u64,
    chain: u32,
    is_sealed: c_int,
    mime_utf8: *const c_char,
    urls_csv_utf8: *const c_char,
    out_needs_key: *mut c_int,
) -> c_int {
    match guard_coded(|| {
        if out_needs_key.is_null() {
            return Err(FfiError::from("null out_needs_key"));
        }
        let cid = cstr(piece_cid_utf8)?;
        let mime = cstr(mime_utf8)?;
        let urls = opt_cstr(urls_csv_utf8)?;
        let (cache, runtime, cancel_token) = {
            let g = FILES.lock().map_err(|_| FfiError::from("file registry poisoned"))?;
            let map = g.as_ref().ok_or_else(|| FfiError::from("no files reserved"))?;
            let f = map.get(&file_handle).ok_or_else(|| FfiError {
                code: MediaErrorCode::Cancelled,
                msg: "The file was closed".to_string(),
            })?;
            (f.cache.clone(), f.runtime.clone(), f.cancel_token.clone())
        };
        let pref = build_piece_ref(&cid, size, chain, urls.as_deref());
        let session = runtime.block_on(ContentSession::prepare(
            cache,
            pref,
            is_sealed != 0,
            mime,
            Some(cancel_token.clone()),
        ))?;
        let needs_key = if session.needs_key() { 1 } else { 0 };
        let installed = {
            let mut g = FILES.lock().map_err(|_| FfiError::from("file registry poisoned"))?;
            if let Some(f) = g.as_mut().and_then(|m| m.get_mut(&file_handle)) {
                if !f.cancel_token.load(Ordering::SeqCst) {
                    f.session = Some(session.clone());
                    true
                } else {
                    false
                }
            } else {
                false
            }
        };
        if !installed {
            session.close();
            return Err(FfiError {
                code: MediaErrorCode::Cancelled,
                msg: "Closed while opening".to_string(),
            });
        }
        unsafe {
            *out_needs_key = needs_key;
        }
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

fn clone_file_session(
    file_handle: u64,
) -> Result<
    (
        u64,
        Arc<ContentSession>,
        Arc<tokio::runtime::Runtime>,
        Option<Arc<MediaServer>>,
    ),
    FfiError,
> {
    let g = FILES.lock().map_err(|_| FfiError::from("file registry poisoned"))?;
    let map = g.as_ref().ok_or_else(|| FfiError {
        code: MediaErrorCode::Cancelled,
        msg: "The file was closed".to_string(),
    })?;
    let f = map.get(&file_handle).ok_or_else(|| FfiError {
        code: MediaErrorCode::Cancelled,
        msg: "The file was closed".to_string(),
    })?;
    let session = f.session.clone().ok_or_else(|| FfiError {
        code: MediaErrorCode::BadResponse,
        msg: "File has not finished preparing".to_string(),
    })?;
    Ok((f.cache_handle, session, f.runtime.clone(), f.server.clone()))
}

/// Unlock an FEE-encrypted file and verify chunk 0 immediately.
#[no_mangle]
pub extern "C" fn foc_file_unlock(
    file_handle: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> c_int {
    match guard_coded(|| {
        if key_ptr.is_null() || key_len == 0 {
            return Err(FfiError {
                code: MediaErrorCode::KeyRejected,
                msg: "Key is empty".to_string(),
            });
        }
        let mut key = unsafe { std::slice::from_raw_parts(key_ptr, key_len) }.to_vec();
        let (_, session, runtime, _) = clone_file_session(file_handle)?;
        let res = runtime.block_on(session.unlock(&key));
        key.zeroize();
        res?;
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// Publish the unlocked file on the cache's native loopback `MediaServer`, start its
/// Two-Zone Paced Sealed Prefetcher, and return the `http://127.0.0.1:...` URL bytes
/// (free with `foc_free_bytes`). Returns URL byte length (>0), or -1 on error.
#[no_mangle]
pub extern "C" fn foc_file_serve(
    file_handle: u64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard_coded(|| {
        let (cache_handle, session, runtime, _) = clone_file_session(file_handle)?;
        if session.needs_key() {
            return Err(FfiError {
                code: MediaErrorCode::KeyRejected,
                msg: "Still locked".to_string(),
            });
        }
        let server = ensure_cache_media_server(cache_handle)?;
        {
            let mut g = FILES.lock().map_err(|_| FfiError::from("file registry poisoned"))?;
            if let Some(f) = g.as_mut().and_then(|m| m.get_mut(&file_handle)) {
                f.server = Some(server.clone());
            } else {
                return Err(FfiError {
                    code: MediaErrorCode::Cancelled,
                    msg: "The file was closed".to_string(),
                });
            }
        }
        let fid = file_handle as i64;
        // A foreign caller need not have a Tokio context. Bind the prefetch
        // task to this cache without blocking the calling thread on its work.
        let _guard = runtime.enter();
        server.publish(fid, session.clone(), session.mime());
        session.start_prefetcher(Some(Arc::downgrade(&server)), fid);
        let url = server.url_of(fid);
        set_out_bytes(url.into_bytes(), out_ptr, out_len).map_err(FfiError::from)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// Pre-warm at least `min_bytes` at `offset` (when `has_offset != 0`) or the current cursor,
/// clear any recorded serving trouble, and output the updated `BufferStatus`.
#[no_mangle]
pub extern "C" fn foc_file_warmup(
    file_handle: u64,
    has_offset: c_int,
    offset: u64,
    min_bytes: u64,
    out_len: *mut u64,
    out_cursor: *mut u64,
    out_buffered_end: *mut u64,
    out_buffered_ahead: *mut u64,
) -> c_int {
    match guard_coded(|| {
        if out_len.is_null()
            || out_cursor.is_null()
            || out_buffered_end.is_null()
            || out_buffered_ahead.is_null()
        {
            return Err(FfiError::from("null status out pointer"));
        }
        let (_, session, runtime, server) = clone_file_session(file_handle)?;
        let srv_weak = server.as_ref().map(Arc::downgrade);
        let opt_off = if has_offset != 0 { Some(offset) } else { None };
        let st = runtime.block_on(session.warmup(
            opt_off,
            min_bytes as usize,
            srv_weak,
            file_handle as i64,
        ))?;
        unsafe {
            *out_len = st.length;
            *out_cursor = st.cursor;
            *out_buffered_end = st.buffered_end;
            *out_buffered_ahead = st.buffered_ahead;
        }
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// 100% non-blocking (`< 5 µs`) read-ahead status query for UI timeline & rebuffer polling.
#[no_mangle]
pub extern "C" fn foc_file_buffer_status(
    file_handle: u64,
    out_len: *mut u64,
    out_cursor: *mut u64,
    out_buffered_end: *mut u64,
    out_buffered_ahead: *mut u64,
) -> c_int {
    match guard_coded(|| {
        if out_len.is_null()
            || out_cursor.is_null()
            || out_buffered_end.is_null()
            || out_buffered_ahead.is_null()
        {
            return Err(FfiError::from("null status out pointer"));
        }
        let (_, session, _, _) = clone_file_session(file_handle)?;
        let st = session.buffer_status();
        unsafe {
            *out_len = st.length;
            *out_cursor = st.cursor;
            *out_buffered_end = st.buffered_end;
            *out_buffered_ahead = st.buffered_ahead;
        }
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// 100% non-blocking query for the last serving failure on `file_handle`.
/// Sets `*out_code = 0` when healthy; when `*out_code != 0`, `*out_ptr`/`*out_len` hold
/// the UTF-8 detail buffer (free with `foc_free_bytes`).
#[no_mangle]
pub extern "C" fn foc_file_trouble(
    file_handle: u64,
    out_code: *mut c_int,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard_coded(|| {
        if out_code.is_null() || out_ptr.is_null() || out_len.is_null() {
            return Err(FfiError::from("null trouble out pointer"));
        }
        let (_, _, _, server) = clone_file_session(file_handle)?;
        if let Some(trouble) = server.and_then(|s| s.trouble_with(file_handle as i64)) {
            unsafe {
                *out_code = trouble.code as c_int;
            }
            let _ = set_out_bytes(trouble.detail.into_bytes(), out_ptr, out_len)?;
        } else {
            unsafe {
                *out_code = 0;
                *out_ptr = std::ptr::null_mut();
                *out_len = 0;
            }
        }
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// Non-blocking logical file length query.
#[no_mangle]
pub extern "C" fn foc_file_length(file_handle: u64, out_len: *mut u64) -> c_int {
    match guard_coded(|| {
        if out_len.is_null() {
            return Err(FfiError::from("null out_len"));
        }
        let (_, session, _, _) = clone_file_session(file_handle)?;
        unsafe {
            *out_len = session.logical_length();
        }
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// Read `len` unlocked logical bytes at `offset` into a heap buffer (free with `foc_free_bytes`).
#[no_mangle]
pub extern "C" fn foc_file_read(
    file_handle: u64,
    offset: u64,
    len: u64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> c_int {
    match guard_coded(|| {
        if out_ptr.is_null() || out_len.is_null() {
            return Err(FfiError::from("null out pointer"));
        }
        let (_, session, runtime, _) = clone_file_session(file_handle)?;
        let bytes = runtime
            .block_on(session.read_unlocked(offset, len as usize))
            .map_err(ContentError::from_fetch)?;
        set_out_bytes(bytes, out_ptr, out_len).map_err(FfiError::from)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error_with_code(e.code, &e.msg);
            -1
        }
    }
}

/// Immediately cancel and close `file_handle` (100% non-blocking, safe concurrently with
/// in-flight `prepare`, `warmup`, `read`, or HTTP player streams).
#[no_mangle]
pub extern "C" fn foc_file_close(file_handle: u64) -> c_int {
    match guard(|| {
        let removed = {
            let mut g = FILES.lock().map_err(|_| "poisoned".to_string())?;
            g.as_mut().and_then(|m| m.remove(&file_handle))
        };
        if let Some(entry) = removed {
            entry.cancel_token.store(true, Ordering::SeqCst);
            if let Some(srv) = entry.server {
                srv.withdraw(file_handle as i64);
            }
            if let Some(session) = entry.session {
                session.close();
            }
        }
        Ok(0)
    }) {
        Ok(rc) => rc,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

// ---------------- Raw streaming random access (legacy / low-level Mode A) ----------------

fn clone_stream(
    handle: u64,
) -> Result<(Arc<foc_cache::stream::StreamingPiece>, Arc<tokio::runtime::Runtime>), String> {
    let g = STREAMS.lock().map_err(|_| "stream registry poisoned".to_string())?;
    let map = g.as_ref().ok_or("no streams created")?;
    let h = map
        .get(&handle)
        .ok_or_else(|| format!("unknown stream handle {handle}"))?;
    Ok((h.stream.clone(), h.runtime.clone()))
}

fn open_stream(
    stream: foc_cache::stream::StreamingPiece,
    runtime: Arc<tokio::runtime::Runtime>,
) -> Result<u64, String> {
    let id = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
    let mut g = STREAMS.lock().map_err(|_| "poisoned".to_string())?;
    g.get_or_insert_with(HashMap::new).insert(
        id,
        StreamHandle {
            stream: Arc::new(stream),
            runtime,
        },
    );
    Ok(id)
}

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
        let (cache, runtime) = clone_cache_and_runtime(cache_handle)?;
        let pref = build_piece_ref(&cid, size, chain, urls.as_deref());
        open_stream(foc_cache::stream::StreamingPiece::new(cache, pref), runtime)
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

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
        let (cache, runtime) = clone_cache_and_runtime(cache_handle)?;
        let urls: Vec<String> = urls
            .map(|s| {
                s.split(',')
                    .map(|u| u.trim().to_string())
                    .filter(|u| !u.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        let foc_chain = if chain == 1 {
            foc_cache::config::FocChain::Calibration
        } else {
            foc_cache::config::FocChain::Mainnet
        };
        open_stream(
            foc_cache::stream::StreamingPiece::ipfs(cache, root, raw != 0, urls, foc_chain),
            runtime,
        )
    }) {
        Ok(id) => id,
        Err(e) => {
            set_error(&e);
            0
        }
    }
}

#[no_mangle]
pub extern "C" fn foc_stream_length(handle: u64, out_len: *mut u64) -> c_int {
    match guard(|| {
        if out_len.is_null() {
            return Err("null argument".to_string());
        }
        let (stream, runtime) = clone_stream(handle)?;
        let len = runtime.block_on(stream.total_bytes()).map_err(|e| e.to_string())?;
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
        let (stream, runtime) = clone_stream(handle)?;
        let bytes = runtime
            .block_on(stream.read_stream(offset, len as usize))
            .map_err(|e| e.to_string())?;
        set_out_bytes(bytes, out_ptr, out_len)
    }) {
        Ok(n) => n,
        Err(e) => {
            set_error(&e);
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn foc_stream_close(handle: u64) -> c_int {
    match guard(|| {
        let removed = {
            let mut g = STREAMS.lock().map_err(|_| "poisoned".to_string())?;
            g.as_mut().and_then(|map| map.remove(&handle))
        };
        if let Some(h) = removed {
            h.stream.close();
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
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut len: usize = 0;
        let cid = CString::new("bafkzcibtest").unwrap();
        let rc = foc_cache_get(99999, cid.as_ptr(), &mut ptr, &mut len);
        assert_eq!(rc, -1);
        assert!(!foc_last_error().is_null());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cache_reports_its_spill_budget() {
        let dir = std::env::temp_dir().join(format!("foc-ffi-spill-{}", std::process::id()));
        let cdir = CString::new(dir.to_str().unwrap()).unwrap();
        let h = foc_cache_new(cdir.as_ptr(), 1);
        assert!(h > 0);
        let spill = foc_cache_stream_spill_bytes(h);
        assert!(spill <= 4 * 1024 * 1024 * 1024, "spill={spill}");
        assert_eq!(foc_cache_free(h), 0);
        assert_eq!(foc_cache_stream_spill_bytes(99999), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn stream_lifecycle_errors_cleanly() {
        let mut len: u64 = 0;
        assert_eq!(foc_stream_length(99999, &mut len), -1);
        let mut ptr: *mut u8 = std::ptr::null_mut();
        let mut out_len: usize = 0;
        assert_eq!(foc_stream_read(99999, 0, 10, &mut ptr, &mut out_len), -1);
        assert_eq!(foc_stream_close(99999), 0);
    }

    #[test]
    fn file_session_reserve_and_cancel_lifecycle() {
        let dir = std::env::temp_dir().join(format!("foc-ffi-file-{}", std::process::id()));
        let cdir = CString::new(dir.to_str().unwrap()).unwrap();
        let cache = foc_cache_new(cdir.as_ptr(), 1);
        assert!(cache > 0);
        let fh = foc_file_reserve(cache);
        assert!(fh > 0);
        assert_eq!(foc_file_close(fh), 0);
        let mut len: u64 = 0;
        assert_eq!(foc_file_length(fh, &mut len), -1);
        assert_eq!(foc_last_error_code(), MediaErrorCode::Cancelled as c_int);
        assert_eq!(foc_cache_free(cache), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn serve_cached_file_from_foreign_thread() {
        use foc_cache::store::DiskStore;
        use foc_core::piece_cid::compute_piece_cid_v2;

        let dir = std::env::temp_dir().join(format!("foc-ffi-serve-{}", std::process::id()));
        let data = vec![42u8; 8192];
        let cid = compute_piece_cid_v2(&data);
        DiskStore::open(&dir, 1024 * 1024, std::time::Duration::ZERO)
            .unwrap()
            .put(&cid, &data)
            .unwrap();
        let path = CString::new(dir.to_str().unwrap()).unwrap();
        let cache = foc_cache_new(path.as_ptr(), 1);
        let file = foc_file_reserve(cache);
        assert!(file > 0);
        let cid = CString::new(cid).unwrap();
        let mime = CString::new("video/mp4").unwrap();
        let mut locked = -1;
        assert_eq!(
            foc_file_prepare(
                file, cid.as_ptr(), data.len() as u64, 0, 0,
                mime.as_ptr(), std::ptr::null(), &mut locked,
            ),
            0
        );
        assert_eq!(locked, 0);
        assert!(tokio::runtime::Handle::try_current().is_err());
        let mut ptr = std::ptr::null_mut();
        let mut len = 0;
        assert!(foc_file_serve(file, &mut ptr, &mut len) > 0);
        let url = unsafe { std::slice::from_raw_parts(ptr, len) };
        assert!(url.starts_with(b"http://127.0.0.1:"));
        foc_free_bytes(ptr, len);
        assert!(tokio::runtime::Handle::try_current().is_err());
        assert_eq!(foc_file_close(file), 0);
        assert_eq!(foc_cache_free(cache), 0);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn media_server_lifecycle() {
        let dir = std::env::temp_dir().join(format!("foc-ffi-media-{}", std::process::id()));
        let cdir = CString::new(dir.to_str().unwrap()).unwrap();
        let h = foc_cache_new(cdir.as_ptr(), 0);
        assert!(h > 0);
        let srv = foc_media_server_new(h);
        assert!(srv > 0, "server must start");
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
        let _ = std::fs::remove_dir_all(&dir);
    }
}
