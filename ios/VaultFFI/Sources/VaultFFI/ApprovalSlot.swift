// SPDX-License-Identifier: MIT
import Foundation

/// Stub: takes every answer and hands on none.
public final class ApprovalSlot: Sendable {
  public init() {}

  @discardableResult
  public func deny() -> Bool { true }

  @discardableResult
  public func approve(crk: Data, with handle: VaultHandle) -> Bool { true }

  public func value() async throws -> ApprovalFfi { .deny }

  var isWaiting: Bool { false }
}
