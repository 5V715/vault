#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Builds vault-ffi for iOS as a static library, packs ios/build/VaultFFI.xcframework
# and generates ios/VaultFFI/Sources/VaultFFI/Generated/vault_ffi.swift from the
# library just built, so the bindings always match it.
#
#   ios/ci/build-ffi.sh [--sim-only] [--debug]
#
# Default: release, for the iPhone and the (Apple silicon) simulator.
# Needs the targets from `scripts/setup-rust.sh aarch64-apple-ios aarch64-apple-ios-sim`
# and the Xcode from ios/ci/select-xcode.sh.
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=ios/toolchain.env
. ios/toolchain.env

targets="aarch64-apple-ios aarch64-apple-ios-sim"
profile=release
for arg in "$@"; do
  case "$arg" in
    --sim-only) targets="aarch64-apple-ios-sim" ;;
    --debug) profile=dev ;;
    *) echo "usage: $0 [--sim-only] [--debug]" >&2; exit 2 ;;
  esac
done
# Cargo names the output directory of the dev profile "debug".
case "$profile" in dev) out_name=debug ;; *) out_name="$profile" ;; esac
target_dir="${CARGO_TARGET_DIR:-target}"

fail() { echo "build-ffi.sh: $*" >&2; exit 1; }

# The library holds arm64 code for this platform only (LC_BUILD_VERSION: 2 is iOS,
# 7 the simulator), nothing in it needs a newer iOS than the app supports, and our
# own code was built for exactly that version. Rust's prebuilt std names an older
# one, which is fine.
check_library() {
  local lib="$1" platform="$2" archs commands platforms versions newest
  archs="$(lipo -archs "$lib")"
  [ "$archs" = arm64 ] || fail "$lib has architectures '$archs', expected arm64"
  commands="$(otool -l "$lib")"
  platforms="$(awk '$1 == "platform" { print $2 }' <<< "$commands" | sort -u)"
  [ "$platforms" = "$platform" ] || fail "$lib is for platforms '$platforms', expected $platform"
  # Objects for iOS before 12 carry LC_VERSION_MIN_IPHONEOS instead, without a platform.
  versions="$(awk '$1 == "cmd" { old = $2 == "LC_VERSION_MIN_IPHONEOS" }
    $1 == "minos" || (old && $1 == "version") { print $2 }' <<< "$commands" \
    | sort -t. -k1,1n -k2,2n | uniq -c)"
  echo "$lib: arm64, platform $platform, objects per minimum iOS version:"
  echo "$versions"
  newest="$(awk 'END { print $2 }' <<< "$versions")"
  [ "$newest" = "$IOS_MIN" ] || fail "$lib needs iOS $newest, expected $IOS_MIN"
}

rm -rf ios/build/VaultFFI.xcframework ios/build/ffi-headers ios/build/ffi-bindings \
  ios/VaultFFI/Sources/VaultFFI/Generated
mkdir -p ios/build/ffi-headers ios/build/ffi-bindings ios/VaultFFI/Sources/VaultFFI/Generated

framework_args=()
lib=
for target in $targets; do
  # The crate type is given here, not in Cargo.toml: other builds have no use for
  # a static library of this size.
  IPHONEOS_DEPLOYMENT_TARGET="$IOS_MIN" cargo rustc -p vault-ffi --lib --crate-type staticlib \
    --profile "$profile" --locked --target "$target" -- --print native-static-libs
  lib="$target_dir/$target/$out_name/libvault_ffi.a"
  case "$target" in *-sim) check_library "$lib" 7 ;; *) check_library "$lib" 2 ;; esac
  framework_args+=(-library "$lib" -headers ios/build/ffi-headers)
done

cargo run -p vault-ffi --features bindgen --bin uniffi-bindgen --locked -- \
  generate --library "$lib" --language swift --no-format --out-dir ios/build/ffi-bindings
mv ios/build/ffi-bindings/vault_ffiFFI.h ios/build/ffi-headers/
# Clang finds a module only in a file of this name.
mv ios/build/ffi-bindings/vault_ffiFFI.modulemap ios/build/ffi-headers/module.modulemap

xcodebuild -create-xcframework "${framework_args[@]}" -output ios/build/VaultFFI.xcframework
mv ios/build/ffi-bindings/vault_ffi.swift ios/VaultFFI/Sources/VaultFFI/Generated/
rm -r ios/build/ffi-headers ios/build/ffi-bindings
