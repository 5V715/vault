// SPDX-License-Identifier: MIT
import Foundation
import XCTest

@testable import VaultFFI

/// Cancelling a Swift Task ends the vault-ffi call in it.
final class CancellationTests: XCTestCase {
  func test_cancelled_task_stops_replicate() async throws {
    let root = try temporaryDirectory()
    let vault = try await TestVault.create(in: root)
    let server = try await HangingServer.start()
    defer { server.stop() }
    let url = server.url
    let call = Call {
      try await cancellable { token in
        try await vault.handle.replicate(
          manifestKey: vault.manifestKey, targets: [webDav(url)], cancel: token)
      }
    }
    await server.accepted()
    XCTAssertFalse(call.isFinished)
    call.cancel()
    await assertCancelled(call)

    // At once: not `Busy`.
    let replica = root.appendingPathComponent("replica").path
    let results = try await vault.handle.replicate(
      manifestKey: vault.manifestKey,
      targets: [NamedReplica(id: "r2", target: .local(path: replica))])
    XCTAssertEqual(results.count, 1)
    guard case .synced = results.first?.outcome else {
      return XCTFail("not synced: \(results)")
    }
  }

  func test_cancelled_task_stops_restore_and_leaves_nothing() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let phone = try temporaryDirectory()
    let server = try await HangingServer.start()
    defer { server.stop() }
    let url = server.url
    let call = Call {
      try await cancellable { token in
        try await vault.factory.restore(
          dir: phone.appendingPathComponent("v").path, source: webDav(url).target,
          sourceId: "r1", recoveryKey: vault.recoveryKey, store: MemoryStore(), cancel: token)
      }
    }
    await server.accepted()
    XCTAssertFalse(call.isFinished)
    call.cancel()
    await assertCancelled(call)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: phone.path), [])
  }

  func test_cancelled_task_stops_serve_offer() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let standIn = StandIn()
    let qr = try await standIn.pair()
    // The browser leaves: the call waits for it for 30 s.
    _ = try await standIn.ok("/cancel")
    let call = Call {
      try await vault.handle.serveOfferCancellable(
        qr: qr, approver: SlotApprover(), listener: RecordingListener())
    }
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertFalse(call.isFinished)
    call.cancel()
    await assertCancelled(call)
    XCTAssertNil(vault.handle.activeSession())
  }

  /// The cancel comes after the handshake: serveOffer has a session, but nobody is left
  /// who would end it.
  func test_session_of_a_cancelled_task_is_locked() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let standIn = StandIn()
    let qr = try await standIn.pair()
    let listener = RecordingListener()
    let call = Call {
      try await vault.handle.lockedIfCancelled { token in
        let info = try await vault.handle.serveOffer(
          qr: qr, approver: SlotApprover(), listener: listener, cancel: token)
        cancelCurrentTask()
        return info
      }
    }
    await assertCancelled(call)
    XCTAssertTrue(vault.handle.isLocked())
    let closed = try await standIn.reached("closed")
    XCTAssertTrue(closed.hasPrefix("closed:"), closed)
    try await eventually("the session's end") { listener.states == [.ended(reason: .locked)] }
  }

  func test_task_cancelled_before_the_call() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let store = vault.store
    let saves = store.saves
    let entered = Entered()
    let call = Call {
      while !Task.isCancelled { await Task.yield() }
      return try await cancellable { token in
        entered.mark()
        return try await vault.handle.compactWithCrk(crk: vault.crk, cancel: token)
      }
    }
    call.cancel()
    await assertCancelled(call)
    XCTAssertFalse(entered.isMarked)
    XCTAssertEqual(store.saves, saves)
  }

  func test_results_and_other_errors_pass_through() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let locked = try await cancellable { _ in try await vault.handle.stats().locked }
    XCTAssertFalse(locked)
    await vault.handle.lock()
    do {
      _ = try await cancellable { token in
        try await vault.handle.compactWithCrk(crk: Data(count: 3), cancel: token)
      }
      XCTFail("compacted with a short key")
    } catch FfiError.InvalidInput {
      // expected
    }
  }
}

private func webDav(_ url: String) -> NamedReplica {
  NamedReplica(id: "r1", target: .webDav(url: url, user: "u", password: "p"))
}

/// Not inline: async code would pick the async `withUnsafeCurrentTask`.
private func cancelCurrentTask() {
  withUnsafeCurrentTask { task in _ = task?.cancel() }
}

private final class Entered: @unchecked Sendable {
  private let lock = NSLock()
  private var marked = false

  var isMarked: Bool { lock.withLock { marked } }

  func mark() { lock.withLock { marked = true } }
}
