//! Global concurrency gate with reserved foreground permits. Port of `TransferScheduler.kt` (simplified async form).

use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Arc;
use tokio::sync::{Mutex, Notify};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum TransferPriority {
    Background = 0,
    Foreground = 1,
}

/// Live coordination handle for one shared piece transfer.
pub struct TransferControl {
    priority: Mutex<TransferPriority>,
    pub contiguous_prefix_bytes: AtomicI64,
    pub known_total_bytes: Mutex<Option<u64>>,
    pub demand_cursor_byte: AtomicI64,
    demands: Mutex<Vec<(u64, u64)>>,
    notify: Notify,
}

impl TransferControl {
    pub fn new(priority: TransferPriority) -> Arc<Self> {
        Arc::new(Self {
            priority: Mutex::new(priority),
            contiguous_prefix_bytes: AtomicI64::new(0),
            known_total_bytes: Mutex::new(None),
            demand_cursor_byte: AtomicI64::new(0),
            demands: Mutex::new(Vec::new()),
            notify: Notify::new(),
        })
    }
    pub async fn priority(&self) -> TransferPriority {
        *self.priority.lock().await
    }
    pub async fn promote_to_foreground(&self) {
        let mut p = self.priority.lock().await;
        if *p != TransferPriority::Foreground {
            *p = TransferPriority::Foreground;
            self.notify.notify_waiters();
        }
    }
    pub fn update_contiguous_prefix(&self, bytes: i64) {
        let cur = self.contiguous_prefix_bytes.load(Ordering::SeqCst);
        if bytes > cur {
            self.contiguous_prefix_bytes.store(bytes, Ordering::SeqCst);
            self.notify.notify_waiters();
        }
    }
    pub async fn register_demand(&self, start: u64, len: u64) {
        self.demand_cursor_byte.store(start as i64, Ordering::SeqCst);
        self.demands.lock().await.push((start, start + len.max(1)));
        self.notify.notify_waiters();
    }
    pub async fn snapshot_demands(&self) -> Vec<(u64, u64)> {
        self.demands.lock().await.clone()
    }
    pub fn downloaded_bytes(&self, block_committed: Option<i64>) -> i64 {
        block_committed.unwrap_or_else(|| self.contiguous_prefix_bytes.load(Ordering::SeqCst))
    }
}

/// Permit returned by `TransferScheduler`; releases on drop.
pub struct Permit {
    sched: Arc<Inner>,
    background: bool,
}
impl Drop for Permit {
    fn drop(&mut self) {
        let s = self.sched.clone();
        let bg = self.background;
        // synchronous release via blocking lock is avoided; use try via spawn if runtime present
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                s.release(bg).await;
            });
        } else {
            // fallback: decrement counts directly (best-effort in sync tests)
            s.active_total.fetch_sub(1, Ordering::SeqCst);
            if bg {
                s.active_background.fetch_sub(1, Ordering::SeqCst);
            }
            s.notify.notify_waiters();
        }
    }
}

struct Inner {
    max_total: i64,
    max_background: i64,
    active_total: AtomicI64,
    active_background: AtomicI64,
    mutex: Mutex<()>,
    notify: Notify,
}
impl Inner {
    async fn release(&self, background: bool) {
        let _g = self.mutex.lock().await;
        self.active_total.fetch_sub(1, Ordering::SeqCst);
        if background {
            self.active_background.fetch_sub(1, Ordering::SeqCst);
        }
        self.notify.notify_waiters();
    }
    fn try_take(&self, priority: TransferPriority) -> Option<Permit> {
        let total = self.active_total.load(Ordering::SeqCst);
        let bg_active = self.active_background.load(Ordering::SeqCst);
        let is_bg = priority == TransferPriority::Background;
        if total >= self.max_total {
            return None;
        }
        if is_bg && bg_active >= self.max_background {
            return None;
        }
        self.active_total.fetch_add(1, Ordering::SeqCst);
        if is_bg {
            self.active_background.fetch_add(1, Ordering::SeqCst);
        }
        Some(Permit { sched: unsafe { std::mem::transmute::<&Inner, Arc<Inner>>(self) }.clone(), background: is_bg })
    }
}

pub struct TransferScheduler {
    inner: Arc<Inner>,
}

impl TransferScheduler {
    pub fn new(max_global: usize, reserved_fg: usize) -> Result<Self, String> {
        if max_global < 1 {
            return Err("maxGlobalStreams must be >= 1".into());
        }
        if reserved_fg >= max_global {
            return Err(format!(
                "reservedForegroundStreams ({reserved_fg}) must be in 0..maxGlobalStreams ({max_global})"
            ));
        }
        let max_bg = ((max_global - reserved_fg) as i64).max(1);
        Ok(Self {
            inner: Arc::new(Inner {
                max_total: max_global as i64,
                max_background: max_bg,
                active_total: AtomicI64::new(0),
                active_background: AtomicI64::new(0),
                mutex: Mutex::new(()),
                notify: Notify::new(),
            }),
        })
    }

    /// Non-blocking opportunistic permit (streams 2..K).
    pub fn try_acquire(&self, priority: TransferPriority) -> Option<Permit> {
        let inner = self.inner.clone();
        // manual try_take without transmute: replicate logic
        let total = inner.active_total.load(Ordering::SeqCst);
        let bg_active = inner.active_background.load(Ordering::SeqCst);
        let is_bg = priority == TransferPriority::Background;
        if total >= inner.max_total {
            return None;
        }
        if is_bg && bg_active >= inner.max_background {
            return None;
        }
        inner.active_total.fetch_add(1, Ordering::SeqCst);
        if is_bg {
            inner.active_background.fetch_add(1, Ordering::SeqCst);
        }
        Some(Permit { sched: inner, background: is_bg })
    }

    /// Guaranteed primary permit; waits until capacity frees.
    pub async fn acquire(&self, priority: TransferPriority) -> Permit {
        loop {
            if let Some(p) = self.try_acquire(priority) {
                return p;
            }
            self.inner.notify.notified().await;
        }
    }

    pub fn active_total(&self) -> i64 {
        self.inner.active_total.load(Ordering::SeqCst)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn foreground_reserved() {
        let s = TransferScheduler::new(3, 1).unwrap(); // max_bg = 2
        let _a = s.try_acquire(TransferPriority::Background).unwrap();
        let _b = s.try_acquire(TransferPriority::Background).unwrap();
        assert!(s.try_acquire(TransferPriority::Background).is_none());
        assert!(s.try_acquire(TransferPriority::Foreground).is_some());
    }
}
