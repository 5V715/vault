#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Packages the unsigned release App Bundle (Google Play) for a release, after
# `gradle.sh --no-build-cache bundleRelease`:
#
#   android/ci/release-aab.sh <version|""> <out-dir>
#
# Runs the pinned bundletool (android/ci/bundletool.sha256: the only thing fetched, its
# SHA-256 checked before it runs; BUNDLETOOL_JAR=<path> uses a JAR you already have, still
# checked), `bundletool dump manifest`, and checks that the bundle's package is
# dev.silas.vault, its versionName equals <version> (the tag without the leading v; empty:
# take the bundle's own versionName, as ci.yml does on every push), that it is a release
# version, that its versionCode is the one scripts/lib/version.sh derives from it, and
# that its permissions are exactly the release allowlist of apk-assertions.sh (the one the
# release APK is held to; the manifest as bundletool dumps it), and that the bundle
# carries no signature (no META-INF/*.RSA, *.DSA, *.EC, *.SF or SIG-*). Copies it
# to <out-dir>/vault-android-<version>-unsigned.aab. The owner signs it offline with the
# upload key; this script and the workflow never sign and hold no key.
# Needs java and unzip.
set -euo pipefail
[ $# = 2 ] || { echo "usage: release-aab.sh <version|\"\"> <out-dir>" >&2; exit 2; }
version="$1"
out="$2"
here="$(cd "$(dirname "$0")" && pwd -P)"
aab="$here/../app/build/outputs/bundle/release/app-release.aab"
pin="$here/bundletool.sha256"

# The permission allowlist and its check, shared with the APK (check-apks.sh). Sourced
# first: this script's own fail() below is the one the assertions call.
# shellcheck source=apk-assertions.sh
source "$here/apk-assertions.sh"

fail() { echo "::error::release-aab.sh: $*" >&2; exit 1; }
sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

[ -f "$aab" ] || fail "no bundle at android/app/build/outputs/bundle/release/app-release.aab (run gradle.sh bundleRelease first)"

# The pinned bundletool: exactly one non-comment line, "<64 hex>  bundletool-all-<version>.jar".
pins="$(grep -Ev '^[[:space:]]*(#|$)' "$pin")"
[ "$(printf '%s\n' "$pins" | wc -l | tr -d ' ')" = 1 ] || fail "$pin must hold exactly one pin line"
[[ "$pins" =~ ^([0-9a-f]{64})\ \ (bundletool-all-([0-9]+\.[0-9]+\.[0-9]+)\.jar)$ ]] || fail "malformed pin line in $pin"
want_hash="${BASH_REMATCH[1]}"
jar_name="${BASH_REMATCH[2]}"
jar_version="${BASH_REMATCH[3]}"

work="$(mktemp -d "${TMPDIR:-/tmp}/vault-aab.XXXXXX")"
trap 'rm -rf "$work"' EXIT
jar="${BUNDLETOOL_JAR:-}"
if [ -z "$jar" ]; then
  jar="$work/$jar_name"
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 \
    --output "$jar" "https://github.com/google/bundletool/releases/download/$jar_version/$jar_name"
fi
[ -f "$jar" ] || fail "no bundletool JAR at $jar"
got_hash="$(sha256_file "$jar")"
[ "$got_hash" = "$want_hash" ] || fail "bundletool JAR SHA-256 is $got_hash, not the pinned $want_hash (android/ci/bundletool.sha256); refusing to run it"
echo "bundletool $jar_version ($got_hash)"

manifest="$(java -jar "$jar" dump manifest --bundle="$aab")" || fail "bundletool could not dump the manifest of the bundle"
# The <manifest ...> start tag, attributes on one line. Only this element has package,
# versionName and versionCode.
tag="$(printf '%s' "$manifest" | tr '\n\t' '  ' | sed -nE 's/.*(<manifest[^>]*>).*/\1/p')"
[ -n "$tag" ] || fail "no <manifest> element in the bundle's manifest"
attr() { sed -nE "s/.*[ ]$1=\"([^\"]*)\".*/\\1/p" <<<"$tag"; }
id="$(attr package)"
name="$(attr android:versionName)"
code="$(attr android:versionCode)"
echo "package=$id versionName=$name versionCode=$code"
printf '%s\n' "$manifest" > "$work/manifest.xml"
[ -n "$name" ] && [[ "$code" =~ ^[0-9]+$ ]] || fail "no versionName/versionCode in the bundle's manifest"
[ "$id" = dev.silas.vault ] || fail "the bundle's application id is '$id', not dev.silas.vault (permanent: owner decision 2026-11-27)"
if [ -z "$version" ]; then
  version="$name"
elif [ "$name" != "$version" ]; then
  fail "the bundle's versionName is '$name' but the tag is v$version: set appVersionName in android/app/build.gradle.kts (versionCode follows), then re-tag"
fi
want_code="$("$here/../../scripts/lib/version.sh" code "$version")" ||
  fail "'$version' is not a release version (MAJOR.MINOR.PATCH or MAJOR.MINOR.PATCH-rc.N; see scripts/lib/version.sh)"
[ "$code" = "$want_code" ] ||
  fail "the bundle's versionCode is $code but versionName $name needs $want_code (scripts/lib/version.sh): android/app/build.gradle.kts and scripts/lib/version.sh disagree"

# The permissions, exactly the release allowlist (as for the APK).
assert_release_permissions_xml "$work/manifest.xml" "the bundle"
echo "permissions: the release allowlist"

# Unsigned: no JAR signature (AGP would sign a bundle with the debug key if the release
# build type named a debug signing config; it must not).
entries="$(unzip -Z1 "$aab")" || fail "cannot list the bundle's entries"
sigs="$(printf '%s\n' "$entries" | grep -Ei '^META-INF/([^/]+\.(RSA|DSA|EC|SF)|SIG-[^/]*)$' || true)"
[ -z "$sigs" ] || fail "the bundle is signed (it must ship unsigned; the owner signs offline): $(printf '%s' "$sigs" | tr '\n' ' ')"

mkdir -p "$out"
dest="$out/vault-android-$version-unsigned.aab"
cp "$aab" "$dest"
echo "versionCode $code, versionName $name, unsigned"
printf '%s  %s\n' "$(sha256_file "$dest")" "$(basename "$dest")"
