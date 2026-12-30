#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Finds the Xcode pinned in ios/toolchain.env, checks its version and build, and
# prints DEVELOPER_DIR=<path> on stdout (everything else goes to stderr):
#   ios/ci/select-xcode.sh >> "$GITHUB_ENV"
#   export "$(ios/ci/select-xcode.sh)"
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=ios/toolchain.env
. ./toolchain.env

app="/Applications/Xcode_$XCODE_VERSION.app"
want="Xcode $XCODE_VERSION
Build version $XCODE_BUILD"
found="not installed"
if [ -d "$app" ]; then
  found="$(DEVELOPER_DIR="$app/Contents/Developer" xcodebuild -version 2>&1)" || true
fi
if [ "$found" != "$want" ]; then
  {
    echo "ios/toolchain.env pins Xcode $XCODE_VERSION ($XCODE_BUILD); $app is: $found"
    echo "Installed:"
    for x in /Applications/Xcode*.app; do
      [ -d "$x" ] || continue
      echo "  $x: $(DEVELOPER_DIR="$x/Contents/Developer" xcodebuild -version 2>&1 | tr '\n' ' ')"
    done
  } >&2
  exit 1
fi
echo "$found" >&2
echo "DEVELOPER_DIR=$app/Contents/Developer"
