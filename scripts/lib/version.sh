#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# The release version rule: which versions a tag v<version> may carry, and the Android
# versionCode each one gets. android/app/build.gradle.kts derives versionCode with the
# same rule (keep them in step; scripts/test/version_test.sh tests this one).
#
#   <version> = MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-rc.N, no leading zeros,
#               MAJOR 0-2099, MINOR and PATCH 0-99, N 1-98
#   versionCode = MAJOR*1000000 + MINOR*10000 + PATCH*100 + (N, or 99 for a final release)
#
# So every rc of a version sorts below its final release, and the final below the next
# patch. The largest code, 2099999999, stays under Play's maximum of 2100000000.
#
# Sourced: version_valid <version> (exit 0/1), version_code <version> (prints the
# integer; exit 1 and prints nothing if invalid).
# Executed: scripts/lib/version.sh valid <version> | code <version> (usage errors: exit 2).
# Works with bash 3.2 (macOS).

VERSION_RE='^(0|[1-9][0-9]{0,2}|1[0-9]{3}|20[0-9]{2})\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)(-rc\.([1-9]|[1-8][0-9]|9[0-8]))?$'

version_valid() {
  [ $# = 1 ] && [[ "$1" =~ $VERSION_RE ]]
}

version_code() {
  version_valid "$@" || return 1
  local n="${BASH_REMATCH[5]:-99}"
  echo $((BASH_REMATCH[1] * 1000000 + BASH_REMATCH[2] * 10000 + BASH_REMATCH[3] * 100 + n))
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  usage() { echo "usage: version.sh valid|code <version>" >&2; exit 2; }
  [ $# = 2 ] || usage
  case "$1" in
    valid) version_valid "$2" ;;
    code) version_code "$2" ;;
    *) usage ;;
  esac
fi
