#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tests for scripts/lib/version.sh: which versions a release tag may carry and the
# Android versionCode each one gets (MAJOR*1000000 + MINOR*10000 + PATCH*100 + N, N the
# rc number 1-98 or 99 for a final release). Both forms: sourced functions and the
# executable (`version.sh valid|code <version>`).
set -uo pipefail
lib="$(cd "$(dirname "$0")/.." && pwd)/lib/version.sh"
fails=0
expect() { # expect <0|1> <name> <command...>: the command succeeds (0) or fails (1)
  local want="$1" name="$2" rc=0
  shift 2
  "$@" > /dev/null 2>&1 || rc=$?
  if { [ "$want" = 0 ] && [ "$rc" = 0 ]; } || { [ "$want" = 1 ] && [ "$rc" != 0 ]; }; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $rc)"; fails=$((fails + 1))
  fi
}

# shellcheck source=scripts/lib/version.sh
. "$lib" || { echo "FAIL cannot source $lib"; exit 1; }

# prints_code <want> <version>: version_code prints exactly <want> (sourced, then executed).
sourced_code() { [ "$(version_code "$2")" = "$1" ]; }
executed_code() { [ "$("$BASH" "$lib" code "$2")" = "$1" ]; }
# refused_code <version>: fails and prints nothing on stdout.
sourced_refused() { local out rc=0; out="$(version_code "$1")" || rc=$?; [ "$rc" != 0 ] && [ -z "$out" ]; }
executed_refused() { local out rc=0; out="$("$BASH" "$lib" code "$1" 2> /dev/null)" || rc=$?; [ "$rc" != 0 ] && [ -z "$out" ]; }

valid_table="0.1.0 10099
0.1.0-rc.1 10001
0.1.0-rc.98 10098
0.99.99 999999
1.0.0 1000099
12.3.4-rc.5 12030405
0.2.0 20099
0.1.0-rc.2 10002
2099.99.99 2099999999"
while read -r v want; do
  expect 0 "valid $v (sourced)" version_valid "$v"
  expect 0 "valid $v (executed)" "$BASH" "$lib" valid "$v"
  expect 0 "code $v = $want (sourced)" sourced_code "$want" "$v"
  expect 0 "code $v = $want (executed)" executed_code "$want" "$v"
done <<< "$valid_table"

# Each one is refused: a part out of range would collide with another version's code,
# a major over 2099 overflows Play's maximum (2100000000), or the suffix is not -rc.N.
for v in 0.1.100 0.100.0 0.1.0-rc.0 0.1.0-rc.99 0.1.0-beta.1 01.1.0 0.01.0 0.1.00 0.1 "" \
  v0.1.0 0.1.0-rc.01 0.1.0-rc. 0.1.0-rc.1.2 0.1.0-RC.1 "0.1.0 " " 0.1.0" $'0.1.0\n' \
  0.1.0+build 2100.0.0 99999.0.0 -1.0.0 1.0.0-rc.1-rc.2; do
  shown="$(printf '%q' "$v")"
  expect 1 "valid refuses $shown (sourced)" version_valid "$v"
  expect 1 "valid refuses $shown (executed)" "$BASH" "$lib" valid "$v"
  expect 0 "code refuses $shown, prints nothing (sourced)" sourced_refused "$v"
  expect 0 "code refuses $shown, prints nothing (executed)" executed_refused "$v"
done

# The executable form: unknown commands and a wrong argument count are usage errors (2).
usage_error() { local rc=0; "$BASH" "$lib" "$@" > /dev/null 2>&1 || rc=$?; [ "$rc" = 2 ]; }
expect 0 "usage error: no arguments" usage_error
expect 0 "usage error: valid without a version" usage_error valid
expect 0 "usage error: code without a version" usage_error code
expect 0 "usage error: unknown command" usage_error frobnicate 0.1.0
expect 0 "usage error: extra argument" usage_error valid 0.1.0 extra

# The checked-in versionName must be valid, or every build would fail. (That the APK's
# versionCode is the derived one is checked by android/ci/release-apk.sh on every CI build.)
gradle="$(cd "$(dirname "$0")/../.." && pwd)/android/app/build.gradle.kts"
name="$(sed -nE 's/^val appVersionName = "([^"]*)".*/\1/p' "$gradle")"
expect 0 "checked-in versionName '$name' is valid" version_valid "$name"

if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
