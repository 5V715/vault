// SPDX-License-Identifier: MIT
import Foundation
import VaultFFI
import XCTest

/// vault-ffi links into an iOS process and works there: async calls, callbacks
/// from Rust threads, records, errors and files.
final class SmokeTests: XCTestCase {
  func test_create_lock_and_reopen() async throws {
    let dir = try temporaryDirectory().appendingPathComponent("v").path
    let store = MemoryStore()
    let factory = try VaultFactory(config: config())

    let crk = try await createAndLock(factory, dir: dir, store: store)

    let reopened = try await factory.open(dir: dir, store: store)
    XCTAssertTrue(reopened.isLocked())
    XCTAssertEqual(
      reopened.binding(), BindingInfo(appId: "todo", origin: "https://todo.example"))
    let stats = try await reopened.stats()
    let before = try XCTUnwrap(stats.seq)
    let after = try await reopened.compactWithCrk(crk: crk)
    XCTAssertGreaterThan(after, before)
    XCTAssertTrue(reopened.isLocked())
    XCTAssertFalse(store.calledOnMain)
  }

  func test_errors_arrive_as_cases() async throws {
    let dir = try temporaryDirectory().path
    let factory = try VaultFactory(config: config())
    do {
      _ = try await factory.open(dir: dir, store: MemoryStore())
      XCTFail("opened an empty directory")
    } catch FfiError.NotFound {
      // expected
    }
  }

  func test_extra_ca_is_checked() throws {
    XCTAssertThrowsError(try VaultFactory(config: config(extraCaPem: "not a certificate"))) {
      guard case FfiError.Tls = $0 else { return XCTFail("unexpected error: \($0)") }
    }
  }

  /// Creates a vault, locks it and releases its handle. Returns its CRK.
  private func createAndLock(_ factory: VaultFactory, dir: String, store: MemoryStore)
    async throws -> Data
  {
    let created = try await factory.create(
      dir: dir, appId: "todo", origin: "https://todo.example", store: store)
    XCTAssertEqual(created.crk.count, 32)
    XCTAssertEqual(created.recoveryKey.split(separator: "-").count, 16)
    XCTAssertFalse(created.handle.isLocked())
    await created.handle.lock()
    XCTAssertTrue(created.handle.isLocked())
    return created.crk
  }

  private func config(extraCaPem: String? = nil) -> FactoryConfig {
    FactoryConfig(extraCaPem: extraCaPem, approvalTimeoutSecs: 60, idleTimeoutSecs: nil)
  }

  /// A new, empty directory, removed after the test.
  private func temporaryDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("vault-ffi-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }
}
