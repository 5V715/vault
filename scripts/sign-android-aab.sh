#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Signs a release's unsigned Android App Bundle offline with the Play upload key, for a
# manual upload to the Google Play Console (owner only, on the offline signing machine).
#
#   scripts/sign-android-aab.sh [--bundle FILE [--trusted-root FILE]] <tag> <upload-keystore> [<key-alias>]
#
# The key alias defaults to vault-play-upload. Works on a draft or a published release and
# never changes it: nothing is uploaded anywhere.
# 1. Checks keys/play-upload-cert.sha256 holds the upload certificate's SHA-256 (not the
#    placeholder) and differs from keys/android-cert.sha256 (the upload key is not the
#    sideload key), that the keystore lives outside the repository, and that the current
#    directory (where the output goes) is outside it too and holds no output yet.
# 2. Downloads SHA256SUMS and vault-android-<version>-unsigned.aab and checks the AAB's
#    hash against its one SHA256SUMS line.
# 3. Checks where the AAB comes from, as scripts/sign-android-apk.sh does for the APK: the
#    commit is the one the owner's local tag <tag> names in this clone (a signed tag must
#    verify with git tag -v), the remote tag must name the same commit, and the AAB's GitHub
#    artifact attestation must have been made by exactly
#    https://github.com/5V715/vault/.github/workflows/release.yml@refs/tags/<tag> from that
#    commit on a GitHub-hosted runner (gh attestation verify --cert-identity
#    --source-digest --deny-self-hosted-runners; with --bundle, from a bundle downloaded
#    beforehand, and with --trusted-root also without fetching Sigstore's trust root).
#    And what it is: the pinned bundletool (android/ci/bundletool.sha256; its SHA-256 is
#    checked before it runs) dump manifest must say package dev.silas.vault, versionName
#    <version> and the versionCode scripts/lib/version.sh derives from it, and the bundle
#    must carry no signature yet (no META-INF/*.RSA, *.DSA, *.EC, *.SF or SIG-*).
# 4. Signs a copy in a private temporary directory: jarsigner -sigalg SHA256withRSA
#    -digestalg SHA-256 with the upload keystore. jarsigner asks for the keystore (and key)
#    password; it is never on a command line or in the environment.
# 5. Verifies it: exactly one signer with one certificate, whose SHA-256 equals
#    keys/play-upload-cert.sha256, and jarsigner -verify -strict with that certificate as
#    the only trust anchor (a throwaway truststore in the temporary directory). Its fixed
#    password (vault-public-truststore, in this script) protects nothing secret: the store
#    holds only the public upload certificate, which is re-hashed against the pin before it
#    is imported.
# 6. Only then writes vault-android-<version>-play.aab into the current directory, prints
#    its SHA-256 and the next step: upload it in the Play Console by hand.
# The keystore is only ever passed to jarsigner by path. Needs git, gh (logged in), unzip
# and a JDK (java, jarsigner, keytool; set JAVA, JARSIGNER, KEYTOOL if they are not on
# PATH). bundletool is downloaded from its GitHub release unless BUNDLETOOL_JAR=<path>
# names a JAR you already have; either way its SHA-256 must equal the pin. See
# docs/android.md ("Releases").
set -euo pipefail

REPO=5V715/vault
APP_ID=dev.silas.vault

die() {
  echo "sign-android-aab.sh: error: $*" >&2
  exit 1
}

usage() { sed -n '6p' "$0" | sed 's/^# *//' >&2; exit 2; }
bundle=""
trusted_root=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bundle) [ $# -ge 2 ] || usage; bundle="$2"; shift 2 ;;
    --trusted-root) [ $# -ge 2 ] || usage; trusted_root="$2"; shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ -z "$trusted_root" ] || [ -n "$bundle" ] || die "--trusted-root needs --bundle"
for f in "$bundle" "$trusted_root"; do
  [ -z "$f" ] || [ -f "$f" ] || die "no such file: $f"
done
[ $# = 2 ] || [ $# = 3 ] || usage
tag="$1"
ks="$2"
key_alias="${3:-vault-play-upload}"
[ -n "$key_alias" ] || usage
# The repository root, from this script's own path only: a bare name (bash found the script
# in PATH, $0 has no directory) would resolve in the current directory, so it is refused;
# CDPATH is ignored. scripts/lib/version.sh and the pins are taken from this root.
case "$0" in
  */*) ;;
  *) die "run this script by its path (e.g. scripts/sign-android-aab.sh), not by bare name" ;;
esac
# A symlink to the script (e.g. in ~/bin) is followed to the real file first, so the root is
# the clone the script lives in, not the directory of the link. Every directory on the way is
# resolved physically (cd -P): a ".." after a symlinked directory means the real parent, as
# the kernel resolves it, never the textual one. Plain readlink (no -f: macOS).
self="$0"
hops=0
while [ "$hops" -lt 40 ]; do
  self_dir="$(CDPATH='' cd -P -- "$(dirname -- "$self")" && pwd -P)" || die "cannot resolve the directory of $self"
  self="$self_dir/$(basename -- "$self")"
  [ -L "$self" ] || break
  hops=$((hops + 1))
  link="$(readlink -- "$self")" || die "cannot read the symlink $self"
  case "$link" in
    /*) self="$link" ;;
    *) self="$self_dir/$link" ;;
  esac
done
[ ! -L "$self" ] || die "too many levels of symbolic links: $0"
root="$(CDPATH='' cd -P -- "$(dirname -- "$self")/.." && pwd -P)" || die "cannot find the repository root"
# The version rule (scripts/lib/version.sh): vX.Y.Z or vX.Y.Z-rc.N, MINOR and PATCH 0-99, N 1-98.
if [[ "$tag" != v* ]] || ! "$root/scripts/lib/version.sh" valid "${tag#v}"; then
  die "invalid tag '$tag' (expected vX.Y.Z or vX.Y.Z-rc.N; MINOR, PATCH 0-99; N 1-98)"
fi
version="${tag#v}"
want_code="$("$root/scripts/lib/version.sh" code "$version")" || die "cannot derive the versionCode of $version"
unsigned="vault-android-$version-unsigned.aab"
out_name="vault-android-$version-play.aab"

# The pins: the upload certificate (not the placeholder), different from the sideload one.
pin_file="$root/keys/play-upload-cert.sha256"
[ -f "$pin_file" ] || die "keys/play-upload-cert.sha256 is missing"
pin="$(tr -d ' \r\n' < "$pin_file")"
[[ "$pin" =~ ^[0-9a-f]{64}$ ]] ||
  die "Play upload certificate not set up: keys/play-upload-cert.sha256 must hold the upload certificate's SHA-256 (64 lowercase hex digits; see docs/android.md)"
sideload_pin="$(tr -d ' \r\n' < "$root/keys/android-cert.sha256" 2> /dev/null || true)"
[ "$pin" != "$sideload_pin" ] ||
  die "keys/play-upload-cert.sha256 must differ from keys/android-cert.sha256: the Play upload key must not be the sideload signing key (see docs/android.md)"

# The keystore: a regular file (not a symlink) outside the repository.
[ -e "$ks" ] || die "no such keystore: $ks"
[ ! -L "$ks" ] || die "the keystore path must not be a symlink: $ks"
[ -f "$ks" ] || die "not a regular file: $ks"
ks_dir="$(CDPATH='' cd -P -- "$(dirname -- "$ks")" && pwd -P)"
ks="$ks_dir/$(basename -- "$ks")"
case "$ks_dir/" in
  "$root"/*) die "the keystore must not be inside the repository ($root); keep it offline" ;;
esac

# The output: in the current directory, which must be outside the repository (a signed
# bundle has no place in the clone), and not there yet.
cwd="$(pwd -P)"
case "$cwd/" in
  "$root"/*) die "the current directory must not be inside the repository ($root): run it from where the signed bundle should go" ;;
esac
dest="$cwd/$out_name"
[ ! -e "$dest" ] && [ ! -L "$dest" ] || die "$dest already exists; move it away first"

# The pinned bundletool: exactly one non-comment line, "<64 hex>  bundletool-all-<version>.jar".
bt_pin_file="$root/android/ci/bundletool.sha256"
[ -f "$bt_pin_file" ] || die "android/ci/bundletool.sha256 is missing"
bt_pins="$(grep -Ev '^[[:space:]]*(#|$)' "$bt_pin_file" || true)"
[ "$(printf '%s\n' "$bt_pins" | grep -c .)" = 1 ] || die "android/ci/bundletool.sha256 must hold exactly one pin line"
[[ "$bt_pins" =~ ^([0-9a-f]{64})\ \ (bundletool-all-([0-9]+\.[0-9]+\.[0-9]+)\.jar)$ ]] ||
  die "malformed pin line in android/ci/bundletool.sha256"
bt_hash="${BASH_REMATCH[1]}"
bt_name="${BASH_REMATCH[2]}"
bt_version="${BASH_REMATCH[3]}"

java="${JAVA:-java}"
jarsigner="${JARSIGNER:-jarsigner}"
keytool="${KEYTOOL:-keytool}"
for tool in git gh unzip "$java" "$jarsigner" "$keytool"; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not installed (java, jarsigner, keytool: a JDK; or set JAVA, JARSIGNER, KEYTOOL)"
done
[ -n "${BUNDLETOOL_JAR:-}" ] || command -v curl > /dev/null 2>&1 ||
  die "curl is required to download bundletool (or set BUNDLETOOL_JAR to a copy of $bt_name)"
gh auth status > /dev/null 2>&1 || die "gh is not logged in to GitHub; run: gh auth login"

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# The commit to sign for: the one the owner's own tag names in this clone, not whatever
# the remote tag points to now.
commit="$(git -C "$root" rev-parse --verify --quiet "refs/tags/$tag^{commit}")" ||
  die "no local tag $tag in $root: fetch or create it (git fetch origin tag $tag), check it is the commit you reviewed, then run this again"
if [ "$(git -C "$root" cat-file -t "refs/tags/$tag")" = tag ] &&
  git -C "$root" cat-file -p "refs/tags/$tag" | grep -q -- '-----BEGIN '; then
  tag_log="$(git -C "$root" tag -v "$tag" 2>&1)" || {
    printf '%s\n' "$tag_log" >&2
    die "tag $tag is signed but its signature does not verify (git tag -v; configure the key, e.g. gpg.ssh.allowedSignersFile); nothing was signed"
  }
  echo "tag signature: verified (git tag -v $tag); commit $commit"
else
  echo "note: tag $tag is not signed: only this clone's tag vouches for commit $commit; check it is the commit you reviewed (git log -1 $commit)"
fi
remote="$(gh api "repos/$REPO/git/ref/tags/$tag" --jq '.object.type + " " + .object.sha')" ||
  die "could not read the remote tag $tag"
for _ in 1 2 3; do
  case "$remote" in
    "tag "*) remote="$(gh api "repos/$REPO/git/tags/${remote#tag }" --jq '.object.type + " " + .object.sha')" ||
      die "could not read the remote tag object of $tag" ;;
    *) break ;;
  esac
done
[ "$remote" = "commit $commit" ] ||
  die "the remote tag $tag names '${remote#commit }', but your local tag names $commit (moved?); nothing was signed"

# Everything from here on happens in a private temporary directory, removed on exit.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-aab.XXXXXX")"
part=""
made="" # the output, while this run has created it but not finished it
cleanup() {
  rm -rf "$tmp"
  if [ -n "$part" ]; then rm -f "$part"; fi
  if [ -n "$made" ] && [ -f "$made" ] && [ ! -L "$made" ]; then rm -f "$made"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$tmp/dl" "$tmp/out"
gh release download "$tag" --repo "$REPO" -p SHA256SUMS -p "$unsigned" -D "$tmp/dl" > /dev/null ||
  die "could not download SHA256SUMS and $unsigned of $tag"
sums="$tmp/dl/SHA256SUMS"
[ -f "$sums" ] || die "release $tag has no SHA256SUMS"
[ -f "$tmp/dl/$unsigned" ] || die "release $tag has no $unsigned"
grep -Eqv '^[0-9a-f]{64}  [^ ]+$' "$sums" && die "SHA256SUMS of $tag has a malformed line; refusing"
[ "$(awk -v f="$unsigned" '$2 == f' "$sums" | wc -l | tr -d ' ')" = 1 ] ||
  die "SHA256SUMS of $tag does not list $unsigned exactly once; refusing"
want="$(awk -v f="$unsigned" '$2 == f {print $1}' "$sums")"
got="$(sha256_file "$tmp/dl/$unsigned")"
[ "$got" = "$want" ] || die "$unsigned does not match SHA256SUMS (got $got, listed $want); refusing"
echo "$unsigned matches SHA256SUMS ($got)"

# Provenance, independent of the release (whose assets anyone with write access could
# replace): the attestation release.yml made for this file. --cert-identity is exact (gh's
# --signer-workflow matches a prefix: release.yml.yml would pass); --source-digest binds it
# to the commit checked above.
att=(gh attestation verify "$tmp/dl/$unsigned" --repo "$REPO"
  --cert-identity "https://github.com/$REPO/.github/workflows/release.yml@refs/tags/$tag"
  --source-ref "refs/tags/$tag" --source-digest "$commit" --deny-self-hosted-runners)
if [ -n "$bundle" ]; then att+=(--bundle "$bundle"); fi
if [ -n "$trusted_root" ]; then att+=(--custom-trusted-root "$trusted_root"); fi
if ! "${att[@]}" > "$tmp/attestation.log" 2>&1; then
  cat "$tmp/attestation.log" >&2
  die "$unsigned has no valid attestation from release.yml at refs/tags/$tag, commit $commit (replaced on the release?); nothing was signed"
fi
echo "attestation: built by release.yml from refs/tags/$tag at commit $commit"

# What it is, read by the pinned bundletool (never run unless its hash matches).
jar="${BUNDLETOOL_JAR:-}"
if [ -z "$jar" ]; then
  jar="$tmp/$bt_name"
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 \
    --output "$jar" "https://github.com/google/bundletool/releases/download/$bt_version/$bt_name" ||
    die "could not download $bt_name (or set BUNDLETOOL_JAR)"
fi
[ -f "$jar" ] || die "no bundletool JAR at $jar"
jar_hash="$(sha256_file "$jar")"
[ "$jar_hash" = "$bt_hash" ] ||
  die "bundletool JAR SHA-256 is $jar_hash, not the pinned $bt_hash (android/ci/bundletool.sha256); refusing to run it"
manifest="$("$java" -jar "$jar" dump manifest --bundle="$tmp/dl/$unsigned" 2> "$tmp/bundletool.log")" || {
  cat "$tmp/bundletool.log" >&2
  die "bundletool could not dump the manifest of $unsigned; nothing was signed"
}
# The <manifest ...> start tag, attributes on one line. Only this element has package,
# versionName and versionCode.
mtag="$(printf '%s' "$manifest" | tr '\n\t' '  ' | sed -nE 's/.*(<manifest[^>]*>).*/\1/p')"
[ -n "$mtag" ] || die "no <manifest> element in the manifest of $unsigned; nothing was signed"
attr() { sed -nE "s/.*[ ]$1=\"([^\"]*)\".*/\\1/p" <<< "$mtag"; }
aab_id="$(attr package)"
aab_name="$(attr android:versionName)"
aab_code="$(attr android:versionCode)"
[ "$aab_id" = "$APP_ID" ] || die "$unsigned is package '${aab_id:-?}', not $APP_ID; nothing was signed"
[ "$aab_name" = "$version" ] || die "$unsigned has versionName '${aab_name:-?}', not $version; nothing was signed"
[ "$aab_code" = "$want_code" ] ||
  die "$unsigned has versionCode ${aab_code:-?}, not $want_code (scripts/lib/version.sh code $version); nothing was signed"
entries="$(unzip -Z1 "$tmp/dl/$unsigned")" || die "cannot list the entries of $unsigned; nothing was signed"
sigs="$(printf '%s\n' "$entries" | grep -Ei '^META-INF/([^/]+\.(RSA|DSA|EC|SF)|SIG-[^/]*)$' || true)"
[ -z "$sigs" ] ||
  die "$unsigned is already signed ($(printf '%s' "$sigs" | tr '\n' ' ')); the release ships it unsigned. Nothing was signed"
echo "identity: $APP_ID versionName $aab_name versionCode $aab_code, unsigned"

# Sign a copy. jarsigner's prompt goes to the terminal; its output is not captured.
signed="$tmp/out/$out_name"
cp "$tmp/dl/$unsigned" "$signed"
echo "signing with $ks, alias $key_alias (jarsigner asks for the keystore password)"
"$jarsigner" -keystore "$ks" -sigalg SHA256withRSA -digestalg SHA-256 "$signed" "$key_alias" ||
  die "jarsigner failed; nothing was written"

# Verify: one signer, one certificate, the pinned one; then -strict with it as the only
# trust anchor (a self-signed upload certificate fails -strict without one).
# keytool and jarsigner translate their reports ("Signaturgeber #1:" in German): every call
# whose output is read runs with an English locale. A -J option comes after
# JAVA_TOOL_OPTIONS and the environment's locale, so it wins over both.
en=(-J-Duser.language=en -J-Duser.country=US)
"$keytool" "${en[@]}" -printcert -jarfile "$signed" > "$tmp/printcert.txt" 2>&1 || {
  cat "$tmp/printcert.txt" >&2
  die "keytool could not read the signed bundle's certificate; nothing was written"
}
[ "$(grep -cE '^Signer #[0-9]+:' "$tmp/printcert.txt")" = 1 ] ||
  { cat "$tmp/printcert.txt" >&2; die "expected exactly one signer; nothing was written"; }
fps="$(sed -nE 's/^[[:space:]]*SHA256: ([0-9A-Fa-f:]+)[[:space:]]*$/\1/p' "$tmp/printcert.txt")"
[ "$(printf '%s\n' "$fps" | grep -c .)" = 1 ] ||
  { cat "$tmp/printcert.txt" >&2; die "expected exactly one certificate; nothing was written"; }
cert="$(printf '%s' "$fps" | tr -d ':' | tr 'A-F' 'a-f')"
[ "$cert" = "$pin" ] ||
  die "the bundle's signing certificate SHA-256 is '${cert:-none}', but keys/play-upload-cert.sha256 holds $pin (wrong keystore or alias?); nothing was written"
# JDK 25's keytool ends the PEM lines with CR LF (17 and 21: LF); the CRs are dropped.
"$keytool" "${en[@]}" -printcert -rfc -jarfile "$signed" > "$tmp/printcert-rfc.txt" 2>&1 || {
  cat "$tmp/printcert-rfc.txt" >&2
  die "keytool could not print the signing certificate; nothing was written"
}
tr -d '\r' < "$tmp/printcert-rfc.txt" |
  sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p' > "$tmp/upload-cert.pem"
[ "$(grep -c '^-----BEGIN CERTIFICATE-----$' "$tmp/upload-cert.pem")" = 1 ] || {
  cat "$tmp/printcert-rfc.txt" >&2
  die "could not extract the signing certificate; nothing was written"
}
# The certificate that goes into the truststore is the one that was checked: its own
# fingerprint (keytool reads the PEM just extracted) must equal the pin, or the truststore
# could trust something else than the pinned upload certificate.
"$keytool" "${en[@]}" -printcert -file "$tmp/upload-cert.pem" > "$tmp/pem-print.txt" 2>&1 || {
  cat "$tmp/pem-print.txt" >&2
  die "keytool could not read the extracted signing certificate; nothing was written"
}
pem_fps="$(sed -nE 's/^[[:space:]]*SHA256: ([0-9A-Fa-f:]+)[[:space:]]*$/\1/p' "$tmp/pem-print.txt")"
[ "$(printf '%s\n' "$pem_fps" | grep -c .)" = 1 ] ||
  { cat "$tmp/pem-print.txt" >&2; die "expected exactly one fingerprint for the extracted certificate; nothing was written"; }
pem_cert="$(printf '%s' "$pem_fps" | tr -d ':' | tr 'A-F' 'a-f')"
[ "$pem_cert" = "$pin" ] ||
  die "the certificate extracted for the truststore has SHA-256 '${pem_cert:-none}', not the pinned $pin; nothing was written"
trust_pass=vault-public-truststore # protects only a public certificate (see the header)
"$keytool" "${en[@]}" -importcert -noprompt -keystore "$tmp/trust.p12" -storetype PKCS12 -storepass "$trust_pass" \
  -alias upload -file "$tmp/upload-cert.pem" > "$tmp/import.log" 2>&1 || {
  cat "$tmp/import.log" >&2
  die "could not build the truststore for jarsigner -verify; nothing was written"
}
verify_log="$("$jarsigner" "${en[@]}" -verify -strict -keystore "$tmp/trust.p12" -storepass "$trust_pass" "$signed" 2>&1)" || {
  printf '%s\n' "$verify_log" >&2
  die "jarsigner -verify -strict failed; nothing was written"
}
grep -qx 'jar verified.' <<< "$verify_log" ||
  { printf '%s\n' "$verify_log" >&2; die "jarsigner -verify -strict did not report 'jar verified.'; nothing was written"; }
echo "signed: one signer, certificate SHA-256 $cert (= keys/play-upload-cert.sha256), jarsigner -verify -strict passed"

# Write the output. A complete file is made next to it first; the final name is then
# created with noclobber (set -C: open with O_EXCL), which refuses an existing file, a
# dangling symlink (never followed) and a directory, atomically and on every file system
# (hard links, as `ln` needs them, do not exist on FAT32/exFAT USB media). The partial file
# is copied into that descriptor, and what was written is compared by hash. If anything
# fails, only a $dest this run created is removed.
part="$(mktemp "$cwd/.$out_name.XXXXXX")" || die "cannot write in $cwd; the signed bundle was not written"
cp "$signed" "$part"
set -C
if ! { exec 9> "$dest"; } 2>| "$tmp/open.log"; then
  set +C
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    die "$dest appeared meanwhile; it was left as it is and nothing was written"
  fi
  cat "$tmp/open.log" >&2
  die "could not create $dest; nothing was written"
fi
set +C
# Opened. It must be the plain file this open created (noclobber also opens a symlink to a
# device such as /dev/null): otherwise it is not ours and is left alone.
if [ ! -f "$dest" ] || [ -L "$dest" ]; then
  exec 9>&-
  die "$dest is not a plain file after creating it (appeared meanwhile?); it was left as it is and nothing was written"
fi
made="$dest"
cat "$part" >&9 || die "could not write $dest; nothing was written"
exec 9>&-
[ "$(sha256_file "$dest")" = "$(sha256_file "$signed")" ] ||
  die "$dest is not the bundle just verified (written incompletely?); nothing was written"
rm -f "$part"
part=""
made=""
echo
echo "wrote $dest"
echo "SHA-256 $(sha256_file "$dest")"
echo
echo "next (by hand): upload $out_name in the Google Play Console (Test and release: a"
echo "testing track for an rc tag, production for a final release). Nothing was uploaded."
