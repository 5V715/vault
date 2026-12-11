#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tests for scripts/sign-release.sh against the fake gh (scripts/test/fake-gh) and a
# copy of the scripts with a throwaway trust root. No network, no real release key.
# Usage: scripts/test/sign_release_test.sh [test-name...]
set -uo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd)"
shim="$scripts/test/fake-gh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-sign-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fails=0
version=1.3.0
tag="v$version"
archives="vault-$version-aarch64-apple-darwin.tar.gz vault-$version-aarch64-unknown-linux-musl.tar.gz
vault-$version-x86_64-apple-darwin.tar.gz vault-$version-x86_64-pc-windows-msvc.zip vault-$version-x86_64-unknown-linux-musl.tar.gz"
# The unsigned AAB is as the workflow ships it; the APKs as scripts/sign-android-apk.sh leaves the draft (its own test runs it for real).
apks="vault-android-$version-unsigned.apk vault-android-$version.apk vault-android-$version-unsigned.aab"
# The signed APK as the fake apksigner (scripts/test/fake-apksigner) signs it: a trailer
# naming the certificate's SHA-256. pin is keys/android-cert.sha256 of every test repo.
pin="$(printf 'test android certificate' | { sha256sum 2> /dev/null || shasum -a 256; } | awk '{print $1}')"
other_pin="$(printf 'another certificate' | { sha256sum 2> /dev/null || shasum -a 256; } | awk '{print $1}')"
# fake_signed <name> <cert> [versionName] [package]: the first line is what the fake aapt2
# (scripts/test/fake-android-tools) reads.
fake_signed() { printf 'FAKE-APK package=%s versionName=%s versionCode=4\nasset %s\nFAKE-APK-SIGNATURE %s' "${4:-dev.silas.vault}" "${3:-$version}" "$1" "$2"; }

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# Throwaway keys outside the repository copies (deleted with $tmp).
mkdir -p "$tmp/offline"
ssh-keygen -q -t ed25519 -N '' -C 'release@vault' -f "$tmp/offline/release"
ssh-keygen -q -t ed25519 -N '' -C 'release@vault' -f "$tmp/offline/other"
line="release@vault namespaces=\"vault-release\" $(awk '{print $1 " " $2}' "$tmp/offline/release.pub")"

# repo <name> [signers-line pub-line]: a copy of the scripts with the given trust root.
repo() {
  local r="$tmp/$1/repo"
  mkdir -p "$r/scripts/lib" "$r/keys"
  cp "$scripts/lib/version.sh" "$r/scripts/lib/"
  cp "$scripts/sign-release.sh" "$scripts/check-key.sh" "$r/scripts/"
  printf '%s\n' "${2:-$line}" > "$r/keys/allowed_signers"
  printf '%s\n' "${3:-$(cat "$tmp/offline/release.pub")}" > "$r/keys/release.pub"
  printf '%s\n' "$pin" > "$r/keys/android-cert.sha256"
  echo "$r"
}

# fake <name>: a fake GitHub holding the draft release $tag, as the workflow and
# sign-android-apk.sh leave it.
fake() {
  local f="$tmp/$1/gh" d a
  d="$f/releases/$tag"
  mkdir -p "$d"
  for a in $archives $apks; do echo "asset $a" > "$d/$a"; done
  fake_signed "vault-android-$version.apk" "$pin" > "$d/vault-android-$version.apk"
  # shellcheck disable=SC2086 # word lists
  (cd "$d" && for a in $(printf '%s\n' $archives $apks | LC_ALL=C sort); do printf '%s  %s\n' "$(sha256_file "$a")" "$a"; done) > "$d/SHA256SUMS"
  touch "$d/.draft"
  echo "$f"
}

# run <name> <repo> <fake> <answer> [args...]: sets $out, $rc, $log.
run() {
  local name="$1" r="$2" f="$3" answer="$4"
  shift 4
  log="$tmp/$name/gh.log"
  : > "$log"
  rc=0
  out="$(printf '%s\n' "$answer" | env PATH="$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    APKSIGNER="$scripts/test/fake-apksigner/apksigner" AAPT2="$scripts/test/fake-android-tools/aapt2" \
    ${auth_fail:+VAULT_FAKE_GH_AUTH_FAIL=1} "$BASH" "${via:-$r/scripts/sign-release.sh}" "$@" 2>&1)" || rc=$?
}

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
says_one() { says "$1" || says "$2"; }
draft() { [ -e "$1/releases/$tag/.draft" ]; }
published() { ! draft "$1"; }
unsigned() { [ ! -e "$1/releases/$tag/SHA256SUMS.sig" ]; }
no_upload() { ! grep -q $'^release\tupload' "$log" && ! grep -q $'^release\tedit' "$log"; }
valid_sig() {
  ssh-keygen -Y verify -f "$2/keys/allowed_signers" -I release@vault -n vault-release \
    -s "$1/releases/$tag/SHA256SUMS.sig" < "$1/releases/$tag/SHA256SUMS" > /dev/null 2>&1
}
no_key_material() {
  local l
  says "PRIVATE KEY" && return 1
  while IFS= read -r l; do
    case "$l" in -----*) continue ;; esac
    [ -n "$l" ] && says "$l" && return 1
  done < "$tmp/offline/release"
  return 0
}

sign_happy_path() {
  local r f
  r="$(repo happy)"; f="$(fake happy)"
  run happy "$r" "$f" y "$tag" "$tmp/offline/release"
  check "exits 0" succeeded
  check "shows SHA256SUMS before asking" says "vault-$version-x86_64-pc-windows-msvc.zip"
  check "shows the signed APK's line" says "  vault-android-$version.apk"
  check "uploads a signature valid under keys/allowed_signers" valid_sig "$f" "$r"
  check "publishes the release" published "$f"
  check "never prints the private key" no_key_material
  check "uploads before publishing" test "$(grep -E $'^release\t(upload|edit)' "$log" | cut -f2 | tr '\n' ' ')" = "upload edit "
}

# Run through (a chain of) symlinks, the repository root is the clone the script lives in.
sign_works_through_symlinks() {
  local r f
  r="$(repo linked)"; f="$(fake linked)"
  mkdir -p "$tmp/linked/links/bin" "$tmp/linked/links/etc"
  ln -s "$r/scripts/sign-release.sh" "$tmp/linked/links/etc/real.sh"
  ln -s ../etc/real.sh "$tmp/linked/links/bin/sign-release.sh" # a relative link to a link
  via="$tmp/linked/links/bin/sign-release.sh" run linked "$r" "$f" y "$tag" "$tmp/offline/release"
  check "via symlinks: exits 0" succeeded
  check "via symlinks: publishes the release" published "$f"
  check "via symlinks: uploads a signature valid under keys/allowed_signers" valid_sig "$f" "$r"
  # A directory on the link path is itself a symlink and the link target has "..": the real
  # parent is meant (as the kernel resolves it), never the textual one, where a planted tree is.
  r="$(repo linkedp)"
  mkdir -p "$tmp/linked/p/real/tools/bin" "$tmp/linked/p/home/vault/scripts/lib"
  ln -s "$r" "$tmp/linked/p/real/tools/vault"
  ln -s ../vault/scripts/sign-release.sh "$tmp/linked/p/real/tools/bin/s.sh"
  ln -s "$tmp/linked/p/real/tools/bin" "$tmp/linked/p/home/bin"
  printf '#!/bin/sh\ntouch "%s"\nexit 0\n' "$tmp/linked/p/used" > "$tmp/linked/p/home/vault/scripts/lib/version.sh"
  chmod +x "$tmp/linked/p/home/vault/scripts/lib/version.sh"
  f="$(fake linkedp)"
  via="$tmp/linked/p/home/bin/s.sh" run linkedp "$r" "$f" y "$tag" "$tmp/offline/release"
  check "symlinked directory, ..: exits 0 (the real root)" succeeded
  check "symlinked directory, ..: the planted tree never ran" test ! -e "$tmp/linked/p/used"
}

sign_aborts_without_confirmation() {
  local r f a
  r="$(repo abort)"; f="$(fake abort)"
  for a in n N no "" yes-please; do
    run abort "$r" "$f" "$a" "$tag" "$tmp/offline/release"
    check "answer '$a': fails" failed
    check "answer '$a': nothing uploaded, still a draft" bash -c "[ -e '$f/releases/$tag/.draft' ] && [ ! -e '$f/releases/$tag/SHA256SUMS.sig' ]"
  done
}

sign_refuses_non_draft() {
  local r f
  r="$(repo published)"; f="$(fake published)"
  rm "$f/releases/$tag/.draft"
  run published "$r" "$f" y "$tag" "$tmp/offline/release"
  check "fails" failed
  check "says the release is not a draft" says "not a draft"
  check "uploads nothing" no_upload
}

sign_refuses_already_signed() {
  local r f
  r="$(repo signed)"; f="$(fake signed)"
  echo "old signature" > "$f/releases/$tag/SHA256SUMS.sig"
  run signed "$r" "$f" y "$tag" "$tmp/offline/release"
  check "fails" failed
  check "says the release is already signed" says "already signed"
  check "uploads nothing" no_upload
  check "still a draft" draft "$f"
}

sign_refuses_key_inside_repo() {
  local r f
  r="$(repo inrepo)"; f="$(fake inrepo)"
  cp "$tmp/offline/release" "$r/keys/release"
  run inrepo "$r" "$f" y "$tag" "$r/keys/release"
  check "fails" failed
  check "says the key must not be inside the repository" says "inside the repository"
  check "uploads nothing" no_upload
  ln -s "$r/keys/release" "$tmp/inrepo/link"
  run inrepo "$r" "$f" y "$tag" "$tmp/inrepo/link"
  check "symlink into the repository: refused" failed
  check "symlink into the repository: uploads nothing" no_upload
  run inrepo "$r" "$f" y "$tag" "$tmp/offline/missing"
  check "missing key file: refused" failed
}

# CDPATH set, and the key given relative to the current directory: a directory of that name
# under CDPATH must not be used (cd would print it and go there), so the key is found.
sign_ignores_cdpath_for_the_key() {
  local r f
  r="$(repo cdpath)"; f="$(fake cdpath)"
  mkdir -p "$tmp/cdpdecoy/offline"
  cd "$tmp" || return 1
  CDPATH="$tmp/cdpdecoy" run cdpath "$r" "$f" y "$tag" offline/release
  cd - > /dev/null || return 1
  check "CDPATH set, relative key path: exits 0" succeeded
  check "CDPATH set, relative key path: publishes the release" published "$f"
}

sign_refuses_wrong_key() {
  local r f
  r="$(repo wrong)"; f="$(fake wrong)"
  run wrong "$r" "$f" y "$tag" "$tmp/offline/other"
  check "fails" failed
  check "says the signature does not verify against keys/allowed_signers" says "keys/allowed_signers"
  check "uploads nothing" no_upload
  check "still a draft, unsigned" bash -c "[ -e '$f/releases/$tag/.draft' ] && [ ! -e '$f/releases/$tag/SHA256SUMS.sig' ]"
}

sign_refuses_placeholder_trust_root() {
  local r f p='PLACEHOLDER — owner must replace'
  r="$(repo placeholder "$p" "$p")"; f="$(fake placeholder)"
  run placeholder "$r" "$f" y "$tag" "$tmp/offline/release"
  check "fails" failed
  check "says the release key is not set up" says "release key not set up"
  check "talks to nothing" test ! -s "$log"
}

sign_refuses_unexpected_sums() {
  local r f d
  r="$(repo extra)"; f="$(fake extra)"
  d="$f/releases/$tag"
  printf '%s  %s\n' "$(sha256_file "$d/SHA256SUMS")" "evil.sh" >> "$d/SHA256SUMS"
  run extra "$r" "$f" y "$tag" "$tmp/offline/release"
  check "extra entry: fails" failed
  check "extra entry: uploads nothing" no_upload
  r="$(repo missing)"; f="$(fake missing)"
  d="$f/releases/$tag"
  grep -v windows "$d/SHA256SUMS" > "$d/s"; mv "$d/s" "$d/SHA256SUMS"
  run missing "$r" "$f" y "$tag" "$tmp/offline/release"
  check "missing entry: fails" failed
  check "missing entry: uploads nothing" no_upload
}

sign_requires_signed_apk() {
  local r f d
  r="$(repo noapk)"; f="$(fake noapk)"
  d="$f/releases/$tag"
  rm "$d/vault-android-$version.apk"
  grep -v " vault-android-$version.apk\$" "$d/SHA256SUMS" > "$d/s"; mv "$d/s" "$d/SHA256SUMS"
  run noapk "$r" "$f" y "$tag" "$tmp/offline/release"
  check "unsigned APK only: fails" failed
  check "unsigned APK only: says to run sign-android-apk.sh" says "sign-android-apk.sh"
  check "unsigned APK only: uploads nothing" no_upload
  r="$(repo swapped)"; f="$(fake swapped)"
  echo "another apk" > "$f/releases/$tag/vault-android-$version.apk"
  run swapped "$r" "$f" y "$tag" "$tmp/offline/release"
  check "signed APK not the listed one: fails" failed
  check "signed APK not the listed one: says so" says "does not match SHA256SUMS"
  check "signed APK not the listed one: uploads nothing" no_upload
}

sign_requires_unsigned_aab() {
  local r f d
  r="$(repo noaab)"; f="$(fake noaab)"
  d="$f/releases/$tag"
  rm "$d/vault-android-$version-unsigned.aab"
  grep -v "  vault-android-$version-unsigned.aab\$" "$d/SHA256SUMS" > "$d/s"; mv "$d/s" "$d/SHA256SUMS"
  run noaab "$r" "$f" y "$tag" "$tmp/offline/release"
  check "no unsigned AAB: fails" failed
  check "no unsigned AAB: names it" says "vault-android-$version-unsigned.aab"
  check "no unsigned AAB: uploads nothing" no_upload
  r="$(repo noaabline)"; f="$(fake noaabline)"
  d="$f/releases/$tag"
  grep -v "  vault-android-$version-unsigned.aab\$" "$d/SHA256SUMS" > "$d/s"; mv "$d/s" "$d/SHA256SUMS"
  run noaabline "$r" "$f" y "$tag" "$tmp/offline/release"
  check "AAB asset without a SHA256SUMS line: fails" failed
  check "AAB asset without a SHA256SUMS line: uploads nothing" no_upload
}

sign_refuses_swapped_signed_apk() {
  local r f d a
  # Between sign-android-apk.sh and this script someone swaps the signed APK for one
  # signed with another certificate and rewrites its SHA256SUMS line to match.
  r="$(repo swapcert)"; f="$(fake swapcert)"
  d="$f/releases/$tag"
  a="vault-android-$version.apk"
  fake_signed "$a" "$other_pin" > "$d/$a"
  grep -v "  $a\$" "$d/SHA256SUMS" > "$d/s"
  printf '%s  %s\n' "$(sha256_file "$d/$a")" "$a" >> "$d/s"
  LC_ALL=C sort -k2,2 "$d/s" > "$d/SHA256SUMS"; rm "$d/s"
  run swapcert "$r" "$f" y "$tag" "$tmp/offline/release"
  check "foreign-certificate APK with a matching line: fails" failed
  check "foreign-certificate APK: names the certificates" says "not keys/android-cert.sha256"
  check "foreign-certificate APK: uploads nothing" no_upload
  check "foreign-certificate APK: asks nothing (refused before the prompt)" bash -c "! grep -q 'Sign this' <<< \"\$1\"" _ "$out"
  # An APK that is not signed at all, with a matching line.
  r="$(repo nosig)"; f="$(fake nosig)"
  d="$f/releases/$tag"
  echo "unsigned" > "$d/$a"
  grep -v "  $a\$" "$d/SHA256SUMS" > "$d/s"
  printf '%s  %s\n' "$(sha256_file "$d/$a")" "$a" >> "$d/s"
  LC_ALL=C sort -k2,2 "$d/s" > "$d/SHA256SUMS"; rm "$d/s"
  run nosig "$r" "$f" y "$tag" "$tmp/offline/release"
  check "unsigned APK with a matching line: fails" failed
  check "unsigned APK with a matching line: uploads nothing" no_upload
  # The pin is not set up: refused before anything is downloaded.
  r="$(repo nopin)"; f="$(fake nopin)"
  echo 'PLACEHOLDER — owner must replace' > "$r/keys/android-cert.sha256"
  run nopin "$r" "$f" y "$tag" "$tmp/offline/release"
  check "placeholder certificate pin: refused" says "Android signing certificate not set up"
  check "placeholder certificate pin: uploads nothing" no_upload
}

sign_refuses_other_owner_signed_apk() {
  local r f d a v
  # An APK the owner did sign (pinned certificate), but of another release or app, swapped
  # in under this tag's name with its line rewritten.
  a="vault-android-$version.apk"
  for v in "1.1.0 dev.silas.vault" "$version dev.silas.vault.other"; do
    r="$(repo "older-${v%% *}")"; f="$(fake "older-${v%% *}")"
    d="$f/releases/$tag"
    # shellcheck disable=SC2086 # two words: version, package
    fake_signed "$a" "$pin" $v > "$d/$a"
    grep -v "  $a\$" "$d/SHA256SUMS" > "$d/s"
    printf '%s  %s\n' "$(sha256_file "$d/$a")" "$a" >> "$d/s"
    LC_ALL=C sort -k2,2 "$d/s" > "$d/SHA256SUMS"; rm "$d/s"
    run "older-${v%% *}" "$r" "$f" y "$tag" "$tmp/offline/release"
    check "owner-signed APK ($v): fails" failed
    check "owner-signed APK ($v): says which" says_one "versionName '1.1.0', not $version" "package 'dev.silas.vault.other', not dev.silas.vault"
    check "owner-signed APK ($v): uploads nothing" no_upload
  done
}

sign_refuses_unlisted_assets() {
  local r f
  # An asset SHA256SUMS does not list would be published unsigned next to the others.
  r="$(repo stray)"; f="$(fake stray)"
  echo "#!/bin/sh" > "$f/releases/$tag/vault-1.3.0-helper.sh"
  run stray "$r" "$f" y "$tag" "$tmp/offline/release"
  check "fails" failed
  check "names the unlisted asset" says "vault-1.3.0-helper.sh"
  check "uploads nothing" no_upload
}

sign_requires_gh_login() {
  local r f
  r="$(repo login)"; f="$(fake login)"
  auth_fail=1 run login "$r" "$f" y "$tag" "$tmp/offline/release"
  check "fails" failed
  check "tells the owner to run gh auth login" says "gh auth login"
  check "uploads nothing" no_upload
}

# The script finds scripts/lib/version.sh and check-key.sh from its own path only: never
# through the current directory (run by bare name, bash found it in PATH: $0 has no
# directory) or CDPATH.
sign_ignores_planted_scripts() {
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
  out="$(cd "$p/cwd" && printf 'y\n' | env PATH="$r/scripts:$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    "$BASH" sign-release.sh v1.3.0-beta.1 "$tmp/offline/release" 2>&1)" || rc=$?
  check "run by bare name from a planted directory: fails" failed
  check "run by bare name: the planted scripts never ran" test ! -e "$p/used"
  check "run by bare name: talks to nothing" test ! -s "$log"
  rm -f "$p/used"
  rc=0
  out="$(cd "$p" && printf 'y\n' | env CDPATH="$p/cdpath" PATH="$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    APKSIGNER="$scripts/test/fake-apksigner/apksigner" AAPT2="$scripts/test/fake-android-tools/aapt2" \
    "$BASH" repo/scripts/sign-release.sh "$tag" "$tmp/offline/release" 2>&1)" || rc=$?
  check "relative path, CDPATH at a planted tree: signs with the real root" succeeded
  check "relative path, CDPATH: the planted scripts never ran" test ! -e "$p/used"
  check "relative path, CDPATH: signature valid under the real keys" valid_sig "$f" "$r"
}

sign_validates_arguments() {
  local r f
  r="$(repo args)"; f="$(fake args)"
  run args "$r" "$f" y "1.3.0" "$tmp/offline/release"
  check "tag without v: refused" says "invalid tag"
  # Outside the version rule (scripts/lib/version.sh): refused before anything else.
  run args "$r" "$f" y "v1.3.0-beta.1" "$tmp/offline/release"
  check "tag v1.3.0-beta.1: refused" says "invalid tag"
  check "tag v1.3.0-beta.1: talks to nothing" test ! -s "$log"
  run args "$r" "$f" y "$tag"
  check "no key: usage" failed
  check "no key: talks to nothing" test ! -s "$log"
}

all="sign_happy_path sign_ignores_cdpath_for_the_key sign_works_through_symlinks sign_aborts_without_confirmation sign_refuses_non_draft sign_refuses_already_signed
sign_refuses_key_inside_repo sign_refuses_wrong_key sign_refuses_placeholder_trust_root
sign_refuses_unexpected_sums sign_requires_signed_apk sign_requires_unsigned_aab sign_refuses_swapped_signed_apk sign_refuses_other_owner_signed_apk sign_refuses_unlisted_assets sign_requires_gh_login sign_ignores_planted_scripts sign_validates_arguments"
# shellcheck disable=SC2086 # word list
[ $# -gt 0 ] || set -- $all
for t in "$@"; do
  echo "$t"
  "$t"
done
if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
