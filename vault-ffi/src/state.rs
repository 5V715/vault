// SPDX-License-Identifier: MIT
//! The opaque state blob Kotlin persists through [`HighWaterStore`]: the
//! container's anti-rollback high-water mark and the replication state
//! (per-replica marks). Not secret by itself (sequence numbers and manifest
//! hashes), but Kotlin seals it under K_bg so that it cannot be rolled back
//! or edited unnoticed.
//!
//! One [`StateCell`] per vault directory and factory ([`StateRegistry`]):
//! every handle of a vault shares it, so no handle can save an older view
//! over another's. Every save merges with what the store holds and only ever
//! raises marks. A save that fails (K_bg refuses while the phone is locked)
//! is kept in memory and retried with the next save, by
//! [`crate::VaultHandle::flush_state`] and by
//! [`crate::VaultFactory::flush_pending_states`] (the app calls it when the
//! phone is unlocked); the registry keeps such a cell alive after its
//! handles are gone.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Serialize};
use vault_container::engine::HighWater;
use vault_container::replicate::{ReplicaRecord, ReplicaState};

use crate::error::FfiError;
use crate::types::HighWaterStore;

/// Version byte in front of the postcard encoding.
const STATE_VERSION: u8 = 1;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Persisted {
    pub high_water: Option<HighWater>,
    pub replicas: ReplicaState,
}

/// The newer of two marks: the higher `seq`; on a tie `incoming`.
fn newer(base: Option<HighWater>, incoming: Option<HighWater>) -> Option<HighWater> {
    match (base, incoming) {
        (Some(b), Some(i)) if b.seq > i.seq => Some(b),
        (b, None) => b,
        (_, i) => i,
    }
}

/// `incoming` merged into `base` without lowering a mark: the newer
/// `last_seen` and `in_flight`, the later success; the rest (`adopt`,
/// `last_error`) is `incoming`'s, the more recent view.
fn merge_record(base: &ReplicaRecord, incoming: ReplicaRecord) -> ReplicaRecord {
    let last_seen = newer(base.last_seen, incoming.last_seen);
    // A write whose mark was seen since is no longer in flight.
    let in_flight = newer(base.in_flight, incoming.in_flight)
        .filter(|f| last_seen.is_none_or(|s| s.seq < f.seq || (s.seq == f.seq && s != *f)));
    ReplicaRecord {
        last_seen,
        in_flight,
        adopt: incoming.adopt,
        last_ok_at_ms: base.last_ok_at_ms.max(incoming.last_ok_at_ms),
        last_error: incoming.last_error,
    }
}

impl Persisted {
    pub(crate) fn encode(&self) -> Result<Vec<u8>, FfiError> {
        let mut out = vec![STATE_VERSION];
        let body = postcard::to_allocvec(self)
            .map_err(|_| FfiError::internal("cannot encode the vault state"))?;
        out.extend_from_slice(&body);
        Ok(out)
    }

    pub(crate) fn decode(bytes: &[u8]) -> Result<Self, FfiError> {
        match bytes.split_first() {
            Some((&STATE_VERSION, body)) => match postcard::take_from_bytes(body) {
                // Trailing bytes are damage too.
                Ok((p, [])) => Ok(p),
                _ => Err(FfiError::Storage {
                    detail: "the saved vault state is malformed".into(),
                }),
            },
            _ => Err(FfiError::Unsupported {
                detail: "unknown vault state version".into(),
            }),
        }
    }

    /// Raise the mark to `hw` unless that would move it backwards.
    pub(crate) fn raise(&mut self, hw: HighWater) {
        self.high_water = newer(self.high_water, Some(hw));
    }

    /// `incoming` merged into `self` (monotonic): no mark goes down and no
    /// replica's record is dropped.
    pub(crate) fn merged(&self, incoming: Persisted) -> Persisted {
        let mut replicas = self.replicas.replicas.clone();
        for (id, rec) in incoming.replicas.replicas {
            let merged = match replicas.get(&id) {
                Some(base) => merge_record(base, rec),
                None => rec,
            };
            replicas.insert(id, merged);
        }
        Persisted {
            high_water: newer(self.high_water, incoming.high_water),
            replicas: ReplicaState {
                replicas,
                restored_floor: newer(
                    self.replicas.restored_floor,
                    incoming.replicas.restored_floor,
                ),
            },
        }
    }
}

fn locked<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

struct Mem {
    state: Persisted,
    /// Bumped by every change; `saved` is the last version known saved.
    version: u64,
    saved: u64,
}

/// The persisted state of one vault and the Kotlin store behind it.
pub(crate) struct StateCell {
    store: Arc<dyn HighWaterStore>,
    mem: Mutex<Mem>,
    /// Serializes load-merge-save (and so makes a flush wait for a save in
    /// flight). Never held together with `mem` across a store call.
    io: Mutex<()>,
}

impl StateCell {
    /// The store's blob of an existing vault. Fails closed: no blob, or a
    /// blob without a high-water mark, is [`FfiError::HighWaterMissing`]
    /// (create and restore save the first mark before they return, so an
    /// existing vault always has one); a damaged blob is an error too.
    pub(crate) fn load_existing(store: &dyn HighWaterStore) -> Result<Persisted, FfiError> {
        let missing = || FfiError::HighWaterMissing {
            detail: "no saved high-water mark for this vault".into(),
        };
        let state = Persisted::decode(&store.load()?.ok_or_else(missing)?)?;
        if state.high_water.is_none() {
            return Err(missing());
        }
        Ok(state)
    }

    /// A cell whose `state` is not saved yet (create, restore).
    pub(crate) fn with(store: Arc<dyn HighWaterStore>, state: Persisted) -> Arc<Self> {
        Arc::new(Self {
            store,
            mem: Mutex::new(Mem {
                state,
                version: 1,
                saved: 0,
            }),
            io: Mutex::new(()),
        })
    }

    /// A cell for `state` as just loaded from `store`.
    fn loaded(store: Arc<dyn HighWaterStore>, state: Persisted) -> Arc<Self> {
        let cell = Self::with(store, state);
        locked(&cell.mem).saved = 1;
        cell
    }

    pub(crate) fn get(&self) -> Persisted {
        locked(&self.mem).state.clone()
    }

    /// Whether a change is not saved yet.
    pub(crate) fn is_dirty(&self) -> bool {
        let m = locked(&self.mem);
        m.version != m.saved
    }

    /// Apply `f` in memory only (cheap; the caller saves later): merged with
    /// the state before, so `f` can't lower a mark.
    pub(crate) fn apply(&self, f: impl FnOnce(&mut Persisted)) {
        let mut m = locked(&self.mem);
        let mut next = m.state.clone();
        f(&mut next);
        let merged = m.state.merged(next);
        if merged != m.state {
            m.state = merged;
            m.version += 1;
        }
    }

    /// Take in what the store said (a handle opened): memory keeps whatever
    /// is newer.
    fn absorb(&self, stored: Persisted) {
        let mut m = locked(&self.mem);
        m.state = stored.merged(m.state.clone());
    }

    /// Save unsaved changes: merged with what the store holds now, so marks
    /// another writer saved are never lowered. On failure the change stays
    /// in memory (dirty) for the next flush, and the error is returned. Waits
    /// for a save in flight. Blocking (the store is a Kotlin callback).
    pub(crate) fn flush(&self) -> Result<(), FfiError> {
        let _io = locked(&self.io);
        let (snapshot, version) = {
            let m = locked(&self.mem);
            if m.version == m.saved {
                return Ok(());
            }
            (m.state.clone(), m.version)
        };
        let merged = match self.store.load()? {
            Some(bytes) => Persisted::decode(&bytes)?.merged(snapshot),
            None => snapshot,
        };
        self.store.save(merged.encode()?)?;
        let mut m = locked(&self.mem);
        m.state = merged.merged(m.state.clone());
        m.saved = m.saved.max(version);
        Ok(())
    }

    /// [`Self::apply`] `f`, then [`Self::flush`].
    pub(crate) fn update(&self, f: impl FnOnce(&mut Persisted)) -> Result<(), FfiError> {
        self.apply(f);
        self.flush()
    }

    /// Save the state now (a new cell's first save).
    pub(crate) fn save(&self) -> Result<(), FfiError> {
        self.flush()
    }
}

/// The live [`StateCell`] of every vault directory a factory has open (or
/// with unsaved state): one per directory, shared by its handles.
#[derive(Default)]
pub(crate) struct StateRegistry {
    cells: Mutex<HashMap<PathBuf, Arc<StateCell>>>,
}

/// The registry key for `dir` (the same directory under another spelling is
/// the same vault).
pub(crate) fn key_of(dir: &Path) -> Result<PathBuf, FfiError> {
    std::fs::canonicalize(dir).map_err(FfiError::io)
}

impl StateRegistry {
    /// Drops cells nobody uses that have nothing left to save.
    fn prune(map: &mut HashMap<PathBuf, Arc<StateCell>>) {
        map.retain(|_, c| Arc::strong_count(c) > 1 || c.is_dirty());
    }

    /// The cell of the existing vault in `dir`: the store's blob is loaded
    /// and checked every time (fails closed, [`StateCell::load_existing`]),
    /// then merged into the live cell if there is one.
    pub(crate) fn open(
        &self,
        dir: &Path,
        store: Arc<dyn HighWaterStore>,
    ) -> Result<Arc<StateCell>, FfiError> {
        let key = key_of(dir)?;
        let stored = StateCell::load_existing(&*store)?;
        let mut map = locked(&self.cells);
        Self::prune(&mut map);
        if let Some(cell) = map.get(&key) {
            cell.absorb(stored);
            return Ok(cell.clone());
        }
        let cell = StateCell::loaded(store, stored);
        map.insert(key, cell.clone());
        Ok(cell)
    }

    /// A new vault's cell (create, restore) replaces anything known for `dir`.
    pub(crate) fn insert(&self, dir: &Path, cell: Arc<StateCell>) -> Result<(), FfiError> {
        let key = key_of(dir)?;
        let mut map = locked(&self.cells);
        Self::prune(&mut map);
        map.insert(key, cell);
        Ok(())
    }

    /// Cells with unsaved state. A vault directory that is gone (deleted)
    /// has nothing to save: its cell is dropped.
    pub(crate) fn dirty(&self) -> Vec<Arc<StateCell>> {
        let mut map = locked(&self.cells);
        map.retain(|dir, c| !c.is_dirty() || dir.join("header").exists());
        Self::prune(&mut map);
        map.values().filter(|c| c.is_dirty()).cloned().collect()
    }
}
