#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tests for scripts/sign-android-apk.sh against the fake gh (scripts/test/fake-gh), and
# the whole owner procedure (sign-android-apk.sh, then sign-release.sh) on one draft.
# No network, no real key. The attestation check runs against the fake gh's attestations.
# apksigner, aapt2 and zipalign are fakes (scripts/test/fake-apksigner,
# scripts/test/fake-android-tools) unless VAULT_TEST_APKSIGNER, VAULT_TEST_AAPT2 and
# VAULT_TEST_ZIPALIGN (the real SDK tools) and VAULT_TEST_APK (a real unsigned APK) are
# set: then a throwaway keystore is made with keytool, the version comes from the APK and
# the real tools read, sign and check it (CI does this in android-release-apk.yml with the
# APK it just built).
# Usage: scripts/test/sign_android_apk_test.sh [test-name...]
set -uo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd)"
shim="$scripts/test/fake-gh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-apk-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fails=0
if [ -n "${VAULT_TEST_APKSIGNER:-}" ]; then
  version="$("$VAULT_TEST_AAPT2" dump badging "$VAULT_TEST_APK" | sed -nE "s/^package: .* versionName='([^']*)'.*/\1/p")"
  [ -n "$version" ] || { echo "no versionName in $VAULT_TEST_APK"; exit 1; }
else
  version=1.3.0
fi
tag="v$version"
archives="vault-$version-aarch64-apple-darwin.tar.gz vault-$version-aarch64-unknown-linux-musl.tar.gz
vault-$version-x86_64-apple-darwin.tar.gz vault-$version-x86_64-pc-windows-msvc.zip vault-$version-x86_64-unknown-linux-musl.tar.gz"
unsigned="vault-android-$version-unsigned.apk"
signed="vault-android-$version.apk"
aab="vault-android-$version-unsigned.aab"
pass=test-only-password

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# Throwaway keys outside the repository copies (deleted with $tmp).
mkdir -p "$tmp/offline"
ssh-keygen -q -t ed25519 -N '' -C 'release@vault' -f "$tmp/offline/release"
line="release@vault namespaces=\"vault-release\" $(awk '{print $1 " " $2}' "$tmp/offline/release.pub")"
# keystore <path>: prints the certificate's SHA-256 (as apksigner reports it).
if [ -n "${VAULT_TEST_APKSIGNER:-}" ]; then
  real=1
  apksigner="$VAULT_TEST_APKSIGNER"
  aapt2="$VAULT_TEST_AAPT2"
  zipalign="$VAULT_TEST_ZIPALIGN"
  keystore() {
    keytool -genkeypair -keystore "$1" -storetype PKCS12 -storepass "$pass" -alias vault \
      -keyalg RSA -keysize 3072 -validity 10000 -dname 'CN=vault test' > /dev/null 2>&1 || return 1
    keytool -exportcert -keystore "$1" -storepass "$pass" -alias vault | sha256_stdin
  }
  echo "real apksigner: $apksigner, APK: $VAULT_TEST_APK"
else
  real=0
  apksigner="$scripts/test/fake-apksigner/apksigner"
  aapt2="$scripts/test/fake-android-tools/aapt2"
  zipalign="$scripts/test/fake-android-tools/zipalign"
  keystore() { head -c 64 /dev/urandom > "$1"; sha256_file "$1"; }
fi
sha256_stdin() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum | awk '{print $1}'; else shasum -a 256 | awk '{print $1}'; fi
}
pin="$(keystore "$tmp/offline/android.p12")" || { echo "could not create the test keystore"; exit 1; }
other_pin="$(keystore "$tmp/offline/other.p12")" || exit 1
[ "$pin" != "$other_pin" ] || { echo "test keystores agree?"; exit 1; }

# repo <name> [pin]: a copy of the scripts with the given trust root and APK pin, in a
# git repository whose (lightweight) tag $tag names its one commit, as the owner's clone.
git_t() { git -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false -c gpg.ssh.program=ssh-keygen "$@"; }
repo() {
  local r="$tmp/$1/repo"
  mkdir -p "$r/scripts/lib" "$r/keys"
  cp "$scripts/lib/version.sh" "$r/scripts/lib/"
  cp "$scripts/sign-android-apk.sh" "$scripts/sign-release.sh" "$scripts/check-key.sh" "$r/scripts/"
  printf '%s\n' "$line" > "$r/keys/allowed_signers"
  cat "$tmp/offline/release.pub" > "$r/keys/release.pub"
  printf '%s\n' "${2:-$pin}" > "$r/keys/android-cert.sha256"
  git_t -C "$r" init -q
  git_t -C "$r" add -A
  git_t -C "$r" commit -q -m "release $tag"
  git_t -C "$r" tag "$tag"
  echo "$r"
}
# The commit of the local tag in the test repo <name>.
commit_of() { git -C "$tmp/$1/repo" rev-parse --verify "refs/tags/$tag^{commit}"; }
san="https://github.com/5V715/vault/.github/workflows/release.yml@refs/tags/$tag"

# fake <name>: a fake GitHub holding the draft release $tag, as release.yml leaves it.
fake() {
  local f="$tmp/$1/gh" d a
  d="$f/releases/$tag"
  mkdir -p "$d"
  for a in $archives; do echo "archive $a" > "$d/$a"; done
  if [ "$real" = 1 ]; then cp "$VAULT_TEST_APK" "$d/$unsigned"; else fake_apk dev.silas.vault "$version" > "$d/$unsigned"; fi
  printf 'FAKE-AAB unsigned bundle\n' > "$d/$aab"
  (cd "$d" && for a in $archives $unsigned $aab; do printf '%s  %s\n' "$(sha256_file "$a")" "$a"; done) > "$d/SHA256SUMS"
  touch "$d/.draft"
  # The remote tag and the attestation name the commit of the owner's local tag.
  mkdir -p "$f/tags"
  src_commit="$(commit_of "$1" 2> /dev/null || echo 0000000000000000000000000000000000000000)"
  echo "$src_commit" > "$f/tags/$tag"
  attest "$f" "$d/$unsigned" "refs/tags/$tag" "$src_commit"
  echo "$f"
}
# fake_apk <id> <versionName> [versionCode]: an unsigned APK as the fake aapt2 reads it
# (versionCode: by default the one scripts/lib/version.sh derives from versionName).
# No fallback code when version.sh refuses the version: the helper fails (and marks the run
# failed, as it is often called in a subshell), so no test passes on a made-up versionCode.
fake_apk_failed="$tmp/fake_apk_failed"
fake_apk() {
  local c="${3:-}"
  if [ -z "$c" ]; then
    c="$("$scripts/lib/version.sh" code "$2" 2> /dev/null)" || {
      echo "FAIL fake_apk: scripts/lib/version.sh refuses '$2'" >&2
      : > "$fake_apk_failed"
      return 1
    }
  fi
  printf 'FAKE-APK package=%s versionName=%s versionCode=%s\nunsigned apk\n' "$1" "$2" "$c"
}
# attest <fake> <file> [ref] [source-commit] [san]: an attestation as release.yml makes it
# (fake gh's store): certificate SAN, source ref, source commit.
attest() {
  mkdir -p "$1/attestations"
  echo "${5:-$san} ${3:-refs/tags/$tag} ${4:-$(cat "$1/tags/$tag")}" >> "$1/attestations/$(sha256_file "$2")"
}
# replace_unsigned <fake> <content-file>: swaps the draft's unsigned APK and its line.
replace_unsigned() {
  local d="$1/releases/$tag"
  cp "$2" "$d/$unsigned"
  grep -v "  $unsigned\$" "$d/SHA256SUMS" > "$d/s"
  printf '%s  %s\n' "$(sha256_file "$d/$unsigned")" "$unsigned" >> "$d/s"
  mv "$d/s" "$d/SHA256SUMS"
}

# run <name> <repo> <fake> <script> <stdin> [args...]: sets $out, $rc, $log.
run() {
  local name="$1" r="$2" f="$3" script="$4" input="$5"
  shift 5
  log="$tmp/$name/gh.log"
  : > "$log"
  rc=0
  out="$(printf '%s\n' "$input" | env PATH="$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    APKSIGNER="$apksigner" AAPT2="$aapt2" ZIPALIGN="$zipalign" ${schemes:+VAULT_FAKE_APKSIGNER_SCHEMES="$schemes"} \
    ${fail_upload:+VAULT_FAKE_GH_FAIL_UPLOAD="$fail_upload"} \
    "$BASH" "${via:-$r/scripts/$script}" "$@" 2>&1)" || rc=$?
}
sign_apk() { local n="$1" r="$2" f="$3"; shift 3; run "$n" "$r" "$f" sign-android-apk.sh "$pass" "$@"; }

check() {
  local what="$1"
  shift
  if "$@"; then
    echo "  ok   $what"
  else
    echo "  FAIL $what"
    printf '%s\n' "$out" | while IFS= read -r l; do printf '       | %s\n' "$l"; done
    fails=$((fails + 1))
  fi
}
failed() { [ "$rc" != 0 ]; }
succeeded() { [ "$rc" = 0 ]; }
says() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
no_upload() { ! grep -q $'^release\tupload' "$log" && ! grep -q $'^release\tedit' "$log"; }
no_signed_apk() { [ ! -e "$1/releases/$tag/$signed" ]; }
sums_unchanged() { [ "$(cat "$1/releases/$tag/SHA256SUMS")" = "$2" ]; }
# The draft's SHA256SUMS lists exactly the archives and both APKs, each matching its asset.
sums_match_assets() {
  local d="$1/releases/$tag" n a h
  n="$(awk '{print $2}' "$d/SHA256SUMS" | LC_ALL=C sort | tr '\n' ' ')"
  # shellcheck disable=SC2086 # word lists
  [ "$n" = "$(printf '%s\n' $archives $unsigned $aab $signed | LC_ALL=C sort | tr '\n' ' ')" ] || return 1
  [ "$(awk '{print $2}' "$d/SHA256SUMS" | tr '\n' ' ')" = "$n" ] || return 1 # sorted by name
  while read -r h a; do [ "$(sha256_file "$d/$a")" = "$h" ] || return 1; done < "$d/SHA256SUMS"
}
signed_apk_cert_is() {
  local v
  v="$("$apksigner" verify --verbose --print-certs "$1/releases/$tag/$signed" 2>&1)" || return 1
  grep -qx "Signer #1 certificate SHA-256 digest: $2" <<<"$v" &&
    grep -qx 'Verified using v3 scheme (APK Signature Scheme v3): true' <<<"$v"
}

apk_happy_path_then_sign_release() {
  local r f before
  r="$(repo happy)"; f="$(fake happy)"
  before="$(grep -F "$unsigned" "$f/releases/$tag/SHA256SUMS")"
  sign_apk happy "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "exits 0" succeeded
  check "uploads the signed APK" test -s "$f/releases/$tag/$signed"
  check "signed with the pinned certificate (v3)" signed_apk_cert_is "$f" "$pin"
  check "SHA256SUMS lists the archives and both APKs, matching the assets" sums_match_assets "$f"
  check "keeps the unsigned APK's line" grep -qxF "$before" "$f/releases/$tag/SHA256SUMS"
  check "uploads the APK before SHA256SUMS" test "$(grep -E $'^release\tupload' "$log" | grep -oE "$signed|SHA256SUMS\$" | tr '\n' ' ')" = "$signed SHA256SUMS "
  check "names the next step" says "scripts/sign-release.sh $tag"
  check "never prints the keystore password" bash -c "! grep -qF '$pass' <<<\"\$1\"" _ "$out"
  check "still a draft" test -e "$f/releases/$tag/.draft"
  # Then the release signature covers the signed APK.
  run happy "$r" "$f" sign-release.sh y "$tag" "$tmp/offline/release"
  check "sign-release.sh then signs and publishes" test "$rc" = 0 -a ! -e "$f/releases/$tag/.draft"
  check "the signature covers the published SHA256SUMS" ssh-keygen -Y verify -f "$r/keys/allowed_signers" \
    -I release@vault -n vault-release -s "$f/releases/$tag/SHA256SUMS.sig" -q < "$f/releases/$tag/SHA256SUMS"
  check "which lists the signed APK" grep -qE "  $signed\$" "$f/releases/$tag/SHA256SUMS"
}

apk_fake_helper_has_no_fallback_code() {
  local o
  o="$(fake_apk_failed="$tmp/m2" fake_apk dev.silas.vault not-a-version 2> /dev/null)" && rc=0 || rc=$?
  out="$o"
  check "fake_apk with a version version.sh refuses: fails" failed
  check "fake_apk with a version version.sh refuses: prints no APK" test -z "$o"
  check "fake_apk with a version version.sh refuses: marks the run failed" test -e "$tmp/m2"
  o="$(fake_apk dev.silas.vault 1.3.0)" && rc=0 || rc=$?
  out="$o"
  check "fake_apk with a valid version: versionCode is the derived one" says "versionCode=1030099"
}

# Run through (a chain of) symlinks, the repository root is the clone the script lives in.
apk_works_through_symlinks() {
  local r f
  r="$(repo linked)"; f="$(fake linked)"
  mkdir -p "$tmp/linked/links/bin" "$tmp/linked/links/etc"
  ln -s "$r/scripts/sign-android-apk.sh" "$tmp/linked/links/etc/real.sh"
  ln -s ../etc/real.sh "$tmp/linked/links/bin/sign-android-apk.sh" # a relative link to a link
  via="$tmp/linked/links/bin/sign-android-apk.sh" sign_apk linked "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "via symlinks: exits 0" succeeded
  check "via symlinks: uploads the signed APK" test -s "$f/releases/$tag/$signed"
  check "via symlinks: signed with the pinned certificate" signed_apk_cert_is "$f" "$pin"
  # A directory on the link path is itself a symlink and the link target has "..": the real
  # parent is meant (as the kernel resolves it), never the textual one, where a planted tree is.
  r="$(repo linkedp)"
  mkdir -p "$tmp/linked/p/real/tools/bin" "$tmp/linked/p/home/vault/scripts/lib"
  ln -s "$r" "$tmp/linked/p/real/tools/vault"
  ln -s ../vault/scripts/sign-android-apk.sh "$tmp/linked/p/real/tools/bin/s.sh"
  ln -s "$tmp/linked/p/real/tools/bin" "$tmp/linked/p/home/bin"
  printf '#!/bin/sh\ntouch "%s"\nexit 0\n' "$tmp/linked/p/used" > "$tmp/linked/p/home/vault/scripts/lib/version.sh"
  chmod +x "$tmp/linked/p/home/vault/scripts/lib/version.sh"
  f="$(fake linkedp)"
  via="$tmp/linked/p/home/bin/s.sh" sign_apk linkedp "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "symlinked directory, ..: exits 0 (the real root)" succeeded
  check "symlinked directory, ..: the planted tree never ran" test ! -e "$tmp/linked/p/used"
}

# Signs the draft's unsigned APK with another keystore, as an attacker with their own key
# would, into <out>.
sign_other() {
  printf '%s\n' "$pass" | "$apksigner" sign --ks "$tmp/offline/other.p12" \
    --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
    --out "$2" "$1" > /dev/null 2>&1
}

apk_swap_between_the_scripts_is_refused() {
  local r f d
  r="$(repo swap)"; f="$(fake swap)"
  d="$f/releases/$tag"
  sign_apk swap "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "sign-android-apk.sh: exits 0" succeeded
  # Before sign-release.sh: the signed APK is swapped for one signed with another
  # certificate, and its SHA256SUMS line rewritten to match.
  sign_other "$d/$unsigned" "$tmp/swap/foreign.apk" || { check "test setup: signing with the other keystore" false; return; }
  cp "$tmp/swap/foreign.apk" "$d/$signed"
  grep -v "  $signed\$" "$d/SHA256SUMS" > "$d/s"
  printf '%s  %s\n' "$(sha256_file "$d/$signed")" "$signed" >> "$d/s"
  LC_ALL=C sort -k2,2 "$d/s" > "$d/SHA256SUMS"; rm "$d/s"
  run swap "$r" "$f" sign-release.sh y "$tag" "$tmp/offline/release"
  check "sign-release.sh refuses the swapped APK" failed
  check "and names the foreign certificate" says "$other_pin"
  check "nothing signed or published" test ! -e "$d/SHA256SUMS.sig" -a -e "$d/.draft"
}

apk_refuses_unattested_apk() {
  local r f
  # The draft's unsigned APK and its line are replaced: the hash check passes, the
  # attestation (made by release.yml for CI's file) does not.
  r="$(repo unattested)"; f="$(fake unattested)"
  if [ "$real" = 1 ]; then
    { cat "$VAULT_TEST_APK"; printf 'tampered'; } > "$tmp/unattested/evil.apk"
  else
    { fake_apk dev.silas.vault "$version"; echo evil; } > "$tmp/unattested/evil.apk"
  fi
  replace_unsigned "$f" "$tmp/unattested/evil.apk"
  : > "$tmp/unattested/apksigner.log"
  VAULT_FAKE_APKSIGNER_LOG="$tmp/unattested/apksigner.log" sign_apk unattested "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "fails" failed
  check "says the attestation does not match" says "no valid attestation"
  check "never signs" test ! -s "$tmp/unattested/apksigner.log" -o "$real" = 1
  check "uploads nothing" no_upload
  # Attested, but from another ref (a branch, not the tag): refused too.
  r="$(repo wrongref)"; f="$(fake wrongref)"
  rm -r "$f/attestations"
  attest "$f" "$f/releases/$tag/$unsigned" refs/heads/main
  sign_apk wrongref "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "attested from refs/heads/main: fails" failed
  check "attested from refs/heads/main: uploads nothing" no_upload
}

apk_binds_the_attestation_to_the_local_tag_commit() {
  local r f c
  # Someone with write access moved the remote tag to their commit, and release.yml ran
  # there: a genuine attestation for refs/tags/<tag>, but not of the owner's commit.
  r="$(repo moved)"; f="$(fake moved)"
  c=1111111111111111111111111111111111111111
  echo "$c" > "$f/tags/$tag"
  rm -r "$f/attestations"; attest "$f" "$f/releases/$tag/$unsigned" "refs/tags/$tag" "$c"
  sign_apk moved "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "remote tag moved: fails" failed
  # shellcheck disable=SC2016 # expanded by the inner bash
  check "remote tag moved: names both commits" bash -c 'grep -qF "$1" <<< "$2" && grep -qF "$3" <<< "$2"' _ "$c" "$out" "$(commit_of moved)"
  check "remote tag moved: never verifies or signs, uploads nothing" no_upload
  # The remote tag agrees, but the attestation is of another commit (tag moved and back).
  r="$(repo othercommit)"; f="$(fake othercommit)"
  rm -r "$f/attestations"; attest "$f" "$f/releases/$tag/$unsigned" "refs/tags/$tag" "$c"
  sign_apk othercommit "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "attestation of another commit: fails" failed
  check "attestation of another commit: passes the local commit to gh" grep -qF -- $'--source-digest\t'"$(commit_of othercommit)" "$log"
  check "attestation of another commit: uploads nothing" no_upload
  # A look-alike workflow (gh's --signer-workflow would match it as a prefix).
  for wf in release.yml.yml release_yml-x.yml; do
    r="$(repo "look-$wf")"; f="$(fake "look-$wf")"
    rm -r "$f/attestations"
    attest "$f" "$f/releases/$tag/$unsigned" "refs/tags/$tag" "$(commit_of "look-$wf")" \
      "https://github.com/5V715/vault/.github/workflows/$wf@refs/tags/$tag"
    sign_apk "look-$wf" "$r" "$f" "$tag" "$tmp/offline/android.p12"
    check "attested by $wf: fails" failed
    check "attested by $wf: asks for the exact identity" grep -qF -- $'--cert-identity\t'"$san" "$log"
    check "attested by $wf: uploads nothing" no_upload
  done
  # No local tag: nothing to bind to.
  r="$(repo notag)"; f="$(fake notag)"
  git -C "$r" tag -d "$tag" > /dev/null
  sign_apk notag "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "no local tag: fails" failed
  check "no local tag: says so" says "no local tag"
}

apk_checks_a_signed_tag() {
  local r f
  # A signed tag (SSH signature) whose key the clone trusts: verified and said so.
  r="$(repo signedtag)"
  git -C "$r" tag -d "$tag" > /dev/null
  git_t -C "$r" -c gpg.format=ssh -c user.signingkey="$tmp/offline/release" tag -s -m "release $tag" "$tag"
  git -C "$r" config gpg.format ssh
  git -C "$r" config gpg.ssh.program ssh-keygen # not a host-wide signing helper
  git -C "$r" config gpg.ssh.allowedSignersFile "$tmp/signedtag/allowed"
  printf 'test@example.invalid %s\n' "$(cut -d' ' -f1,2 "$tmp/offline/release.pub")" > "$tmp/signedtag/allowed"
  f="$(fake signedtag)"
  sign_apk signedtag "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "signed tag, key trusted: signs" succeeded
  check "signed tag, key trusted: says the tag signature verified" says "tag signature: verified"
  # The same signed tag where git cannot verify it: refused.
  r="$(repo badsig)"
  git -C "$r" tag -d "$tag" > /dev/null
  git_t -C "$r" -c gpg.format=ssh -c user.signingkey="$tmp/offline/release" tag -s -m "release $tag" "$tag"
  git -C "$r" config gpg.format ssh
  git -C "$r" config gpg.ssh.program ssh-keygen # not a host-wide signing helper
  git -C "$r" config gpg.ssh.allowedSignersFile "$tmp/badsig/allowed"
  printf 'test@example.invalid %s\n' "$(cut -d' ' -f1,2 "$tmp/offline/release.pub" | sed 's/AAAA/AAAB/')" > "$tmp/badsig/allowed"
  f="$(fake badsig)"
  sign_apk badsig "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "signed tag that does not verify: fails" failed
  check "signed tag that does not verify: says so" says "does not verify"
  check "signed tag that does not verify: uploads nothing" no_upload
  # An unsigned (lightweight) tag: signs, and says exactly what was checked.
  r="$(repo plaintag)"; f="$(fake plaintag)"
  sign_apk plaintag "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "unsigned tag: signs" succeeded
  # shellcheck disable=SC2016 # expanded by the inner bash
  check "unsigned tag: says the tag is not signed and which commit it binds to" \
    bash -c 'grep -qF "is not signed" <<< "$1" && grep -qF "$2" <<< "$1"' _ "$out" "$(commit_of plaintag)"
}

apk_verifies_a_downloaded_bundle() {
  local r f d dg
  r="$(repo bundle)"; f="$(fake bundle)"
  d="$f/releases/$tag"
  rm -r "$f/attestations" # only the bundle can vouch for it now
  dg="$(sha256_file "$d/$unsigned")"
  echo "fake-bundle $dg $san refs/tags/$tag $(commit_of bundle)" > "$tmp/bundle/good.jsonl"
  echo "fake-bundle $dg https://github.com/5V715/vault/.github/workflows/ci.yml@refs/tags/$tag refs/tags/$tag $(commit_of bundle)" > "$tmp/bundle/other.jsonl"
  echo "fake-bundle $dg $san refs/tags/$tag 1111111111111111111111111111111111111111" > "$tmp/bundle/othercommit.jsonl"
  echo "trusted root" > "$tmp/bundle/root.jsonl"
  sign_apk bundle "$r" "$f" --bundle "$tmp/bundle/other.jsonl" "$tag" "$tmp/offline/android.p12"
  check "bundle from another workflow: fails" failed
  check "bundle from another workflow: uploads nothing" no_upload
  sign_apk bundle "$r" "$f" --bundle "$tmp/bundle/othercommit.jsonl" "$tag" "$tmp/offline/android.p12"
  check "bundle of another commit: fails" failed
  check "bundle of another commit: uploads nothing" no_upload
  sign_apk bundle "$r" "$f" --trusted-root "$tmp/bundle/root.jsonl" "$tag" "$tmp/offline/android.p12"
  check "--trusted-root without --bundle: refused" says "needs --bundle"
  sign_apk bundle "$r" "$f" --bundle "$tmp/bundle/good.jsonl" --trusted-root "$tmp/bundle/root.jsonl" "$tag" "$tmp/offline/android.p12"
  check "bundle from release.yml at the tag: signs" succeeded
  check "bundle from release.yml at the tag: passed to gh" grep -qF -- $'--bundle\t'"$tmp/bundle/good.jsonl" "$log"
  check "bundle from release.yml at the tag: trusted root passed to gh" grep -qF -- $'--custom-trusted-root\t'"$tmp/bundle/root.jsonl" "$log"
  check "bundle from release.yml at the tag: SHA256SUMS lists the signed APK" sums_match_assets "$f"
}

apk_checks_identity_and_alignment() {
  [ "$real" = 0 ] || return 0
  local r f n
  for n in pkg ver; do
    r="$(repo "id$n")"; f="$(fake "id$n")"
    if [ "$n" = pkg ]; then fake_apk dev.vault.android "$version" > "$tmp/id$n/x.apk"; else fake_apk dev.silas.vault 9.9.9 > "$tmp/id$n/x.apk"; fi
    replace_unsigned "$f" "$tmp/id$n/x.apk"
    attest "$f" "$f/releases/$tag/$unsigned" # attested, but not this app or not this version
    sign_apk "id$n" "$r" "$f" "$tag" "$tmp/offline/android.p12"
    check "wrong $n: fails" failed
    check "wrong $n: says so" says "$([ "$n" = pkg ] && echo "not dev.silas.vault" || echo "not $version")"
    check "wrong $n: uploads nothing" no_upload
  done
  r="$(repo misaligned)"; f="$(fake misaligned)"
  { fake_apk dev.silas.vault "$version"; echo MISALIGNED; } > "$tmp/misaligned/x.apk"
  replace_unsigned "$f" "$tmp/misaligned/x.apk"
  attest "$f" "$f/releases/$tag/$unsigned"
  sign_apk misaligned "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "misaligned: fails" failed
  check "misaligned: says so" says "not aligned"
  check "misaligned: uploads nothing" no_upload
}

# The versionCode must be the one scripts/lib/version.sh derives from the versionName.
apk_refuses_wrong_version_code() {
  [ "$real" = 0 ] || return 0
  local r f
  r="$(repo vcode)"; f="$(fake vcode)"
  fake_apk dev.silas.vault "$version" 4 > "$tmp/vcode/x.apk"
  replace_unsigned "$f" "$tmp/vcode/x.apk"
  attest "$f" "$f/releases/$tag/$unsigned" # attested, but with the wrong versionCode
  : > "$tmp/vcode/apksigner.log"
  VAULT_FAKE_APKSIGNER_LOG="$tmp/vcode/apksigner.log" sign_apk vcode "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "fails" failed
  check "names the derived versionCode" says "versionCode 4, not $("$scripts/lib/version.sh" code "$version")"
  check "never signs" test ! -s "$tmp/vcode/apksigner.log"
  check "uploads nothing" no_upload
}

apk_failed_sums_upload_can_be_undone() {
  local r f d keep
  r="$(repo clobber)"; f="$(fake clobber)"
  d="$f/releases/$tag"
  cp "$d/SHA256SUMS" "$tmp/clobber/original"
  fail_upload=SHA256SUMS sign_apk clobber "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "fails" failed
  check "the draft lost SHA256SUMS (as gh --clobber can leave it)" test ! -e "$d/SHA256SUMS"
  keep="$(sed -nE "s/.*kept in ([^;]*);.*/\1/p" <<< "$out" | sed -n 1p)"
  check "names where the files are kept" test -s "$keep/original/SHA256SUMS" -a -s "$keep/new/SHA256SUMS"
  check "kept the original SHA256SUMS" cmp -s "$keep/original/SHA256SUMS" "$tmp/clobber/original"
  check "says how to undo it" says "gh release delete-asset $tag $signed --yes"
  # The undo it prints, then a fresh run.
  env PATH="$shim:$PATH" VAULT_FAKE_GH_DIR="$f" gh release upload "$tag" "$keep/original/SHA256SUMS" --clobber --repo 5V715/vault
  env PATH="$shim:$PATH" VAULT_FAKE_GH_DIR="$f" gh release delete-asset "$tag" "$signed" --yes --repo 5V715/vault
  rm -rf "${keep:?}"
  sign_apk clobber "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "after the undo, a new run succeeds" succeeded
  check "and SHA256SUMS matches the assets" sums_match_assets "$f"
}

apk_key_alias_is_passed() {
  [ "$real" = 0 ] || return 0
  local r f
  r="$(repo alias)"; f="$(fake alias)"
  : > "$tmp/alias.log"
  VAULT_FAKE_APKSIGNER_LOG="$tmp/alias.log" sign_apk alias "$r" "$f" "$tag" "$tmp/offline/android.p12" mykey
  check "exits 0" succeeded
  check "passes --ks-key-alias" grep -qF -- $'--ks-key-alias\tmykey' "$tmp/alias.log"
}

apk_refuses_placeholder_pin() {
  local r f
  r="$(repo placeholder 'PLACEHOLDER — owner must replace')"; f="$(fake placeholder)"
  sign_apk placeholder "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "fails" failed
  check "says the certificate is not set up" says "Android signing certificate not set up"
  check "talks to nothing" test ! -s "$log"
}

apk_refuses_wrong_keystore() {
  local r f s
  r="$(repo wrong)"; f="$(fake wrong)"
  s="$(cat "$f/releases/$tag/SHA256SUMS")"
  sign_apk wrong "$r" "$f" "$tag" "$tmp/offline/other.p12"
  check "fails" failed
  check "names both certificates" says "$other_pin"
  check "uploads nothing" no_upload
  check "SHA256SUMS unchanged" sums_unchanged "$f" "$s"
}

apk_refuses_tampered_unsigned_apk() {
  local r f
  r="$(repo tampered)"; f="$(fake tampered)"
  echo "changed" >> "$f/releases/$tag/$unsigned"
  sign_apk tampered "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "fails" failed
  check "says it does not match SHA256SUMS" says "does not match SHA256SUMS"
  check "uploads nothing" no_upload
}

apk_refuses_missing_scheme() {
  [ "$real" = 0 ] || return 0
  local r f
  r="$(repo nov3)"; f="$(fake nov3)"
  schemes=v2 sign_apk nov3 "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "no v3: fails" failed
  check "no v3: says so" says "v3 scheme"
  check "no v3: uploads nothing" no_upload
}

apk_refuses_signed_or_published_release() {
  local r f
  r="$(repo again)"; f="$(fake again)"
  echo "signed apk" > "$f/releases/$tag/$signed"
  sign_apk again "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "signed APK present: fails" failed
  check "signed APK present: says how to redo it" says "delete-asset"
  check "signed APK present: uploads nothing" no_upload
  r="$(repo sig)"; f="$(fake sig)"
  echo "sig" > "$f/releases/$tag/SHA256SUMS.sig"
  sign_apk sig "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "SHA256SUMS.sig present: fails" failed
  check "SHA256SUMS.sig present: uploads nothing" no_upload
  r="$(repo pub)"; f="$(fake pub)"
  rm "$f/releases/$tag/.draft"
  sign_apk pub "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "published: fails" failed
  check "published: says not a draft" says "not a draft"
  check "published: uploads nothing" no_upload
  r="$(repo nounsigned)"; f="$(fake nounsigned)"
  rm "$f/releases/$tag/$unsigned"
  sign_apk nounsigned "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "no unsigned APK: fails" failed
  check "no unsigned APK: uploads nothing" no_upload
}

# The draft must carry the unsigned AAB (Google Play) with one SHA256SUMS line: without it
# the release could not be signed by sign-release.sh anyway, so nothing is signed here.
apk_refuses_missing_aab() {
  local r f d before
  r="$(repo noaab)"; f="$(fake noaab)"
  d="$f/releases/$tag"
  rm "$d/$aab"
  sign_apk noaab "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "no AAB asset: fails" failed
  check "no AAB asset: names the AAB" says "$aab"
  check "no AAB asset: uploads nothing" no_upload
  r="$(repo noaabline)"; f="$(fake noaabline)"
  d="$f/releases/$tag"
  grep -v "  $aab\$" "$d/SHA256SUMS" > "$d/s"; mv "$d/s" "$d/SHA256SUMS"
  before="$(cat "$d/SHA256SUMS")"
  sign_apk noaabline "$r" "$f" "$tag" "$tmp/offline/android.p12"
  check "AAB without a SHA256SUMS line: fails" failed
  check "AAB without a SHA256SUMS line: says so" says "does not list $aab exactly once"
  check "AAB without a SHA256SUMS line: uploads nothing" no_upload
  check "AAB without a SHA256SUMS line: SHA256SUMS unchanged" sums_unchanged "$f" "$before"
}

apk_refuses_keystore_inside_repo() {
  local r f
  r="$(repo inrepo)"; f="$(fake inrepo)"
  cp "$tmp/offline/android.p12" "$r/keys/android.p12"
  sign_apk inrepo "$r" "$f" "$tag" "$r/keys/android.p12"
  check "fails" failed
  check "says the keystore must not be inside the repository" says "inside the repository"
  check "uploads nothing" no_upload
  ln -s "$tmp/offline/android.p12" "$tmp/inrepo/link.p12"
  sign_apk inrepo "$r" "$f" "$tag" "$tmp/inrepo/link.p12"
  check "symlink: refused" says "symlink"
  sign_apk inrepo "$r" "$f" "$tag" "$tmp/offline/missing.p12"
  check "missing keystore: refused" failed
}

# CDPATH set, and the keystore given relative to the current directory: a directory of that
# name under CDPATH must not be used (cd would print it and go there).
apk_ignores_cdpath_for_the_keystore() {
  local r f
  r="$(repo cdpath)"; f="$(fake cdpath)"
  mkdir -p "$tmp/cdpdecoy/offline"
  cd "$tmp" || return 1
  CDPATH="$tmp/cdpdecoy" sign_apk cdpath "$r" "$f" "$tag" offline/android.p12
  cd - > /dev/null || return 1
  check "CDPATH set, relative keystore path: exits 0" succeeded
  check "CDPATH set, relative keystore path: uploads the signed APK" test -s "$f/releases/$tag/$signed"
}

# The script finds scripts/lib/version.sh and its repository from its own path only: never
# through the current directory (run by bare name, bash found it in PATH: $0 has no
# directory) or CDPATH.
apk_ignores_planted_scripts() {
  local r f p d
  r="$(repo planted)"; f="$(fake planted)"
  p="$tmp/planted"
  # Accept-everything stand-ins that leave a mark, where a lookup relative to the current
  # directory or through CDPATH would find them.
  for d in "$p/cwd/lib" "$p/scripts/lib" "$p/cdpath/repo/scripts/lib"; do
    mkdir -p "$d"
    printf '#!/bin/sh\ntouch "%s/used"\nexit 0\n' "$p" > "$d/version.sh"
    cp "$d/version.sh" "$d/../check-key.sh"
    chmod +x "$d/version.sh" "$d/../check-key.sh"
  done
  log="$p/gh.log"; : > "$log"
  rc=0
  out="$(cd "$p/cwd" && printf '%s\n' "$pass" | env PATH="$r/scripts:$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    "$BASH" sign-android-apk.sh v1.3.0-rc.0 "$tmp/offline/android.p12" 2>&1)" || rc=$?
  check "run by bare name from a planted directory: fails" failed
  check "run by bare name: the planted scripts never ran" test ! -e "$p/used"
  check "run by bare name: talks to nothing" test ! -s "$log"
  rm -f "$p/used"
  # Relative path, CDPATH at a planted tree without keys/: the real root (and its pin) is
  # used, so it gets as far as the (missing) keystore.
  rc=0
  out="$(cd "$p" && printf '%s\n' "$pass" | env CDPATH="$p/cdpath" PATH="$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    "$BASH" repo/scripts/sign-android-apk.sh "$tag" "$tmp/offline/missing.p12" 2>&1)" || rc=$?
  check "relative path, CDPATH at a planted tree: uses the real root" says "no such keystore"
  check "relative path, CDPATH: the planted scripts never ran" test ! -e "$p/used"
}

apk_validates_arguments() {
  local r f
  r="$(repo args)"; f="$(fake args)"
  sign_apk args "$r" "$f" "1.3.0" "$tmp/offline/android.p12"
  check "tag without v: refused" says "invalid tag"
  # Outside the version rule (scripts/lib/version.sh): refused before anything else.
  sign_apk args "$r" "$f" "v1.3.0-rc.0" "$tmp/offline/android.p12"
  check "tag v1.3.0-rc.0: refused" says "invalid tag"
  check "tag v1.3.0-rc.0: talks to nothing" test ! -s "$log"
  sign_apk args "$r" "$f" "$tag"
  check "no keystore: usage" failed
  check "no keystore: talks to nothing" test ! -s "$log"
}

all="apk_happy_path_then_sign_release apk_fake_helper_has_no_fallback_code apk_works_through_symlinks apk_swap_between_the_scripts_is_refused apk_refuses_unattested_apk
apk_binds_the_attestation_to_the_local_tag_commit apk_checks_a_signed_tag
apk_verifies_a_downloaded_bundle apk_checks_identity_and_alignment apk_refuses_wrong_version_code apk_failed_sums_upload_can_be_undone apk_key_alias_is_passed apk_refuses_placeholder_pin apk_refuses_wrong_keystore
apk_refuses_tampered_unsigned_apk apk_refuses_missing_scheme apk_refuses_signed_or_published_release
apk_refuses_missing_aab apk_refuses_keystore_inside_repo apk_ignores_cdpath_for_the_keystore apk_ignores_planted_scripts apk_validates_arguments"
# shellcheck disable=SC2086 # word list
[ $# -gt 0 ] || set -- $all
for t in "$@"; do
  echo "$t"
  "$t"
done
if [ -e "$fake_apk_failed" ]; then echo "FAIL a fake_apk call failed (see above)"; fails=$((fails + 1)); fi
if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
