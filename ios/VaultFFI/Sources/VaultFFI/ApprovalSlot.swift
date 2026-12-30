// SPDX-License-Identifier: MIT
import Foundation

/// Stub: takes every answer and hands on none.
public final class ApprovalSlot: Sendable {
  public init() {}

  @discardableResult
  public func answer(_ a: ApprovalFfi) -> Bool { true }

  public func value() async throws -> ApprovalFfi { .deny }
}
