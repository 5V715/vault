#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Packages the unsigned release APK for a release, after
# `gradle.sh --no-build-cache assembleDebug assembleRelease`:
#
#   android/ci/release-apk.sh <version|""> <out-dir>
#
# Runs the APK checker's self-test and the APK checks (check-apks.sh), checks that
# the APK's versionName equals <version> (the tag without the leading v; empty:
# take the APK's own versionName, as ci.yml does on every push), that it is a release
# version and that the APK's versionCode is the one scripts/lib/version.sh derives from
# it, and copies the APK to <out-dir>/vault-android-<version>-unsigned.apk. The owner
# signs it offline (scripts/sign-android-apk.sh, docs/android.md "Releases").
# Needs ANDROID_HOME and ANDROID_BUILD_TOOLS.
set -euo pipefail
[ $# = 2 ] || { echo "usage: release-apk.sh <version|\"\"> <out-dir>" >&2; exit 2; }
version="$1"
out="$2"
here="$(cd "$(dirname "$0")" && pwd -P)"
apk="$here/../app/build/outputs/apk/release/app-release-unsigned.apk"
aapt2="$ANDROID_HOME/build-tools/$ANDROID_BUILD_TOOLS/aapt2"

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

"$here/check-apks-selftest.sh"
"$here/check-apks.sh"

badging="$("$aapt2" dump badging "$apk" | sed -n 1p)"
echo "$badging"
name="$(sed -nE "s/^package: .* versionName='([^']*)'.*/\\1/p" <<<"$badging")"
code="$(sed -nE "s/^package: .* versionCode='([0-9]+)'.*/\\1/p" <<<"$badging")"
[ -n "$name" ] && [ -n "$code" ] || { echo "release-apk.sh: no versionName/versionCode in the APK" >&2; exit 1; }
id="$(sed -nE "s/^package: name='([^']*)'.*/\\1/p" <<<"$badging")"
[ "$id" = dev.silas.vault ] || { echo "::error::the APK's application id is '$id', not dev.silas.vault (permanent: owner decision 2026-11-27)" >&2; exit 1; }
if [ -z "$version" ]; then
  version="$name"
elif [ "$name" != "$version" ]; then
  echo "::error::the APK's versionName is '$name' but the tag is v$version: set appVersionName in android/app/build.gradle.kts (versionCode follows), then re-tag" >&2
  exit 1
fi
# The version rule and its versionCode (scripts/lib/version.sh; build.gradle.kts derives
# versionCode from versionName with the same rule, so a mismatch means the two disagree).
want_code="$("$here/../../scripts/lib/version.sh" code "$version")" ||
  { echo "::error::'$version' is not a release version (MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-rc.N; see scripts/lib/version.sh)" >&2; exit 1; }
[ "$code" = "$want_code" ] ||
  { echo "::error::the APK's versionCode is $code but versionName $name needs $want_code (scripts/lib/version.sh): android/app/build.gradle.kts and scripts/lib/version.sh disagree" >&2; exit 1; }

mkdir -p "$out"
dest="$out/vault-android-$version-unsigned.apk"
cp "$apk" "$dest"
echo "versionCode $code, versionName $name"
printf '%s  %s\n' "$(sha256_file "$dest")" "$(basename "$dest")"
