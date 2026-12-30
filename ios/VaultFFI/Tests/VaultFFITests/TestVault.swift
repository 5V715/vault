// SPDX-License-Identifier: MIT
import Foundation
import VaultFFI
import XCTest

/// A new vault in a temporary directory, with its own factory and keys.
struct TestVault: Sendable {
  let factory: VaultFactory
  let store: MemoryStore
  let handle: VaultHandle
  let recoveryKey: String
  let crk: Data
  let manifestKey: Data

  /// The CRK as the app holds it for one answer.
  func crkCopy() -> Data { crk.withUnsafeBytes(SecretData.copy) }

  /// Creates the vault in `root`/v; it is unlocked.
  static func create(in root: URL, approvalTimeoutSecs: UInt64 = 60) async throws -> TestVault {
    let factory = try VaultFactory(config: .test(approvalTimeoutSecs: approvalTimeoutSecs))
    let store = MemoryStore()
    let created = try await factory.create(
      dir: root.appendingPathComponent("v").path, appId: "todo",
      origin: "https://todo.example", store: store)
    return TestVault(
      factory: factory, store: store, handle: created.handle,
      recoveryKey: created.recoveryKey, crk: created.crk, manifestKey: created.manifestKey)
  }
}

extension FactoryConfig {
  static func test(extraCaPem: String? = nil, approvalTimeoutSecs: UInt64 = 60) -> FactoryConfig {
    FactoryConfig(
      extraCaPem: extraCaPem, approvalTimeoutSecs: approvalTimeoutSecs, idleTimeoutSecs: nil)
  }
}

extension XCTestCase {
  /// A new, empty directory, removed after the test.
  func temporaryDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vault-ffi-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }
}

/// Keeps the session states of one `serveOffer`.
final class RecordingListener: SessionListener, @unchecked Sendable {
  private let lock = NSLock()
  private var heard: [SessionStateFfi] = []
  private var onMain = false

  /// Whether Rust ever called on the main thread (see `MemoryStore.calledOnMain`).
  var calledOnMain: Bool { lock.withLock { onMain } }

  var states: [SessionStateFfi] { lock.withLock { heard } }

  func onState(sessionId: UInt64, state: SessionStateFfi) throws {
    lock.withLock {
      onMain = onMain || Thread.isMainThread
      heard.append(state)
    }
  }
}

/// Passes each prompt to one slot, as the app's approver does.
final class SlotApprover: ApproverCallback, @unchecked Sendable {
  let slot = ApprovalSlot()
  private let lock = NSLock()
  private var asked: [ApprovalRequestFfi] = []
  private var thrown: (any Error)?

  var requests: [ApprovalRequestFfi] { lock.withLock { asked } }
  /// What `slot.value()` threw.
  var error: (any Error)? { lock.withLock { thrown } }

  func approve(request: ApprovalRequestFfi) async throws -> ApprovalFfi {
    lock.withLock { asked.append(request) }
    do {
      return try await slot.value()
    } catch {
      lock.withLock { thrown = error }
      throw error
    }
  }
}

/// A call in its own Task, whose end can be waited for with a limit: a call that ignores
/// its cancellation then fails the test instead of holding it up.
final class Call<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var outcome: Result<T, any Error>?
  private var task: Task<Void, Never>?

  init(_ body: @escaping @Sendable () async throws -> T) {
    task = Task {
      let result: Result<T, any Error>
      do {
        result = .success(try await body())
      } catch {
        result = .failure(error)
      }
      self.lock.withLock { self.outcome = result }
    }
  }

  var isFinished: Bool { lock.withLock { outcome != nil } }

  func cancel() { task?.cancel() }

  /// The result; throws `TimedOut` if there is none after `seconds`.
  func value(within seconds: Double) async throws -> T {
    try await eventually("the call's end", within: seconds) { self.isFinished }
    guard let ended = lock.withLock({ self.outcome }) else {
      throw TimedOut(what: "the call's end")
    }
    return try ended.get()
  }
}

struct TimedOut: Error {
  let what: String
}

/// Waits until `condition` holds; throws `TimedOut` after `seconds`.
func eventually(
  _ what: String, within seconds: Double = 10, _ condition: @Sendable () -> Bool
) async throws {
  let clock = ContinuousClock()
  let deadline = clock.now + .seconds(seconds)
  while !condition() {
    if clock.now >= deadline { throw TimedOut(what: what) }
    try await Task.sleep(for: .milliseconds(10))
  }
}

/// A continuation that is resumed once: a connection or listener can report several
/// states, and only the first that decides counts.
final class FirstResult: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, any Error>?

  init(_ continuation: CheckedContinuation<Void, any Error>) { self.continuation = continuation }

  func finish(_ result: Result<Void, any Error>) {
    let waiting = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
      defer { continuation = nil }
      return continuation
    }
    waiting?.resume(with: result)
  }
}

/// Checks that `call`, just cancelled, throws `CancellationError` within 2 s.
func assertCancelled<T: Sendable>(
  _ call: Call<T>, file: StaticString = #filePath, line: UInt = #line
) async {
  do {
    _ = try await call.value(within: 2)
    XCTFail("the cancelled call returned a result", file: file, line: line)
  } catch is CancellationError {
    // expected
  } catch {
    XCTFail("not a CancellationError: \(error)", file: file, line: line)
  }
}
