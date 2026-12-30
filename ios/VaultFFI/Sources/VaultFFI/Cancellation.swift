// SPDX-License-Identifier: MIT
import Foundation

/// Stub: ignores the Task's cancellation.
public func cancellable<T: Sendable>(
  _ body: @Sendable (CancelToken) async throws -> T
) async throws -> T {
  try await body(CancelToken())
}

extension VaultHandle {
  /// Stub: as `cancellable`, and leaves a session running.
  public func serveOfferCancellable(
    qr: String, approver: ApproverCallback, listener: SessionListener
  ) async throws -> SessionInfo {
    try await lockedIfCancelled { token in
      try await self.serveOffer(qr: qr, approver: approver, listener: listener, cancel: token)
    }
  }

  func lockedIfCancelled<T: Sendable>(
    _ body: @Sendable (CancelToken) async throws -> T
  ) async throws -> T {
    try await cancellable(body)
  }
}
