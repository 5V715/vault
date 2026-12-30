// SPDX-License-Identifier: MIT
// Stand-ins for the generated bindings that return wrong values, to see the
// smoke tests fail. Replaced by Generated/vault_ffi.swift in the next commit.
import Foundation

public protocol HighWaterStore: AnyObject, Sendable {
  func load() throws -> Data?
  func save(state: Data) throws
}

public enum FfiError: Error {
  case NotFound(detail: String)
  case Tls(detail: String)
}

public struct FactoryConfig: Sendable {
  public init(extraCaPem: String?, approvalTimeoutSecs: UInt64, idleTimeoutSecs: UInt64?) {}
}

public struct BindingInfo: Equatable, Sendable {
  let appId: String
  let origin: String
  public init(appId: String, origin: String) {
    self.appId = appId
    self.origin = origin
  }
}

public struct VaultStats: Sendable {
  public let seq: UInt64?
}

public struct CreatedVault: Sendable {
  public let handle = VaultHandle()
  public let recoveryKey = ""
  public let crk = Data()
}

public final class VaultHandle: Sendable {
  public func isLocked() -> Bool { false }
  public func binding() -> BindingInfo { BindingInfo(appId: "", origin: "") }
  public func lock() async {}
  public func stats() async throws -> VaultStats { VaultStats(seq: 0) }
  public func compactWithCrk(crk: Data) async throws -> UInt64 { 0 }
}

public final class VaultFactory: Sendable {
  public init(config: FactoryConfig) throws {}
  public func create(dir: String, appId: String, origin: String, store: HighWaterStore)
    async throws -> CreatedVault
  { CreatedVault() }
  public func open(dir: String, store: HighWaterStore) async throws -> VaultHandle { VaultHandle() }
}
