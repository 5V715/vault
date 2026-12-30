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
    XCTAssertFalse(approver.slot.answer(.deny))
  }

  func test_late_answer_is_refused_and_wiped() async throws {
    let slot = ApprovalSlot()
    let call = Call { try await slot.value() }
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(call.isFinished)
    call.cancel()
    await assertCancelled(call)

    let crk = secret()
    XCTAssertFalse(slot.answer(.approve(crk: crk)))
    XCTAssertTrue(isZero(crk))
  }

  func test_second_answer_is_refused_and_wiped() async throws {
    let slot = ApprovalSlot()
    let (first, second) = (secret(), secret())
    XCTAssertTrue(slot.answer(.approve(crk: first)))
    XCTAssertFalse(slot.answer(.approve(crk: second)))
    XCTAssertTrue(isZero(second))
    let taken = try await Call { try await slot.value() }.value(within: 2)
    XCTAssertTrue(taken == .approve(crk: secret()))

    // Taken: nothing is wiped any more, and nothing is given twice.
    XCTAssertFalse(slot.answer(.deny))
    await assertCancelled(Call { try await slot.value() })
    XCTAssertFalse(isZero(first))
  }

  func test_answer_nobody_took_is_wiped() async throws {
    let slot = ApprovalSlot()
    let crk = secret()
    XCTAssertTrue(slot.answer(.approve(crk: crk)))
    let call = Call {
      while !Task.isCancelled { await Task.yield() }
      return try await slot.value()
    }
    call.cancel()
    await assertCancelled(call)
    XCTAssertTrue(isZero(crk))
  }

  func test_answer_wakes_the_waiting_approver() async throws {
    let slot = ApprovalSlot()
    let call = Call { try await slot.value() }
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(call.isFinished)
    XCTAssertTrue(slot.answer(.approve(crk: secret())))
    let answer = try await call.value(within: 2)
    XCTAssertTrue(answer == .approve(crk: secret()))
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

    XCTAssertTrue(approver.slot.answer(.approve(crk: vault.crk.withUnsafeBytes(SecretData.copy))))
    _ = try await standIn.ok("/confirm")
    _ = try await standIn.reached("active")
    _ = try await standIn.ok("/put?k=colour&v=green")
    let value = try await standIn.ok("/get?k=colour")
    XCTAssertEqual(value, "green")
    try await eventually("the listener") { listener.states == [.active] }
    XCTAssertEqual(vault.handle.activeSession(), info.sessionId)
    // Rust has its own copy: the one that carried the key across is overwritten.
    try await eventually("the CRK's copy to go") { SecretData.liveBuffers == 0 }
    await vault.handle.lockAtOnce()
  }
}

private final class ThrowingApprover: ApproverCallback {
  func approve(request: ApprovalRequestFfi) async throws -> ApprovalFfi {
    throw CancellationError()
  }
}

/// Stands for a CRK.
private func secret() -> Data { Data(repeating: 0xA5, count: 32) }

private func isZero(_ data: Data) -> Bool { data.count == 32 && data.allSatisfy { $0 == 0 } }
