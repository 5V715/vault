#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Assertions over `aapt2 dump xmltree` output of a built APK, sourced by
# check-apks.sh and exercised against fixture dumps by check-apks-selftest.sh.
# Each function takes a dump file and a label, and exits 1 with a message that
# starts with "check-apks:" when the assertion does not hold.

fail() { echo "check-apks: $*" >&2; exit 1; }

# Attribute value test shared by the awk programs: aapt2 prints booleans as
# `true`/`false` or as `(type 0x12)0xffffffff`/`0x0`, and raw strings quoted.
# shellcheck disable=SC2016
AWK_ATTR='
function attr_name(line,   eq, qn, parts, n) {
  sub(/^ *A: /, "", line); eq = index(line, "="); qn = substr(line, 1, eq - 1)
  sub(/\(0x[0-9a-fA-F]+\)$/, "", qn); n = split(qn, parts, ":"); return parts[n]
}
function attr_val(line) { sub(/^ *A: /, "", line); return substr(line, index(line, "=") + 1) }
function is_true(v) { return v ~ /true|0xffffffff/ }
function quoted(v) { if (match(v, /"[^"]*"/)) return substr(v, RSTART + 1, RLENGTH - 2); return v }
function indent(line) { match(line, /^ */); return RLENGTH }
'

# Components (activity, receiver, ...) with their exported flag: "<element> <name> <exported>".
manifest_components() {
  awk "$AWK_ATTR"'
    function flush() { if (kind != "") print kind, name, exported; kind = ""; name = ""; exported = "false" }
    /^ *E: / { flush(); e = $0; sub(/^ *E: /, "", e); sub(/ .*/, "", e)
               if (e ~ /^(activity|activity-alias|service|receiver|provider)$/) kind = e; next }
    /^ *A: / && kind != "" { n = attr_name($0)
               if (n == "name") name = quoted(attr_val($0))
               if (n == "exported") exported = is_true(attr_val($0)) ? "true" : "false" }
    END { flush() }' "$1"
}

# exported=true appears only on the launcher MainActivity.
assert_only_launcher_exported() {
  local dump=$1 label=$2 comps exported
  comps="$(manifest_components "$dump")"
  [ -n "$comps" ] || fail "$label: found no components in the manifest dump (aapt2 output format changed?)"
  grep -qE '^activity ([A-Za-z0-9_.]*\.)?MainActivity ' <<<"$comps" || fail "$label: MainActivity is not in the manifest"
  exported="$(echo "$comps" | awk '$3 == "true" { print $1 " " $2 }')"
  grep -qxE 'activity ([A-Za-z0-9_.]*\.)?MainActivity' <<<"$exported" ||
    fail "$label: MainActivity is not exported (it is the launcher)"
  [ "$(echo "$exported" | wc -l)" -eq 1 ] ||
    fail "$label: exported=true is allowed only on MainActivity, but the merged manifest also exports: $(echo "$exported" | grep -vE 'MainActivity$' | tr '\n' ';')"
  grep -q 'android.intent.category.LAUNCHER' "$dump" || fail "$label: MainActivity has no LAUNCHER category"
}

# The APK is not debuggable.
assert_not_debuggable() {
  local dump=$1 label=$2
  grep -q 'A: .*android:debuggable\|A: .*debuggable' "$dump" || return 0
  awk "$AWK_ATTR"'/^ *A: / && attr_name($0) == "debuggable" && is_true(attr_val($0)) { bad = 1 } END { exit bad }' "$dump" ||
    fail "$label: the APK is debuggable"
}

# Data extraction rules: every domain excluded (path ".") for both cloud-backup
# and device-transfer, and no <include> that could carve an exception.
assert_extraction_rules_exclude_all() {
  local dump=$1 label=$2 section domain lines
  lines="$(awk "$AWK_ATTR"'
    /^ *E: / { e = $0; sub(/^ *E: /, "", e); sub(/ .*/, "", e); dom = ""; path = ""
               if (e == "cloud-backup" || e == "device-transfer") section = e
               if (e == "include") print section, "include"
               cur = e; next }
    /^ *A: / && cur == "exclude" { n = attr_name($0)
               if (n == "domain") dom = quoted(attr_val($0))
               if (n == "path") path = quoted(attr_val($0))
               if (dom != "" && path != "") { print section, "exclude", dom, path; dom = ""; path = "" } }' "$dump")"
  for section in cloud-backup device-transfer; do
    grep -q "^$section " <<<"$lines" || fail "$label: data extraction rules have no <$section> section"
    grep -q "^$section include" <<<"$lines" && fail "$label: <$section> has an <include>"
    for domain in root file database sharedpref external device_root device_file device_database device_sharedpref; do
      grep -qx "$section exclude $domain \\." <<<"$lines" ||
        fail "$label: <$section> does not exclude domain '$domain' (path \".\")"
    done
  done
}

# The debug network security config: user CAs trusted, cleartext only for
# loopback hosts, and never in base-config.
assert_debug_nsc_loopback_only() {
  local dump=$1 label=$2 bad
  grep -q '"user"' "$dump" || fail "$label: the debug NSC does not trust user CAs"
  bad="$(awk -v q="'" "$AWK_ATTR"'
    /^ *E: / { e = $0; sub(/^ *E: /, "", e); sub(/ .*/, "", e); cur = e
               if (e == "domain-config") cleartext = 0
               next }
    /^ *A: / && attr_name($0) == "cleartextTrafficPermitted" && is_true(attr_val($0)) {
               if (cur == "base-config") print "base-config permits cleartext"
               if (cur == "domain-config") cleartext = 1
               next }
    /^ *T: / && cleartext { v = $0; sub(/^ *T: /, "", v); gsub("^[" q "\"]|[" q "\"]$", "", v)
               if (v !~ /^(localhost|127\.0\.0\.1|::1|\[::1\])$/) print "cleartext permitted for non-loopback domain " v }
  ' "$dump")"
  [ -z "$bad" ] || fail "$label: debug NSC is not loopback-only: $(echo "$bad" | tr '\n' ';')"
  # Guards against a parser that sees nothing: the loopback domains must be listed.
  if ! grep -q 'localhost' "$dump" || ! grep -qE '127\.0\.0\.1' "$dump"; then
    fail "$label: debug NSC lists no loopback domain (aapt2 output format changed?)"
  fi
}

# Debug-only code (src/debug: the "import CA" setting, the local network notice and the
# instrumented tests' coordinator and replicator hooks) is in the debug dex files and absent from release.
# Each marker is a string that only that code holds: the CA setting's label and
# its sealed file name, the local network notice's title, and the hook's function name. The dump is the APK's
# classes*.dex concatenated (`unzip -p <apk> 'classes*.dex'`).
DEBUG_ONLY_MARKERS=('Import a CA certificate' 'debug-extra-ca.sealed' 'Local network access is off' 'replacePairingForTest' 'replaceReplicatorForTest')
assert_dex_has_debug_only_code() {
  local dump=$1 label=$2 m
  [ -s "$dump" ] || fail "$label: no dex content to inspect"
  for m in "${DEBUG_ONLY_MARKERS[@]}"; do
    grep -aqF "$m" "$dump" || fail "$label: debug-only code is missing (no '$m')"
  done
}
assert_dex_lacks_debug_only_code() {
  local dump=$1 label=$2 m
  [ -s "$dump" ] || fail "$label: no dex content to inspect"
  for m in "${DEBUG_ONLY_MARKERS[@]}"; do
    if grep -aqF "$m" "$dump"; then
      fail "$label: contains debug-only code ('$m')"
    fi
  done
}

# The permissions of the release APK, exactly: every <uses-permission> (and
# <uses-permission-sdk-23>) the merged manifest requests must be on this list and
# every entry must be requested, so a new permission (from the app or pulled in
# by a library's manifest) fails CI until it is reviewed and listed here. The
# same holds for <permission> declarations: only androidx.core's
# signature-level DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION, which it declares and
# requests for receivers registered as not exported. "@pkg" stands for the
# manifest's package (the applicationId).
RELEASE_USES_PERMISSIONS=(
  android.permission.ACCESS_NETWORK_STATE        # "Wi-Fi only" replication
  android.permission.CAMERA                      # scanning the pairing code
  android.permission.FOREGROUND_SERVICE          # the session service
  android.permission.FOREGROUND_SERVICE_SPECIAL_USE
  android.permission.INTERNET                    # relay and replicas (TLS, from Rust)
  android.permission.POST_NOTIFICATIONS          # the session notification (Stop)
  android.permission.RECEIVE_BOOT_COMPLETED      # persisted replication jobs
  android.permission.USE_BIOMETRIC               # the prompt that unwraps a vault's key
  @pkg.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION  # androidx.core
)
RELEASE_DECLARED_PERMISSIONS=(
  @pkg.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION
)

# "<element> <name>" per permission element, and "package <name>" for the manifest.
manifest_permissions() {
  awk "$AWK_ATTR"'
    /^ *E: / { e = $0; sub(/^ *E: /, "", e); sub(/ .*/, "", e); cur = e; next }
    /^ *A: / && cur == "manifest" && attr_name($0) == "package" { print "package", quoted(attr_val($0)); next }
    /^ *A: / && cur ~ /^(uses-permission|uses-permission-sdk-23|permission)$/ && attr_name($0) == "name" {
      print (cur == "permission" ? "declares" : "uses"), quoted(attr_val($0)) }' "$1"
}

# The allowlist check, over "<element> <name>" / "package <name>" lines (see
# manifest_permissions): shared by the APK (aapt2 dump xmltree) and the AAB (bundletool
# dump manifest, assert_release_permissions_xml).
check_release_permission_lines() {
  local lines=$1 label=$2 pkg want got kind
  pkg="$(awk '$1 == "package" { print $2; exit }' <<<"$lines")"
  [ -n "$pkg" ] || fail "$label: no package attribute in the manifest dump (aapt2 or bundletool output format changed?)"
  for kind in uses declares; do
    if [ "$kind" = uses ]; then
      want="$(printf '%s\n' "${RELEASE_USES_PERMISSIONS[@]}")"
    else
      want="$(printf '%s\n' "${RELEASE_DECLARED_PERMISSIONS[@]}")"
    fi
    want="$(LC_ALL=C sort <<<"${want//@pkg./$pkg.}")"
    got="$(awk -v k="$kind" '$1 == k { print $2 }' <<<"$lines" | LC_ALL=C sort)"
    if [ "$got" != "$want" ]; then
      fail "$label: permissions ($kind) differ from the allowlist in apk-assertions.sh; not allowed: $(comm -13 <(echo "$want") <(echo "$got") | tr '\n' ' ')missing: $(comm -23 <(echo "$want") <(echo "$got") | tr '\n' ' ')(all: $(echo "$got" | tr '\n' ' '))"
    fi
  done
}

assert_release_permissions() {
  check_release_permission_lines "$(manifest_permissions "$1")" "$2"
}

# The same lines from `bundletool dump manifest` (the bundle's manifest as XML): the
# package attribute of <manifest>, and the android:name of every <uses-permission>,
# <uses-permission-sdk-23> and <permission> start tag. This is not an XML parser, so it is
# fail-closed: CR is blank, every start tag of any <uses-permission...> or <permission>
# element is counted (also unknown variants such as uses-permission-sdk-m), and the function
# fails unless each one yielded exactly one android:name="..." (double quotes, the prefix
# android: and no ">" in an earlier attribute, as bundletool prints them). Single quotes,
# spaces around "=", another prefix, a missing name and the like are refused, not skipped.
manifest_permissions_xml() {
  local flat tags want_n got
  flat="$(tr '\r\n\t' '   ' < "$1")"
  want_n="$(grep -oE '<(uses-permission[-A-Za-z0-9_]*|permission)[[:space:]/>]' <<<"$flat" | wc -l | tr -d ' ')"
  grep -oE '<manifest[[:space:]][^>]*>' <<<"$flat" | head -n 1 |
    sed -nE 's/^<manifest[[:space:]](.*[[:space:]])?package="([^"]*)".*/package \2/p'
  tags="$(grep -oE '<(uses-permission|uses-permission-sdk-23|permission)[[:space:]][^>]*>' <<<"$flat" || true)"
  # (a tag naming itself twice is refused too: it is not counted as readable)
  got="$(
    { grep -vE 'android:name.*android:name' <<<"$tags" || true; } |
    sed -nE 's/^<(uses-permission|uses-permission-sdk-23|permission)[[:space:]](.*[[:space:]])?android:name="([^"]*)".*$/\1 \3/p')"
  if [ "$(grep -c . <<<"$got" || true)" != "$want_n" ]; then
    echo "permission-parse-error: $want_n permission start tags, $(grep -c . <<<"$got" || true) readable android:name values" >&2
    return 1
  fi
  [ -z "$got" ] || sed -E 's/^permission /declares /; s/^uses-permission(-sdk-23)? /uses /' <<<"$got"
}

assert_release_permissions_xml() {
  local lines
  lines="$(manifest_permissions_xml "$1" 2> "${TMPDIR:-/tmp}/perm-parse.$$")" ||
    { lines="$(cat "${TMPDIR:-/tmp}/perm-parse.$$")"; rm -f "${TMPDIR:-/tmp}/perm-parse.$$"; fail "$2: cannot read the permissions of the manifest dump reliably (${lines#permission-parse-error: }); refusing"; }
  rm -f "${TMPDIR:-/tmp}/perm-parse.$$"
  check_release_permission_lines "$lines" "$2"
}

# The debug APK declares the Android 17 local network permission (src/debug manifest:
# LAN showcase, LAN relay or replica); the release APK must not, which
# assert_release_permissions enforces through its exact list.
assert_debug_declares_local_network() {
  local dump=$1 label=$2 lines
  lines="$(manifest_permissions "$dump")"
  grep -q '^package ' <<<"$lines" || fail "$label: no package attribute in the manifest dump (aapt2 output format changed?)"
  grep -qx 'uses android.permission.ACCESS_LOCAL_NETWORK' <<<"$lines" ||
    fail "$label: the debug APK does not declare android.permission.ACCESS_LOCAL_NETWORK"
}

# The permanent application id (owner decision 2026-11-27): an APK with another id is
# another app, which can neither update nor read the installed one's vaults.
APPLICATION_ID=dev.silas.vault
assert_application_id() {
  local dump=$1 label=$2 pkg lines
  lines="$(manifest_permissions "$dump")"
  pkg="$(awk '$1 == "package" { print $2; exit }' <<<"$lines")"
  [ -n "$pkg" ] || fail "$label: no package attribute in the manifest dump (aapt2 output format changed?)"
  [ "$pkg" = "$APPLICATION_ID" ] || fail "$label: the application id is '$pkg', not $APPLICATION_ID"
}
