// SPDX-License-Identifier: MIT
import Foundation
import VaultFFI
import XCTest

/// Locking at once, as the app does when it leaves the screen.
final class LockTests: XCTestCase {
  func test_lock_at_once_ends_the_session() async throws {
    let running = try await RunningSession.start(in: temporaryDirectory())
    await running.vault.handle.lockAtOnce()
    XCTAssertTrue(running.vault.handle.isLocked())
    XCTAssertNil(running.vault.handle.activeSession())
    let closed = try await running.standIn.reached("closed")
    XCTAssertTrue(closed.hasPrefix("closed:"), closed)
    let listener = running.listener
    try await eventually("the session's end") {
      listener.states == [.active, .ended(reason: .locked)]
    }
  }

  @MainActor
  func test_lock_from_the_main_thread_does_not_deadlock() async throws {
    let running = try await RunningSession.start(in: temporaryDirectory())
    let saves = running.vault.store.saves
    _ = try await running.standIn.ok("/put?k=colour&v=green")
    MainActor.assertIsolated()
    await running.vault.handle.lockAtOnce()
    MainActor.assertIsolated()
    XCTAssertTrue(running.vault.handle.isLocked())
    // The commit's mark is saved by now, and never from the main thread.
    XCTAssertGreaterThan(running.vault.store.saves, saves)
    XCTAssertFalse(running.vault.store.calledOnMain)
  }
}

/// A vault that serves the stand-in's browser.
private struct RunningSession: Sendable {
  let vault: TestVault
  let standIn: StandIn
  let listener: RecordingListener

  static func start(in root: URL) async throws -> RunningSession {
    let vault = try await TestVault.create(in: root)
    await vault.handle.lock()
    let standIn = StandIn()
    let (approver, listener) = (SlotApprover(), RecordingListener())
    let qr = try await standIn.pair()
    _ = try await vault.handle.serveOffer(qr: qr, approver: approver, listener: listener)
    approver.slot.answer(.approve(crk: vault.crk.withUnsafeBytes(SecretData.copy)))
    _ = try await standIn.ok("/confirm")
    _ = try await standIn.reached("active")
    try await eventually("the listener") { listener.states == [.active] }
    return RunningSession(vault: vault, standIn: standIn, listener: listener)
  }
}
