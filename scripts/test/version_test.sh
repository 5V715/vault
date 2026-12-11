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

# The Gradle derivation uses the same pattern as this library (without the anchors:
# Kotlin's matchEntire anchors it).
kotlin_re="$(sed -nE 's/^ *"""(.*)""",?$/\1/p' "$gradle")"
lib_re="${VERSION_RE#^}"
lib_re="${lib_re%\$}"
expect 0 "build.gradle.kts pattern equals VERSION_RE without anchors" test -n "$kotlin_re" -a "$kotlin_re" = "$lib_re"

# Locale-independent: in glibc's en_US.UTF-8, for one, [0-9] also matches non-ASCII digits
# (٠, ０, ¹, …). Under every other installed locale, and under an en_US.UTF-8 generated
# here when localedef is available, non-ASCII digits are refused and ASCII ones accepted.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-version-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# The affected locale is glibc's en_US.UTF-8: an installed one, or one generated here with
# localedef. Neither available (a minimal image): print a NOTE, so the gap is visible, and
# on CI (CI=true) fail: there the check must really run.
locales="$(locale -a 2> /dev/null | grep -viE '^(C|POSIX)$' | head -n 5 || true)"
affected=""
if locale -a 2> /dev/null | grep -qiE '^en_US\.utf-?8$'; then affected=installed; fi
if command -v localedef > /dev/null 2>&1 && localedef -i en_US -f UTF-8 "$tmp/en_US.UTF-8" > /dev/null 2>&1; then
  locales="$locales gen:en_US.UTF-8"
  affected="${affected:-generated}"
fi
# Only glibc widens [0-9] (getconf GNU_LIBC_VERSION answers there; macOS and musl have no
# affected locale at all, so nothing is missing there).
glibc=0
if getconf GNU_LIBC_VERSION 2> /dev/null | grep -q '^glibc '; then glibc=1; fi
if [ -z "$affected" ] && [ "$glibc" = 0 ]; then
  echo "NOTE: not glibc (getconf GNU_LIBC_VERSION): no locale widens [0-9] here; the non-ASCII digit checks run under the locales that exist ($(printf '%s' "${locales:-C.UTF-8}" | tr '\n' ' '))"
elif [ -z "$affected" ]; then
  echo "NOTE: no affected locale (en_US.UTF-8) is installed and localedef cannot generate one: the non-ASCII digit checks below only cover the locales that exist ($(printf '%s' "${locales:-C.UTF-8}" | tr '\n' ' '))"
  if [ "${CI:-}" = true ]; then
    echo "FAIL on CI an affected locale (installed en_US.UTF-8 or a working localedef) is required"; fails=$((fails + 1))
  fi
fi
[ -n "$locales" ] || locales="C.UTF-8"
# VAULT_TEST_LOCALE_PROBE_ONLY=1 (the checks of this probe, below): stop after it.
if [ "${VAULT_TEST_LOCALE_PROBE_ONLY:-}" = 1 ]; then
  if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
  exit 0
fi
# The probe itself: with no affected locale (stub locale and localedef), it prints a NOTE
# and passes off CI; on CI it fails.
stubs="$tmp/stubs"
mkdir "$stubs"
printf '#!/bin/sh\nprintf "C\\nPOSIX\\n"\n' > "$stubs/locale"
printf '#!/bin/sh\nexit 1\n' > "$stubs/localedef"
printf '#!/bin/sh\necho "glibc 2.39"\n' > "$stubs/getconf"
chmod +x "$stubs/locale" "$stubs/localedef" "$stubs/getconf"
# The same, not glibc (getconf fails, as on macOS and musl): a NOTE, a pass even on CI.
mkdir "$tmp/stubs-nonglibc"
cp "$stubs/locale" "$stubs/localedef" "$tmp/stubs-nonglibc/"
printf '#!/bin/sh\nexit 1\n' > "$tmp/stubs-nonglibc/getconf"
chmod +x "$tmp/stubs-nonglibc/getconf"
nonglibc_passes_on_ci() {
  local out rc=0
  out="$(PATH="$tmp/stubs-nonglibc:$PATH" CI=true VAULT_TEST_LOCALE_PROBE_ONLY=1 "$BASH" "${BASH_SOURCE[0]}" 2>&1)" || rc=$?
  [ "$rc" = 0 ] && grep -q '^NOTE: not glibc' <<< "$out" && ! grep -q '^FAIL' <<< "$out"
}
# probe_says <CI value> <pass|fail>: the probe ends as wanted and prints the NOTE.
probe_says() {
  local out rc=0
  out="$(PATH="$stubs:$PATH" CI="$1" VAULT_TEST_LOCALE_PROBE_ONLY=1 "$BASH" "${BASH_SOURCE[0]}" 2>&1)" || rc=$?
  grep -q '^NOTE: no affected locale' <<< "$out" || return 1
  if [ "$2" = pass ]; then [ "$rc" = 0 ]; else [ "$rc" != 0 ]; fi
}
expect 0 "no affected locale, off CI: prints a NOTE and passes" probe_says false pass
expect 0 "no affected locale, on CI: prints the NOTE and fails" probe_says true fail
expect 0 "not glibc, on CI: prints the NOTE and passes" nonglibc_passes_on_ci

# Raw UTF-8 bytes (\u escapes would depend on this script's own locale): ٠.1.0 0.١.0 0.1.٢
# 0.1.0-rc.٣ ０.1.0 1٠.0.0 0.1.0-rc.1١ १.0.0 ¹.0.0 ².0.0 １.0.0 ١.0.0
non_ascii=$'\xd9\xa0.1.0 0.\xd9\xa1.0 0.1.\xd9\xa2 0.1.0-rc.\xd9\xa3 \xef\xbc\x90.1.0 1\xd9\xa0.0.0 0.1.0-rc.1\xd9\xa1 \xe0\xa5\xa7.0.0 \xc2\xb9.0.0 \xc2\xb2.0.0 \xef\xbc\x91.0.0 \xd9\xa1.0.0'
in_locale() { # in_locale <locale> <command...>: run under <locale> (gen:<name>: the one generated here)
  local loc="$1" locpath=""
  shift
  case "$loc" in gen:*) loc="${loc#gen:}"; locpath="$tmp" ;; esac
  env ${locpath:+LOCPATH="$locpath"} LC_ALL="$loc" LC_COLLATE="$loc" LANG="$loc" "$@" 2> /dev/null
}
# shellcheck disable=SC2016 # expanded by the inner bash
code_in_locale() { [ "$(in_locale "$1" "$BASH" -c '. "$1"; version_code 12.3.4-rc.5' _ "$lib")" = 12030405 ]; }
for loc in $locales; do
  for v in $non_ascii; do
    # shellcheck disable=SC2016 # expanded by the inner bash
    expect 1 "locale $loc: valid refuses $(printf '%q' "$v") (sourced)" in_locale "$loc" "$BASH" -c '. "$1"; version_valid "$2"' _ "$lib" "$v"
    expect 1 "locale $loc: valid refuses $(printf '%q' "$v") (executed)" in_locale "$loc" "$BASH" "$lib" valid "$v"
  done
  expect 0 "locale $loc: valid 0.1.0-rc.98 (executed)" in_locale "$loc" "$BASH" "$lib" valid 0.1.0-rc.98
  expect 0 "locale $loc: code 12.3.4-rc.5 = 12030405" code_in_locale "$loc"
done

if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
