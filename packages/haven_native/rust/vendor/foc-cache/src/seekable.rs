//! Random-access handle over a cached or downloading piece. Port of `SeekablePiece.kt`.
//!
//! `read_at` registers an urgent demand on the shared `TransferControl` (consumed by
//! multi-source striping via `snapshot_demands`), then serves exactly the requested
//! slice. Bytes served before `is_complete` have not yet passed whole-piece
//! verification; chunk-authenticating consumers (FEE) must verify per chunk.

use crate::config::PieceRef;
use crate::remote::FetchError;
use crate::scheduler::{TransferControl, TransferPriority};
use crate::FocCache;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::sync::OnceCell;

pub struct SeekablePiece {
    cache: Arc<FocCache>,
    piece_ref: PieceRef,
    control: Arc<TransferControl>,
    bytes: OnceCell<Vec<u8>>,
    complete: AtomicBool,
    closed: AtomicBool,
}

impl SeekablePiece {
    pub fn new(cache: Arc<FocCache>, piece_ref: PieceRef) -> Self {
        Self::with_control(cache, piece_ref, TransferControl::new(TransferPriority::Foreground))
    }

    pub fn with_control(cache: Arc<FocCache>, piece_ref: PieceRef, control: Arc<TransferControl>) -> Self {
        // Known total is derived synchronously in total_bytes() from PieceCIDv2 /
        // declared size, so construction never needs a runtime context (FFI-safe).
        Self {
            cache,
            piece_ref,
            control,
            bytes: OnceCell::new(),
            complete: AtomicBool::new(false),
            closed: AtomicBool::new(false),
        }
    }

    pub fn control(&self) -> &Arc<TransferControl> {
        &self.control
    }

    /// Known total size: PieceCIDv2 raw size, else declared size, else learned on fetch.
    pub async fn total_bytes(&self) -> Option<u64> {
        if let Some(t) = *self.control.known_total_bytes.lock().await {
            return Some(t);
        }
        if self.complete.load(Ordering::SeqCst) {
            if let Some(b) = self.bytes.get() {
                return Some(b.len() as u64);
            }
        }
        foc_core::piece_cid::piece_cid_v2_raw_size(&self.piece_ref.piece_cid)
            .or(if self.piece_ref.size > 0 { Some(self.piece_ref.size) } else { None })
    }

    /// Blocks until total length is known (fetches the piece if it must).
    pub async fn await_total_bytes(&self) -> Result<u64, FetchError> {
        if let Some(t) = self.total_bytes().await {
            return Ok(t);
        }
        let _ = self.ensure_bytes().await?;
        Ok(self.bytes.get().map(|b| b.len() as u64).unwrap_or(0))
    }

    pub fn is_complete(&self) -> bool {
        self.complete.load(Ordering::SeqCst)
    }

    pub fn contiguous_prefix_bytes(&self) -> i64 {
        self.control.contiguous_prefix_bytes.load(Ordering::SeqCst)
    }

    pub fn downloaded_bytes(&self) -> i64 {
        if self.is_complete() {
            self.bytes.get().map(|b| b.len() as i64).unwrap_or(0)
        } else {
            self.control.downloaded_bytes(None)
        }
    }

    async fn ensure_bytes(&self) -> Result<&Vec<u8>, FetchError> {
        self.bytes
            .get_or_try_init(|| async {
                let b = self.cache.get(&self.piece_ref).await?;
                let total = b.len() as u64;
                *self.control.known_total_bytes.lock().await = Some(total);
                self.control.update_contiguous_prefix(total as i64);
                self.complete.store(true, Ordering::SeqCst);
                Ok(b)
            })
            .await
    }

    /// Positional read of `[offset, offset+len)`. Out-of-bounds fails closed.
    pub async fn read_at(&self, offset: u64, len: usize) -> Result<Vec<u8>, FetchError> {
        if self.closed.load(Ordering::SeqCst) {
            return Err(FetchError::Cancelled);
        }
        if len == 0 {
            return Ok(Vec::new());
        }
        // Urgent demand ticket for the striping coordinator.
        self.control.register_demand(offset, len as u64).await;
        if let Some(total) = self.total_bytes().await {
            if offset + len as u64 > total {
                return Err(FetchError::Http(format!(
                    "Read [{offset}, {}) exceeds piece length {total}",
                    offset + len as u64
                )));
            }
        }
        let all = self.ensure_bytes().await?;
        if offset as usize + len > all.len() {
            return Err(FetchError::Http(format!(
                "Read [{offset}, {}) exceeds piece length {}",
                offset + len as u64,
                all.len()
            )));
        }
        Ok(all[offset as usize..offset as usize + len].to_vec())
    }

    pub fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
    }
}
