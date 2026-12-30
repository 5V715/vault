// SPDX-License-Identifier: MIT
import Foundation

/// One approval prompt's answer, handed from the screen to vault-ffi's approver call.
///
/// `approve(request:)` makes a new slot, shows the prompt with it and returns
/// `try await slot.value()`; the screen calls `approve` or `deny`. One slot serves one
/// prompt: do not keep it in the approver. When Rust gives up on the prompt (timeout,
/// lock, the browser left) it cancels the Task of that call, and `value()` throws, which
/// counts as a denial.
///
/// The slot never holds the CRK: `approve` hands it to Rust, which wipes it when the
/// approver call ends. Any thread may call this; nothing here needs the main one.
public final class ApprovalSlot: Sendable {
  private enum State {
    /// No answer yet; `waiter` is the call of `value()`, once there is one.
    case open(waiter: CheckedContinuation<Void, Never>?)
    /// `.deny` or `.approveProvided`, never one that carries a key.
    case answered(ApprovalFfi)
    /// `value()` returned the answer.
    case taken
    /// `value()` was cancelled.
    case abandoned
  }

  private let lock = NSLock()
  /// Only touched while `lock` is held.
  nonisolated(unsafe) private var state = State.open(waiter: nil)

  public init() {}

  /// The user said no. False if the prompt is gone or already answered.
  @discardableResult
  public func deny() -> Bool {
    answer { .deny } == .deny
  }

  /// The user compared the codes and unlocked `crk`, the key of the vault `handle`, whose
  /// approver call this slot belongs to.
  ///
  /// False if the prompt is gone or already answered. Also false if Rust refuses the key
  /// (the approver call just ended): the prompt is then denied.
  ///
  /// `crk` is wiped in place in any case: every `Data` that shares its buffer reads zeros
  /// then. Give each answer its own `SecretData.copy`.
  @discardableResult
  public func approve(crk: Data, with handle: VaultHandle) -> Bool {
    defer { crk.overwriteShared() }
    // Under the lock, so that of two answers only the first gives a key. Rust only
    // stores it: the call does not wait and does not call back.
    return answer {
      do {
        try handle.provideCrk(crk: crk)
        return .approveProvided
      } catch {
        return .deny
      }
    } == .approveProvided
  }

  /// Waits for the answer. For one caller, once; a second call throws.
  ///
  /// Throws `CancellationError` when its Task is cancelled. That also closes the slot.
  public func value() async throws -> ApprovalFfi {
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let waits = lock.withLock { () -> Bool in
          guard case .open(waiter: .none) = state else { return false }
          state = .open(waiter: continuation)
          return true
        }
        if !waits { continuation.resume() }
      }
    } onCancel: {
      abandon()
    }
    return try lock.withLock {
      guard case .answered(let answer) = state else { throw CancellationError() }
      state = .taken
      return answer
    }
  }

  /// Whether a call of `value()` waits for the answer. Tests only.
  var isWaiting: Bool {
    lock.withLock {
      guard case .open(waiter: .some) = state else { return false }
      return true
    }
  }

  /// Settles the slot with the answer `make` returns; nil, without calling it, if the
  /// prompt is gone or already answered.
  private func answer(_ make: () -> ApprovalFfi) -> ApprovalFfi? {
    var waiter: CheckedContinuation<Void, Never>?
    let given = lock.withLock { () -> ApprovalFfi? in
      guard case .open(let waiting) = state else { return nil }
      waiter = waiting
      let answer = make()
      state = .answered(answer)
      return answer
    }
    waiter?.resume()
    return given
  }

  private func abandon() {
    var waiter: CheckedContinuation<Void, Never>?
    lock.withLock {
      if case .open(let waiting) = state { waiter = waiting }
      if case .taken = state { return }
      state = .abandoned
    }
    waiter?.resume()
  }
}
