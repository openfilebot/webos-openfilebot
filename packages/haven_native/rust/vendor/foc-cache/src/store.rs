//! Hybrid backing store: pure-Rust DiskStore (pieces/ + tmp/ + JSON meta) and
//! bounded SparseArenaStore. Port of `LocalStore.kt` (SQLite -> JSON snapshot; see docs/01 §4).

use crate::config::SpaceInfo;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct MetaRow {
    piece_cid: String,
    size: u64,
    last_access_ms: i64,
    expires_at_ms: i64, // 0 = never
    pinned_tier: i32,    // 0 normal, higher = pinned longer
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn sanitize(cid: &str) -> String {
    // piece CIDs are base32; keep filename safe
    cid.chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect()
}

pub struct DiskStore {
    pieces_dir: PathBuf,
    tmp_dir: PathBuf,
    meta_path: PathBuf,
    quota_bytes: u64,
    ttl_ms: i64,
    meta: Mutex<HashMap<String, MetaRow>>,
    access_counter: Mutex<i64>,
}

impl DiskStore {
    pub fn open(cache_dir: &Path, quota_bytes: u64, block_ttl: std::time::Duration) -> Result<Self, String> {
        let pieces_dir = cache_dir.join("pieces");
        let tmp_dir = cache_dir.join("tmp");
        std::fs::create_dir_all(&pieces_dir).map_err(|e| e.to_string())?;
        std::fs::create_dir_all(&tmp_dir).map_err(|e| e.to_string())?;
        let meta_path = cache_dir.join("meta.json");
        let meta: HashMap<String, MetaRow> = if meta_path.exists() {
            let raw = std::fs::read_to_string(&meta_path).unwrap_or_else(|_| "{}".into());
            let rows: Vec<MetaRow> = serde_json::from_str(&raw).unwrap_or_default();
            rows.into_iter().map(|r| (r.piece_cid.clone(), r)).collect()
        } else {
            HashMap::new()
        };
        let ttl_ms = if block_ttl.is_zero() { 0 } else { block_ttl.as_millis() as i64 };
        Ok(Self {
            pieces_dir,
            tmp_dir,
            meta_path,
            quota_bytes,
            ttl_ms,
            meta: Mutex::new(meta),
            access_counter: Mutex::new(now_ms()),
        })
    }

    fn persist(&self, meta: &HashMap<String, MetaRow>) {
        let rows: Vec<&MetaRow> = meta.values().collect();
        if let Ok(json) = serde_json::to_string(&rows) {
            let tmp = self.meta_path.with_extension("json.tmp");
            if std::fs::write(&tmp, json).is_ok() {
                let _ = std::fs::rename(&tmp, &self.meta_path);
            }
        }
    }

    fn file_for(&self, cid: &str) -> PathBuf {
        self.pieces_dir.join(sanitize(cid))
    }

    fn is_expired(&self, row: &MetaRow) -> bool {
        row.expires_at_ms != 0 && now_ms() > row.expires_at_ms
    }

    pub fn has_block(&self, cid: &str) -> bool {
        if let Some(row) = self.meta.lock().unwrap().get(cid).cloned() {
            if self.is_expired(&row) {
                return false;
            }
        } else {
            return false;
        }
        self.file_for(cid).exists()
    }

    pub fn get(&self, cid: &str) -> Option<Vec<u8>> {
        if !self.has_block(cid) {
            return None;
        }
        let data = std::fs::read(self.file_for(cid)).ok()?;
        self.touch(cid);
        Some(data)
    }

    /// Read cached bytes without mutating LRU order (residency/inspection probes).
    pub fn peek_bytes(&self, cid: &str) -> Option<Vec<u8>> {
        let meta = self.meta.lock().unwrap();
        let row = meta.get(cid)?;
        if row.expires_at_ms != 0 && now_ms() > row.expires_at_ms {
            return None;
        }
        drop(meta);
        std::fs::read(self.file_for(cid)).ok()
    }

    pub fn file_path(&self, cid: &str) -> Option<PathBuf> {
        if self.has_block(cid) {
            Some(self.file_for(cid))
        } else {
            None
        }
    }

    fn next_access(&self) -> i64 {
        let mut c = self.access_counter.lock().unwrap();
        *c += 1;
        // monotonic even if wall clock goes backwards
        let w = now_ms();
        if w > *c {
            *c = w;
        }
        *c
    }

    pub fn touch(&self, cid: &str) {
        let ts = self.next_access();
        let mut meta = self.meta.lock().unwrap();
        if let Some(row) = meta.get_mut(cid) {
            row.last_access_ms = ts;
            self.persist(&meta);
        }
    }

    pub fn put(&self, cid: &str, bytes: &[u8]) -> Result<(), String> {
        let tmp = self.tmp_dir.join(format!("piece-{}-{}.tmp", sanitize(cid), std::process::id()));
        std::fs::write(&tmp, bytes).map_err(|e| e.to_string())?;
        self.install(cid, &tmp).map(|_| ())
    }

    pub fn install(&self, cid: &str, source: &Path) -> Result<PathBuf, String> {
        let size = std::fs::metadata(source).map_err(|e| e.to_string())?.len();
        self.evict_until(size, cid);
        let dest = self.file_for(cid);
        std::fs::rename(source, &dest).or_else(|_| {
            std::fs::copy(source, &dest).map(|_| ()).and_then(|_| std::fs::remove_file(source))
        })
        .map_err(|e: std::io::Error| e.to_string())?;
        let ts = self.next_access();
        let expires = if self.ttl_ms == 0 { 0 } else { ts + self.ttl_ms };
        let mut meta = self.meta.lock().unwrap();
        meta.insert(
            cid.to_string(),
            MetaRow { piece_cid: cid.to_string(), size, last_access_ms: ts, expires_at_ms: expires, pinned_tier: 0 },
        );
        self.persist(&meta);
        Ok(dest)
    }

    /// Create an empty temp file for streaming writes; caller installs via `install`.
    pub fn new_temp_path(&self, cid: &str) -> PathBuf {
        self.tmp_dir.join(format!("piece-{}-{}.tmp", sanitize(cid), std::process::id()))
    }

    pub fn remove(&self, cid: &str) -> bool {
        let mut meta = self.meta.lock().unwrap();
        let had = meta.remove(cid).is_some();
        self.persist(&meta);
        let _ = std::fs::remove_file(self.file_for(cid));
        had
    }

    pub fn clear(&self) {
        let mut meta = self.meta.lock().unwrap();
        let cids: Vec<String> = meta.keys().cloned().collect();
        meta.clear();
        self.persist(&meta);
        drop(meta);
        for cid in cids {
            let _ = std::fs::remove_file(self.file_for(&cid));
        }
    }

    pub fn cached_cids(&self) -> Vec<String> {
        self.meta.lock().unwrap().keys().cloned().collect()
    }

    pub fn space(&self) -> SpaceInfo {
        let meta = self.meta.lock().unwrap();
        SpaceInfo {
            total_pieces: meta.len() as u64,
            quota_max_bytes: self.quota_bytes,
            quota_used_bytes: meta.values().map(|r| r.size).sum(),
        }
    }

    fn evict_until(&self, needed: u64, keep: &str) {
        let mut meta = self.meta.lock().unwrap();
        let mut used: u64 = meta.values().map(|r| r.size).sum();
        if used + needed <= self.quota_bytes {
            return;
        }
        // LRU ascending, never evict `keep`, respect pinned tiers last
        let mut rows: Vec<MetaRow> = meta.values().cloned().collect();
        rows.sort_by_key(|r| (r.pinned_tier, r.last_access_ms));
        for row in rows {
            if used + needed <= self.quota_bytes {
                break;
            }
            if row.piece_cid == keep {
                continue;
            }
            let _ = std::fs::remove_file(self.file_for(&row.piece_cid));
            used -= row.size;
            meta.remove(&row.piece_cid);
        }
        self.persist(&meta);
    }
}

/// Bounded in-memory sparse block pool for oversized pieces on flash-limited TVs.
pub struct SparseArenaStore {
    max_bytes: usize,
    blocks: Mutex<HashMap<String, HashMap<usize, Vec<u8>>>>,
    used: Mutex<usize>,
}

impl SparseArenaStore {
    pub fn new(max_bytes: usize) -> Self {
        Self { max_bytes, blocks: Mutex::new(HashMap::new()), used: Mutex::new(0) }
    }
    pub fn put_block(&self, cid: &str, block_idx: usize, data: Vec<u8>) -> Result<(), String> {
        let mut used = self.used.lock().unwrap();
        if *used + data.len() > self.max_bytes {
            return Err(format!("arena full: {} + {} > {}", *used, data.len(), self.max_bytes));
        }
        *used += data.len();
        self.blocks.lock().unwrap().entry(cid.to_string()).or_default().insert(block_idx, data);
        Ok(())
    }
    pub fn read_range(&self, cid: &str, block_size: usize, offset: u64, len: usize) -> Option<Vec<u8>> {
        let blocks = self.blocks.lock().unwrap();
        let piece = blocks.get(cid)?;
        let mut out = vec![0u8; len];
        for i in 0..len {
            let pos = offset + i as u64;
            let b = (pos / block_size as u64) as usize;
            let within = (pos % block_size as u64) as usize;
            let block = piece.get(&b)?;
            if within >= block.len() {
                return None;
            }
            out[i] = block[within];
        }
        Some(out)
    }
    pub fn assemble(&self, cid: &str, total: u64, block_size: usize) -> Option<Vec<u8>> {
        let nblocks = ((total + block_size as u64 - 1) / block_size as u64) as usize;
        let mut out = vec![0u8; total as usize];
        let blocks = self.blocks.lock().unwrap();
        let piece = blocks.get(cid)?;
        for b in 0..nblocks {
            let block = piece.get(&b)?;
            let off = b * block_size;
            let n = block.len().min(total as usize - off);
            out[off..off + n].copy_from_slice(&block[..n]);
        }
        Some(out)
    }
    pub fn remove(&self, cid: &str) {
        let mut blocks = self.blocks.lock().unwrap();
        if let Some(piece) = blocks.remove(cid) {
            let freed: usize = piece.values().map(|v| v.len()).sum();
            *self.used.lock().unwrap() -= freed;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disk_roundtrip_and_eviction() {
        let dir = std::env::temp_dir().join(format!("foc-store-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = DiskStore::open(&dir, 300, std::time::Duration::ZERO).unwrap();
        store.put("cidaaa", &vec![1u8; 100]).unwrap();
        store.put("cidbbb", &vec![2u8; 100]).unwrap();
        assert_eq!(store.get("cidaaa").unwrap(), vec![1u8; 100]);
        // third put evicts LRU (cidbbb was touched? cidaaa touched by get, so bbb is LRU... actually get touches aaa, bbb older)
        store.put("cidccc", &vec![3u8; 150]).unwrap();
        assert_eq!(store.space().quota_used_bytes, 250);
        assert!(store.remove("cidccc"));
        assert!(!store.has_block("cidccc"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn arena_bounds() {
        let arena = SparseArenaStore::new(200);
        arena.put_block("c", 0, vec![7u8; 100]).unwrap();
        assert!(arena.put_block("c", 1, vec![8u8; 150]).is_err());
        arena.put_block("c", 1, vec![8u8; 100]).unwrap();
        assert_eq!(arena.read_range("c", 100, 50, 100).unwrap()[0], 7);
        assert_eq!(arena.assemble("c", 200, 100).unwrap().len(), 200);
    }
}
