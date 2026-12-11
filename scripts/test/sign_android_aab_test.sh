#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Tests for scripts/sign-android-aab.sh against the fake gh (scripts/test/fake-gh). No
# network, no real key, nothing uploaded. The attestation check runs against the fake gh's
# attestations; bundletool is a fake (scripts/test/fake-bundletool/java) reading the test
# bundles, which are real ZIP files with a plain-text manifest; jarsigner and keytool are
# fakes (scripts/test/fake-jarsigner) unless VAULT_TEST_REAL_JARSIGNER=1: then the JDK's
# jarsigner and keytool sign and check the test bundles with throwaway keystores.
# Usage: scripts/test/sign_android_aab_test.sh [test-name...]
# The bash -c snippets of the checks expand their own arguments:
# shellcheck disable=SC2016
set -uo pipefail
scripts="$(cd "$(dirname "$0")/.." && pwd)"
shim="$scripts/test/fake-gh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-aab-test.XXXXXX")"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
fails=0
version=1.3.0
code=1030099 # scripts/lib/version.sh code 1.3.0
tag="v$version"
aab="vault-android-$version-unsigned.aab"
play="vault-android-$version-play.aab"
pass=test-only-password
java="$scripts/test/fake-bundletool/java"

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
sha256_stdin() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum | awk '{print $1}'; else shasum -a 256 | awk '{print $1}'; fi
}

# keystore <path>: makes a keystore holding alias vault-play-upload and prints its
# certificate's SHA-256.
mkdir -p "$tmp/offline"
if [ "${VAULT_TEST_REAL_JARSIGNER:-}" = 1 ]; then
  real=1
  jarsigner="$(command -v jarsigner)" || { echo "no jarsigner"; exit 1; }
  keytool="$(command -v keytool)" || { echo "no keytool"; exit 1; }
  keystore() {
    "$keytool" -genkeypair -keystore "$1" -storetype PKCS12 -storepass "$pass" -alias vault-play-upload \
      -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=vault play upload test' > /dev/null 2>&1 || return 1
    "$keytool" -exportcert -keystore "$1" -storepass "$pass" -alias vault-play-upload 2> /dev/null | sha256_stdin
  }
  echo "real jarsigner: $jarsigner"
else
  real=0
  jarsigner="$scripts/test/fake-jarsigner/jarsigner"
  keytool="$scripts/test/fake-jarsigner/keytool"
  keystore() { head -c 64 /dev/urandom > "$1"; sha256_file "$1"; }
fi
pin="$(keystore "$tmp/offline/upload.p12")" || { echo "could not create the test keystore"; exit 1; }
other_pin="$(keystore "$tmp/offline/other.p12")" || exit 1
sideload_pin="$(printf 'sideload' | sha256_stdin)"
[ "$pin" != "$other_pin" ] || { echo "test keystores agree?"; exit 1; }

# The pinned bundletool: a stand-in JAR (run by the fake java) and its pin line.
jar="$tmp/offline/bundletool-all-1.18.3.jar"
echo "fake bundletool" > "$jar"
jar_pin="$(sha256_file "$jar")  bundletool-all-1.18.3.jar"

# make_aab <out> <package> <versionName> <versionCode> [signed|sig]: a bundle (ZIP) as the fake
# bundletool reads it; "signed" adds a JAR signature block, "sig" a META-INF/SIG-* entry.
make_aab() {
  python3 -I -c '
import sys, zipfile
out, pkg, name, code = sys.argv[1:5]
with zipfile.ZipFile(out, "w") as z:
    z.writestr("BundleConfig.pb", "fake")
    z.writestr("base/manifest/AndroidManifest.xml",
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        "<manifest xmlns:android=\"http://schemas.android.com/apk/res/android\" "
        f"android:versionCode=\"{code}\" android:versionName=\"{name}\" package=\"{pkg}\">\n"
        "  <application/>\n</manifest>\n")
    z.writestr("base/dex/classes.dex", "dex")
    if len(sys.argv) > 5 and sys.argv[5] == "sig":
        z.writestr("META-INF/SIG-UPLOAD", "x")  # a signature block named SIG-*
    elif len(sys.argv) > 5:
        z.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
        z.writestr("META-INF/CERT.SF", "Signature-Version: 1.0\n")
        z.writestr("META-INF/CERT.RSA", "FAKE-CERT " + "0" * 64 + "\n")
' "$@"
}

# repo <name> [play-pin] [sideload-pin]: a copy of the script with the given pins, in a git
# repository whose (lightweight) tag $tag names its one commit, as the owner's clone.
git_t() { git -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
repo() {
  local r="$tmp/$1/repo"
  mkdir -p "$r/scripts/lib" "$r/keys" "$r/android/ci" "$tmp/$1/work"
  cp "$scripts/lib/version.sh" "$r/scripts/lib/"
  cp "$scripts/sign-android-aab.sh" "$r/scripts/"
  printf '%s\n' "${2:-$pin}" > "$r/keys/play-upload-cert.sha256"
  printf '%s\n' "${3:-$sideload_pin}" > "$r/keys/android-cert.sha256"
  printf '# pin\n%s\n' "$jar_pin" > "$r/android/ci/bundletool.sha256"
  git_t -C "$r" init -q
  git_t -C "$r" add -A
  git_t -C "$r" commit -q -m "release $tag"
  git_t -C "$r" tag "$tag"
  echo "$r"
}
commit_of() { git -C "$tmp/$1/repo" rev-parse --verify "refs/tags/$tag^{commit}"; }
san="https://github.com/5V715/vault/.github/workflows/release.yml@refs/tags/$tag"

# fake <name>: a fake GitHub holding the draft release $tag with the unsigned AAB, as
# release.yml leaves it.
fake() {
  local f="$tmp/$1/gh" d a
  d="$f/releases/$tag"
  mkdir -p "$d" "$f/tags"
  echo "archive" > "$d/vault-$version-x86_64-unknown-linux-musl.tar.gz"
  echo "apk" > "$d/vault-android-$version-unsigned.apk"
  make_aab "$d/$aab" dev.silas.vault "$version" "$code"
  (cd "$d" && for a in *; do printf '%s  %s\n' "$(sha256_file "$a")" "$a"; done) > "$d/SHA256SUMS"
  touch "$d/.draft"
  commit_of "$1" > "$f/tags/$tag"
  attest "$f" "$d/$aab"
  echo "$f"
}
# attest <fake> <file> [ref] [source-commit] [san]: an attestation as release.yml makes it.
attest() {
  mkdir -p "$1/attestations"
  echo "${5:-$san} ${3:-refs/tags/$tag} ${4:-$(cat "$1/tags/$tag")}" >> "$1/attestations/$(sha256_file "$2")"
}
# replace_aab <fake> <file>: swaps the release's AAB and its SHA256SUMS line, and attests
# the new one (as if release.yml had built it): only the checks after provenance can stop it.
replace_aab() {
  local d="$1/releases/$tag"
  cp "$2" "$d/$aab"
  grep -v "  $aab\$" "$d/SHA256SUMS" > "$d/s"
  printf '%s  %s\n' "$(sha256_file "$d/$aab")" "$aab" >> "$d/s"
  mv "$d/s" "$d/SHA256SUMS"
  attest "$1" "$d/$aab"
}

# run <name> <repo> <fake> [args...]: runs the script from $tmp/<name>/work (or $cwd),
# the password on stdin; sets $out, $rc, $log, $jlog. With $jdk_opts: in that
# JAVA_TOOL_OPTIONS and a German locale.
run() {
  local name="$1" r="$2" f="$3"
  shift 3
  log="$tmp/$name/gh.log"
  jlog="$tmp/$name/jarsigner.log"
  : > "$log"
  : > "$jlog"
  rc=0
  out="$(cd "${cwd:-$tmp/$name/work}" && printf '%s\n' "$pass" | env PATH="$shim:$PATH" \
    VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" VAULT_FAKE_JARSIGNER_LOG="$jlog" \
    JARSIGNER="$jarsigner" KEYTOOL="$keytool" JAVA="$java" BUNDLETOOL_JAR="$jar" \
    ${jdk_opts:+JAVA_TOOL_OPTIONS="$jdk_opts" LANG=de_DE.UTF-8} \
    "$BASH" "${via:-$r/scripts/sign-android-aab.sh}" "$@" 2>&1)" || rc=$?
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
silent() { [ ! -s "$log" ]; }                                          # talked to no GitHub
no_upload() { ! grep -qE $'^release\t(upload|edit|delete|delete-asset|create)' "$log"; }
never_signed() { [ "$real" = 1 ] || ! grep -qF -- '-sigalg' "$jlog"; }
no_output() { [ -z "$(ls -A "${cwd:-$tmp/$1/work}")" ]; } # nothing written, not even a partial file
release_unchanged() { diff -r "$1" "$2" > /dev/null; }
# The output's signer certificate SHA-256 (one signer), via keytool.
cert_of() {
  "$keytool" -printcert -jarfile "$1" 2> /dev/null | sed -nE 's/^[[:space:]]*SHA256: ([0-9A-F:]{95})$/\1/p' | tr -d ':' | tr 'A-F' 'a-f'
}

happy_path() {
  local r f w
  r="$(repo happy)"; f="$(fake happy)"; w="$tmp/happy/work"
  cp -R "$f" "$tmp/happy/before"
  run happy "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "exits 0" succeeded
  check "writes $play in the current directory" test -s "$w/$play"
  check "signed with the pinned upload certificate" test "$(cert_of "$w/$play")" = "$pin"
  check "verifies with jarsigner -verify -strict against that certificate" bash -c \
    "\"\$1\" -J-Duser.language=en -printcert -rfc -jarfile \"\$2\" 2>/dev/null | tr -d '\\r' | sed -n '/-----BEGIN/,/-----END/p' > \"\$3/c.pem\" &&
     \"\$1\" -J-Duser.language=en -importcert -noprompt -keystore \"\$3/t.p12\" -storetype PKCS12 -storepass trust-test -alias c -file \"\$3/c.pem\" >/dev/null 2>&1 &&
     \"\$4\" -J-Duser.language=en -verify -strict -keystore \"\$3/t.p12\" -storepass trust-test \"\$2\" 2>&1 | grep -qx 'jar verified.'" \
    _ "$keytool" "$w/$play" "$tmp/happy" "$jarsigner"
  check "keeps the bundle's entries" bash -c 'diff <(unzip -Z1 "$1" | sort) <(unzip -Z1 "$2" | grep -Ev "^META-INF/" | sort)' \
    _ "$f/releases/$tag/$aab" "$w/$play"
  check "prints the output's SHA-256" says "$(sha256_file "$w/$play")"
  check "names the manual Play Console upload" says "Play Console"
  check "uploads nothing, the release is unchanged" release_unchanged "$tmp/happy/before" "$f"
  check "uploads nothing (no gh write)" no_upload
  check "asks for the exact attestation identity, source digest, no self-hosted runners" bash -c \
    'grep -F -- $'"'"'--cert-identity\t'"'"'"$1" "$3" | grep -F -- $'"'"'--source-digest\t'"'"'"$2" | grep -qF -- --deny-self-hosted-runners' \
    _ "$san" "$(commit_of happy)" "$log"
  if [ "$real" = 0 ]; then
    check "signs with SHA256withRSA, SHA-256 and alias vault-play-upload" \
      grep -qE $'^-keystore\t[^\t]+\t-sigalg\tSHA256withRSA\t-digestalg\tSHA-256\t[^\t]+\tvault-play-upload$' "$jlog"
    check "signs a temporary copy, not in the current directory" bash -c '! grep -F -- "-sigalg" "$1" | grep -qF "$2"' _ "$jlog" "$w"
  fi
  check "never prints the keystore password" bash -c '! grep -qF "$1" <<< "$2"' _ "$pass" "$out"
  check "leaves nothing else in the current directory" test "$(ls -A "$w")" = "$play"
  # Again: the output exists, refused before anything else.
  cp "$w/$play" "$tmp/happy/first.aab"
  run happy "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "existing output: refused" says "already exists"
  check "existing output: talks to nothing" silent
  check "existing output: left as it was" cmp -s "$w/$play" "$tmp/happy/first.aab"
  # Another keystore: signed, but the certificate is not the pin; nothing written.
  rm "$w/$play"
  run happy "$r" "$f" "$tag" "$tmp/offline/other.p12"
  check "wrong keystore: fails" failed
  check "wrong keystore: names the certificate it got" says "$other_pin"
  check "wrong keystore: writes nothing" no_output happy
  # Another alias is passed on.
  if [ "$real" = 0 ]; then
    run happy "$r" "$f" "$tag" "$tmp/offline/upload.p12" mykey
    check "alias argument: passed to jarsigner" grep -qE $'\tmykey$' "$jlog"
  fi
}

# Run through (a chain of) symlinks, the repository root is the clone the script lives in.
works_through_symlinks() {
  local r f w
  r="$(repo linked)"; f="$(fake linked)"; w="$tmp/linked/work"
  mkdir -p "$tmp/linked/links/bin" "$tmp/linked/links/etc"
  ln -s "$r/scripts/sign-android-aab.sh" "$tmp/linked/links/etc/real.sh"
  ln -s ../etc/real.sh "$tmp/linked/links/bin/sign-android-aab.sh" # a relative link to a link
  via="$tmp/linked/links/bin/sign-android-aab.sh" run linked "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "via symlinks: exits 0" succeeded
  check "via symlinks: writes $play" test -s "$w/$play"
  check "via symlinks: signed with the pinned upload certificate" test "$(cert_of "$w/$play")" = "$pin"
  # A directory on the link path is itself a symlink and the link target has "..": the real
  # parent is meant (as the kernel resolves it), never the textual one, where a planted tree is.
  r="$(repo linkedp)"
  mkdir -p "$tmp/linked/p/real/tools/bin" "$tmp/linked/p/home/vault/scripts/lib"
  ln -s "$r" "$tmp/linked/p/real/tools/vault"
  ln -s ../vault/scripts/sign-android-aab.sh "$tmp/linked/p/real/tools/bin/s.sh"
  ln -s "$tmp/linked/p/real/tools/bin" "$tmp/linked/p/home/bin"
  printf '#!/bin/sh\ntouch "%s"\nexit 0\n' "$tmp/linked/p/used" > "$tmp/linked/p/home/vault/scripts/lib/version.sh"
  chmod +x "$tmp/linked/p/home/vault/scripts/lib/version.sh"
  f="$(fake linkedp)"; mkdir -p "$tmp/linkedp/work"
  via="$tmp/linked/p/home/bin/s.sh" run linkedp "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "symlinked directory, ..: exits 0 (the real root)" succeeded
  check "symlinked directory, ..: the planted tree never ran" test ! -e "$tmp/linked/p/used"
}

placeholder_pin() {
  local r f
  r="$(repo placeholder 'PLACEHOLDER — owner must replace')"; f="$(fake placeholder)"
  run placeholder "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  check "says the upload certificate is not set up" says "Play upload certificate not set up"
  check "talks to nothing" silent
  check "writes nothing" no_output placeholder
}

pin_equals_sideload_pin() {
  local r f
  r="$(repo samepin "$pin" "$pin")"; f="$(fake samepin)"
  run samepin "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  check "says the upload key must differ from the sideload key" says "must differ from keys/android-cert.sha256"
  check "talks to nothing" silent
  check "writes nothing" no_output samepin
}

# CDPATH set, the keystore given relative to the current directory: a directory of that name
# under CDPATH must not be used.
keystore_ignores_cdpath() {
  local r f w
  r="$(repo cdpath)"; f="$(fake cdpath)"; w="$tmp/cdpath/work"
  mkdir -p "$tmp/cdpdecoy/ks" "$w/ks"
  cp "$tmp/offline/upload.p12" "$w/ks/upload.p12" # run from $w: ks/upload.p12
  CDPATH="$tmp/cdpdecoy" run cdpath "$r" "$f" "$tag" ks/upload.p12
  check "CDPATH set, relative keystore path: exits 0" succeeded
  check "CDPATH set, relative keystore path: writes $play" test -s "$w/$play"
  rm -rf "$w/ks"
}

keystore_inside_repo() {
  local r f
  r="$(repo ksrepo)"; f="$(fake ksrepo)"
  cp "$tmp/offline/upload.p12" "$r/keys/upload.p12"
  run ksrepo "$r" "$f" "$tag" "$r/keys/upload.p12"
  check "fails" failed
  check "says the keystore must not be inside the repository" says "keystore must not be inside the repository"
  check "talks to nothing" silent
  ln -s "$tmp/offline/upload.p12" "$tmp/ksrepo/link.p12"
  run ksrepo "$r" "$f" "$tag" "$tmp/ksrepo/link.p12"
  check "symlink: refused" says "symlink"
  run ksrepo "$r" "$f" "$tag" "$tmp/offline/missing.p12"
  check "missing keystore: refused" says "no such keystore"
  check "writes nothing" no_output ksrepo
}

output_dir_inside_repo() {
  local r f
  r="$(repo outrepo)"; f="$(fake outrepo)"
  mkdir -p "$r/out"
  for cwd in "$r" "$r/out"; do
    run outrepo "$r" "$f" "$tag" "$tmp/offline/upload.p12"
    check "from ${cwd#"$tmp/"}: fails" failed
    check "from ${cwd#"$tmp/"}: says the output must not be inside the repository" says "current directory must not be inside the repository"
    check "from ${cwd#"$tmp/"}: talks to nothing" silent
  done
  unset cwd
  check "writes nothing into the repository" test -z "$(git -C "$r" status --porcelain --untracked-files=all | grep -v '^?? out/$')"
  check "writes no AAB anywhere in the repository" test -z "$(find "$r" -name '*.aab')"
}

wrong_identity() {
  local r f wf
  # Attested, from the right commit and ref, but by a look-alike workflow (gh's
  # --signer-workflow would match release.yml.yml as a prefix) or another one.
  for wf in release.yml.yml ci.yml; do
    r="$(repo "id-$wf")"; f="$(fake "id-$wf")"
    rm -r "$f/attestations"
    attest "$f" "$f/releases/$tag/$aab" "refs/tags/$tag" "$(commit_of "id-$wf")" \
      "https://github.com/5V715/vault/.github/workflows/$wf@refs/tags/$tag"
    run "id-$wf" "$r" "$f" "$tag" "$tmp/offline/upload.p12"
    check "attested by $wf: fails" failed
    check "attested by $wf: says the attestation does not match" says "no valid attestation"
    check "attested by $wf: asks for the exact identity" grep -qF -- $'--cert-identity\t'"$san" "$log"
    check "attested by $wf: never signs" never_signed
    check "attested by $wf: writes nothing" no_output "id-$wf"
  done
  # Attested from a branch instead of the tag.
  r="$(repo idref)"; f="$(fake idref)"
  rm -r "$f/attestations"
  attest "$f" "$f/releases/$tag/$aab" refs/heads/main
  run idref "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "attested from refs/heads/main: fails" failed
  check "attested from refs/heads/main: writes nothing" no_output idref
  # With a bundle: one from another workflow is refused, release.yml's is accepted.
  r="$(repo idbundle)"; f="$(fake idbundle)"
  rm -r "$f/attestations"
  local dg
  dg="$(sha256_file "$f/releases/$tag/$aab")"
  echo "fake-bundle $dg https://github.com/5V715/vault/.github/workflows/ci.yml@refs/tags/$tag refs/tags/$tag $(commit_of idbundle)" > "$tmp/idbundle/other.jsonl"
  echo "fake-bundle $dg $san refs/tags/$tag $(commit_of idbundle)" > "$tmp/idbundle/good.jsonl"
  echo "trusted root" > "$tmp/idbundle/root.jsonl"
  run idbundle "$r" "$f" --bundle "$tmp/idbundle/other.jsonl" "$tag" "$tmp/offline/upload.p12"
  check "bundle from another workflow: fails" failed
  check "bundle from another workflow: writes nothing" no_output idbundle
  run idbundle "$r" "$f" --trusted-root "$tmp/idbundle/root.jsonl" "$tag" "$tmp/offline/upload.p12"
  check "--trusted-root without --bundle: refused" says "needs --bundle"
  run idbundle "$r" "$f" --bundle "$tmp/idbundle/good.jsonl" --trusted-root "$tmp/idbundle/root.jsonl" "$tag" "$tmp/offline/upload.p12"
  check "bundle from release.yml at the tag: signs" succeeded
  check "bundle and trusted root passed to gh" bash -c \
    'grep -F -- $'"'"'--bundle\t'"'"'"$1" "$3" | grep -qF -- $'"'"'--custom-trusted-root\t'"'"'"$2"' \
    _ "$tmp/idbundle/good.jsonl" "$tmp/idbundle/root.jsonl" "$log"
}

wrong_source_digest() {
  local r f c
  # The remote tag agrees with the local one, but the attestation is of another commit
  # (the tag was moved, release.yml ran, and the tag was moved back).
  r="$(repo digest)"; f="$(fake digest)"
  c=1111111111111111111111111111111111111111
  rm -r "$f/attestations"
  attest "$f" "$f/releases/$tag/$aab" "refs/tags/$tag" "$c"
  run digest "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  check "says the attestation does not match" says "no valid attestation"
  check "passes the local tag's commit to gh" grep -qF -- $'--source-digest\t'"$(commit_of digest)" "$log"
  check "never signs" never_signed
  check "writes nothing" no_output digest
}

moved_remote_tag() {
  local r f c
  r="$(repo moved)"; f="$(fake moved)"
  c=1111111111111111111111111111111111111111
  echo "$c" > "$f/tags/$tag"
  rm -r "$f/attestations"
  attest "$f" "$f/releases/$tag/$aab" "refs/tags/$tag" "$c" # a genuine attestation of their commit
  run moved "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  # shellcheck disable=SC2016 # expanded by the inner bash
  check "names both commits" bash -c 'grep -qF "$1" <<< "$2" && grep -qF "$3" <<< "$2"' _ "$c" "$out" "$(commit_of moved)"
  check "never downloads or verifies" bash -c '! grep -qE $'"'"'^(release\tdownload|attestation)'"'"' "$1"' _ "$log"
  check "never signs" never_signed
  check "writes nothing" no_output moved
  # No local tag: nothing to bind to.
  r="$(repo notag)"; f="$(fake notag)"
  git -C "$r" tag -d "$tag" > /dev/null
  run notag "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "no local tag: fails" failed
  check "no local tag: says so" says "no local tag"
}

hash_mismatch() {
  local r f
  r="$(repo hash)"; f="$(fake hash)"
  printf 'x' >> "$f/releases/$tag/$aab"
  attest "$f" "$f/releases/$tag/$aab" # even attested: SHA256SUMS is checked first
  run hash "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "AAB changed after SHA256SUMS: fails" failed
  check "AAB changed after SHA256SUMS: says it does not match" says "does not match SHA256SUMS"
  check "AAB changed after SHA256SUMS: never signs" never_signed
  check "AAB changed after SHA256SUMS: writes nothing" no_output hash
  # No line, or two lines, for the AAB.
  r="$(repo noline)"; f="$(fake noline)"
  grep -v "  $aab\$" "$f/releases/$tag/SHA256SUMS" > "$tmp/noline/s"; cp "$tmp/noline/s" "$f/releases/$tag/SHA256SUMS"
  run noline "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "AAB not in SHA256SUMS: says so" says "does not list $aab exactly once"
  # The bundletool JAR does not match its pin: never run.
  r="$(repo jar)"; f="$(fake jar)"
  printf '# pin\n%s  bundletool-all-1.18.3.jar\n' "$(printf 'other' | sha256_stdin)" > "$r/android/ci/bundletool.sha256"
  : > "$tmp/jar/java.log"
  VAULT_FAKE_JAVA_LOG="$tmp/jar/java.log" run jar "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "bundletool JAR not the pinned one: fails" failed
  check "bundletool JAR not the pinned one: says so" says "refusing to run it"
  check "bundletool JAR not the pinned one: never runs it" test ! -s "$tmp/jar/java.log"
  check "bundletool JAR not the pinned one: never signs" never_signed
  check "bundletool JAR not the pinned one: writes nothing" no_output jar
}

wrong_package() {
  local r f
  r="$(repo pkg)"; f="$(fake pkg)"
  make_aab "$tmp/pkg/x.aab" dev.vault.android "$version" "$code"
  replace_aab "$f" "$tmp/pkg/x.aab"
  run pkg "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  check "says so" says "not dev.silas.vault"
  check "never signs" never_signed
  check "writes nothing" no_output pkg
  # And the version name.
  r="$(repo vname)"; f="$(fake vname)"
  make_aab "$tmp/vname/x.aab" dev.silas.vault 1.3.1 1030199
  replace_aab "$f" "$tmp/vname/x.aab"
  run vname "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "wrong versionName: fails" failed
  check "wrong versionName: says so" says "versionName '1.3.1', not $version"
  check "wrong versionName: writes nothing" no_output vname
}

wrong_version_code() {
  local r f
  r="$(repo vcode)"; f="$(fake vcode)"
  make_aab "$tmp/vcode/x.aab" dev.silas.vault "$version" 4
  replace_aab "$f" "$tmp/vcode/x.aab"
  run vcode "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  check "names the derived versionCode" says "versionCode 4, not $code"
  check "never signs" never_signed
  check "writes nothing" no_output vcode
}

already_signed_input() {
  local r f
  r="$(repo presigned)"; f="$(fake presigned)"
  make_aab "$tmp/presigned/x.aab" dev.silas.vault "$version" "$code" signed
  replace_aab "$f" "$tmp/presigned/x.aab"
  run presigned "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "fails" failed
  check "says it is already signed" says "already signed"
  check "names the signature files" says "META-INF/CERT.RSA"
  check "never signs" never_signed
  check "writes nothing" no_output presigned
}

# META-INF/SIG-* is a JAR signature block too (any name): the bundle counts as signed.
sig_entry_is_signed() {
  local r f
  r="$(repo sigentry)"; f="$(fake sigentry)"
  make_aab "$tmp/sigentry/x.aab" dev.silas.vault "$version" "$code" sig
  replace_aab "$f" "$tmp/sigentry/x.aab"
  run sigentry "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "META-INF/SIG-*: fails" failed
  check "META-INF/SIG-*: says it is already signed" says "already signed"
  check "META-INF/SIG-*: names the entry" says "META-INF/SIG-UPLOAD"
  check "META-INF/SIG-*: never signs" never_signed
  check "META-INF/SIG-*: writes nothing" no_output sigentry
}

# The certificate imported into the truststore is re-hashed: when the PEM extracted from the
# signed bundle is not the pinned certificate, nothing is written (fake keytool only: it can
# print another certificate for -printcert -rfc).
truststore_certificate_is_the_pin() {
  local r f w
  if [ "$real" = 1 ]; then echo "  NOTE: needs the fake keytool; skipped with the real JDK"; return; fi
  r="$(repo pemhash)"; f="$(fake pemhash)"; w="$tmp/pemhash/work"
  VAULT_FAKE_KEYTOOL_RFC_CERT="$other_pin" run pemhash "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "other certificate in the PEM: fails" failed
  check "other certificate in the PEM: says the extracted certificate is not the pin" says "extracted for the truststore has SHA-256 '$other_pin', not the pinned $pin"
  check "other certificate in the PEM: writes nothing" no_output pemhash
  run pemhash "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "the pinned certificate in the PEM: exits 0" succeeded
  check "the pinned certificate in the PEM: writes $play" test -s "$w/$play"
}

# The output is created with noclobber (O_EXCL), not mv -n or ln: whatever appears under the
# output's name while the owner types the password is never replaced or written through
# (file, dangling symlink, symlink to /dev/null, directory, symlink to a directory), even
# where mv would replace it (the mv shim drops -n and replaces, as a check-then-rename mv -n
# loses a race). No hard links are needed (FAT32/exFAT media): an ln that always fails
# changes nothing. Fake jarsigner only (it creates the intruder).
publish_never_clobbers() {
  local r f w sh kind
  if [ "$real" = 1 ]; then echo "  NOTE: needs the fake jarsigner; skipped with the real JDK"; return; fi
  r="$(repo race)"; f="$(fake race)"; w="$tmp/race/work"; sh="$tmp/race/shim"
  mkdir -p "$sh"
  printf '#!/bin/sh\nfor a; do shift; [ "$a" = -n ] || set -- "$@" "$a"; done\nexec /bin/mv -f "$@"\n' > "$sh/mv"
  chmod +x "$sh/mv"
  printf '#!/bin/sh\necho "ln: cannot create hard link: Operation not permitted" >&2\nexit 1\n' > "$sh/ln"
  chmod +x "$sh/ln"
  for kind in file symlink devnull dir dirlink; do
    rm -rf "$w"; mkdir -p "$w"
    PATH="$sh:$PATH" VAULT_FAKE_JARSIGNER_CREATE="$w/$play" VAULT_FAKE_JARSIGNER_CREATE_KIND="$kind" \
      run race "$r" "$f" "$tag" "$tmp/offline/upload.p12"
    check "$kind appears while signing: fails" failed
    check "$kind appears while signing: says so" says "appeared meanwhile"
    check "$kind appears while signing: uploads nothing" no_upload
    check "$kind appears while signing: nothing but the intruder is left" test "$(find "$w" -mindepth 1 -maxdepth 1 ! -name '*.dir' | sed 's#.*/##' | tr '\n' ' ')" = "$play "
    case "$kind" in
      file) check "file appears while signing: left as it was" test "$(cat "$w/$play")" = intruder ;;
      symlink) check "symlink appears while signing: still dangling, its target not created" bash -c '[ -L "$1" ] && [ ! -e "$1.missing" ] && [ "$(readlink "$1")" = "$1.missing" ]' _ "$w/$play" ;;
      devnull) check "devnull link appears while signing: still the link, /dev/null is no regular file" bash -c '[ "$(readlink "$1")" = /dev/null ] && [ -c /dev/null ]' _ "$w/$play" ;;
      dir) check "directory appears while signing: empty" test -z "$(ls -A "$w/$play")" ;;
      dirlink) check "directory link appears while signing: the directory is empty" test -z "$(ls -A "$w/$play.dir")" ;;
    esac
  done
  # No hard links (ln always fails: FAT32/exFAT): it publishes all the same.
  rm -rf "$w"; mkdir -p "$w"
  PATH="$sh:$PATH" run race "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "ln always fails: exits 0" succeeded
  check "ln always fails: writes $play" test -s "$w/$play"
  check "ln always fails: signed with the pinned upload certificate" test "$(cert_of "$w/$play")" = "$pin"
  check "ln always fails: leaves nothing else" test "$(ls -A "$w")" = "$play"
  check "ln always fails: prints the file's SHA-256" says "$(sha256_file "$w/$play")"
}

invalid_tag() {
  local r f t
  r="$(repo badtag)"; f="$(fake badtag)"
  for t in 1.3.0 v1.3.0-rc.0 v1.3.0-beta.1 v1.3.100 "v1.3.0;x"; do
    run badtag "$r" "$f" "$t" "$tmp/offline/upload.p12"
    check "tag '$t': refused" says "invalid tag"
    check "tag '$t': talks to nothing" silent
  done
  run badtag "$r" "$f" "$tag"
  check "no keystore: usage" failed
  check "no keystore: talks to nothing" silent
  # Run by bare name (found in PATH): refused, as the other signing scripts.
  rc=0
  out="$(cd "$tmp/badtag/work" && printf '%s\n' "$pass" | env PATH="$r/scripts:$shim:$PATH" VAULT_FAKE_GH_DIR="$f" VAULT_FAKE_GH_LOG="$log" \
    "$BASH" sign-android-aab.sh "$tag" "$tmp/offline/upload.p12" 2>&1)" || rc=$?
  check "by bare name: refused" says "by its path"
  check "writes nothing" no_output badtag
}

published_release_ok() {
  local r f w
  # Published, signed (SHA256SUMS.sig) and with the signed APK: the AAB is signed all the
  # same, and the release is left as it is.
  r="$(repo published)"; f="$(fake published)"; w="$tmp/published/work"
  rm "$f/releases/$tag/.draft"
  echo "sig" > "$f/releases/$tag/SHA256SUMS.sig"
  echo "signed apk" > "$f/releases/$tag/vault-android-$version.apk"
  cp -R "$f" "$tmp/published/before"
  run published "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "exits 0" succeeded
  check "writes $play" test -s "$w/$play"
  check "signed with the pinned upload certificate" test "$(cert_of "$w/$play")" = "$pin"
  check "the release is unchanged" release_unchanged "$tmp/published/before" "$f"
  check "uploads nothing" no_upload
}

# The owner's JDK may speak German: keytool and jarsigner then translate the reports the
# script reads ("Signaturgeber #1:", "JAR-Datei verifiziert."). The fakes speak German
# unless called with -J-Duser.language=en; with the real JDK, JAVA_TOOL_OPTIONS and the
# locale make it German.
german_jdk() {
  local r f w
  r="$(repo german)"; f="$(fake german)"; w="$tmp/german/work"
  local opts="-Duser.language=de -Duser.country=DE -Duser.language.display=de"
  jdk_opts="$opts" run german "$r" "$f" "$tag" "$tmp/offline/upload.p12"
  check "German JDK: exits 0" succeeded
  check "German JDK: writes $play" test -s "$w/$play"
  check "German JDK: signed with the pinned upload certificate" test "$(cert_of "$w/$play")" = "$pin"
  if [ "$real" = 1 ]; then
    # The probe is keytool's report, as the script reads it (jarsigner's own messages are
    # not translated in every JDK build: 17 from Ubuntu prints "jar signed.").
    check "German JDK: keytool does answer in German there (Signaturgeber #1:)" bash -c \
      'JAVA_TOOL_OPTIONS="$1" "$2" -printcert -jarfile "$3" 2> /dev/null | grep -q "^Signaturgeber #1:"' \
      _ "$opts" "$keytool" "$w/$play"
  fi
}

all="happy_path keystore_ignores_cdpath works_through_symlinks placeholder_pin pin_equals_sideload_pin keystore_inside_repo output_dir_inside_repo
wrong_identity wrong_source_digest moved_remote_tag hash_mismatch wrong_package wrong_version_code
already_signed_input sig_entry_is_signed truststore_certificate_is_the_pin publish_never_clobbers invalid_tag published_release_ok german_jdk"
# shellcheck disable=SC2086 # word list
[ $# -gt 0 ] || set -- $all
for t in "$@"; do
  echo "$t"
  "$t"
done
if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
