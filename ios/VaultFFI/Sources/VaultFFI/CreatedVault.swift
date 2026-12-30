// SPDX-License-Identifier: MIT

/// Interpolating, printing or dumping a new vault never shows its recovery key, CRK or
/// manifest key. Its fields themselves are ordinary values: do not print those.
extension CreatedVault: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "CreatedVault(<redacted>)" }
  public var debugDescription: String { description }
  /// Without children: `dump` and `Mirror(reflecting:)` find no field.
  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
