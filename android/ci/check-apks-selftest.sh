#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Self-test of apk-assertions.sh against small fixture dumps in testdata/ (shaped
# like `aapt2 dump xmltree` output): a good dump must pass and each bad one must
# fail with the expected message. Needs no Android tooling.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=apk-assertions.sh
source ./apk-assertions.sh
errors=0

expect_pass() { # <function> <fixture>
  if ! out="$("$1" "testdata/$2" "$2" 2>&1)"; then
    echo "selftest FAIL: $1 rejected good fixture $2: $out" >&2
    errors=$((errors + 1))
  fi
}
expect_fail() { # <function> <fixture> <message regex>
  if out="$( ("$1" "testdata/$2" "$2") 2>&1)"; then
    echo "selftest FAIL: $1 accepted bad fixture $2" >&2
    errors=$((errors + 1))
  elif ! echo "$out" | grep -qE "^check-apks: .*$3"; then
    echo "selftest FAIL: $1 on $2 failed with an unexpected message: $out" >&2
    errors=$((errors + 1))
  fi
}

expect_pass assert_only_launcher_exported manifest-good.txt
expect_fail assert_only_launcher_exported manifest-exported-receiver.txt 'ProfileInstallReceiver'
expect_fail assert_only_launcher_exported manifest-exported-receiver-hex.txt 'ProfileInstallReceiver'
expect_fail assert_only_launcher_exported nsc-debug-good.txt 'no components'

expect_pass assert_release_permissions manifest-good.txt
expect_fail assert_release_permissions manifest-extra-permission.txt 'not allowed: android.permission.READ_CONTACTS'
expect_fail assert_release_permissions manifest-extra-permission-sdk23.txt 'not allowed: android.permission.ACCESS_FINE_LOCATION'
expect_fail assert_release_permissions manifest-extra-local-network.txt 'not allowed: android.permission.ACCESS_LOCAL_NETWORK'
expect_fail assert_release_permissions manifest-missing-permission.txt 'missing: android.permission.CAMERA'
expect_fail assert_release_permissions manifest-extra-declared.txt '[(]declares[)].*not allowed: dev.silas.vault.EVIL'
expect_fail assert_release_permissions nsc-debug-good.txt 'no package attribute'

# The AAB's manifest (bundletool dump manifest, XML) against the same allowlist.
expect_pass assert_release_permissions_xml aab-manifest-good.xml
expect_fail assert_release_permissions_xml aab-manifest-extra-permission.xml 'not allowed: android.permission.READ_CONTACTS'
expect_fail assert_release_permissions_xml aab-manifest-extra-local-network.xml 'not allowed: android.permission.ACCESS_LOCAL_NETWORK'
expect_fail assert_release_permissions_xml aab-manifest-missing-permission.xml 'missing: android.permission.CAMERA'
expect_fail assert_release_permissions_xml aab-manifest-extra-declared.xml '[(]declares[)].*not allowed: dev.silas.vault.EVIL'
expect_fail assert_release_permissions_xml manifest-good.txt 'no package attribute'
# Notations the reader must not skip over (each hides a permission from a naive match):
for b in single-quote spaced-equals gt-in-attr other-prefix nameless nameless-sdk23 sdk-m double-name; do
  expect_fail assert_release_permissions_xml "aab-manifest-bypass-$b.xml" 'cannot read the permissions'
done
expect_fail assert_release_permissions_xml aab-manifest-bypass-cr.xml 'not allowed: android.permission.READ_CONTACTS'

expect_pass assert_debug_declares_local_network manifest-extra-local-network.txt
expect_fail assert_debug_declares_local_network manifest-good.txt 'does not declare android.permission.ACCESS_LOCAL_NETWORK'
expect_fail assert_debug_declares_local_network nsc-debug-good.txt 'no package attribute'

expect_pass assert_application_id manifest-good.txt
expect_fail assert_application_id manifest-wrong-id.txt "application id is 'dev.vault.android', not dev.silas.vault"
expect_fail assert_application_id nsc-debug-good.txt 'no package attribute'

expect_pass assert_not_debuggable manifest-good.txt
expect_fail assert_not_debuggable manifest-debuggable.txt 'debuggable'

expect_pass assert_extraction_rules_exclude_all rules-good.txt
expect_fail assert_extraction_rules_exclude_all rules-missing-domain.txt "device-transfer.*'device_file'"
expect_fail assert_extraction_rules_exclude_all rules-include.txt 'has an <include>'
expect_fail assert_extraction_rules_exclude_all manifest-good.txt 'no <cloud-backup>'

expect_pass assert_debug_nsc_loopback_only nsc-debug-good.txt
expect_fail assert_debug_nsc_loopback_only nsc-debug-bad-domain.txt 'non-loopback domain example.com'
expect_fail assert_debug_nsc_loopback_only nsc-debug-bad-base.txt 'base-config permits cleartext'
expect_fail assert_debug_nsc_loopback_only nsc-debug-no-user-cas.txt 'does not trust user CAs'

expect_pass assert_dex_has_debug_only_code dex-debug.bin
expect_fail assert_dex_has_debug_only_code dex-release.bin "no 'Import a CA certificate'"
expect_fail assert_dex_has_debug_only_code dex-debug-no-hook.bin "no 'replacePairingForTest'"
expect_fail assert_dex_has_debug_only_code dex-debug-no-lnp.bin "no 'Local network access is off'"
expect_pass assert_dex_lacks_debug_only_code dex-release.bin
expect_fail assert_dex_lacks_debug_only_code dex-debug.bin "contains debug-only code \\('Import a CA certificate'\\)"
expect_fail assert_dex_lacks_debug_only_code dex-release-ca-file.bin "contains debug-only code \\('debug-extra-ca.sealed'\\)"
expect_fail assert_dex_lacks_debug_only_code dex-release-hook.bin "contains debug-only code \\('replacePairingForTest'\\)"
expect_fail assert_dex_lacks_debug_only_code dex-release-lnp.bin "contains debug-only code \\('Local network access is off'\\)"
expect_fail assert_dex_lacks_debug_only_code empty.bin 'no dex content'

# release-aab.sh end to end, on a copy of the tree in a temporary directory, with the fake
# bundletool (scripts/test/fake-bundletool/java: prints the bundle's plain-text manifest).
# Needs python3 for the fixture bundles; without it the section is skipped (CI has it).
if command -v python3 > /dev/null 2>&1; then
  root="$(cd ../.. && pwd -P)"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-release-aab-selftest.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/tree/android/ci" "$tmp/tree/scripts/lib" "$tmp/bin"
  cp release-aab.sh apk-assertions.sh "$tmp/tree/android/ci/"
  cp "$root/scripts/lib/version.sh" "$tmp/tree/scripts/lib/"
  echo "fake bundletool" > "$tmp/bundletool.jar"
  printf '%s  bundletool-all-1.18.3.jar\n' "$(python3 -I -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$tmp/bundletool.jar")" \
    > "$tmp/tree/android/ci/bundletool.sha256"
  ln -s "$root/scripts/test/fake-bundletool/java" "$tmp/bin/java"
  # make_bundle <manifest-xml> [extra-entry]: the tree's built release bundle.
  make_bundle() {
    mkdir -p "$tmp/tree/android/app/build/outputs/bundle/release"
    python3 -I -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("BundleConfig.pb", "fake")
    z.writestr("base/manifest/AndroidManifest.xml", open(sys.argv[2], encoding="utf-8").read())
    z.writestr("base/dex/classes.dex", "dex")
    for e in sys.argv[3:]:
        z.writestr(e, "x")
' "$tmp/tree/android/app/build/outputs/bundle/release/app-release.aab" "testdata/$1" "${@:2}"
  }
  # run_release_aab <path-dir>...: sets $aab_out, $aab_rc (version 0.1.0, the fixtures' versionName).
  run_release_aab() {
    aab_rc=0
    rm -rf "$tmp/out"
    aab_out="$(env PATH="$1" BUNDLETOOL_JAR="$tmp/bundletool.jar" "$BASH" "$tmp/tree/android/ci/release-aab.sh" 0.1.0 "$tmp/out" 2>&1)" || aab_rc=$?
  }
  aab_expect() { # <name> <pass|fail> <message regex>
    if [ "$2" = pass ] && [ "$aab_rc" != 0 ]; then
      echo "selftest FAIL: release-aab.sh $1: failed: $aab_out" >&2; errors=$((errors + 1))
    elif [ "$2" = fail ] && { [ "$aab_rc" = 0 ] || ! grep -qE "$3" <<<"$aab_out"; }; then
      echo "selftest FAIL: release-aab.sh $1: did not fail with '$3' (rc $aab_rc): $aab_out" >&2; errors=$((errors + 1))
    fi
  }
  normal_path="$tmp/bin:$PATH"
  make_bundle aab-manifest-good.xml
  run_release_aab "$normal_path"
  aab_expect "good bundle" pass
  want_hash="$(python3 -I -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$tmp/out/vault-android-0.1.0-unsigned.aab")"
  if [ "$(tail -n 1 <<<"$aab_out")" != "$want_hash  vault-android-0.1.0-unsigned.aab" ]; then
    echo "selftest FAIL: release-aab.sh good bundle: the printed hash line is not '$want_hash  vault-android-0.1.0-unsigned.aab': $aab_out" >&2
    errors=$((errors + 1))
  fi
  # The printed hash comes from the portable helper: with shasum only (no sha256sum, as on
  # macOS) the script still runs. PATH holds just the tools it needs and a shasum shim.
  mkdir -p "$tmp/nosum"
  for t in bash env sed grep awk tr unzip mktemp cp mkdir rm dirname basename wc head comm sort cat python3 cut; do
    for d in /usr/bin /bin; do [ -x "$d/$t" ] && { ln -sf "$d/$t" "$tmp/nosum/$t"; break; }; done
    [ -e "$tmp/nosum/$t" ] || ln -sf "$(command -v "$t")" "$tmp/nosum/$t"
  done
  ln -sf "$tmp/bin/java" "$tmp/nosum/java"
  printf '#!/usr/bin/env python3\nimport hashlib, sys\nassert sys.argv[1:3] == ["-a", "256"]\nfor f in sys.argv[3:]:\n    print(hashlib.sha256(open(f, "rb").read()).hexdigest(), "", f)\n' > "$tmp/nosum/shasum"
  chmod +x "$tmp/nosum/shasum"
  run_release_aab "$tmp/nosum"
  aab_expect "good bundle, shasum only (no sha256sum)" pass
  if [ "$(tail -n 1 <<<"$aab_out")" != "$want_hash  vault-android-0.1.0-unsigned.aab" ]; then
    echo "selftest FAIL: release-aab.sh shasum only: wrong hash line: $aab_out" >&2; errors=$((errors + 1))
  fi
  # Permissions: the APK's allowlist holds for the bundle too.
  make_bundle aab-manifest-extra-permission.xml
  run_release_aab "$normal_path"
  aab_expect "extra permission" fail 'not allowed: android.permission.READ_CONTACTS'
  make_bundle aab-manifest-missing-permission.xml
  run_release_aab "$normal_path"
  aab_expect "missing permission" fail 'missing: android.permission.CAMERA'
  make_bundle aab-manifest-extra-declared.xml
  run_release_aab "$normal_path"
  aab_expect "extra declared permission" fail '[(]declares[)].*not allowed: dev.silas.vault.EVIL'
  # Unsigned: every JAR signature form, including META-INF/SIG-*.
  for e in META-INF/CERT.RSA META-INF/CERT.SF META-INF/SIG-UPLOAD META-INF/SIG-X.ABC; do
    make_bundle aab-manifest-good.xml "$e"
    run_release_aab "$normal_path"
    aab_expect "signed ($e)" fail 'the bundle is signed'
  done
fi

if [ "$errors" -ne 0 ]; then
  echo "check-apks-selftest: $errors failure(s)" >&2
  exit 1
fi
echo "check-apks-selftest: all assertions behave"
