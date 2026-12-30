// SPDX-License-Identifier: MIT
import Foundation
import VaultFFI

/// The vault's state blob in memory (the app seals it in a file).
final class MemoryStore: HighWaterStore, @unchecked Sendable {
  private let lock = NSLock()
  private var saved: Data?
  private var onMain = false

  /// Whether Rust ever called on the main thread. It must not: a call that
  /// waits for the main thread deadlocks with a main thread that waits for Rust.
  var calledOnMain: Bool { lock.withLock { onMain } }

  func load() throws -> Data? {
    lock.withLock {
      onMain = onMain || Thread.isMainThread
      return saved
    }
  }

  func save(state: Data) throws {
    lock.withLock {
      onMain = onMain || Thread.isMainThread
      saved = state
    }
  }
}
