// SPDX-License-Identifier: MIT
//! [`CancelToken`]: explicit cancellation of a long call.

use std::sync::Arc;

use tokio::sync::watch;

/// Stops the calls it was passed to, for callers whose bindings do not.
///
/// The generated Kotlin code drops the Rust future when its coroutine is
/// cancelled, which aborts the call. The generated Swift code does not: it
/// keeps polling after its `Task` was cancelled. Swift therefore passes a
/// token and cancels it (`withTaskCancellationHandler`).
///
/// A cancelled call fails with `Cancelled`, once its work has stopped and
/// cleaned up; one that finished first returns its result. One token may serve
/// several calls. It stays cancelled: a later call with it does not start.
#[derive(Debug, uniffi::Object)]
pub struct CancelToken {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export]
impl CancelToken {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::Sender::new(false),
        })
    }

    /// Cancel every call that has this token. Doing it again, or after a call
    /// ended, does nothing. Returns at once, without waiting for the calls.
    pub fn cancel(&self) {
        // Not `send`: that keeps the old value while no call is waiting.
        self.cancelled.send_replace(true);
    }

    pub fn is_cancelled(&self) -> bool {
        *self.cancelled.borrow()
    }
}

impl CancelToken {
    /// Completes once the token is cancelled.
    pub(crate) async fn cancelled(&self) {
        // Fails only if the sender is gone, and `self` holds it.
        let _ = self.cancelled.subscribe().wait_for(|c| *c).await;
    }
}
