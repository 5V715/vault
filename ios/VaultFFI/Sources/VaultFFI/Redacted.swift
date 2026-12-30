// SPDX-License-Identifier: MIT

// Interpolating, printing or dumping these values never shows the secrets in them. The
// empty mirrors are for `dump` and `Mirror(reflecting:)`, which look at fields directly.
// A field printed on its own is an ordinary value: do not print those.

/// Holds the recovery key, the CRK and the manifest key.
extension CreatedVault: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "CreatedVault(<redacted>)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Can hold the CRK.
extension ApprovalFfi: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String {
    switch self {
    case .deny: "ApprovalFfi.deny"
    case .approve: "ApprovalFfi.approve(<redacted>)"
    case .approveProvided: "ApprovalFfi.approveProvided"
    }
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}

/// Holds the credentials of a replica. The address stays out as well: a WebDAV URL can
/// contain a password. `NamedReplica` shows its target through this.
extension ReplicaTarget: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String {
    switch self {
    case .local: "ReplicaTarget.local(<redacted>)"
    case .s3: "ReplicaTarget.s3(<redacted>)"
    case .webDav: "ReplicaTarget.webDav(<redacted>)"
    }
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}
