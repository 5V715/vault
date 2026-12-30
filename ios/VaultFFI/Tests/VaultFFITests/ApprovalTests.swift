// SPDX-License-Identifier: MIT
import Foundation
import XCTest

@testable import VaultFFI

/// Approving, denying and running out of time, with a browser on the other side.
final class ApprovalTests: XCTestCase {
  func test_approval_timeout_cancels_the_waiting_approver() async throws {
    // The limit also covers the wait for the browser's request, which takes a slow
    // runner some time.
    let vault = try await TestVault.create(in: temporaryDirectory(), approvalTimeoutSecs: 3)
    let (approver, listener) = (SlotApprover(), RecordingListener())
    let qr = try await StandIn().pair()
    _ = try await vault.handle.serveOffer(qr: qr, approver: approver, listener: listener)
    try await eventually("the session's end") {
      listener.states == [.ended(reason: .approvalTimeout)]
    }
    XCTAssertEqual(approver.requests.count, 1)
    try await eventually("the approver's end") { approver.error != nil }
    XCTAssertTrue(approver.error is CancellationError)
    try await eventually("no approver call left") { uniffiForeignFutureHandleCountVaultFfi() == 0 }
    XCTAssertFalse(approver.slot.deny())
  }

  func test_late_answer_is_refused_and_wiped() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let slot = ApprovalSlot()
    let call = Call { try await slot.value() }
    try await eventually("value() waiting") { slot.isWaiting }
    call.cancel()
    await assertCancelled(call)

    let crk = Data(repeating: 0xA5, count: 32)
    XCTAssertFalse(slot.approve(crk: crk, with: vault.handle))
    XCTAssertTrue(isZero(crk))
    XCTAssertFalse(slot.deny())
  }

  func test_second_answer_is_refused_and_wiped() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let slot = ApprovalSlot()
    XCTAssertTrue(slot.deny())
    let crk = Data(repeating: 0xA5, count: 32)
    XCTAssertFalse(slot.approve(crk: crk, with: vault.handle))
    XCTAssertTrue(isZero(crk))
    let taken = try await Call { try await slot.value() }.value(within: 2)
    XCTAssertEqual(taken, .deny)
    // Given once only.
    await assertCancelled(Call { try await slot.value() })
  }

  func test_answer_wakes_the_waiting_approver() async throws {
    let slot = ApprovalSlot()
    let call = Call { try await slot.value() }
    try await eventually("value() waiting") { slot.isWaiting }
    XCTAssertTrue(slot.deny())
    let answer = try await call.value(within: 2)
    XCTAssertEqual(answer, .deny)
  }

  /// Rust refuses the key: the prompt must not stay open, and must not approve.
  func test_approve_that_rust_refuses_denies() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let slot = ApprovalSlot()
    let crk = Data(repeating: 0xA5, count: 32)
    XCTAssertFalse(slot.approve(crk: crk, with: vault.handle))
    XCTAssertTrue(isZero(crk))
    XCTAssertFalse(vault.handle.hasProvidedCrk())
    let answer = try await Call { try await slot.value() }.value(within: 2)
    XCTAssertEqual(answer, .deny)
  }

  func test_throwing_approver_denies() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    await vault.handle.lock()
    let listener = RecordingListener()
    let standIn = StandIn()
    let qr = try await standIn.pair()
    _ = try await vault.handle.serveOffer(
      qr: qr, approver: ThrowingApprover(), listener: listener)
    let closed = try await standIn.reached("closed")
    XCTAssertTrue(closed.hasPrefix("closed:"), closed)
    try await eventually("the session's end") { listener.states == [.ended(reason: .denied)] }
    XCTAssertTrue(vault.handle.isLocked())
  }

  func test_approve_serves_and_commits() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    await vault.handle.lock()
    let (approver, listener) = (SlotApprover(), RecordingListener())
    let standIn = StandIn()
    let qr = try await standIn.pair()
    let offer = try vault.factory.parseOffer(qr: qr)
    let info = try await vault.handle.serveOfferCancellable(
      qr: qr, approver: approver, listener: listener)
    let shown = try await standIn.ok("/sas")
    XCTAssertEqual(shown, info.sas)
    try await eventually("the prompt") { approver.requests.count == 1 }
    XCTAssertEqual(
      approver.requests,
      [
        ApprovalRequestFfi(
          appId: "todo", origin: "https://todo.example", relayHost: offer.relayHost,
          deviceName: "Stand-in Browser", sas: info.sas, mailboxTaken: false)
      ])
    XCTAssertTrue(vault.handle.isLocked())

    XCTAssertTrue(approver.slot.approve(crk: vault.crkCopy(), with: vault.handle))
    XCTAssertFalse(approver.slot.approve(crk: vault.crkCopy(), with: vault.handle))  // a double tap
    _ = try await standIn.ok("/confirm")
    _ = try await standIn.reached("active")
    _ = try await standIn.ok("/put?k=colour&v=green")
    let value = try await standIn.ok("/get?k=colour")
    XCTAssertEqual(value, "green")
    try await eventually("the listener") { listener.states == [.active] }
    XCTAssertEqual(vault.handle.activeSession(), info.sessionId)
    XCTAssertFalse(vault.handle.hasProvidedCrk())
    try await eventually("the CRK's copies to go") { SecretData.liveBuffers == 0 }
    await vault.handle.lockAtOnce()
  }

  /// The calls the slot makes, without the slot.
  func test_provided_crk_approves() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    await vault.handle.lock()
    XCTAssertThrowsError(try vault.handle.provideCrk(crk: vault.crk)) {
      guard case FfiError.InvalidInput = $0 else { return XCTFail("unexpected error: \($0)") }
    }
    let (approver, listener) = (ProvidingApprover(vault: vault), RecordingListener())
    let standIn = StandIn()
    let qr = try await standIn.pair()
    _ = try await vault.handle.serveOffer(qr: qr, approver: approver, listener: listener)
    _ = try await standIn.ok("/confirm")
    _ = try await standIn.reached("active")
    XCTAssertTrue(approver.secondWasRefused)
    XCTAssertFalse(vault.handle.isLocked())
    XCTAssertFalse(vault.handle.hasProvidedCrk())
    await vault.handle.lockAtOnce()
  }

  /// What the app does when it leaves the screen with a prompt open.
  func test_lock_denies_an_open_prompt() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    await vault.handle.lock()
    let (approver, listener) = (SlotApprover(), RecordingListener())
    let qr = try await StandIn().pair()
    _ = try await vault.handle.serveOffer(qr: qr, approver: approver, listener: listener)
    try await eventually("the open prompt") { approver.slot.isWaiting }
    XCTAssertEqual(approver.requests.count, 1)
    await vault.handle.lockAtOnce()

    // Also before the approver's Task heard of it: Rust takes no key any more.
    let crk = Data(vault.crk)
    XCTAssertFalse(approver.slot.approve(crk: crk, with: vault.handle))
    XCTAssertTrue(isZero(crk))
    XCTAssertFalse(vault.handle.hasProvidedCrk())
    try await eventually("the session's end") { listener.states == [.ended(reason: .locked)] }
    try await eventually("no approver call left") { uniffiForeignFutureHandleCountVaultFfi() == 0 }
    XCTAssertTrue(vault.handle.isLocked())
  }

  /// The slot throws when the lock comes and nobody answers.
  func test_lock_cancels_the_waiting_approver() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    let (approver, listener) = (SlotApprover(), RecordingListener())
    let qr = try await StandIn().pair()
    _ = try await vault.handle.serveOffer(qr: qr, approver: approver, listener: listener)
    try await eventually("the open prompt") { approver.slot.isWaiting }
    await vault.handle.lockAtOnce()
    try await eventually("the approver's end") { approver.error != nil }
    XCTAssertTrue(approver.error is CancellationError)
    XCTAssertFalse(approver.slot.deny())
    try await eventually("the session's end") { listener.states == [.ended(reason: .locked)] }
  }

  /// Approve, then leave the app at once: Rust may drop the approver call before, while
  /// or after it reads the answer.
  func test_lock_right_after_approve_leaves_no_key() async throws {
    let vault = try await TestVault.create(in: temporaryDirectory())
    await vault.handle.lock()
    let standIn = StandIn()
    for round in 1...50 {
      let (approver, listener) = (SlotApprover(), RecordingListener())
      let qr = try await standIn.pair()
      _ = try await vault.handle.serveOffer(qr: qr, approver: approver, listener: listener)
      try await eventually("the prompt") { approver.requests.count == 1 }
      XCTAssertTrue(approver.slot.approve(crk: vault.crkCopy(), with: vault.handle), "\(round)")
      await vault.handle.lockAtOnce()
      XCTAssertFalse(vault.handle.hasProvidedCrk(), "round \(round)")
      XCTAssertTrue(vault.handle.isLocked(), "round \(round)")
      try await eventually("the session's end") {
        listener.states.last == .ended(reason: .locked)
      }
      XCTAssertTrue(vault.handle.isLocked(), "round \(round), after the session")
      XCTAssertThrowsError(try vault.handle.provideCrk(crk: vault.crk), "round \(round)")
    }
    try await eventually("the CRK's copies to go") { SecretData.liveBuffers == 0 }
  }
}

private final class ThrowingApprover: ApproverCallback {
  func approve(request: ApprovalRequestFfi) async throws -> ApprovalFfi {
    throw CancellationError()
  }
}

/// Hands the CRK over twice, then approves with it.
private final class ProvidingApprover: ApproverCallback, @unchecked Sendable {
  private let vault: TestVault
  private let lock = NSLock()
  private var refused = false

  init(vault: TestVault) { self.vault = vault }

  var secondWasRefused: Bool { lock.withLock { refused } }

  func approve(request: ApprovalRequestFfi) async throws -> ApprovalFfi {
    try vault.handle.provideCrk(crk: vault.crk)
    do {
      try vault.handle.provideCrk(crk: vault.crk)
    } catch FfiError.Busy {
      lock.withLock { refused = true }
    }
    return .approveProvided
  }
}

private func isZero(_ data: Data) -> Bool { data.count == 32 && data.allSatisfy { $0 == 0 } }
