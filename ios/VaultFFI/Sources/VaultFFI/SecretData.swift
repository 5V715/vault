// SPDX-License-Identifier: MIT
import Foundation

/// Buffers for secrets that are kept as `Data`, above all the CRK: they are overwritten
/// also when somebody else, such as a framework or a closure, had the last reference.
///
/// Best effort. A changed or converted copy (`Array(d)`, `d.append(…)`) is an ordinary
/// buffer, and so are those in which the generated code passes `Data` to Rust.
/// `VaultHandle.provideCrk` makes none.
public enum SecretData {
  /// A copy whose buffer is overwritten when the last reference goes.
  ///
  /// Not for secrets of up to 14 bytes, such as a short password: Foundation may store
  /// those inside the `Data` itself, which nobody overwrites. `liveBuffers` does not
  /// count them then.
  public static func copy(_ bytes: UnsafeRawBufferPointer) -> Data {
    guard let source = bytes.baseAddress, bytes.count > 0 else { return Data() }
    guard let buffer = malloc(bytes.count) else {
      preconditionFailure("out of memory")
    }
    memcpy(buffer, source, bytes.count)
    #if DEBUG
    probe.withLock { SecretData.live += 1 }
    #endif
    return Data(
      bytesNoCopy: buffer, count: bytes.count,
      deallocator: .custom { pointer, count in
        overwrite(UnsafeMutableRawBufferPointer(start: pointer, count: count))
        #if DEBUG
        let hook = SecretData.probe.withLock { () -> Hook? in
          SecretData.live -= 1
          return SecretData.beforeFree
        }
        hook?(UnsafeRawBufferPointer(start: pointer, count: count))
        #endif
        free(pointer)
      })
  }

  #if DEBUG
  typealias Hook = @Sendable (UnsafeRawBufferPointer) -> Void

  /// Guards `live` and `beforeFree`.
  private static let probe = NSLock()
  nonisolated(unsafe) private static var live = 0
  nonisolated(unsafe) private static var beforeFree: Hook?

  /// Copies that are not overwritten yet. Tests only.
  public static var liveBuffers: Int { probe.withLock { live } }

  /// Shows each buffer to `hook` just before it is freed. Tests only.
  static func onFree(_ hook: Hook?) {
    probe.withLock { beforeFree = hook }
  }
  #endif
}

extension Data {
  /// Overwrites the bytes, then empties this `Data`. If another `Data` shares the buffer,
  /// that one keeps the bytes: wipe the last one, or make it with `SecretData.copy`.
  public mutating func wipe() {
    withUnsafeMutableBytes { overwrite($0) }
    removeAll()
  }

  /// Overwrites the bytes in place, also for every other `Data` that shares the buffer.
  /// Only for a secret nobody may use any more, in memory that can be written (not a
  /// mapped file). Up to 14 bytes are stored in the `Data` itself and stay.
  func overwriteShared() {
    withUnsafeBytes { overwrite(UnsafeMutableRawBufferPointer(mutating: $0)) }
  }
}

/// Zeros `bytes`. `memset_s` because the compiler may drop a `memset` before a `free`.
private func overwrite(_ bytes: UnsafeMutableRawBufferPointer) {
  guard let start = bytes.baseAddress, bytes.count > 0 else { return }
  _ = memset_s(start, bytes.count, 0, bytes.count)
}
