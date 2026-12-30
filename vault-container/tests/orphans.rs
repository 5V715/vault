// SPDX-License-Identifier: MIT

//! Removal of segments that no manifest lists: what it deletes, and that it never
//! deletes one that another writer's manifest may still list.

use std::collections::HashSet;
use std::future::pending;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::{oneshot, watch};
use vault_container::backend::{ContainerBackend, Etag, MemoryBackend, PutOutcome};
use vault_container::engine::Container;
use vault_container::replicate::{ReplicaId, ReplicaSet, ReplicaState};
use vault_container::{Error, RecoveryKey, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Op {
    SegmentPut,
    List,
    Manifest,
    Delete,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Fault {
    List,
    Delete,
    /// The manifest is not written.
    Manifest,
    /// The manifest is written, but its writer gets an error.
    ManifestAnswer,
    /// The manifest is written, but its writer gets `Conflict`, as when a proxy
    /// sends the request again because the first answer was lost.
    FalseConflict,
}

/// Memory backend that logs its writes and lists, fails them on request, and
/// holds one kind of them until released. As with the local backend, a held
/// operation goes on when its caller is dropped. Clones share everything.
#[derive(Clone)]
struct Probe {
    inner: MemoryBackend,
    log: Arc<Mutex<Vec<(Op, String)>>>,
    fault: Arc<Mutex<Option<Fault>>>,
    hold: Arc<Mutex<Option<Op>>>,
    /// How often [`Probe::release`] was called.
    released: Arc<watch::Sender<usize>>,
    /// Operations that were held, and those of them that have ended.
    held: Arc<watch::Sender<usize>>,
    ended: Arc<watch::Sender<usize>>,
}

async fn reaches(count: &watch::Sender<usize>, n: usize) {
    let mut count = count.subscribe();
    tokio::time::timeout(Duration::from_secs(10), count.wait_for(|c| *c >= n))
        .await
        .expect("did not happen")
        .unwrap();
}

impl Probe {
    fn new() -> Self {
        Self {
            inner: MemoryBackend::new(),
            log: Arc::default(),
            fault: Arc::default(),
            hold: Arc::default(),
            released: Arc::new(watch::Sender::new(0)),
            held: Arc::new(watch::Sender::new(0)),
            ended: Arc::new(watch::Sender::new(0)),
        }
    }

    async fn run<R: Send + 'static>(
        &self,
        op: Op,
        name: &str,
        work: impl Future<Output = R> + Send + 'static,
    ) -> R {
        self.log.lock().unwrap().push((op, name.to_owned()));
        if *self.hold.lock().unwrap() != Some(op) {
            return work.await;
        }
        let (mut released, ended) = (self.released.subscribe(), self.ended.clone());
        let before = *released.borrow();
        let task = tokio::spawn(async move {
            let _ = released.wait_for(|n| *n > before).await;
            let r = work.await;
            ended.send_modify(|n| *n += 1);
            r
        });
        self.held.send_modify(|n| *n += 1);
        task.await.unwrap()
    }

    fn hold(&self, op: Op) {
        *self.hold.lock().unwrap() = Some(op);
    }
    /// What is held stays so, but nothing that starts now.
    fn hold_no_more(&self) {
        *self.hold.lock().unwrap() = None;
    }
    fn release(&self) {
        self.hold_no_more();
        self.released.send_modify(|n| *n += 1);
    }
    fn fail(&self, fault: impl Into<Option<Fault>>) {
        *self.fault.lock().unwrap() = fault.into();
    }
    fn check(&self, fault: Fault) -> Result<()> {
        if *self.fault.lock().unwrap() == Some(fault) {
            return Err(Error::Io(format!("injected: {fault:?}")));
        }
        Ok(())
    }
    /// The operations since the last call.
    fn take_log(&self) -> Vec<(Op, String)> {
        std::mem::take(&mut *self.log.lock().unwrap())
    }
    fn take_ops(&self) -> Vec<Op> {
        self.take_log().into_iter().map(|(op, _)| op).collect()
    }
    async fn segments(&self) -> HashSet<String> {
        let names = self.inner.list("seg/").await.unwrap();
        names.into_iter().collect()
    }
    /// A segment that no manifest lists.
    async fn plant(&self, n: u8) -> String {
        let name = format!("seg/{}", format!("{n:02x}").repeat(16));
        let put = self.inner.put_if_absent(&name, b"orphan").await.unwrap();
        assert!(matches!(put, PutOutcome::Written(_)));
        name
    }
}

#[async_trait::async_trait]
impl ContainerBackend for Probe {
    async fn get(&self, name: &str) -> Result<Option<(Vec<u8>, Etag)>> {
        self.inner.get(name).await
    }
    async fn put_if_absent(&self, name: &str, data: &[u8]) -> Result<PutOutcome> {
        let (b, n, data) = (self.inner.clone(), name.to_owned(), data.to_vec());
        self.run(Op::SegmentPut, name, async move {
            b.put_if_absent(&n, &data).await
        })
        .await
    }
    async fn put_if_match(&self, name: &str, data: &[u8], etag: &Etag) -> Result<PutOutcome> {
        self.check(Fault::Manifest)?;
        let (b, n, data, etag) = (
            self.inner.clone(),
            name.to_owned(),
            data.to_vec(),
            etag.clone(),
        );
        let r = self
            .run(Op::Manifest, name, async move {
                b.put_if_match(&n, &data, &etag).await
            })
            .await;
        self.check(Fault::ManifestAnswer)?;
        if self.check(Fault::FalseConflict).is_err() {
            assert!(matches!(r, Ok(PutOutcome::Written(_))));
            return Ok(PutOutcome::Conflict);
        }
        r
    }
    async fn delete(&self, name: &str) -> Result<()> {
        let (b, n) = (self.inner.clone(), name.to_owned());
        let failed = self.check(Fault::Delete);
        self.run(Op::Delete, name, async move {
            failed?;
            b.delete(&n).await
        })
        .await
    }
    async fn list(&self, prefix: &str) -> Result<Vec<String>> {
        let (b, p) = (self.inner.clone(), prefix.to_owned());
        let failed = self.check(Fault::List);
        self.run(Op::List, prefix, async move {
            failed?;
            b.list(&p).await
        })
        .await
    }
}

/// A new container with keys `k0`.. in one segment each.
async fn vault(p: &Probe, commits: u8) -> (Container<Probe>, RecoveryKey) {
    let (mut c, rk) = Container::create(p.clone(), "test-app", "https://app.example")
        .await
        .unwrap();
    for i in 0..commits {
        put_commit(&mut c, &format!("k{i}")).await.unwrap();
    }
    p.take_log();
    (c, rk)
}

async fn put_commit(c: &mut Container<Probe>, key: &str) -> Result<u64> {
    c.put(key.as_bytes(), b"v").unwrap();
    c.commit().await
}

async fn open(p: &Probe, rk: &RecoveryKey) -> Container<Probe> {
    Container::open_with_recovery(p.clone(), rk, None)
        .await
        .expect("the vault opens")
        .0
}

fn listed(c: &Container<Probe>) -> HashSet<String> {
    let name = |id: &[u8; 16]| format!("seg/{}", data_encoding::HEXLOWER.encode(id));
    c.segment_ids().iter().map(name).collect()
}

/// The vault opens and holds exactly `keys`.
async fn expect_keys(p: &Probe, rk: &RecoveryKey, keys: &[&str]) {
    let c = open(p, rk).await;
    let got: Vec<_> = c.scan_prefix(b"").into_iter().map(|(k, _)| k).collect();
    let want: Vec<_> = keys.iter().map(|k| k.as_bytes().to_vec()).collect();
    assert_eq!(got, want);
}

/// Stops a compaction of `c` while it is at its first `op`.
async fn stop_compaction_at(p: &Probe, c: &mut Container<Probe>, op: Op) -> Option<u64> {
    let (tx, rx) = oneshot::channel::<()>();
    let held = *p.held.borrow();
    p.hold(op);
    let stop = async {
        let _ = rx.await;
    };
    let (done, ()) = tokio::join!(c.compact_unless(stop), async {
        reaches(&p.held, held + 1).await;
        tx.send(()).unwrap();
    });
    p.release();
    reaches(&p.ended, held + 1).await;
    done.unwrap()
}

#[tokio::test]
async fn orphans_of_an_abandoned_compaction_are_removed() {
    for by_compaction in [false, true] {
        let p = Probe::new();
        let (mut c, rk) = vault(&p, 3).await;
        // One leaves its new segment in flight, one leaves it complete.
        for op in [Op::SegmentPut, Op::List] {
            assert_eq!(stop_compaction_at(&p, &mut c, op).await, None);
        }
        drop(c);
        assert_eq!(p.segments().await.len(), 5);

        let mut c = open(&p, &rk).await;
        if by_compaction {
            c.compact().await.unwrap();
            expect_keys(&p, &rk, &["k0", "k1", "k2"]).await;
        } else {
            put_commit(&mut c, "k3").await.unwrap();
            c.remove_orphans(pending()).await;
            expect_keys(&p, &rk, &["k0", "k1", "k2", "k3"]).await;
        }
        assert_eq!(p.segments().await, listed(&c));
    }
}

/// The sequence that broke a vault with the list taken after the manifest write:
/// a second writer has stored its segment on top of the new manifest, and its own
/// manifest is still on the way.
#[tokio::test]
async fn second_writers_new_segment_survives() {
    for compaction in [false, true] {
        let p = Probe::new();
        let (mut a, rk) = vault(&p, 2).await;
        let orphan = p.plant(1).await;
        // The first commit of an opened container cleans up, `a` had its already.
        drop(a);
        a = open(&p, &rk).await;
        if compaction {
            a.put(b"k2", b"v").unwrap();
            a.compact_unless(pending()).await.unwrap().unwrap();
        } else {
            put_commit(&mut a, "k2").await.unwrap();
        }
        assert_eq!(p.take_ops(), [Op::SegmentPut, Op::List, Op::Manifest]);

        let mut b = open(&p, &rk).await;
        p.hold(Op::Manifest);
        let second = tokio::spawn(async move { put_commit(&mut b, "k3").await });
        reaches(&p.held, 1).await;
        a.remove_orphans(pending()).await;
        assert!(!p.segments().await.contains(&orphan), "cleaned up");
        p.release();
        second.await.unwrap().unwrap();
        expect_keys(&p, &rk, &["k0", "k1", "k2", "k3"]).await;
    }
}

/// The manifest write of a cancelled compaction may land at any later time. If
/// it lands after a clean-up that removed its segments, it is refused; if it
/// lands first, the clean-up does not happen.
#[tokio::test]
async fn late_manifest_after_a_cancel_is_never_broken() {
    for lands_first in [false, true] {
        let p = Probe::new();
        let (mut c, rk) = vault(&p, 3).await;
        let mut other = open(&p, &rk).await;
        p.hold(Op::Manifest);
        let compaction = tokio::spawn(async move { c.compact().await });
        reaches(&p.held, 1).await;
        compaction.abort();
        assert!(compaction.await.unwrap_err().is_cancelled());
        let late: HashSet<_> = &p.segments().await - &listed(&other);
        assert_eq!(late.len(), 1);

        if lands_first {
            p.release();
            reaches(&p.ended, 1).await;
            let r = put_commit(&mut other, "k3").await;
            assert!(matches!(r, Err(Error::Conflict)), "{r:?}");
            other.remove_orphans(pending()).await;
            expect_keys(&p, &rk, &["k0", "k1", "k2"]).await;
            other.reload().await.unwrap();
            other.commit().await.unwrap();
        } else {
            p.hold_no_more();
            put_commit(&mut other, "k3").await.unwrap();
            other.remove_orphans(pending()).await;
            assert!(!p.segments().await.is_superset(&late), "cleaned up");
            p.release();
            reaches(&p.ended, 1).await;
        }
        other.remove_orphans(pending()).await;
        expect_keys(&p, &rk, &["k0", "k1", "k2", "k3"]).await;
        assert_eq!(p.segments().await, listed(&other));
    }
}

/// Stopped or dropped at any of the deletes, the vault is complete, and the
/// next call goes on where this one ended.
#[tokio::test]
async fn cancel_during_the_deletes_keeps_the_vault() {
    for dropped in [false, true] {
        let p = Probe::new();
        let (mut c, rk) = vault(&p, 4).await;
        p.plant(1).await;
        c.compact_unless(pending()).await.unwrap().unwrap();
        for left in (1..=5).rev() {
            assert_eq!(p.segments().await.len(), left + 1);
            let n = *p.held.borrow() + 1;
            p.hold(Op::Delete);
            if dropped {
                tokio::select! {
                    () = c.remove_orphans(pending()) => panic!("nothing was held"),
                    () = reaches(&p.held, n) => {}
                }
            } else {
                c.remove_orphans(reaches(&p.held, n)).await;
            }
            // The delete in flight lands late.
            p.release();
            reaches(&p.ended, n).await;
            expect_keys(&p, &rk, &["k0", "k1", "k2", "k3"]).await;
            // Asked for again, which does no harm.
            assert!(c.remove_orphan().await);
        }
        assert!(!c.remove_orphan().await);
        assert_eq!(p.segments().await, listed(&c));
    }
}

#[tokio::test]
async fn nothing_is_deleted_after_conflict_or_error() {
    for compaction in [false, true] {
        for fault in [None, Some(Fault::Manifest), Some(Fault::ManifestAnswer)] {
            let p = Probe::new();
            let (first, rk) = vault(&p, 2).await;
            drop(first);
            p.plant(1).await;
            let mut c = open(&p, &rk).await;
            let mut keys = vec!["k0", "k1"];
            if fault.is_none() {
                put_commit(&mut open(&p, &rk).await, "other").await.unwrap();
                keys.push("other");
            }
            let mut want = p.segments().await;
            p.take_log();
            p.fail(fault);
            c.put(b"x", b"v").unwrap();
            let r = if compaction {
                c.compact().await
            } else {
                c.commit().await
            };
            p.fail(None);
            c.remove_orphans(pending()).await;
            let case = format!("{compaction} {fault:?}");
            match fault {
                None => assert!(matches!(r, Err(Error::Conflict)), "{case}: {r:?}"),
                Some(_) => assert!(matches!(r, Err(Error::Io(_))), "{case}: {r:?}"),
            }
            // Not even what this attempt wrote.
            let put = p.take_log().into_iter();
            want.extend(put.filter(|(op, _)| *op == Op::SegmentPut).map(|(_, n)| n));
            assert_eq!(want.len(), keys.len() + 2, "{case}");
            assert_eq!(p.segments().await, want, "{case}");
            if fault == Some(Fault::ManifestAnswer) {
                keys.push("x"); // it was written
            }
            expect_keys(&p, &rk, &keys).await;
        }
    }
}

/// `Conflict` does not prove that the manifest was not written. The vault stays
/// complete, and the next successful commit removes what is really unlisted.
#[tokio::test]
async fn a_landed_write_reported_as_conflict_keeps_the_vault() {
    for compaction in [false, true] {
        let p = Probe::new();
        let (mut c, rk) = vault(&p, 2).await;
        p.fail(Fault::FalseConflict);
        c.put(b"x", b"v").unwrap();
        let r = if compaction {
            c.compact().await
        } else {
            c.commit().await
        };
        p.fail(None);
        assert!(matches!(r, Err(Error::Conflict)), "{r:?}");
        c.remove_orphans(pending()).await;
        expect_keys(&p, &rk, &["k0", "k1", "x"]).await;

        // `c` had its first commit; the conflict makes the next one list again.
        p.plant(1).await;
        c.reload().await.unwrap();
        c.commit().await.unwrap();
        c.remove_orphans(pending()).await;
        assert_eq!(p.segments().await, listed(&c));
        expect_keys(&p, &rk, &["k0", "k1", "x"]).await;
    }
}

/// A commit that lost against another writer leaves its segment to the next one.
#[tokio::test]
async fn segments_of_a_real_conflict_go_with_the_next_commit() {
    let p = Probe::new();
    let (mut a, rk) = vault(&p, 1).await;
    put_commit(&mut open(&p, &rk).await, "b").await.unwrap();
    for _ in 0..2 {
        let r = put_commit(&mut a, "a").await;
        assert!(matches!(r, Err(Error::Conflict)), "{r:?}");
    }
    assert_eq!(p.segments().await.len(), 4);
    a.reload().await.unwrap();
    a.commit().await.unwrap();
    a.remove_orphans(pending()).await;
    assert_eq!(p.segments().await, listed(&a));
    expect_keys(&p, &rk, &["a", "b", "k0"]).await;
}

#[tokio::test]
async fn failed_list_or_delete_does_not_fail_the_commit() {
    for fault in [Fault::List, Fault::Delete] {
        let p = Probe::new();
        let (first, rk) = vault(&p, 2).await;
        drop(first);
        let orphan = p.plant(1).await;
        let mut c = open(&p, &rk).await;
        p.fail(fault);
        assert_eq!(put_commit(&mut c, "k2").await.unwrap(), 3);
        c.remove_orphans(pending()).await;
        assert_eq!(c.compact().await.unwrap(), 4);
        let left = p.segments().await;
        assert!(left.contains(&orphan), "{fault:?}");
        if fault == Fault::List {
            // The replaced segments are known without the list.
            assert_eq!(left, &listed(&c) | &HashSet::from([orphan]));
        }
        p.fail(None);
        expect_keys(&p, &rk, &["k0", "k1", "k2"]).await;
        // The next clean-up gets what is left.
        c.compact().await.unwrap();
        assert_eq!(p.segments().await, listed(&c), "{fault:?}");
    }
}

#[tokio::test]
async fn only_the_first_commit_lists() {
    let p = Probe::new();
    let (first, rk) = vault(&p, 1).await;
    drop(first);
    let mut c = open(&p, &rk).await;
    let lists = |p: &Probe| p.take_ops().iter().filter(|op| **op == Op::List).count();
    // Neither a commit of nothing nor a failed one is the first.
    c.commit().await.unwrap();
    assert_eq!(lists(&p), 0);
    p.fail(Fault::Manifest);
    assert!(put_commit(&mut c, "a").await.is_err());
    assert_eq!(lists(&p), 1);
    p.fail(None);
    put_commit(&mut c, "a").await.unwrap();
    assert_eq!(lists(&p), 1);
    for key in ["b", "c", "d"] {
        put_commit(&mut c, key).await.unwrap();
        c.remove_orphans(pending()).await;
    }
    assert_eq!(lists(&p), 0);
    // Every compaction does.
    for _ in 0..2 {
        c.compact().await.unwrap();
        assert_eq!(lists(&p), 1);
    }
}

/// A replicator writes segments under the ids they have on the vault, so there an
/// unlisted one may well be listed later.
#[tokio::test]
async fn replica_directory_is_never_cleaned() {
    let (p, replica) = (Probe::new(), Probe::new());
    let (first, rk) = vault(&p, 2).await;
    let key = first.crk().subkeys().manifest;
    drop(first);
    let mut set = ReplicaSet::new(
        Arc::new(p.clone()),
        vec![(ReplicaId("r".into()), Arc::new(replica.clone()))],
        ReplicaState::default(),
    );
    set.replicate_once(&key, |_: &ReplicaState| Ok(())).await;
    expect_keys(&replica, &rk, &["k0", "k1"]).await;
    replica.take_log();
    replica.plant(1).await;
    p.plant(1).await;
    let before = replica.segments().await;

    let mut c = open(&p, &rk).await;
    put_commit(&mut c, "k2").await.unwrap();
    c.remove_orphans(pending()).await;
    c.compact().await.unwrap();
    assert_eq!(p.segments().await, listed(&c), "the vault was cleaned");
    assert_eq!(replica.take_log(), []);
    assert_eq!(replica.segments().await, before);
}
