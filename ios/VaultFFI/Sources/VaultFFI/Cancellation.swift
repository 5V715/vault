// SPDX-License-Identifier: MIT
import Foundation

/// Runs `body` with a token that is cancelled when the surrounding Task is. Pass it
/// to the vault-ffi call in `body`: the generated code keeps waiting for a call whose
/// Task was cancelled, so without the token the call would run to its end.
///
/// Throws `CancellationError` when the token stopped the call, or when the Task was
/// cancelled before (then `body` does not run). A call that finished first returns its
/// result, also in a cancelled Task.
public func cancellable<T: Sendable>(
  _ body: @Sendable (CancelToken) async throws -> T
) async throws -> T {
  try Task.checkCancellation()
  let token = CancelToken()
  return try await withTaskCancellationHandler {
    do {
      return try await body(token)
    } catch FfiError.Cancelled {
      throw CancellationError()
    }
  } onCancel: {
    token.cancel()
  }
}

extension VaultHandle {
  /// `serveOffer` that ends with the surrounding Task: once cancelled, it throws and
  /// leaves no session. The cancel can come too late to stop the handshake; the vault
  /// is then locked at once, which ends the session it started (and any other one).
  ///
  /// A session that was returned is the caller's to end, with `lockAtOnce()`.
  public func serveOfferCancellable(
    qr: String, approver: ApproverCallback, listener: SessionListener
  ) async throws -> SessionInfo {
    try await lockedIfCancelled { token in
      try await self.serveOffer(qr: qr, approver: approver, listener: listener, cancel: token)
    }
  }

  /// `cancellable`, but a result that arrives in a cancelled Task locks the vault.
  func lockedIfCancelled<T: Sendable>(
    _ body: @Sendable (CancelToken) async throws -> T
  ) async throws -> T {
    let result = try await cancellable(body)
    if Task.isCancelled {
      await lockAtOnce()
      throw CancellationError()
    }
    return result
  }
}
