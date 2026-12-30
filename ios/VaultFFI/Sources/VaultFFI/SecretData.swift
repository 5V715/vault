// SPDX-License-Identifier: MIT
import Foundation

/// Stub: plain copies.
public enum SecretData {
  public static func copy(_ bytes: UnsafeRawBufferPointer) -> Data { Data(bytes) }

  #if DEBUG
  public static var liveBuffers: Int { -1 }

  static func onFree(_ hook: (@Sendable (UnsafeRawBufferPointer) -> Void)?) {}
  #endif
}

extension Data {
  public mutating func wipe() {}
}
