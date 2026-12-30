// SPDX-License-Identifier: MIT
import Foundation
import XCTest

@testable import VaultFFI

final class SecretDataTests: XCTestCase {
  func test_secret_buffer_is_zeroed_on_release() async throws {
    // An approval of an earlier test may still be on its way out.
    try await eventually("no buffer left") { SecretData.liveBuffers == 0 }
    let freed = Freed()
    SecretData.onFree { freed.add(Array($0)) }
    defer { SecretData.onFree(nil) }
    useCopies(freed)
    XCTAssertEqual(freed.buffers, [[UInt8](repeating: 0, count: 32)])
    XCTAssertEqual(SecretData.liveBuffers, 0)
  }

  /// Makes one copy, shares it and lets both references go.
  private func useCopies(_ freed: Freed) {
    let secret = [UInt8](repeating: 0xA5, count: 32)
    let copy = secret.withUnsafeBytes(SecretData.copy)
    let shared = copy
    XCTAssertTrue(shared == Data(secret))
    XCTAssertEqual(SecretData.liveBuffers, 1)
    XCTAssertEqual(freed.buffers, [])
    withExtendedLifetime((copy, shared)) {}
  }

  func test_empty_secret_has_no_buffer() async throws {
    try await eventually("no buffer left") { SecretData.liveBuffers == 0 }
    XCTAssertEqual(SecretData.copy(UnsafeRawBufferPointer(start: nil, count: 0)), Data())
    XCTAssertEqual(SecretData.liveBuffers, 0)
  }

  func test_wipe_overwrites_the_bytes() {
    let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: 32, alignment: 16)
    defer { memory.deallocate() }
    memory.initializeMemory(as: UInt8.self, repeating: 0xA5)
    guard let start = memory.baseAddress else { return XCTFail("no memory") }
    var data = Data(bytesNoCopy: start, count: 32, deallocator: .none)
    data.wipe()
    XCTAssertTrue(data.isEmpty)
    XCTAssertEqual(Array(memory), [UInt8](repeating: 0, count: 32))
  }

  func test_created_vault_never_shows_its_secrets() async throws {
    let factory = try VaultFactory(config: .test())
    let created = try await factory.create(
      dir: temporaryDirectory().appendingPathComponent("v").path, appId: "todo",
      origin: "https://todo.example", store: MemoryStore())
    // Of the keys only the fact that they appear is reported, never the text.
    let groups = created.recoveryKey.split(separator: "-")
    for (i, text) in texts(of: created).enumerated() {
      XCTAssertTrue(text.contains("CreatedVault(<redacted>)"), "text \(i)")
      XCTAssertFalse(groups.contains { text.contains($0) }, "recovery key in text \(i)")
      XCTAssertFalse(text.contains("bytes"), "key data in text \(i)")
    }
    XCTAssertEqual(Mirror(reflecting: created).children.count, 0)
  }

  func test_replica_target_never_shows_its_credentials() {
    let targets: [(ReplicaTarget, String)] = [
      (.local(path: "/sesame"), "local"),
      (
        .s3(
          endpoint: "https://sesame.example", region: "sesame", bucket: "sesame", prefix: "sesame",
          accessKeyId: "sesame", secretAccessKey: "sesame", pathStyle: true), "s3"
      ),
      (.webDav(url: "https://u:sesame@dav.example/", user: "sesame", password: "sesame"), "webDav"),
    ]
    for (target, name) in targets {
      // The app passes targets in a NamedReplica, which has no description of its own.
      let named = NamedReplica(id: "r1", target: target)
      for (i, text) in (texts(of: target) + texts(of: named)).enumerated() {
        XCTAssertTrue(text.contains("ReplicaTarget.\(name)(<redacted>)"), "\(name), text \(i)")
        XCTAssertFalse(text.contains("sesame"), "\(name), text \(i)")
      }
      XCTAssertEqual(Mirror(reflecting: target).children.count, 0)
    }
  }

  func test_approval_never_shows_its_key() {
    let approval = ApprovalFfi.approve(crk: Data(repeating: 0xA5, count: 32))
    for (i, text) in texts(of: approval).enumerated() {
      XCTAssertTrue(text.contains("ApprovalFfi.approve(<redacted>)"), "text \(i)")
      XCTAssertFalse(text.contains("165") || text.contains("bytes"), "text \(i)")
    }
    XCTAssertEqual(Mirror(reflecting: approval).children.count, 0)
    XCTAssertEqual("\(ApprovalFfi.deny)", "ApprovalFfi.deny")
  }
}

/// `value` interpolated, converted and dumped, alone and inside other values.
private func texts<T>(of value: T) -> [String] {
  var dumped = ""
  dump(value, to: &dumped)
  var dumpedInside = ""
  dump(["key": Optional(value)], to: &dumpedInside)
  return [
    "\(value)", String(describing: value), String(reflecting: value),
    "\([value])", "\(Optional(value) as Any)", dumped, dumpedInside,
  ]
}

/// The buffers seen just before they were freed.
private final class Freed: @unchecked Sendable {
  private let lock = NSLock()
  private var seen: [[UInt8]] = []

  var buffers: [[UInt8]] { lock.withLock { seen } }

  func add(_ buffer: [UInt8]) { lock.withLock { seen.append(buffer) } }
}
