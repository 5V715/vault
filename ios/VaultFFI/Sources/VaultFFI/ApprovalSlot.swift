// SPDX-License-Identifier: MIT
import Foundation

/// One approval prompt's answer, handed from the screen to vault-ffi's approver call.
///
/// `approve(request:)` returns `try await slot.value()`; the screen calls `answer`. When
/// Rust gives up on the prompt (timeout, lock, the browser left) it cancels the Task of
/// that call, and `value()` throws, which counts as a denial. An answer nobody takes any
/// more is wiped. Any thread may call this; nothing here needs the main one.
public final class ApprovalSlot: Sendable {
  private enum State {
    /// No answer yet; `waiter` is the call of `value()`, once there is one.
    case open(waiter: CheckedContinuation<Void, Never>?)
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

  /// Gives the answer. False, and `a` wiped, if the prompt is gone or already answered.
  ///
  /// The CRK is wiped in place: every `Data` that shares its buffer reads zeros then.
  @discardableResult
  public func answer(_ a: ApprovalFfi) -> Bool {
    var waiter: CheckedContinuation<Void, Never>?
    let accepted = lock.withLock { () -> Bool in
      guard case .open(let waiting) = state else { return false }
      waiter = waiting
      state = .answered(a)
      return true
    }
    guard accepted else {
      a.wipe()
      return false
    }
    waiter?.resume()
    return true
  }

  /// Waits for the answer. For one caller, once; a second call throws.
  ///
  /// Throws `CancellationError` when its Task is cancelled. That also closes the slot
  /// and wipes an answer that was given but not returned yet.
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

  private func abandon() {
    var waiter: CheckedContinuation<Void, Never>?
    var unused: ApprovalFfi?
    lock.withLock {
      switch state {
      case .open(let waiting): waiter = waiting
      case .answered(let answer): unused = answer
      case .taken, .abandoned: return
      }
      state = .abandoned
    }
    unused?.wipe()
    waiter?.resume()
  }
}

extension ApprovalFfi {
  /// Overwrites the CRK it carries, in every `Data` that shares the buffer.
  func wipe() {
    if case .approve(let crk) = self { crk.overwriteShared() }
  }
}
