#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Runs `xcodebuild test` on the simulator pinned in ios/toolchain.env and writes
# ios/build/<scheme>.xcresult. Fails if no test ran.
#
#   ios/ci/test.sh <package-dir|x.xcodeproj> <scheme> [xcodebuild args...]
set -euo pipefail
if [ $# -lt 2 ]; then
  echo "usage: $0 <package-dir|x.xcodeproj> <scheme> [xcodebuild args...]" >&2
  exit 2
fi
root="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=ios/toolchain.env
. "$root/ios/toolchain.env"
source_path="$1"
scheme="$2"
shift 2

result="$root/ios/build/$scheme.xcresult"
mkdir -p "$root/ios/build"
rm -rf "$result"

# xcodebuild finds a package or project in the current directory.
case "$source_path" in
  *.xcodeproj) cd "$(dirname "$source_path")"; set -- -project "$(basename "$source_path")" "$@" ;;
  *) cd "$source_path" ;;
esac
xcodebuild test -scheme "$scheme" \
  -destination "platform=iOS Simulator,arch=arm64,name=$IOS_SIM_DEVICE,OS=$IOS_SIM_OS" \
  -derivedDataPath "$root/ios/build/DerivedData/$scheme" \
  -resultBundlePath "$result" \
  -parallel-testing-enabled NO \
  "$@"

# xcodebuild also succeeds when a scheme or filter matches no test.
summary="$root/ios/build/$scheme-summary.json"
xcrun xcresulttool get test-results summary --path "$result" > "$summary"
passed="$(plutil -extract passedTests raw -o - "$summary")"
echo "$scheme: $passed tests passed"
[ "$passed" -gt 0 ] || { echo "test.sh: no test ran for scheme $scheme" >&2; exit 1; }
