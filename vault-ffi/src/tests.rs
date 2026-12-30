// SPDX-License-Identifier: MIT
//! Host tests: the FFI surface driven from Rust (standing in for Kotlin),
//! against real container directories, an in-process relay and a browser
//! stand-in (`vault-client` native).

use std::cell::RefCell;
use std::net::SocketAddr;
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::net::TcpListener;
use tokio::sync::{mpsc, oneshot, watch};
use vault_client::native::{TokioClock, TokioFactory};
use vault_client::{CloseReason, SessionCallbacks, SessionState, SystemRng, VaultSession};
use vault_container::backend::{ContainerBackend, Etag, LocalBackend, PutOutcome};
use vault_container::engine::{Container, HighWater};
use vault_container::{Crk, RecoveryKey};
use vault_server::ServerError;

use crate::state::Persisted;
use crate::*;

const APP: &str = "test-app";
const ORIGIN: &str = "https://app.example";
const T: Duration = Duration::from_secs(10);

// ---------- Kotlin stand-ins ----------

#[derive(Default)]
struct MemStore {
    blob: Mutex<Option<Vec<u8>>>,
    saves: AtomicUsize,
}

impl HighWaterStore for MemStore {
    fn load(&self) -> Result<Option<Vec<u8>>, FfiError> {
        Ok(self.blob.lock().unwrap().clone())
    }
    fn save(&self, state: Vec<u8>) -> Result<(), FfiError> {
        *self.blob.lock().unwrap() = Some(state);
        self.saves.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

impl MemStore {
    fn state(&self) -> Persisted {
        Persisted::decode(self.blob.lock().unwrap().as_ref().expect("saved")).unwrap()
    }
    fn seq(&self) -> Option<u64> {
        self.blob
            .lock()
            .unwrap()
            .as_ref()
            .and_then(|b| Persisted::decode(b).ok())
            .and_then(|p| p.high_water)
            .map(|h| h.seq)
    }
}

fn store() -> Arc<MemStore> {
    Arc::new(MemStore::default())
}

enum Mode {
    Approve(Vec<u8>),
    Deny,
    Hang,
    /// Kotlin threw (an exception or a cancellation).
    Throw,
    /// The implementation panicked.
    Panic,
}

struct TestApprover {
    mode: Mutex<Mode>,
    requests: Mutex<Vec<ApprovalRequestFfi>>,
}

impl TestApprover {
    fn new(mode: Mode) -> Arc<Self> {
        Arc::new(Self {
            mode: Mutex::new(mode),
            requests: Mutex::default(),
        })
    }
    fn requests(&self) -> Vec<ApprovalRequestFfi> {
        self.requests.lock().unwrap().clone()
    }
}

#[async_trait::async_trait]
impl ApproverCallback for TestApprover {
    async fn approve(&self, request: ApprovalRequestFfi) -> Result<ApprovalFfi, FfiError> {
        self.requests.lock().unwrap().push(request);
        let answer = match &*self.mode.lock().unwrap() {
            Mode::Approve(crk) => Some(Ok(ApprovalFfi::Approve { crk: crk.clone() })),
            Mode::Deny => Some(Ok(ApprovalFfi::Deny)),
            Mode::Throw => Some(Err(FfiError::Callback {
                detail: "kotlin threw".into(),
            })),
            Mode::Panic => panic!("approver bug"),
            Mode::Hang => None,
        };
        match answer {
            Some(a) => a,
            None => std::future::pending().await,
        }
    }
}

#[derive(Default)]
struct TestListener {
    events: Mutex<Vec<(u64, SessionStateFfi)>>,
    /// Record, then fail like a throwing Kotlin listener.
    fail: bool,
}

impl SessionListener for TestListener {
    fn on_state(&self, session_id: u64, state: SessionStateFfi) -> Result<(), FfiError> {
        self.events.lock().unwrap().push((session_id, state));
        if self.fail {
            return Err(FfiError::Callback {
                detail: "listener threw".into(),
            });
        }
        Ok(())
    }
}

impl TestListener {
    fn events(&self) -> Vec<(u64, SessionStateFfi)> {
        self.events.lock().unwrap().clone()
    }
    fn ended(&self) -> Option<EndReasonFfi> {
        self.events().into_iter().find_map(|(_, s)| match s {
            SessionStateFfi::Ended { reason } => Some(reason),
            _ => None,
        })
    }
}

// ---------- helpers ----------

fn config() -> FactoryConfig {
    FactoryConfig {
        extra_ca_pem: None,
        approval_timeout_secs: 10,
        idle_timeout_secs: None,
    }
}

fn factory() -> Arc<VaultFactory> {
    VaultFactory::new(config()).unwrap()
}

fn path_str(p: &Path) -> String {
    p.to_str().unwrap().to_string()
}

async fn create(f: &VaultFactory, dir: &Path, st: &Arc<MemStore>) -> CreatedVault {
    f.create(path_str(dir), APP.into(), ORIGIN.into(), st.clone())
        .await
        .unwrap()
}

/// Wait (real time) until `cond` holds; panics after `T`.
async fn eventually(what: &str, mut cond: impl FnMut() -> bool) {
    let start = std::time::Instant::now();
    while !cond() {
        assert!(start.elapsed() < T, "timeout: {what}");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// Write `k = v` straight into the container in `dir` and commit.
async fn commit_direct(dir: &Path, crk: &[u8], k: &[u8], v: &[u8]) -> HighWater {
    let b = LocalBackend::open(dir).await.unwrap();
    let mut c = Container::open_with_crk(b, Crk::from_slice(crk).unwrap(), None)
        .await
        .unwrap();
    c.put(k, v).unwrap();
    c.commit().await.unwrap();
    c.high_water()
}

struct Relay {
    addr: SocketAddr,
    mailboxes: vault_mailbox::Mailboxes,
    _stop: oneshot::Sender<()>,
}

async fn relay_with(tls: Option<Arc<rustls::ServerConfig>>) -> Relay {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let (tx, rx) = oneshot::channel::<()>();
    let mailboxes = vault_mailbox::Mailboxes::new(vault_mailbox::MailboxConfig::default());
    tokio::spawn(vault_mailbox::serve_tls(
        l,
        mailboxes.clone(),
        tls,
        async move {
            let _ = rx.await;
        },
    ));
    Relay {
        addr,
        mailboxes,
        _stop: tx,
    }
}

async fn relay() -> Relay {
    relay_with(None).await
}

/// What the browser stand-in reported.
#[derive(Clone, Default)]
struct Seen {
    states: Rc<RefCell<Vec<SessionState>>>,
    sas: Rc<RefCell<Option<String>>>,
}

impl Seen {
    fn has(&self, s: &SessionState) -> bool {
        self.states.borrow().contains(s)
    }
    fn closed(&self) -> Option<CloseReason> {
        self.states.borrow().iter().find_map(|s| match s {
            SessionState::Closed(r) => Some(r.clone()),
            _ => None,
        })
    }
}

/// The browser stand-in pairs through `relay` and the vault scans its QR via
/// `handle.serve_offer`. Must run inside a `LocalSet`.
async fn pair(
    relay: &Relay,
    handle: &Arc<VaultHandle>,
    approver: Arc<dyn ApproverCallback>,
    listener: Arc<TestListener>,
) -> (VaultSession, Seen, Result<SessionInfo, FfiError>) {
    pair_with(relay, handle, approver, listener, None).await
}

/// [`pair`] with a cancel token for `serve_offer`.
async fn pair_with(
    relay: &Relay,
    handle: &Arc<VaultHandle>,
    approver: Arc<dyn ApproverCallback>,
    listener: Arc<TestListener>,
    cancel: Option<Arc<CancelToken>>,
) -> (VaultSession, Seen, Result<SessionInfo, FfiError>) {
    let seen = Seen::default();
    let (qr_tx, mut qr_rx) = mpsc::unbounded_channel::<String>();
    let cb = {
        let states = seen.states.clone();
        let sas = seen.sas.clone();
        SessionCallbacks::new(
            Rc::new(move |qr: &str| {
                let _ = qr_tx.send(qr.to_string());
            }),
            Rc::new(move |s: &str| *sas.borrow_mut() = Some(s.to_string())),
            Rc::new(move |s| states.borrow_mut().push(s)),
        )
    };
    let (session, fut) = VaultSession::pair(
        TokioFactory,
        TokioClock,
        &SystemRng,
        &format!("http://{}", relay.addr),
        APP,
        ORIGIN,
        "Test Browser",
        cb,
    )
    .unwrap();
    tokio::task::spawn_local(fut);
    let qr = tokio::time::timeout(T, qr_rx.recv())
        .await
        .unwrap()
        .unwrap();
    let info = handle
        .clone()
        .serve_offer(qr, approver, listener, cancel)
        .await;
    (session, seen, info)
}

/// The user clicks "Codes match" in the browser once the code is shown.
async fn confirm_and_wait_active(session: &VaultSession, seen: &Seen) {
    let s = seen.clone();
    eventually("sas shown", move || s.sas.borrow().is_some()).await;
    session.confirm_sas().unwrap();
    let s = seen.clone();
    eventually("active", move || s.has(&SessionState::Active)).await;
}

async fn wait_closed(seen: &Seen) -> CloseReason {
    let s = seen.clone();
    eventually("browser closed", move || s.closed().is_some()).await;
    seen.closed().unwrap()
}

async fn wait_ended(l: &TestListener) -> EndReasonFfi {
    eventually("session ended", || l.ended().is_some()).await;
    l.ended().unwrap()
}

// ---------- tests ----------

#[tokio::test(flavor = "multi_thread")]
async fn create_open_roundtrip() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    assert_eq!(c.crk.len(), 32);
    assert_eq!(c.manifest_key.len(), 32);
    let rk = RecoveryKey::parse(&c.recovery_key).unwrap();
    // The exported keys belong together and to this container.
    let crk = Crk::from_slice(&c.crk).unwrap();
    assert_eq!(crk.subkeys().manifest[..], c.manifest_key[..]);
    let b = LocalBackend::open(&dir).await.unwrap();
    let (_, crk2) = Container::open_with_recovery(b, &rk, None).await.unwrap();
    assert_eq!(crk2.to_bytes()[..], c.crk[..]);

    let h = c.handle;
    assert!(!h.is_locked());
    assert_eq!(
        h.binding(),
        BindingInfo {
            app_id: APP.into(),
            origin: ORIGIN.into()
        }
    );
    let s = h.clone().stats().await.unwrap();
    assert_eq!((s.locked, s.seq, s.segments), (false, Some(0), Some(0)));
    assert_eq!(
        st.seq(),
        Some(0),
        "initial mark saved before create returns"
    );
    drop(h);

    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    assert!(h.is_locked());
    assert_eq!(h.binding().app_id, APP);
    let s = h.clone().stats().await.unwrap();
    assert_eq!((s.locked, s.seq, s.segments), (true, Some(0), None));

    // Create refuses a non-empty directory and leaves an invalid one uncreated.
    let again = f
        .create(path_str(&dir), APP.into(), ORIGIN.into(), store())
        .await;
    assert!(
        matches!(again, Err(FfiError::AlreadyExists { .. })),
        "{again:?}"
    );
    let bad = tmp.path().join("bad");
    let r = f
        .create(path_str(&bad), "Bad App".into(), ORIGIN.into(), store())
        .await;
    assert!(matches!(r, Err(FfiError::InvalidInput { .. })), "{r:?}");
    assert!(!bad.exists());
    // Opening looks without creating.
    let missing = tmp.path().join("missing");
    let r = f.open(path_str(&missing), store()).await;
    assert!(matches!(r, Err(FfiError::NotFound { .. })), "{r:?}");
    assert!(!missing.exists());
}

#[tokio::test(flavor = "multi_thread")]
async fn serve_and_approve_via_callback() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let crk = c.crk.clone();
    let h = c.handle;
    h.clone().lock().await;
    assert!(h.is_locked());
    let relay = relay().await;

    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let approver = TestApprover::new(Mode::Approve(crk.clone()));
            let listener = Arc::new(TestListener::default());
            let (session, seen, info) = pair(&relay, &h, approver.clone(), listener.clone()).await;
            let info = info.unwrap();
            confirm_and_wait_active(&session, &seen).await;
            assert_eq!(seen.sas.borrow().as_deref(), Some(info.sas.as_str()));
            let reqs = approver.requests();
            assert_eq!(
                reqs,
                vec![ApprovalRequestFfi {
                    app_id: APP.into(),
                    origin: ORIGIN.into(),
                    relay_host: relay.addr.to_string(),
                    device_name: "Test Browser".into(),
                    sas: info.sas.clone(),
                    mailbox_taken: false,
                }]
            );
            eventually("listener active", || {
                listener.events() == vec![(info.session_id, SessionStateFfi::Active)]
            })
            .await;
            assert!(!h.is_locked(), "the approval unlocked the vault");
            assert_eq!(h.active_session(), Some(info.session_id));

            let b = session.backend().unwrap();
            b.put(b"k", b"v").await.unwrap();
            b.flush_commit().await.unwrap();
            eventually("high-water saved", || st.seq() == Some(1)).await;
            assert_eq!(h.clone().stats().await.unwrap().seq, Some(1));

            session.lock().await;
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::Closed);
        })
        .await;

    // Lock, reopen from disk and read back through a new approved session.
    h.clone().lock().await;
    drop(h);
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    assert!(h.is_locked());
    local
        .run_until(async {
            let approver = TestApprover::new(Mode::Approve(crk.clone()));
            let listener = Arc::new(TestListener::default());
            let (session, seen, info) = pair(&relay, &h, approver, listener).await;
            info.unwrap();
            confirm_and_wait_active(&session, &seen).await;
            let b = session.backend().unwrap();
            assert_eq!(b.get(b"k").await.unwrap().as_deref(), Some(&b"v"[..]));
            session.lock().await;
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn approve_requires_crk_unwrap() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let st = store();
    let c = create(&f, &tmp.path().join("v"), &st).await;
    let h = c.handle;
    let relay = relay().await;
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            // Unlocked vault: an approval with another key is a denial.
            for wrong in [vec![7u8; 32], vec![1u8; 31], Vec::new()] {
                let listener = Arc::new(TestListener::default());
                let (session, seen, info) = pair(
                    &relay,
                    &h,
                    TestApprover::new(Mode::Approve(wrong)),
                    listener.clone(),
                )
                .await;
                info.unwrap();
                session.confirm_sas().ok();
                assert_eq!(wait_ended(&listener).await, EndReasonFfi::Denied);
                assert_eq!(wait_closed(&seen).await, CloseReason::Denied);
                assert!(!seen.has(&SessionState::Active));
            }
            // Locked vault: the wrong key does not open it.
            h.clone().lock().await;
            let listener = Arc::new(TestListener::default());
            let (_session, seen, info) = pair(
                &relay,
                &h,
                TestApprover::new(Mode::Approve(vec![7u8; 32])),
                listener.clone(),
            )
            .await;
            info.unwrap();
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::UnlockFailed);
            assert_eq!(wait_closed(&seen).await, CloseReason::Denied);
            assert!(h.is_locked());
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn approver_deny_and_timeout() {
    let tmp = tempfile::tempdir().unwrap();
    let f = VaultFactory::new(FactoryConfig {
        approval_timeout_secs: 1,
        ..config()
    })
    .unwrap();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let h = c.handle;
    h.clone().lock().await;
    let relay = relay().await;
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let listener = Arc::new(TestListener::default());
            let (_s, seen, info) =
                pair(&relay, &h, TestApprover::new(Mode::Deny), listener.clone()).await;
            info.unwrap();
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::Denied);
            assert_eq!(wait_closed(&seen).await, CloseReason::Denied);

            let listener = Arc::new(TestListener::default());
            let approver = TestApprover::new(Mode::Hang);
            let (_s, _seen, info) = pair(&relay, &h, approver.clone(), listener.clone()).await;
            info.unwrap();
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::ApprovalTimeout);
            assert_eq!(approver.requests().len(), 1);
            assert!(h.is_locked());
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn mailbox_taken_forces_deny() {
    use futures::StreamExt as _;
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let crk = c.crk.clone();
    let h = c.handle;
    h.clone().lock().await;
    let relay = relay().await;
    let keys = vault_proto::noise::PairKeys::generate(
        format!("http://{}", relay.addr),
        [5; 16],
        APP.into(),
        ORIGIN.into(),
    )
    .unwrap();
    let qr = keys.offer().to_qr().unwrap();
    // Two parties already hold the mailbox.
    let url = format!("ws://{}/mailbox/{}", relay.addr, "05".repeat(16));
    let (mut a, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
    let (mut b, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
    let approver = TestApprover::new(Mode::Approve(crk));
    let listener = Arc::new(TestListener::default());
    let r = h
        .clone()
        .serve_offer(qr, approver.clone(), listener.clone(), None)
        .await;
    assert!(matches!(r, Err(FfiError::MailboxTaken { .. })), "{r:?}");
    let reqs = approver.requests();
    assert_eq!(reqs.len(), 1);
    assert!(reqs[0].mailbox_taken);
    assert_eq!(
        (reqs[0].sas.as_str(), reqs[0].device_name.as_str()),
        ("", "")
    );
    assert!(
        h.is_locked(),
        "an approval of a taken mailbox unlocks nothing"
    );
    assert_eq!(h.secret_buffers(), (0, 1), "the CRK copy was dropped");
    assert!(listener.events().is_empty());
    let _ = (a.next(), b.next());
    drop((a, b));
}

#[tokio::test(flavor = "multi_thread")]
async fn crk_zeroized_after_approval() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let crk = c.crk.clone();
    let h = c.handle;
    h.clone().lock().await;
    let relay = relay().await;
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let listener = Arc::new(TestListener::default());
            let (session, seen, info) = pair(
                &relay,
                &h,
                TestApprover::new(Mode::Approve(crk.clone())),
                listener.clone(),
            )
            .await;
            info.unwrap();
            confirm_and_wait_active(&session, &seen).await;
            assert!(!h.is_locked());
            // The copy Rust made of the Kotlin bytes (a `Zeroizing` buffer,
            // wiped on drop) is gone once the session is active.
            assert_eq!(h.secret_buffers(), (0, 1));
            session.lock().await;
            wait_ended(&listener).await;
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn manifest_key_export_for_background() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let h = c.handle;
    assert_eq!(
        h.clone().export_manifest_key().await.unwrap(),
        c.manifest_key
    );
    h.clone().lock().await;
    let r = h.clone().export_manifest_key().await;
    assert!(matches!(r, Err(FfiError::Locked { .. })), "{r:?}");
    drop(h);
    let h = f.open(path_str(&dir), st).await.unwrap();
    let r = h.clone().export_manifest_key().await;
    assert!(matches!(r, Err(FfiError::Locked { .. })), "{r:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn replicate_with_manifest_key_only() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let rep = tmp.path().join("replica");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let mk = c.manifest_key.clone();
    drop(c.handle);
    commit_direct(&dir, &c.crk, b"k", b"v").await;

    // Background job: a locked handle and only the manifest key.
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    assert!(h.is_locked());
    let target = || NamedReplica {
        id: "r1".into(),
        target: ReplicaTarget::Local {
            path: path_str(&rep),
        },
    };
    let res = h
        .clone()
        .replicate(mk.clone(), vec![target()], None)
        .await
        .unwrap();
    assert_eq!(res.len(), 1);
    assert_eq!(res[0].id, "r1");
    assert_eq!(
        res[0].outcome,
        ReplicaOutcomeFfi::Synced {
            seq: 1,
            uploaded: 1,
            deleted: 0
        }
    );
    assert!(rep.join("header").exists() && rep.join("manifest").exists());
    let saved = st.state();
    let mark = saved.replicas.replicas[&vault_container::replicate::ReplicaId("r1".into())]
        .last_seen
        .unwrap();
    assert_eq!(mark.seq, 1);
    assert!(
        h.clone()
            .stats()
            .await
            .unwrap()
            .last_replication_ms
            .is_some()
    );
    assert!(h.is_locked(), "replication does not unlock");

    // Idempotent.
    let res = h
        .clone()
        .replicate(mk.clone(), vec![target()], None)
        .await
        .unwrap();
    assert_eq!(
        res[0].outcome,
        ReplicaOutcomeFfi::Synced {
            seq: 1,
            uploaded: 0,
            deleted: 0
        }
    );
    // A wrong key or a malformed one is refused before any replica is touched.
    let r = h.clone().replicate(vec![9; 32], vec![target()], None).await;
    assert!(matches!(r, Err(FfiError::WrongKey { .. })), "{r:?}");
    let r = h
        .clone()
        .replicate(mk[..31].to_vec(), vec![target()], None)
        .await;
    assert!(matches!(r, Err(FfiError::InvalidInput { .. })), "{r:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn restore_from_local_replica() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let rep = tmp.path().join("replica");
    let f = factory();
    let st0 = store();
    let c = create(&f, &dir, &st0).await;
    drop(c.handle);
    commit_direct(&dir, &c.crk, b"k", b"v").await;
    let h = f.open(path_str(&dir), st0).await.unwrap();
    let source = || ReplicaTarget::Local {
        path: path_str(&rep),
    };
    h.clone()
        .replicate(
            c.manifest_key.clone(),
            vec![NamedReplica {
                id: "r1".into(),
                target: source(),
            }],
            None,
        )
        .await
        .unwrap();

    let phone2 = tmp.path().join("phone2");
    std::fs::create_dir(&phone2).unwrap();
    let new_dir = phone2.join("v");
    let entries = || std::fs::read_dir(&phone2).unwrap().count();

    // Failures leave nothing behind.
    let other = RecoveryKey::generate().to_display().to_string();
    let r = f
        .restore(
            path_str(&new_dir),
            source(),
            "r1".into(),
            other,
            store(),
            None,
        )
        .await;
    assert!(matches!(r, Err(FfiError::WrongKey { .. })), "{r:?}");
    let mut typo = c.recovery_key.clone();
    typo.replace_range(0..1, if typo.starts_with('A') { "B" } else { "A" });
    let r = f
        .restore(
            path_str(&new_dir),
            source(),
            "r1".into(),
            typo,
            store(),
            None,
        )
        .await;
    assert!(matches!(r, Err(FfiError::RecoveryKeyTypo { .. })), "{r:?}");
    assert_eq!(entries(), 0, "no staging or target directory left");

    let st = store();
    let r = f
        .restore(
            path_str(&new_dir),
            source(),
            "r1".into(),
            c.recovery_key.clone(),
            st.clone(),
            None,
        )
        .await
        .unwrap();
    assert_eq!(r.seq, 1);
    assert_eq!(entries(), 1, "only the vault directory");
    let h2 = r.handle;
    assert!(!h2.is_locked());
    assert_eq!(h2.binding().origin, ORIGIN);
    assert_eq!(h2.clone().stats().await.unwrap().seq, Some(1));
    assert_eq!(st.seq(), Some(1), "restored mark saved");
    assert!(
        st.state()
            .replicas
            .replicas
            .contains_key(&vault_container::replicate::ReplicaId("r1".into())),
        "the source is a known replica"
    );
    // The keys for the new phone's Keystore: the same vault.
    assert_eq!(
        h2.clone().export_manifest_key().await.unwrap(),
        c.manifest_key
    );
    let crk = f
        .rewrap_with_recovery_key(path_str(&new_dir), c.recovery_key.clone(), st.clone())
        .await
        .unwrap();
    assert_eq!(crk, c.crk);
    // The data came along.
    drop(h2);
    let b = LocalBackend::open(&new_dir).await.unwrap();
    let rc = Container::open_with_crk(b, Crk::from_slice(&crk).unwrap(), None)
        .await
        .unwrap();
    assert_eq!(rc.get(b"k").as_deref(), Some(&b"v"[..]));

    // A non-empty target is refused.
    let r = f
        .restore(
            path_str(&new_dir),
            source(),
            "r1".into(),
            c.recovery_key,
            store(),
            None,
        )
        .await;
    assert!(matches!(r, Err(FfiError::AlreadyExists { .. })), "{r:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn rewrap_with_recovery_key() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    drop(c.handle);
    let hw = commit_direct(&dir, &c.crk, b"k", b"v").await;

    let crk = f
        .rewrap_with_recovery_key(path_str(&dir), c.recovery_key.clone(), st.clone())
        .await
        .unwrap();
    assert_eq!(crk, c.crk, "a fresh copy of the same CRK");
    assert_eq!(
        st.state().high_water,
        Some(hw),
        "mark raised to the opened manifest"
    );

    // The saved floor is enforced: a mark ahead of the container is a rollback.
    let ahead = store();
    ahead
        .save(
            Persisted {
                high_water: Some(HighWater {
                    seq: 99,
                    hash: [0; 32],
                }),
                ..Persisted::default()
            }
            .encode()
            .unwrap(),
        )
        .unwrap();
    let r = f
        .rewrap_with_recovery_key(path_str(&dir), c.recovery_key.clone(), ahead)
        .await;
    assert!(matches!(r, Err(FfiError::Rollback { .. })), "{r:?}");
    let r = f
        .rewrap_with_recovery_key(path_str(&dir), "not a key".into(), st.clone())
        .await;
    assert!(r.is_err());
    let r = f
        .rewrap_with_recovery_key(path_str(&tmp.path().join("none")), c.recovery_key, st)
        .await;
    assert!(matches!(r, Err(FfiError::NotFound { .. })), "{r:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn compact_with_crk_unlocks_only_for_the_compaction() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let crk = c.crk.clone();
    c.handle.clone().lock().await;
    drop(c);
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    assert!(h.is_locked());
    let before = st.seq().unwrap();

    // Another key, or a malformed one: refused, still locked.
    let wrong = h.clone().compact_with_crk(vec![7u8; 32], None).await;
    assert!(matches!(wrong, Err(FfiError::WrongKey { .. })), "{wrong:?}");
    let short = h.clone().compact_with_crk(vec![1u8; 31], None).await;
    assert!(
        matches!(short, Err(FfiError::InvalidInput { .. })),
        "{short:?}"
    );
    assert!(h.is_locked());

    // The right CRK: compacted, the new mark saved, and locked again.
    let seq = h.clone().compact_with_crk(crk, None).await.unwrap();
    assert!(seq > before, "{seq} > {before}");
    assert!(h.is_locked());
    eventually("mark saved", || st.seq() == Some(seq)).await;
    assert!(h.clone().stats().await.unwrap().locked);
}

#[tokio::test(flavor = "multi_thread")]
async fn idle_timeout_set_later_applies_to_new_handles() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let crk = c.crk.clone();
    c.handle.clone().lock().await;
    drop(c);
    // Set after the factory was built: a handle opened now uses it.
    f.set_idle_timeout_secs(Some(1));
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    let relay = relay().await;
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let listener = Arc::new(TestListener::default());
            let (session, seen, info) = pair(
                &relay,
                &h,
                TestApprover::new(Mode::Approve(crk)),
                listener.clone(),
            )
            .await;
            info.unwrap();
            confirm_and_wait_active(&session, &seen).await;
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::IdleTimeout);
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn errors_map_to_ffi_enum() {
    use vault_container::Error as E;
    fn kind(e: &FfiError) -> &'static str {
        match e {
            FfiError::InvalidInput { .. } => "InvalidInput",
            FfiError::NotFound { .. } => "NotFound",
            FfiError::AlreadyExists { .. } => "AlreadyExists",
            FfiError::Locked { .. } => "Locked",
            FfiError::Busy { .. } => "Busy",
            FfiError::RecoveryKeyTypo { .. } => "RecoveryKeyTypo",
            FfiError::WrongKey { .. } => "WrongKey",
            FfiError::Rollback { .. } => "Rollback",
            FfiError::Diverged { .. } => "Diverged",
            FfiError::HighWaterMissing { .. } => "HighWaterMissing",
            FfiError::RollbackDetected { .. } => "RollbackDetected",
            FfiError::BadOffer { .. } => "BadOffer",
            FfiError::Relay { .. } => "Relay",
            FfiError::Tls { .. } => "Tls",
            FfiError::MailboxTaken { .. } => "MailboxTaken",
            FfiError::Timeout { .. } => "Timeout",
            FfiError::Storage { .. } => "Storage",
            FfiError::Unsupported { .. } => "Unsupported",
            FfiError::Callback { .. } => "Callback",
            FfiError::Cancelled { .. } => "Cancelled",
            FfiError::Internal { .. } => "Internal",
        }
    }
    let cases: Vec<(FfiError, &str)> = vec![
        (E::RecoveryKeyTypo.into(), "RecoveryKeyTypo"),
        (E::Crypto.into(), "WrongKey"),
        (E::BadSecrets.into(), "WrongKey"),
        (E::Rollback.into(), "Rollback"),
        (E::DivergedReplicas(vec!["a".into()]).into(), "Diverged"),
        (E::InvalidBinding("x".into()).into(), "InvalidInput"),
        (E::Conflict.into(), "AlreadyExists"),
        (E::PreV1Container.into(), "Unsupported"),
        (E::UnsupportedFormatVersion(9).into(), "Unsupported"),
        (E::IncompleteCreate.into(), "Storage"),
        (E::Io("disk".into()).into(), "Storage"),
        (E::Format("bad".into()).into(), "Storage"),
        (ServerError::MailboxTaken.into(), "MailboxTaken"),
        (ServerError::BadOffer.into(), "BadOffer"),
        (ServerError::Relay("connect failed".into()).into(), "Relay"),
        (ServerError::Handshake.into(), "Relay"),
        (ServerError::Tls("bad pem").into(), "Tls"),
        (ServerError::Timeout.into(), "Timeout"),
        (ServerError::Rng.into(), "Internal"),
        (ServerError::Container(E::Rollback).into(), "Rollback"),
        (
            uniffi::UnexpectedUniFFICallbackError::new("kotlin threw").into(),
            "Callback",
        ),
    ];
    for (e, want) in &cases {
        assert_eq!(kind(e), *want, "{e:?}");
    }

    // End to end, and no secret in any message.
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let h = c.handle;
    let r = f.parse_offer("vault-pair:v1:@@@".into());
    assert!(matches!(r, Err(FfiError::BadOffer { .. })), "{r:?}");
    let r = f.parse_offer("https://example.com".into());
    assert!(matches!(r, Err(FfiError::BadOffer { .. })), "{r:?}");
    let r = h
        .clone()
        .serve_offer(
            "nope".into(),
            TestApprover::new(Mode::Deny),
            Arc::new(TestListener::default()),
            None,
        )
        .await;
    assert!(matches!(r, Err(FfiError::BadOffer { .. })), "{r:?}");
    let other = RecoveryKey::generate().to_display().to_string();
    let r = f
        .rewrap_with_recovery_key(path_str(&dir), other.clone(), st.clone())
        .await;
    let e = r.unwrap_err();
    assert!(matches!(e, FfiError::WrongKey { .. }), "{e:?}");
    let shown = format!("{e} {e:?}");
    assert!(!shown.contains(&other[..8]) && !shown.contains(&c.recovery_key[..8]));
    let secret = "s3cr3t-pa55w0rd";
    let r = h
        .clone()
        .replicate(
            c.manifest_key.clone(),
            vec![NamedReplica {
                id: "dav".into(),
                target: ReplicaTarget::WebDav {
                    url: "ftp://example.com/x".into(),
                    user: "u".into(),
                    password: secret.into(),
                },
            }],
            None,
        )
        .await;
    let e = r.unwrap_err();
    assert!(
        matches!(e, FfiError::InvalidInput { .. } | FfiError::Storage { .. }),
        "{e:?}"
    );
    assert!(!format!("{e} {e:?}").contains(secret));
    h.clone().lock().await;
    let r = h.clone().compact().await;
    assert!(matches!(r, Err(FfiError::Locked { .. })), "{r:?}");
    let r = h.clone().export_manifest_key().await;
    assert!(matches!(r, Err(FfiError::Locked { .. })), "{r:?}");
}

/// A CA and a leaf for 127.0.0.1 (in-test only): `(ca_pem, leaf_pem, key_pem)`.
fn local_pki() -> (String, String, String) {
    use rcgen::{BasicConstraints, CertificateParams, IsCa, Issuer, KeyPair, SanType};
    let ca_key = KeyPair::generate().unwrap();
    let mut ca_params = CertificateParams::new(Vec::<String>::new()).unwrap();
    ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    let ca = ca_params.self_signed(&ca_key).unwrap();
    let leaf_key = KeyPair::generate().unwrap();
    let mut p = CertificateParams::new(Vec::<String>::new()).unwrap();
    p.subject_alt_names
        .push(SanType::IpAddress("127.0.0.1".parse().unwrap()));
    let leaf = p
        .signed_by(&leaf_key, &Issuer::from_params(&ca_params, &ca_key))
        .unwrap();
    (ca.pem(), leaf.pem(), leaf_key.serialize_pem())
}

#[tokio::test(flavor = "multi_thread")]
async fn extra_ca_only_when_set() {
    // A PEM that holds no certificate is refused up front.
    let r = VaultFactory::new(FactoryConfig {
        extra_ca_pem: Some("not a pem".into()),
        ..config()
    });
    assert!(matches!(r, Err(FfiError::Tls { .. })), "{r:?}");

    let (ca, leaf, key) = local_pki();
    let tls = vault_mailbox::tls_server_config(leaf.as_bytes(), key.as_bytes()).unwrap();
    let relay = relay_with(Some(tls)).await;
    let qr = || {
        vault_proto::noise::PairKeys::generate(
            format!("https://{}", relay.addr),
            [3; 16],
            APP.into(),
            ORIGIN.into(),
        )
        .unwrap()
        .offer()
        .to_qr()
        .unwrap()
    };
    let tmp = tempfile::tempdir().unwrap();

    // Without the extra CA, only the bundled roots: the local CA is refused.
    let plain = factory();
    let h = create(&plain, &tmp.path().join("a"), &store()).await.handle;
    let r = h
        .clone()
        .serve_offer(
            qr(),
            TestApprover::new(Mode::Deny),
            Arc::new(TestListener::default()),
            None,
        )
        .await;
    match r {
        Err(FfiError::Relay { detail }) => assert!(detail.contains("TLS"), "{detail}"),
        other => panic!("expected a TLS failure, got {other:?}"),
    }
    assert_eq!(relay.mailboxes.open_connections(), 0);

    // With it, TLS succeeds and the vault waits in the mailbox for the browser.
    let trusting = VaultFactory::new(FactoryConfig {
        extra_ca_pem: Some(ca),
        ..config()
    })
    .unwrap();
    let h = create(&trusting, &tmp.path().join("b"), &store())
        .await
        .handle;
    let serve = tokio::spawn(h.clone().serve_offer(
        qr(),
        TestApprover::new(Mode::Deny),
        Arc::new(TestListener::default()),
        None,
    ));
    eventually("vault in the mailbox", || {
        relay.mailboxes.open_connections() == 1
    })
    .await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(!serve.is_finished(), "waiting for the browser's handshake");
    serve.abort();
}

// ---------- fix round 1: anti-rollback floor, fallible callbacks ----------

fn saved_with(st: &MemStore, f: impl FnOnce(&mut Persisted)) {
    let mut p = st.state();
    f(&mut p);
    st.save(p.encode().unwrap()).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn open_without_high_water_fails() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    drop(create(&f, &dir, &st).await.handle);
    // No blob at all.
    let r = f.open(path_str(&dir), store()).await;
    assert!(matches!(r, Err(FfiError::HighWaterMissing { .. })), "{r:?}");
    // A blob without a mark.
    saved_with(&st, |p| p.high_water = None);
    let r = f.open(path_str(&dir), st).await;
    assert!(matches!(r, Err(FfiError::HighWaterMissing { .. })), "{r:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn rewrap_without_high_water_fails() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let c = create(&f, &dir, &store()).await;
    drop(c.handle);
    let r = f
        .rewrap_with_recovery_key(path_str(&dir), c.recovery_key.clone(), store())
        .await;
    assert!(matches!(r, Err(FfiError::HighWaterMissing { .. })), "{r:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn tampered_high_water_fails() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    drop(c.handle);
    let good = st.blob.lock().unwrap().clone().unwrap();
    let mut bad_version = good.clone();
    bad_version[0] ^= 0xff;
    let mut truncated = good.clone();
    truncated.truncate(good.len() - 1);
    let mut trailing = good.clone();
    trailing.push(0);
    for blob in [bad_version, truncated, trailing, Vec::new()] {
        let s = store();
        s.save(blob).unwrap();
        let r = f.open(path_str(&dir), s.clone()).await;
        assert!(r.is_err(), "open accepted a damaged mark");
        let r = f
            .rewrap_with_recovery_key(path_str(&dir), c.recovery_key.clone(), s)
            .await;
        assert!(r.is_err(), "rewrap accepted a damaged mark");
    }
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for e in std::fs::read_dir(from).unwrap() {
        let e = e.unwrap();
        let t = to.join(e.file_name());
        if e.file_type().unwrap().is_dir() {
            copy_dir(&e.path(), &t);
        } else {
            std::fs::copy(e.path(), t).unwrap();
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn bg_replication_refuses_rollback() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let old = tmp.path().join("old");
    let rep = tmp.path().join("replica");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let mk = c.manifest_key.clone();
    drop(c.handle);
    let hw1 = commit_direct(&dir, &c.crk, b"k", b"1").await;
    copy_dir(&dir, &old); // the attacker's snapshot at seq 1
    let hw2 = commit_direct(&dir, &c.crk, b"k", b"2").await;
    saved_with(&st, |p| p.high_water = Some(hw2));
    let target = || NamedReplica {
        id: "r1".into(),
        target: ReplicaTarget::Local {
            path: path_str(&rep),
        },
    };
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    let res = h
        .clone()
        .replicate(mk.clone(), vec![target()], None)
        .await
        .unwrap();
    assert!(matches!(
        res[0].outcome,
        ReplicaOutcomeFfi::Synced { seq: 2, .. }
    ));
    drop(h);
    let replica_manifest = || std::fs::read(rep.join("manifest")).unwrap();
    let synced = replica_manifest();

    // The primary is rolled back to seq 1, below the saved mark (seq 2).
    std::fs::remove_dir_all(&dir).unwrap();
    copy_dir(&old, &dir);
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    let r = h.clone().replicate(mk.clone(), vec![target()], None).await;
    assert!(matches!(r, Err(FfiError::RollbackDetected { .. })), "{r:?}");
    assert_eq!(replica_manifest(), synced, "nothing was pushed");
    // Same seq as the mark but another manifest: a fork, refused too. (The
    // handle reads the saved state when it is opened. A factory never lowers
    // the marks it holds, so a lowered saved state is seen by a new one, as
    // in a new process.)
    drop(h);
    saved_with(&st, |p| {
        p.high_water = Some(HighWater {
            seq: hw1.seq,
            hash: [7; 32],
        })
    });
    let f = factory();
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    let r = h.clone().replicate(mk.clone(), vec![target()], None).await;
    assert!(matches!(r, Err(FfiError::RollbackDetected { .. })), "{r:?}");
    assert_eq!(replica_manifest(), synced);

    // With a mark the primary does pass, a replica newer than the primary is
    // reported diverged and left alone (existing behaviour).
    drop(h);
    saved_with(&st, |p| p.high_water = Some(hw1));
    let f = factory();
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    let res = h.clone().replicate(mk, vec![target()], None).await.unwrap();
    assert!(
        matches!(
            res[0].outcome,
            ReplicaOutcomeFfi::Diverged {
                replica_seq: Some(2),
                primary_seq: 1
            }
        ),
        "{res:?}"
    );
    assert_eq!(replica_manifest(), synced);
}

/// A locked vault, a relay and one pairing whose approver behaves per `mode`.
async fn pair_once(mode: Mode) -> (EndReasonFfi, CloseReason, bool) {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let h = c.handle;
    h.clone().lock().await;
    let relay = relay().await;
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let listener = Arc::new(TestListener::default());
            let (_s, seen, info) =
                pair(&relay, &h, TestApprover::new(mode), listener.clone()).await;
            info.unwrap();
            let end = wait_ended(&listener).await;
            (end, wait_closed(&seen).await, h.is_locked())
        })
        .await
}

#[tokio::test(flavor = "multi_thread")]
async fn approver_error_denies() {
    let (end, closed, locked) = pair_once(Mode::Throw).await;
    assert_eq!(end, EndReasonFfi::Denied);
    assert_eq!(closed, CloseReason::Denied);
    assert!(locked);

    // On a taken mailbox the error still reports MailboxTaken.
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let h = create(&f, &tmp.path().join("v"), &store()).await.handle;
    h.clone().lock().await;
    let relay = relay().await;
    let qr = vault_proto::noise::PairKeys::generate(
        format!("http://{}", relay.addr),
        [6; 16],
        APP.into(),
        ORIGIN.into(),
    )
    .unwrap()
    .offer()
    .to_qr()
    .unwrap();
    let url = format!("ws://{}/mailbox/{}", relay.addr, "06".repeat(16));
    let _a = tokio_tungstenite::connect_async(&url).await.unwrap();
    let _b = tokio_tungstenite::connect_async(&url).await.unwrap();
    let approver = TestApprover::new(Mode::Throw);
    let r = h
        .clone()
        .serve_offer(
            qr,
            approver.clone(),
            Arc::new(TestListener::default()),
            None,
        )
        .await;
    assert!(matches!(r, Err(FfiError::MailboxTaken { .. })), "{r:?}");
    assert_eq!(approver.requests().len(), 1);
    assert!(h.is_locked());
}

#[tokio::test(flavor = "multi_thread")]
async fn approver_panic_denies() {
    let (end, closed, locked) = pair_once(Mode::Panic).await;
    assert_eq!(end, EndReasonFfi::Denied);
    assert_eq!(closed, CloseReason::Denied);
    assert!(locked);
}

#[tokio::test(flavor = "multi_thread")]
async fn listener_error_ignored() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let crk = c.crk.clone();
    let h = c.handle;
    h.clone().lock().await;
    let relay = relay().await;
    let local = tokio::task::LocalSet::new();
    local
        .run_until(async {
            let listener = Arc::new(TestListener {
                fail: true,
                ..TestListener::default()
            });
            let (session, seen, info) = pair(
                &relay,
                &h,
                TestApprover::new(Mode::Approve(crk)),
                listener.clone(),
            )
            .await;
            let info = info.unwrap();
            confirm_and_wait_active(&session, &seen).await;
            eventually("active reported", || {
                listener.events() == vec![(info.session_id, SessionStateFfi::Active)]
            })
            .await;
            // The failing listener did not end the session: it still serves.
            let b = session.backend().unwrap();
            b.put(b"k", b"v").await.unwrap();
            b.flush_commit().await.unwrap();
            assert_eq!(h.active_session(), Some(info.session_id));
            session.lock().await;
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::Closed);
        })
        .await;
}

// ---------- final review I1: the anti-rollback state is persisted reliably ----------

/// [`MemStore`] behind a K_bg stand-in: saves take `delay` (a StrongBox seal),
/// and while `down` (the phone is locked: K_bg refuses) loads and saves fail.
struct GatedStore {
    mem: Arc<MemStore>,
    delay: Duration,
    down: std::sync::atomic::AtomicBool,
}

impl GatedStore {
    fn new(mem: &Arc<MemStore>, delay: Duration) -> Arc<Self> {
        Arc::new(Self {
            mem: mem.clone(),
            delay,
            down: false.into(),
        })
    }
    fn set_down(&self, down: bool) {
        self.down.store(down, Ordering::SeqCst);
    }
    fn refused(&self) -> Result<(), FfiError> {
        if self.down.load(Ordering::SeqCst) {
            return Err(FfiError::Callback {
                detail: "K_bg needs an unlocked device".into(),
            });
        }
        Ok(())
    }
}

impl HighWaterStore for GatedStore {
    fn load(&self) -> Result<Option<Vec<u8>>, FfiError> {
        self.refused()?;
        self.mem.load()
    }
    fn save(&self, state: Vec<u8>) -> Result<(), FfiError> {
        std::thread::sleep(self.delay);
        self.refused()?;
        self.mem.save(state)
    }
}

fn hw(seq: u64) -> HighWater {
    HighWater {
        seq,
        hash: [seq as u8; 32],
    }
}

fn record(seq: u64) -> vault_container::replicate::ReplicaRecord {
    vault_container::replicate::ReplicaRecord {
        last_seen: Some(hw(seq)),
        ..Default::default()
    }
}

fn rid(s: &str) -> vault_container::replicate::ReplicaId {
    vault_container::replicate::ReplicaId(s.into())
}

#[tokio::test(flavor = "multi_thread")]
async fn lock_waits_for_pending_state_saves() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let mem = store();
    let st = GatedStore::new(&mem, Duration::from_millis(300));
    let c = f
        .create(path_str(&dir), APP.into(), ORIGIN.into(), st.clone())
        .await
        .unwrap();
    let crk = c.crk.clone();
    let h = c.handle;
    // A commit's mark is saved in the background (slowly)...
    let seq = h.clone().compact().await.unwrap();
    // ...and lock() returns only once it is.
    h.clone().lock().await;
    assert_eq!(mem.seq(), Some(seq), "saved when lock() returns");
    h.clone().flush_state().await.unwrap();

    // compact_with_crk saves its mark before it returns, too.
    let seq = h.clone().compact_with_crk(crk, None).await.unwrap();
    assert_eq!(mem.seq(), Some(seq), "saved when compact_with_crk returns");
}

#[tokio::test(flavor = "multi_thread")]
async fn lock_at_once_saves_the_state() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let mem = store();
    let st = GatedStore::new(&mem, Duration::from_millis(300));
    let c = f
        .create(path_str(&dir), APP.into(), ORIGIN.into(), st.clone())
        .await
        .unwrap();
    let h = c.handle;
    let seq = h.clone().compact().await.unwrap();
    h.clone().lock_at_once().await;
    assert!(h.is_locked());
    assert_eq!(mem.seq(), Some(seq), "saved when lock_at_once() returns");
    // The vault opens again with its key.
    h.clone()
        .compact_with_crk(c.crk.clone(), None)
        .await
        .unwrap();
}

/// What a [`HeldBackend`] holds back.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Hold {
    Nothing,
    Gets,
    Manifest,
}

/// A vault's own backend, with reads or manifest writes held until released. As
/// with the local backend, a manifest write goes on when its caller is dropped.
struct HeldBackend {
    inner: Arc<dyn ContainerBackend>,
    hold: watch::Sender<Hold>,
    held: AtomicUsize,
    /// Manifest writes that have ended.
    written: Arc<AtomicUsize>,
    gets: AtomicUsize,
}

impl HeldBackend {
    fn hold(&self, kind: Hold) {
        self.hold.send_replace(kind);
    }
    /// Completes when `kind` is not held. Takes its place when called, not when
    /// first polled.
    fn pass(&self, kind: Hold) -> impl Future<Output = ()> + Send + 'static {
        let mut hold = self.hold.subscribe();
        let held = *hold.borrow() == kind;
        if held {
            self.held.fetch_add(1, Ordering::SeqCst);
        }
        async move {
            if held {
                let _ = hold.wait_for(|h| *h != kind).await;
            }
        }
    }
    fn written(&self) -> usize {
        self.written.load(Ordering::SeqCst)
    }
    fn held(&self) -> usize {
        self.held.load(Ordering::SeqCst)
    }
    fn gets(&self) -> usize {
        self.gets.load(Ordering::SeqCst)
    }
}

#[async_trait::async_trait]
impl ContainerBackend for HeldBackend {
    async fn get(&self, name: &str) -> vault_container::Result<Option<(Vec<u8>, Etag)>> {
        self.gets.fetch_add(1, Ordering::SeqCst);
        self.pass(Hold::Gets).await;
        self.inner.get(name).await
    }
    async fn put_if_absent(&self, name: &str, data: &[u8]) -> vault_container::Result<PutOutcome> {
        self.inner.put_if_absent(name, data).await
    }
    async fn put_if_match(
        &self,
        name: &str,
        data: &[u8],
        etag: &Etag,
    ) -> vault_container::Result<PutOutcome> {
        let pass = self.pass(Hold::Manifest);
        let (inner, written) = (self.inner.clone(), self.written.clone());
        let (name, data, etag) = (name.to_owned(), data.to_vec(), etag.clone());
        let write = tokio::spawn(async move {
            pass.await;
            let r = inner.put_if_match(&name, &data, &etag).await;
            written.fetch_add(1, Ordering::SeqCst);
            r
        });
        write.await.unwrap()
    }
    async fn delete(&self, name: &str) -> vault_container::Result<()> {
        self.inner.delete(name).await
    }
    async fn list(&self, prefix: &str) -> vault_container::Result<Vec<String>> {
        self.inner.list(prefix).await
    }
}

/// `h` again, opening its vault through a [`HeldBackend`].
fn held_handle(h: &Arc<VaultHandle>) -> (Arc<HeldBackend>, Arc<VaultHandle>) {
    let b = Arc::new(HeldBackend {
        inner: h.primary.clone(),
        hold: watch::Sender::new(Hold::Nothing),
        held: 0.into(),
        written: Arc::default(),
        gets: 0.into(),
    });
    let h = VaultHandle::new(
        h.rt.clone(),
        h.server.clone(),
        b.clone(),
        h.shared.clone(),
        None,
    );
    (b, h)
}

async fn stored_seq(dir: &Path, crk: &[u8]) -> u64 {
    let b = LocalBackend::open(dir).await.unwrap();
    Container::open_with_crk(b, Crk::from_slice(crk).unwrap(), None)
        .await
        .unwrap()
        .seq()
}

/// Wait until `h` is (or no longer is) being locked at once.
async fn wait_closing(h: &VaultHandle, want: bool) {
    in_time(async {
        loop {
            let ran = h.server.unless_closing(std::future::ready(())).await;
            if ran.is_none() == want {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
}

async fn in_time<F: Future>(f: F) -> F::Output {
    tokio::time::timeout(T, f).await.expect("took too long")
}

/// "Compact now" is still reading the vault when the app leaves the screen:
/// its container and key are gone once `lock_at_once` returned.
#[tokio::test(flavor = "multi_thread")]
async fn lock_at_once_stops_a_compact_with_crk_opening_the_vault() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let c = create(&factory(), &dir, &store()).await;
    c.handle.clone().lock().await;
    let (backend, h) = held_handle(&c.handle);
    let before = stored_seq(&dir, &c.crk).await;
    let users = Arc::strong_count(&backend);

    backend.hold(Hold::Gets);
    let compaction = tokio::spawn(h.clone().compact_with_crk(c.crk.clone(), None));
    eventually("the open reads", || backend.held() == 1).await;
    in_time(h.clone().lock_at_once()).await;
    let left = Arc::strong_count(&backend);
    backend.hold(Hold::Nothing);
    let r = in_time(compaction).await.unwrap();
    assert!(matches!(r, Err(FfiError::Busy { .. })), "{r:?}");
    assert_eq!(left, users, "a container was still being opened");
    assert!(h.is_locked());
    assert_eq!(stored_seq(&dir, &c.crk).await, before);

    // Only while locking.
    let seq = in_time(h.clone().compact_with_crk(c.crk.clone(), None))
        .await
        .unwrap();
    assert_eq!(seq, before + 1);
}

/// The same with calls that wait for the vault while the lock does: one that
/// came before it, and one that comes after it and never opens the vault.
#[tokio::test(flavor = "multi_thread")]
async fn lock_at_once_stops_queued_compact_with_crk() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let c = create(&factory(), &dir, &store()).await;
    c.handle.clone().lock().await;
    let (backend, h) = held_handle(&c.handle);
    let before = stored_seq(&dir, &c.crk).await;
    let users = Arc::strong_count(&backend);

    // Someone else's compaction has the vault, in its manifest write.
    let shared: Arc<dyn ContainerBackend> = backend.clone();
    let other = Container::open_with_crk(shared, Crk::from_slice(&c.crk).unwrap(), None)
        .await
        .unwrap();
    backend.hold(Hold::Manifest);
    let server = h.server.clone();
    let other = tokio::spawn(async move { server.compact_with(other).await });
    eventually("the manifest write", || backend.held() == 1).await;

    let gets = backend.gets();
    let ahead = tokio::spawn(h.clone().compact_with_crk(c.crk.clone(), None));
    eventually("the first call opens", || backend.gets() > gets).await;
    let lock = tokio::spawn(h.clone().lock_at_once());
    wait_closing(&h, true).await;
    let behind = tokio::spawn(h.clone().compact_with_crk(c.crk.clone(), None));
    // Refused right away, not queued.
    let refused = tokio::time::timeout(T, behind).await;
    assert!(!lock.is_finished(), "waits for the manifest write");
    backend.hold(Hold::Nothing);
    in_time(lock).await.unwrap();
    let left = Arc::strong_count(&backend);
    let r = refused.expect("queued behind the lock").unwrap();
    assert!(matches!(r, Err(FfiError::Busy { .. })), "{r:?}");
    let r = in_time(ahead).await.unwrap();
    assert!(matches!(r, Err(FfiError::Busy { .. })), "{r:?}");
    assert_eq!(left, users, "a container outlived the lock");
    assert!(h.is_locked());
    assert_eq!(in_time(other).await.unwrap().unwrap(), Some(before + 1));
    assert_eq!(stored_seq(&dir, &c.crk).await, before + 1);
}

/// A caller that gives up on `lock_at_once` leaves "compact now" working.
#[tokio::test(flavor = "multi_thread")]
async fn a_dropped_lock_at_once_leaves_compact_with_crk_working() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let c = create(&factory(), &dir, &store()).await;
    c.handle.clone().lock().await;
    let (backend, h) = held_handle(&c.handle);
    let shared: Arc<dyn ContainerBackend> = backend.clone();
    let other = Container::open_with_crk(shared, Crk::from_slice(&c.crk).unwrap(), None)
        .await
        .unwrap();
    backend.hold(Hold::Manifest);
    let server = h.server.clone();
    let other = tokio::spawn(async move { server.compact_with(other).await });
    eventually("the manifest write", || backend.held() == 1).await;
    let lock = tokio::spawn(h.clone().lock_at_once());
    wait_closing(&h, true).await;
    lock.abort();
    assert!(lock.await.unwrap_err().is_cancelled());
    wait_closing(&h, false).await;
    backend.hold(Hold::Nothing);
    let seq = in_time(other).await.unwrap().unwrap().expect("compacted");
    let next = in_time(h.clone().compact_with_crk(c.crk.clone(), None)).await;
    assert_eq!(next.unwrap(), seq + 1);
}

/// Scenario A of the final review: a session's last save still in flight
/// while the next handle (a replication run) opens the vault. Neither the
/// floor nor the replica marks may be lost, whichever save lands last.
#[tokio::test(flavor = "multi_thread")]
async fn handles_of_one_vault_share_state() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let rep = tmp.path().join("replica");
    let f = factory();
    let mem = store();
    let st = GatedStore::new(&mem, Duration::from_millis(300));
    let c = f
        .create(path_str(&dir), APP.into(), ORIGIN.into(), st.clone())
        .await
        .unwrap();
    let mk = c.manifest_key.clone();
    let h1 = c.handle;
    let seq = h1.clone().compact().await.unwrap();
    // h1's save is still running: a replication opens the vault meanwhile.
    let h2 = f.open(path_str(&dir), st.clone()).await.unwrap();
    assert_eq!(h2.clone().stats().await.unwrap().seq, Some(seq));
    let res = h2
        .clone()
        .replicate(
            mk,
            vec![NamedReplica {
                id: "r1".into(),
                target: ReplicaTarget::Local {
                    path: path_str(&rep),
                },
            }],
            None,
        )
        .await
        .unwrap();
    assert!(
        matches!(res[0].outcome, ReplicaOutcomeFfi::Synced { seq: s, .. } if s == seq),
        "{res:?}"
    );
    h1.clone().lock().await;
    h2.clone().lock().await;
    drop((h1, h2));
    // Whatever was still in flight has landed by now.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let saved = mem.state();
    assert_eq!(saved.high_water.map(|h| h.seq), Some(seq), "floor kept");
    assert_eq!(
        saved.replicas.replicas[&rid("r1")].last_seen.map(|m| m.seq),
        Some(seq),
        "replica mark kept"
    );
}

#[test]
fn state_updates_never_lower_marks() {
    let mem = store();
    // Another writer already saved newer marks.
    let newer = Persisted {
        high_water: Some(hw(5)),
        replicas: vault_container::replicate::ReplicaState {
            replicas: [(rid("r1"), record(5)), (rid("r2"), record(2))].into(),
            restored_floor: Some(hw(2)),
        },
    };
    mem.save(newer.encode().unwrap()).unwrap();
    // This writer's view is older.
    let cell = crate::state::StateCell::with(
        mem.clone(),
        Persisted {
            high_water: Some(hw(3)),
            replicas: vault_container::replicate::ReplicaState {
                replicas: [(rid("r1"), record(3))].into(),
                restored_floor: None,
            },
        },
    );
    cell.update(|p| {
        p.high_water = Some(hw(4));
        p.replicas.replicas.insert(rid("r1"), record(4));
        p.replicas.replicas.insert(rid("r3"), record(1));
    })
    .unwrap();
    let check = |p: &Persisted| {
        assert_eq!(p.high_water, Some(hw(5)));
        assert_eq!(p.replicas.restored_floor, Some(hw(2)));
        let seen = |id: &str| p.replicas.replicas[&rid(id)].last_seen.map(|m| m.seq);
        assert_eq!(
            (seen("r1"), seen("r2"), seen("r3")),
            (Some(5), Some(2), Some(1))
        );
    };
    check(&mem.state());
    check(&cell.get());
    // Not even this writer's own update can lower a mark.
    cell.update(|p| {
        p.high_water = Some(hw(1));
        p.replicas.replicas.clear();
        p.replicas.restored_floor = None;
    })
    .unwrap();
    check(&mem.state());
    check(&cell.get());
}

/// Scenario B of the final review: commits while the phone is locked (the
/// "lock on screen off" setting is off) can't be saved; they are kept and
/// saved once the phone is unlocked, even after the session's handle is gone.
#[tokio::test(flavor = "multi_thread")]
async fn failed_state_saves_are_kept_and_retried() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let mem = store();
    let st = GatedStore::new(&mem, Duration::ZERO);
    let c = f
        .create(path_str(&dir), APP.into(), ORIGIN.into(), st.clone())
        .await
        .unwrap();
    let h = c.handle;
    st.set_down(true);
    let seq = h.clone().compact().await.unwrap();
    h.clone().lock().await;
    let r = h.clone().flush_state().await;
    assert!(r.is_err(), "the failure is reported: {r:?}");
    drop(h);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(mem.seq(), Some(0), "nothing could be saved yet");
    let r = f.flush_pending_states().await;
    assert!(r.is_err(), "still locked: {r:?}");

    // The phone is unlocked.
    st.set_down(false);
    f.flush_pending_states().await.unwrap();
    assert_eq!(mem.seq(), Some(seq));
    f.flush_pending_states().await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn unsaved_state_reaches_the_next_handle() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let mem = store();
    let st = GatedStore::new(&mem, Duration::ZERO);
    let c = f
        .create(path_str(&dir), APP.into(), ORIGIN.into(), st.clone())
        .await
        .unwrap();
    let h = c.handle;
    st.set_down(true);
    let seq = h.clone().compact().await.unwrap();
    h.clone().lock().await;
    drop(h);
    st.set_down(false);
    // The next handle (say a replication run after unlock) has the floor the
    // failed save left, and saving anything saves it too.
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    assert_eq!(h.clone().stats().await.unwrap().seq, Some(seq));
    h.clone().lock().await;
    assert_eq!(mem.seq(), Some(seq));
}

// ---------- explicit cancellation (Swift) ----------

/// A cancelled call returns within this.
const PROMPT: Duration = Duration::from_secs(2);

/// A server that accepts connections (the receiver fires at the first) and
/// never answers. Returns its URL, for a WebDAV replica.
async fn silent_server() -> (String, oneshot::Receiver<()>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/dav", l.local_addr().unwrap());
    let (tx, rx) = oneshot::channel();
    tokio::spawn(async move {
        let mut tx = Some(tx);
        let mut open = Vec::new();
        while let Ok((s, _)) = l.accept().await {
            open.push(s);
            if let Some(tx) = tx.take() {
                let _ = tx.send(());
            }
        }
    });
    (url, rx)
}

fn dav(url: String) -> ReplicaTarget {
    ReplicaTarget::WebDav {
        url,
        user: "u".into(),
        password: "p".into(),
    }
}

fn local(path: &Path) -> ReplicaTarget {
    ReplicaTarget::Local {
        path: path_str(path),
    }
}

fn named(target: ReplicaTarget) -> Vec<NamedReplica> {
    vec![NamedReplica {
        id: "r1".into(),
        target,
    }]
}

/// A pairing code for mailbox `mailbox` at `relay`, and that mailbox's URL.
fn offer_at(relay: &Relay, mailbox: u8) -> (String, String) {
    let qr = vault_proto::noise::PairKeys::generate(
        format!("http://{}", relay.addr),
        [mailbox; 16],
        APP.into(),
        ORIGIN.into(),
    )
    .unwrap()
    .offer()
    .to_qr()
    .unwrap();
    let id = format!("{mailbox:02x}").repeat(16);
    (qr, format!("ws://{}/mailbox/{id}", relay.addr))
}

/// The result of a spawned call that was just cancelled; panics if it takes
/// longer than [`PROMPT`].
async fn prompt<R>(call: tokio::task::JoinHandle<R>) -> R {
    tokio::time::timeout(PROMPT, call)
        .await
        .expect("a cancelled call returns promptly")
        .unwrap()
}

/// Key/value pairs that fill several segments, committed one by one.
async fn fill(dir: &Path, crk: &[u8], commits: u8, size: usize) -> Vec<(Vec<u8>, Vec<u8>)> {
    let mut all = Vec::new();
    for i in 0..commits {
        let (k, v) = (vec![b'k', i], vec![i; size]);
        commit_direct(dir, crk, &k, &v).await;
        all.push((k, v));
    }
    all
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelled_replicate_returns_and_frees_the_vault() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let (h, mk) = (c.handle, c.manifest_key);
    let (url, accepted) = silent_server().await;
    let token = CancelToken::new();
    let call = tokio::spawn(
        h.clone()
            .replicate(mk.clone(), named(dav(url)), Some(token.clone())),
    );
    tokio::time::timeout(T, accepted).await.unwrap().unwrap();
    assert!(!call.is_finished());
    assert!(!token.is_cancelled());
    token.cancel();
    token.cancel(); // twice is once
    assert!(token.is_cancelled());
    let r = prompt(call).await;
    assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
    assert_eq!(r.unwrap_err().to_string(), "cancelled");

    // At once: the replication guard is already free.
    let r = h
        .clone()
        .replicate(mk, named(local(&tmp.path().join("rep"))), None)
        .await
        .unwrap();
    assert!(
        matches!(r[0].outcome, ReplicaOutcomeFfi::Synced { .. }),
        "{r:?}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelled_restore_leaves_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let phone = tmp.path().join("phone");
    std::fs::create_dir(&phone).unwrap();
    let f = factory();
    let (url, accepted) = silent_server().await;
    let token = CancelToken::new();
    let call = tokio::spawn({
        let (f, dir, token) = (f.clone(), path_str(&phone.join("v")), token.clone());
        let rk = RecoveryKey::generate().to_display().to_string();
        async move {
            f.restore(dir, dav(url), "r1".into(), rk, store(), Some(token))
                .await
        }
    });
    tokio::time::timeout(T, accepted).await.unwrap().unwrap();
    token.cancel();
    let r = prompt(call).await;
    assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
    assert_eq!(std::fs::read_dir(&phone).unwrap().count(), 0);
}

/// Like [`cancelled_restore_leaves_nothing`], but with the staging directory
/// in use: file writes in flight must not outlive (or bring back) it.
#[tokio::test(flavor = "multi_thread")]
async fn restore_cancelled_at_any_point_leaves_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let (dir, rep) = (tmp.path().join("v"), tmp.path().join("rep"));
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    drop(c.handle);
    fill(&dir, &c.crk, 12, 20_000).await;
    let h = f.open(path_str(&dir), st).await.unwrap();
    h.clone()
        .replicate(c.manifest_key, named(local(&rep)), None)
        .await
        .unwrap();

    let mut cancelled = 0;
    for round in 0..60u64 {
        let phone = tmp.path().join(format!("phone{round}"));
        std::fs::create_dir(&phone).unwrap();
        let token = CancelToken::new();
        let call = tokio::spawn({
            let (f, dir, token) = (f.clone(), path_str(&phone.join("v")), token.clone());
            let (src, rk) = (local(&rep), c.recovery_key.clone());
            async move {
                f.restore(dir, src, "r1".into(), rk, store(), Some(token))
                    .await
            }
        });
        tokio::time::sleep(Duration::from_micros(round * 500)).await;
        token.cancel();
        let entries = || -> Vec<_> {
            std::fs::read_dir(&phone)
                .unwrap()
                .map(|e| e.unwrap().file_name())
                .collect()
        };
        match prompt(call).await {
            Ok(_) => assert_eq!(entries(), ["v"], "round {round}"),
            Err(FfiError::Cancelled { .. }) => {
                cancelled += 1;
                assert!(entries().is_empty(), "round {round}: {:?}", entries());
                tokio::time::sleep(Duration::from_millis(20)).await;
                assert!(
                    entries().is_empty(),
                    "round {round}, later: {:?}",
                    entries()
                );
            }
            Err(e) => panic!("round {round}: {e:?}"),
        }
    }
    assert!(cancelled > 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelled_serve_offer_returns_before_the_handshake_limit() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let (h, crk) = (c.handle, c.crk);
    h.clone().lock().await;
    let relay = relay().await;
    let (qr, _) = offer_at(&relay, 7);
    let token = CancelToken::new();
    let call = tokio::spawn(h.clone().serve_offer(
        qr,
        TestApprover::new(Mode::Deny),
        Arc::new(TestListener::default()),
        Some(token.clone()),
    ));
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(!call.is_finished(), "waiting for the browser");
    token.cancel();
    let r = prompt(call).await;
    assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
    assert_eq!(h.active_session(), None);

    tokio::task::LocalSet::new()
        .run_until(async {
            let listener = Arc::new(TestListener::default());
            let approver = TestApprover::new(Mode::Approve(crk));
            let (session, seen, info) = pair(&relay, &h, approver, listener.clone()).await;
            info.unwrap();
            confirm_and_wait_active(&session, &seen).await;
            session.lock().await;
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::Closed);
        })
        .await;
}

/// Never answers; `shown` and `dropped` tell when its call began and ended.
#[derive(Default)]
struct SilentApprover {
    shown: AtomicUsize,
    dropped: Arc<AtomicUsize>,
}

#[async_trait::async_trait]
impl ApproverCallback for SilentApprover {
    async fn approve(&self, request: ApprovalRequestFfi) -> Result<ApprovalFfi, FfiError> {
        struct CountDrop(Arc<AtomicUsize>);
        impl Drop for CountDrop {
            fn drop(&mut self) {
                self.0.fetch_add(1, Ordering::SeqCst);
            }
        }
        let _count = CountDrop(self.dropped.clone());
        assert!(request.mailbox_taken);
        self.shown.fetch_add(1, Ordering::SeqCst);
        std::future::pending().await
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelled_serve_offer_cancels_the_mailbox_warning() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let h = create(&f, &tmp.path().join("v"), &store()).await.handle;
    let relay = relay().await;
    let (qr, url) = offer_at(&relay, 8);
    // Two parties already hold the mailbox.
    let _a = tokio_tungstenite::connect_async(&url).await.unwrap();
    let _b = tokio_tungstenite::connect_async(&url).await.unwrap();
    let approver = Arc::new(SilentApprover::default());
    let token = CancelToken::new();
    let call = tokio::spawn(h.clone().serve_offer(
        qr,
        approver.clone(),
        Arc::new(TestListener::default()),
        Some(token.clone()),
    ));
    eventually("warning shown", || {
        approver.shown.load(Ordering::SeqCst) == 1
    })
    .await;
    assert_eq!(approver.dropped.load(Ordering::SeqCst), 0);
    token.cancel();
    let r = prompt(call).await;
    assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
    eventually("approver call dropped", || {
        approver.dropped.load(Ordering::SeqCst) == 1
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn token_cancelled_before_the_call_runs_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    let h = c.handle;
    h.clone().lock().await;
    let (seq, manifest) = (st.seq(), std::fs::read(dir.join("manifest")).unwrap());
    let token = CancelToken::new();
    token.cancel();
    let r = h
        .clone()
        .compact_with_crk(c.crk.clone(), Some(token.clone()))
        .await;
    assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
    // One token serves several calls, and nothing at all runs: not even the
    // key check.
    let r = h.clone().compact_with_crk(vec![1; 3], Some(token)).await;
    assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
    assert_eq!(st.seq(), seq);
    assert_eq!(h.clone().stats().await.unwrap().seq, seq);
    assert_eq!(std::fs::read(dir.join("manifest")).unwrap(), manifest);
    assert!(h.is_locked());
}

#[tokio::test(flavor = "multi_thread")]
async fn cancel_after_completion_changes_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let (h, crk) = (c.handle, c.crk);
    h.clone().lock().await;
    let relay = relay().await;
    tokio::task::LocalSet::new()
        .run_until(async {
            let token = CancelToken::new();
            let listener = Arc::new(TestListener::default());
            let approver = TestApprover::new(Mode::Approve(crk));
            let (session, seen, info) =
                pair_with(&relay, &h, approver, listener.clone(), Some(token.clone())).await;
            let info = info.unwrap();
            token.cancel();
            confirm_and_wait_active(&session, &seen).await;
            assert_eq!(h.active_session(), Some(info.session_id));
            let b = session.backend().unwrap();
            b.put(b"k", b"v").await.unwrap();
            b.flush_commit().await.unwrap();
            assert_eq!(b.get(b"k").await.unwrap().as_deref(), Some(&b"v"[..]));
            session.lock().await;
            assert_eq!(wait_ended(&listener).await, EndReasonFfi::Closed);
        })
        .await;
}

/// The cancel points are spread over (and past) the time one compaction takes.
/// That is measured again every few rounds, by a compaction that runs to its
/// end: it also leaves one segment, and with many, opening them would take up
/// all the time before the cancel. A container opened before each round commits
/// right after the cancel, so it races a manifest write that the cancelled
/// compaction left running: one of the two wins, and nothing committed is lost.
#[tokio::test(flavor = "multi_thread")]
async fn compact_cancelled_at_any_point_keeps_the_vault() {
    const ROUNDS: u32 = 40;
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let f = factory();
    let st = store();
    let c = create(&f, &dir, &st).await;
    drop(c.handle);
    let mut written = fill(&dir, &c.crk, 2, 2_000).await;
    let h = f.open(path_str(&dir), st.clone()).await.unwrap();
    let open = || async {
        let b = LocalBackend::open(&dir).await.unwrap();
        let mark = st.state().high_water;
        Container::open_with_crk(b, Crk::from_slice(&c.crk).unwrap(), mark).await
    };
    let mut whole = Duration::ZERO;
    let (mut before, mut after) = (0, 0);
    for round in 0..ROUNDS {
        if round % 4 == 0 {
            let start = std::time::Instant::now();
            h.clone()
                .compact_with_crk(c.crk.clone(), None)
                .await
                .unwrap();
            whole = start.elapsed();
        }
        let mut v = open().await.unwrap();
        let token = CancelToken::new();
        let call = tokio::spawn(
            h.clone()
                .compact_with_crk(c.crk.clone(), Some(token.clone())),
        );
        // Early and late points in turn, from 0 to twice `whole`.
        tokio::time::sleep(whole * (round * 17 % ROUNDS) * 2 / ROUNDS).await;
        token.cancel();
        let compacted = match prompt(call).await {
            Ok(_) => true,
            Err(FfiError::Cancelled { .. }) => false,
            Err(e) => panic!("round {round}: {e:?}"),
        };
        assert!(h.is_locked());

        let (key, value) = (vec![b'r', round as u8], vec![round as u8; 100]);
        v.put(&key, &value).unwrap();
        match v.commit().await {
            Ok(_) => {
                assert!(!compacted, "round {round}: committed on an old manifest");
                before += 1;
                written.push((key, value));
            }
            Err(vault_container::Error::Conflict) => after += 1,
            Err(e) => panic!("round {round}: {e:?}"),
        }
        let v = open()
            .await
            .unwrap_or_else(|e| panic!("round {round}: {e:?}"));
        for (k, want) in &written {
            assert!(v.get(k).as_deref() == Some(&want[..]), "round {round}");
        }
    }
    // `after` also counts the rounds whose compaction was complete before the
    // cancel, so this does not show that a cancel fell after the manifest write:
    // `cancel_lands_on_both_sides_of_the_manifest_write` covers that.
    assert!(before > 0 && after > 0, "{before} before, {after} after");
}

/// A compaction cancelled during its manifest write leaves that write running.
/// Whether it lands before or after the next commit of a container opened
/// earlier, which also removes unlisted segments, one of the two wins and
/// the vault is complete.
#[tokio::test(flavor = "multi_thread")]
async fn cancel_lands_on_both_sides_of_the_manifest_write() {
    for lands_first in [false, true] {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("v");
        let st = store();
        let c = create(&factory(), &dir, &st).await;
        c.handle.clone().lock().await;
        let mut written = fill(&dir, &c.crk, 3, 100).await;
        let open = || async {
            let b = LocalBackend::open(&dir).await.unwrap();
            let mark = st.state().high_water;
            Container::open_with_crk(b, Crk::from_slice(&c.crk).unwrap(), mark)
                .await
                .unwrap()
        };
        let mut v = open().await;
        let before = v.seq();
        let segments = || std::fs::read_dir(dir.join("seg")).unwrap().count();

        let (backend, h) = held_handle(&c.handle);
        backend.hold(Hold::Manifest);
        let token = CancelToken::new();
        let call = tokio::spawn(
            h.clone()
                .compact_with_crk(c.crk.clone(), Some(token.clone())),
        );
        eventually("the manifest write", || backend.held() == 1).await;
        token.cancel();
        let r = prompt(call).await;
        assert!(matches!(r, Err(FfiError::Cancelled { .. })), "{r:?}");
        assert!(h.is_locked());
        assert_eq!(backend.written(), 0, "still in flight");
        assert_eq!(segments(), 4, "the new segment is stored");

        let release = || async {
            backend.hold(Hold::Nothing);
            eventually("the late write ends", || backend.written() == 1).await;
        };
        if lands_first {
            release().await;
        }
        v.put(b"r", b"raced").unwrap();
        let r = v.commit().await;
        v.remove_orphans(std::future::pending()).await;
        if lands_first {
            let r = r.unwrap_err();
            assert!(matches!(r, vault_container::Error::Conflict), "{r:?}");
            assert_eq!(segments(), 5, "nothing removed after a conflict");
        } else {
            r.unwrap();
            written.push((b"r".to_vec(), b"raced".to_vec()));
            assert_eq!(segments(), 4, "three, the new one, not the compaction's");
            release().await;
        }

        let v = open().await;
        assert_eq!(v.seq(), before + 1);
        assert_eq!(v.segment_ids().len(), if lands_first { 1 } else { 4 });
        for (k, want) in &written {
            assert_eq!(v.get(k).as_ref(), Some(want));
        }
        drop(v);
        let seq = h.clone().compact_with_crk(c.crk.clone(), None).await;
        assert_eq!(seq.unwrap(), before + 2);
        assert_eq!(segments(), 1, "nothing is left behind");
    }
}

/// What a cancelled Kotlin coroutine does to `create`.
#[tokio::test(flavor = "multi_thread")]
async fn create_dropped_at_any_point_leaves_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let mut dropped = Vec::new();
    for round in 0..200u64 {
        let dir = tmp.path().join(format!("v{round}"));
        let st = store();
        let call = tokio::spawn({
            let (f, dir, st) = (f.clone(), path_str(&dir), st.clone());
            async move { f.create(dir, APP.into(), ORIGIN.into(), st).await }
        });
        tokio::time::sleep(Duration::from_micros(round * 20)).await;
        call.abort();
        if call.await.is_err() {
            dropped.push((round, dir, st));
        }
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!dropped.is_empty());
    for (round, dir, st) in dropped {
        // Once the state is saved, the vault is complete.
        assert!(st.seq().is_some() || !dir.exists(), "round {round}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn calls_without_a_token_behave_as_before() {
    let tmp = tempfile::tempdir().unwrap();
    let f = factory();
    let c = create(&f, &tmp.path().join("v"), &store()).await;
    let (h, mk) = (c.handle, c.manifest_key);
    let (url, accepted) = silent_server().await;
    let call = tokio::spawn(h.clone().replicate(mk.clone(), named(dav(url)), None));
    tokio::time::timeout(T, accepted).await.unwrap().unwrap();
    let target = || named(local(&tmp.path().join("rep")));
    let r = h.clone().replicate(mk.clone(), target(), None).await;
    assert!(matches!(r, Err(FfiError::Busy { .. })), "{r:?}");
    // Dropping the future (what a cancelled Kotlin coroutine does) aborts the
    // task, soon after.
    call.abort();
    let start = std::time::Instant::now();
    loop {
        match h.clone().replicate(mk.clone(), target(), None).await {
            Ok(_) => break,
            Err(FfiError::Busy { .. }) => {}
            Err(e) => panic!("{e:?}"),
        }
        assert!(start.elapsed() < PROMPT, "the dropped call still runs");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

// ---------- the CRK handed over outside the approver's answer (Task 22) ----------

/// Answers each prompt with what the test sends, as a user would.
struct AskedApprover {
    asked: AtomicUsize,
    answer: mpsc::UnboundedSender<Result<ApprovalFfi, FfiError>>,
    answers: tokio::sync::Mutex<mpsc::UnboundedReceiver<Result<ApprovalFfi, FfiError>>>,
}

impl AskedApprover {
    fn new() -> Arc<Self> {
        let (answer, answers) = mpsc::unbounded_channel();
        Arc::new(Self {
            asked: AtomicUsize::new(0),
            answer,
            answers: tokio::sync::Mutex::new(answers),
        })
    }

    async fn wait_asked(&self) {
        eventually("prompt shown", || self.asked.load(Ordering::SeqCst) == 1).await;
    }

    fn answer(&self, a: ApprovalFfi) {
        self.answer.send(Ok(a)).unwrap();
    }
}

#[async_trait::async_trait]
impl ApproverCallback for AskedApprover {
    async fn approve(&self, _: ApprovalRequestFfi) -> Result<ApprovalFfi, FfiError> {
        self.asked.fetch_add(1, Ordering::SeqCst);
        self.answers.lock().await.recv().await.unwrap()
    }
}

/// A locked vault and a relay for [`AskedApprover`]'s tests.
struct Prompted {
    h: Arc<VaultHandle>,
    crk: Vec<u8>,
    relay: Relay,
    _tmp: tempfile::TempDir,
}

/// A pairing whose prompt is shown.
struct Prompt {
    session: VaultSession,
    seen: Seen,
    approver: Arc<AskedApprover>,
    listener: Arc<TestListener>,
}

impl Prompted {
    async fn new(approval_timeout_secs: u64) -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let f = VaultFactory::new(FactoryConfig {
            approval_timeout_secs,
            ..config()
        })
        .unwrap();
        let c = create(&f, &tmp.path().join("v"), &store()).await;
        c.handle.clone().lock().await;
        Self {
            h: c.handle,
            crk: c.crk,
            relay: relay().await,
            _tmp: tmp,
        }
    }

    /// Must run inside a `LocalSet`.
    async fn prompt(&self) -> Prompt {
        let (approver, listener) = (AskedApprover::new(), Arc::new(TestListener::default()));
        let (session, seen, info) =
            pair(&self.relay, &self.h, approver.clone(), listener.clone()).await;
        info.unwrap();
        approver.wait_asked().await;
        Prompt {
            session,
            seen,
            approver,
            listener,
        }
    }

    /// No copy of a key is left, and none is accepted.
    fn assert_no_key(&self) {
        assert!(!self.h.has_provided_crk());
        assert_eq!(self.h.secret_buffers().0, 0);
        let r = self.h.provide_crk(&self.crk);
        assert!(matches!(r, Err(FfiError::InvalidInput { .. })), "{r:?}");
        assert_eq!(self.h.secret_buffers().0, 0);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn provided_crk_approves() {
    let v = Prompted::new(10).await;
    tokio::task::LocalSet::new()
        .run_until(async {
            let p = v.prompt().await;
            v.h.provide_crk(&v.crk).unwrap();
            assert!(v.h.has_provided_crk());
            assert!(v.h.is_locked(), "a key alone approves nothing");
            assert!(p.listener.events().is_empty());
            p.approver.answer(ApprovalFfi::ApproveProvided);
            confirm_and_wait_active(&p.session, &p.seen).await;
            assert!(!v.h.is_locked());
            assert_eq!(v.h.secret_buffers(), (0, 1));
            v.assert_no_key();
            p.session.lock().await;
            assert_eq!(wait_ended(&p.listener).await, EndReasonFfi::Closed);

            // The vault is unlocked now: a key that is not its own is a denial.
            let p = v.prompt().await;
            v.h.provide_crk(&[7; 32]).unwrap();
            p.approver.answer(ApprovalFfi::ApproveProvided);
            assert_eq!(wait_ended(&p.listener).await, EndReasonFfi::Denied);
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn approve_provided_without_a_key_denies() {
    let v = Prompted::new(10).await;
    tokio::task::LocalSet::new()
        .run_until(async {
            let p = v.prompt().await;
            p.approver.answer(ApprovalFfi::ApproveProvided);
            assert_eq!(wait_ended(&p.listener).await, EndReasonFfi::Denied);
            assert_eq!(wait_closed(&p.seen).await, CloseReason::Denied);
            assert!(v.h.is_locked());
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn provide_crk_outside_a_call_is_refused_and_wiped() {
    let v = Prompted::new(10).await;
    v.assert_no_key();
    tokio::task::LocalSet::new()
        .run_until(async {
            let p = v.prompt().await;
            for len in [0, 31, 33] {
                let r = v.h.provide_crk(&vec![1; len]);
                assert!(matches!(r, Err(FfiError::InvalidInput { .. })), "{r:?}");
                assert!(!v.h.has_provided_crk());
            }
            p.approver.answer(ApprovalFfi::Deny);
            assert_eq!(wait_ended(&p.listener).await, EndReasonFfi::Denied);
            v.assert_no_key();
        })
        .await;
    assert_eq!(v.h.secret_buffers(), (0, 0), "a refused key is not copied");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_second_key_is_refused() {
    let v = Prompted::new(10).await;
    tokio::task::LocalSet::new()
        .run_until(async {
            let p = v.prompt().await;
            v.h.provide_crk(&v.crk).unwrap();
            let r = v.h.provide_crk(&[7; 32]);
            assert!(matches!(r, Err(FfiError::Busy { .. })), "{r:?}");
            assert_eq!(v.h.secret_buffers(), (1, 1));
            // The first one stays, and approves.
            p.approver.answer(ApprovalFfi::ApproveProvided);
            confirm_and_wait_active(&p.session, &p.seen).await;
            p.session.lock().await;
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_key_never_reaches_the_next_call() {
    let v = Prompted::new(2).await;
    tokio::task::LocalSet::new()
        .run_until(async {
            for (how, end) in [
                ("deny", EndReasonFfi::Denied),
                ("throw", EndReasonFfi::Denied),
                ("timeout", EndReasonFfi::ApprovalTimeout),
                ("browser", EndReasonFfi::Disconnected),
            ] {
                let p = v.prompt().await;
                v.h.provide_crk(&v.crk).unwrap();
                match how {
                    "deny" => p.approver.answer(ApprovalFfi::Deny),
                    "throw" => {
                        let e = FfiError::internal("thrown");
                        p.approver.answer.send(Err(e)).unwrap();
                    }
                    "browser" => p.session.cancel_pairing().unwrap(),
                    _ => {}
                }
                let ended = wait_ended(&p.listener).await;
                assert_eq!(ended, end, "{how}");
                v.assert_no_key();

                let p = v.prompt().await;
                assert!(!v.h.has_provided_crk(), "{how}");
                p.approver.answer(ApprovalFfi::ApproveProvided);
                assert_eq!(wait_ended(&p.listener).await, EndReasonFfi::Denied, "{how}");
                assert!(v.h.is_locked(), "{how}");
            }
        })
        .await;
}

/// A call that timed out is dropped only after the next one may have started.
#[tokio::test]
async fn an_ended_call_does_not_touch_the_next_ones_key() {
    let v = Prompted::new(10).await;
    let shared = v.h.shared.clone();
    let first = crate::handle::KeyCallGuard::start(&shared);
    v.h.provide_crk(&v.crk).unwrap();
    let second = crate::handle::KeyCallGuard::start(&shared);
    assert!(!v.h.has_provided_crk());
    assert_eq!(v.h.secret_buffers(), (0, 1));
    v.h.provide_crk(&v.crk).unwrap();
    assert!(first.finish().is_none());
    assert!(v.h.has_provided_crk());
    assert!(second.finish().is_some());
    v.assert_no_key();
}

#[tokio::test(flavor = "multi_thread")]
async fn lock_between_provide_and_answer_wipes_the_key() {
    let v = Prompted::new(10).await;
    tokio::task::LocalSet::new()
        .run_until(async {
            for round in 0..20 {
                let p = v.prompt().await;
                v.h.provide_crk(&v.crk).unwrap();
                if round % 2 == 0 {
                    v.h.clone().lock_at_once().await;
                } else {
                    v.h.clone().lock().await;
                }
                v.assert_no_key();
                p.approver.answer(ApprovalFfi::ApproveProvided);
                assert_eq!(wait_ended(&p.listener).await, EndReasonFfi::Locked);
                assert!(v.h.is_locked());
            }
        })
        .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn mailbox_taken_ignores_a_provided_key() {
    let v = Prompted::new(10).await;
    let (qr, url) = offer_at(&v.relay, 9);
    let _a = tokio_tungstenite::connect_async(&url).await.unwrap();
    let _b = tokio_tungstenite::connect_async(&url).await.unwrap();
    let approver = AskedApprover::new();
    let call = tokio::spawn(v.h.clone().serve_offer(
        qr,
        approver.clone(),
        Arc::new(TestListener::default()),
        None,
    ));
    approver.wait_asked().await;
    v.h.provide_crk(&v.crk).unwrap();
    approver.answer(ApprovalFfi::ApproveProvided);
    let r = call.await.unwrap();
    assert!(matches!(r, Err(FfiError::MailboxTaken { .. })), "{r:?}");
    assert!(v.h.is_locked());
    assert_eq!(v.h.secret_buffers(), (0, 1));
    v.assert_no_key();
}

/// Android's way: the answer brings the key. One handed over as well is not used.
#[tokio::test(flavor = "multi_thread")]
async fn old_approve_still_works() {
    let v = Prompted::new(10).await;
    tokio::task::LocalSet::new()
        .run_until(async {
            for extra in [false, true] {
                let p = v.prompt().await;
                if extra {
                    v.h.provide_crk(&[7; 32]).unwrap();
                }
                let crk = v.crk.clone();
                p.approver.answer(ApprovalFfi::Approve { crk });
                confirm_and_wait_active(&p.session, &p.seen).await;
                assert!(!v.h.is_locked());
                v.assert_no_key();
                p.session.lock().await;
                wait_ended(&p.listener).await;
                v.h.clone().lock().await;
            }
        })
        .await;
}
