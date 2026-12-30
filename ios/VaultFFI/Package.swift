// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
// vault-ffi for Swift. Run ios/ci/build-ffi.sh first: it builds the binary target
// and generates Sources/VaultFFI/Generated.
import PackageDescription

let package = Package(
  name: "VaultFFI",
  platforms: [.iOS(.v17)],
  products: [
    .library(name: "VaultFFI", targets: ["VaultFFI"])
  ],
  targets: [
    .binaryTarget(name: "vault_ffiFFI", path: "../build/VaultFFI.xcframework"),
    .target(
      name: "VaultFFI",
      dependencies: ["vault_ffiFFI"],
      // The library needs no linkerSettings: it uses no Apple framework.
      // UniFFI 0.32 generates Swift 5 code.
      swiftSettings: [.swiftLanguageMode(.v5)]
    ),
    .testTarget(name: "VaultFFITests", dependencies: ["VaultFFI"]),
  ]
)
