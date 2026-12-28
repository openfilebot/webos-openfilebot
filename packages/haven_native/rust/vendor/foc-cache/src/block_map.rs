//! Fr32-subtree-aligned logical block map. Port of `LogicalBlockMap.kt`.
//! Writer is abstracted: `try_commit_block` writes into a `&mut dyn BlockWriter`
//! (file-backed in production, Vec-backed in tests).

use foc_core::piece_cid::{compute_aligned_subtree_root, hash_pair, zero_tree_hash};
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Mutex;

#[derive(Debug, Clone, PartialEq)]
pub enum BlockState {
    Unclaimed,
    InFlight { worker_id: i32, provider_url: String, claimed_at_ms: i64 },
    Committing { worker_id: i32, provider_url: String },
    Committed { provider_url: String, subtree_hash: Option<[u8; 32]> },
}

impl<T: BlockWriter + ?Sized> BlockWriter for &mut T {
    fn write_at(&mut self, offset: u64, data: &[u8]) -> Result<(), String> {
        (**self).write_at(offset, data)
    }
}

pub trait BlockWriter {
    fn write_at(&mut self, offset: u64, data: &[u8]) -> Result<(), String>;
}

/// In-memory writer for tests / SparseArenaStore.
pub struct VecWriter(pub Vec<u8>);
impl BlockWriter for VecWriter {
    fn write_at(&mut self, offset: u64, data: &[u8]) -> Result<(), String> {
        let off = offset as usize;
        if off + data.len() > self.0.len() {
            self.0.resize(off + data.len(), 0);
        }
        self.0[off..off + data.len()].copy_from_slice(data);
        Ok(())
    }
}

pub struct LogicalBlockMap {
    pub total_bytes: u64,
    pub logical_block_shift: u32,
    pub piece_tree_height: Option<u32>,
    pub compute_subtree_hashes: bool,
    pub block_size: u64,
    pub block_count: usize,
    pub effective_subtree_height: u32,
    states: Mutex<Vec<BlockState>>,
    committed_blocks: AtomicI64,
    committed_bytes: AtomicI64,
    duplicate_bytes: AtomicI64,
}

impl LogicalBlockMap {
    pub fn new(
        total_bytes: u64,
        logical_block_shift: u32,
        piece_tree_height: Option<u32>,
        compute_subtree_hashes: Option<bool>,
    ) -> Result<Self, String> {
        if total_bytes == 0 {
            return Err(format!("totalBytes ({total_bytes}) must be > 0"));
        }
        if logical_block_shift > 14 {
            return Err(format!("logicalBlockShift ({logical_block_shift}) must be in 0..=14"));
        }
        let compute = compute_subtree_hashes.unwrap_or(piece_tree_height.is_some());
        if compute {
            match piece_tree_height {
                Some(h) if h >= 2 => {}
                _ => return Err("pieceTreeHeight must be >= 2 when computeSubtreeHashes is enabled".into()),
            }
        }
        let block_size = 127u64 * (1u64 << logical_block_shift);
        let block_count = ((total_bytes + block_size - 1) / block_size) as usize;
        let natural = logical_block_shift + 2;
        let effective = if let Some(pth) = piece_tree_height {
            if block_count == 1 && pth < natural {
                pth
            } else {
                if compute && pth < natural {
                    return Err(format!(
                        "pieceTreeHeight ({pth}) < block subtree height ({natural}) for multi-block piece ({block_count} blocks)"
                    ));
                }
                natural
            }
        } else {
            natural
        };
        Ok(Self {
            total_bytes,
            logical_block_shift,
            piece_tree_height,
            compute_subtree_hashes: compute,
            block_size,
            block_count,
            effective_subtree_height: effective,
            states: Mutex::new(vec![BlockState::Unclaimed; block_count]),
            committed_blocks: AtomicI64::new(0),
            committed_bytes: AtomicI64::new(0),
            duplicate_bytes: AtomicI64::new(0),
        })
    }

    pub fn block_offset(&self, idx: usize) -> u64 {
        idx as u64 * self.block_size
    }
    pub fn block_length(&self, idx: usize) -> usize {
        if idx < self.block_count - 1 {
            self.block_size as usize
        } else {
            (self.total_bytes - self.block_offset(idx)) as usize
        }
    }
    pub fn byte_range_for_blocks(&self, start: usize, end_excl: usize) -> (u64, u64) {
        let s = self.block_offset(start);
        let last = end_excl - 1;
        let e = self.block_offset(last) + self.block_length(last) as u64 - 1;
        (s, e)
    }
    pub fn is_committed(&self, idx: usize) -> bool {
        matches!(self.states.lock().unwrap()[idx], BlockState::Committed { .. })
    }
    pub fn state_of(&self, idx: usize) -> BlockState {
        self.states.lock().unwrap()[idx].clone()
    }
    pub fn all_committed(&self) -> bool {
        self.committed_blocks.load(Ordering::SeqCst) as usize == self.block_count
    }
    pub fn committed_blocks(&self) -> i64 {
        self.committed_blocks.load(Ordering::SeqCst)
    }
    pub fn committed_bytes(&self) -> i64 {
        self.committed_bytes.load(Ordering::SeqCst)
    }
    pub fn duplicate_bytes(&self) -> i64 {
        self.duplicate_bytes.load(Ordering::SeqCst)
    }
    pub fn contiguous_committed_prefix_bytes(&self) -> u64 {
        let states = self.states.lock().unwrap();
        let mut prefix = 0u64;
        for i in 0..self.block_count {
            if !matches!(states[i], BlockState::Committed { .. }) {
                break;
            }
            prefix += self.block_length(i) as u64;
        }
        prefix
    }
    pub fn has_unclaimed(&self) -> bool {
        self.states.lock().unwrap().iter().any(|s| *s == BlockState::Unclaimed)
    }
    pub fn byte_to_block(&self, off: u64) -> usize {
        (off / self.block_size) as usize
    }
    pub fn is_byte_range_committed(&self, off: u64, len: usize) -> bool {
        if len == 0 {
            return off <= self.total_bytes;
        }
        if off + len as u64 > self.total_bytes {
            return false;
        }
        let first = self.byte_to_block(off);
        let last = self.byte_to_block(off + len as u64 - 1);
        let states = self.states.lock().unwrap();
        (first..=last).all(|b| matches!(states[b], BlockState::Committed { .. }))
    }

    /// Claims first contiguous Unclaimed run of up to `max_blocks` starting at
    /// `start_from` (wrapping). Returns `[start, end_exclusive)`.
    pub fn claim_unclaimed_run(
        &self,
        worker_id: i32,
        provider_url: &str,
        max_blocks: usize,
        now_ms: i64,
        start_from: usize,
        wrap_around: bool,
    ) -> Option<(usize, usize)> {
        let mut states = self.states.lock().unwrap();
        if self.block_count == 0 {
            return None;
        }
        let cap = max_blocks.max(1);
        let origin = start_from.min(self.block_count - 1);
        let mut start: Option<usize> = None;
        for i in origin..self.block_count {
            if states[i] == BlockState::Unclaimed {
                start = Some(i);
                break;
            }
        }
        if start.is_none() && wrap_around {
            for i in 0..origin {
                if states[i] == BlockState::Unclaimed {
                    start = Some(i);
                    break;
                }
            }
        }
        let start = start?;
        let claim = BlockState::InFlight {
            worker_id,
            provider_url: provider_url.to_string(),
            claimed_at_ms: now_ms,
        };
        states[start] = claim.clone();
        let mut end = start + 1;
        while end < self.block_count && end - start < cap {
            if states[end] == BlockState::Unclaimed {
                states[end] = claim.clone();
                end += 1;
            } else {
                break;
            }
        }
        Some((start, end))
    }

    pub fn transfer_suffix(
        &self,
        from_worker: i32,
        to_worker: i32,
        to_url: &str,
        split_block: usize,
        end_excl: usize,
        now_ms: i64,
    ) -> Option<(usize, usize)> {
        if split_block >= end_excl {
            return None;
        }
        let mut states = self.states.lock().unwrap();
        let mut actual_start: Option<usize> = None;
        let mut actual_end = split_block;
        let new_state = BlockState::InFlight {
            worker_id: to_worker,
            provider_url: to_url.to_string(),
            claimed_at_ms: now_ms,
        };
        for i in split_block..end_excl.min(self.block_count) {
            let transferable = match &states[i] {
                BlockState::Unclaimed => true,
                BlockState::InFlight { worker_id, .. } => *worker_id == from_worker,
                _ => false,
            };
            if transferable {
                if actual_start.is_none() {
                    actual_start = Some(i);
                }
                states[i] = new_state.clone();
                actual_end = i + 1;
            } else if actual_start.is_some() {
                break;
            }
        }
        actual_start.map(|s| (s, actual_end))
    }

    pub fn release_worker_blocks(&self, worker_id: i32, from: usize, to_excl: usize) {
        let mut states = self.states.lock().unwrap();
        let end = to_excl.min(self.block_count);
        for i in from.min(end)..end {
            if let BlockState::InFlight { worker_id: w, .. } = &states[i] {
                if *w == worker_id {
                    states[i] = BlockState::Unclaimed;
                }
            }
        }
    }

    /// Hash inline, CAS to Committing, positional write, mark Committed.
    /// Returns false if another worker won (bytes counted duplicate).
    pub fn try_commit_block(
        &self,
        writer: &mut dyn BlockWriter,
        block_index: usize,
        data: &[u8],
        worker_id: i32,
        provider_url: &str,
    ) -> Result<bool, String> {
        let expected = self.block_length(block_index);
        if data.len() != expected {
            return Err(format!(
                "Block {block_index} length mismatch: got {}, expected {expected}",
                data.len()
            ));
        }
        {
            let states = self.states.lock().unwrap();
            if matches!(states[block_index], BlockState::Committed { .. } | BlockState::Committing { .. }) {
                self.duplicate_bytes.fetch_add(data.len() as i64, Ordering::SeqCst);
                return Ok(false);
            }
        }
        let subtree = if self.compute_subtree_hashes {
            Some(compute_aligned_subtree_root(data, 0, data.len(), self.effective_subtree_height))
        } else {
            None
        };
        {
            let mut states = self.states.lock().unwrap();
            if matches!(states[block_index], BlockState::Committed { .. } | BlockState::Committing { .. }) {
                self.duplicate_bytes.fetch_add(data.len() as i64, Ordering::SeqCst);
                return Ok(false);
            }
            states[block_index] = BlockState::Committing {
                worker_id,
                provider_url: provider_url.to_string(),
            };
        }
        if let Err(e) = writer.write_at(self.block_offset(block_index), data) {
            let mut states = self.states.lock().unwrap();
            states[block_index] = BlockState::Unclaimed;
            return Err(e);
        }
        {
            let mut states = self.states.lock().unwrap();
            states[block_index] = BlockState::Committed {
                provider_url: provider_url.to_string(),
                subtree_hash: subtree,
            };
        }
        self.committed_bytes.fetch_add(data.len() as i64, Ordering::SeqCst);
        self.committed_blocks.fetch_add(1, Ordering::SeqCst);
        Ok(true)
    }

    pub fn record_dropped_partial(&self, bytes: i64) {
        if bytes > 0 {
            self.duplicate_bytes.fetch_add(bytes, Ordering::SeqCst);
        }
    }

    pub fn distinct_contributors(&self) -> Vec<String> {
        let states = self.states.lock().unwrap();
        let mut out: Vec<String> = Vec::new();
        for s in states.iter() {
            if let BlockState::Committed { provider_url, .. } = s {
                if !out.contains(provider_url) {
                    out.push(provider_url.clone());
                }
            }
        }
        out
    }

    pub fn reconstruct_piece_root(&self, expected_height: u32) -> Result<[u8; 32], String> {
        if !self.compute_subtree_hashes {
            return Err("Subtree hashes were not computed on this LogicalBlockMap".into());
        }
        if expected_height < self.effective_subtree_height {
            return Err(format!(
                "expectedTreeHeight ({expected_height}) < effectiveSubtreeHeight ({})",
                self.effective_subtree_height
            ));
        }
        let mut level: Vec<[u8; 32]> = Vec::with_capacity(self.block_count);
        {
            let states = self.states.lock().unwrap();
            for i in 0..self.block_count {
                match &states[i] {
                    BlockState::Committed { subtree_hash: Some(h), .. } => level.push(*h),
                    _ => return Err(format!("Cannot reconstruct piece root: block {i} is not Committed")),
                }
            }
        }
        let mut h = self.effective_subtree_height;
        while h < expected_height {
            let mut next = Vec::with_capacity((level.len() + 1) / 2);
            let mut i = 0;
            while i < level.len() {
                let left = level[i];
                let right = if i + 1 < level.len() { level[i + 1] } else { zero_tree_hash(h) };
                next.push(hash_pair(&left, &right));
                i += 2;
            }
            level = next;
            h += 1;
        }
        if level.len() != 1 {
            return Err("reconstruct did not converge to single root".into());
        }
        Ok(level[0])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use foc_core::piece_cid::{compute_piece_cid_v2, parse_piece_cid_v2};

    #[test]
    fn claim_split_commit_reconstruct() {
        // 4 blocks at shift 0 (127 B blocks) -> total 508
        let data: Vec<u8> = (0..508).map(|i| (i / 127) as u8).collect();
        let cid = compute_piece_cid_v2(&data);
        let parsed = parse_piece_cid_v2(&cid).unwrap();
        let map = LogicalBlockMap::new(508, 0, Some(parsed.tree_height), None).unwrap();
        assert_eq!(map.block_count, 4);
        assert_eq!(map.block_size, 127);
        let (s, e) = map.claim_unclaimed_run(1, "https://a", 2, 0, 0, true).unwrap();
        assert_eq!((s, e), (0, 2));
        let (s2, e2) = map.claim_unclaimed_run(2, "https://b", 10, 0, 0, true).unwrap();
        assert_eq!((s2, e2), (2, 4));
        // transfer suffix: move block 3 from worker 2 to worker 3
        let t = map.transfer_suffix(2, 3, "https://c", 3, 4, 0).unwrap();
        assert_eq!(t, (3, 4));

        let mut w = VecWriter(vec![0u8; 508]);
        for i in 0..4 {
            let off = map.block_offset(i) as usize;
            let len = map.block_length(i);
            let chunk = data[off..off + len].to_vec();
            assert!(map.try_commit_block(&mut w, i, &chunk, 1, "https://a").unwrap());
        }
        assert!(map.all_committed());
        assert_eq!(w.0, data);
        let root = map.reconstruct_piece_root(parsed.tree_height).unwrap();
        assert_eq!(root, parsed.expected_root);
        // duplicate commit counted
        let chunk = data[0..127].to_vec();
        assert!(!map.try_commit_block(&mut w, 0, &chunk, 9, "https://z").unwrap());
        assert_eq!(map.duplicate_bytes(), 127);
    }

    #[test]
    fn release_and_prefix() {
        let map = LogicalBlockMap::new(127 * 3, 0, Some(4), None).unwrap();
        let (s, e) = map.claim_unclaimed_run(1, "https://a", 3, 0, 0, true).unwrap();
        assert_eq!((s, e), (0, 3));
        map.release_worker_blocks(1, 1, 3);
        assert_eq!(map.state_of(0), BlockState::InFlight { worker_id: 1, provider_url: "https://a".into(), claimed_at_ms: 0 });
        assert_eq!(map.state_of(1), BlockState::Unclaimed);
        assert_eq!(map.contiguous_committed_prefix_bytes(), 0);
    }
}
