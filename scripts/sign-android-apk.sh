#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Signs the draft release's Android APK offline and adds it to SHA256SUMS (owner only,
# on the offline signing machine, BEFORE scripts/sign-release.sh).
#
#   scripts/sign-android-apk.sh [--bundle FILE [--trusted-root FILE]] <tag> <keystore-path> [<key-alias>]
#
# 1. Checks keys/android-cert.sha256 holds the signing certificate's SHA-256 (not the
#    placeholder), the release <tag> is a draft, not yet signed (no SHA256SUMS.sig) and
#    has no signed APK yet, and the keystore lives outside the repository.
# 2. Downloads SHA256SUMS and vault-android-<version>-unsigned.apk and checks the APK's
#    hash against its one SHA256SUMS line (as CI wrote it). The draft must also hold the
#    unsigned AAB vault-android-<version>-unsigned.aab (Google Play; signed by a later
#    step) with exactly one SHA256SUMS line, or nothing is signed: sign-release.sh
#    would refuse the release anyway.
# 3. Checks where the APK comes from, independently of the draft (whose assets anyone with
#    write access to the repository could replace) and of the remote tag (which they could
#    move): the commit is the one the owner's local tag <tag> names in this clone (a signed
#    tag must verify with git tag -v), the remote tag must name the same commit, and the
#    APK's GitHub artifact attestation must have been made by exactly
#    https://github.com/5V715/vault/.github/workflows/release.yml@refs/tags/<tag> from that
#    commit (gh attestation verify --cert-identity --source-digest; with --bundle, from a
#    bundle downloaded beforehand, and with --trusted-root also without fetching Sigstore's
#    trust root). And what it is: aapt2 dump badging must say package dev.silas.vault,
#    versionName <version> and the versionCode scripts/lib/version.sh derives from it.
# 4. Signs it: apksigner sign --ks <keystore> with v2 and v3 enabled, v1 and v4 off
#    (minSdk 30 needs no v1; no v4 file). apksigner asks for the keystore password. For a
#    minSdk of 28 or more apksigner writes only the v3 signature: every device that can
#    install the app verifies v3, so v2 would be dead weight.
# 5. Verifies it: apksigner verify --print-certs must report v3, one signer, and that
#    signer's certificate SHA-256 must equal keys/android-cert.sha256; zipalign -c -P 16
#    must accept its alignment (16 KB pages for the native libraries).
# 6. Uploads vault-android-<version>.apk, then SHA256SUMS with its line added, and checks
#    the draft now serves exactly that SHA256SUMS. sign-release.sh signs it next. Both
#    SHA256SUMS files are kept in a directory it names until it succeeds, so a failed
#    upload can be undone.
# The keystore is only ever passed to apksigner by path. apksigner, aapt2 and zipalign
# come from the SDK build tools (35 or later, for zipalign -P); set APKSIGNER, AAPT2 and
# ZIPALIGN if they are not on PATH. See docs/android.md ("Releases").
set -euo pipefail

REPO=5V715/vault

die() {
  echo "sign-android-apk.sh: error: $*" >&2
  exit 1
}

APP_ID=dev.silas.vault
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
alias_args=() # empty-safe expansion below: macOS bash 3.2 treats an empty array as unset
if [ $# = 3 ]; then alias_args=(--ks-key-alias "$3"); fi
# The repository root, from this script's own path only: a bare name (bash found the script
# in PATH, $0 has no directory) would resolve in the current directory, so it is refused;
# CDPATH is ignored. scripts/lib/version.sh and check-key.sh are taken from this root.
case "$0" in
  */*) ;;
  *) die "run this script by its path (e.g. scripts/sign-android-apk.sh), not by bare name" ;;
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
unsigned="vault-android-$version-unsigned.apk"
signed="vault-android-$version.apk"
unsigned_aab="vault-android-$version-unsigned.aab"

pin_file="$root/keys/android-cert.sha256"
[ -f "$pin_file" ] || die "keys/android-cert.sha256 is missing"
pin="$(tr -d ' \r\n' < "$pin_file")"
[[ "$pin" =~ ^[0-9a-f]{64}$ ]] ||
  die "Android signing certificate not set up: keys/android-cert.sha256 must hold the certificate's SHA-256 (64 lowercase hex digits; see docs/android.md)"

# The keystore: a regular file (not a symlink) outside the repository.
[ -e "$ks" ] || die "no such keystore: $ks"
[ ! -L "$ks" ] || die "the keystore path must not be a symlink: $ks"
[ -f "$ks" ] || die "not a regular file: $ks"
ks_dir="$(CDPATH='' cd -P -- "$(dirname -- "$ks")" && pwd -P)"
ks="$ks_dir/$(basename -- "$ks")"
case "$ks_dir/" in
  "$root"/*) die "the keystore must not be inside the repository ($root); keep it offline" ;;
esac

apksigner="${APKSIGNER:-apksigner}"
aapt2="${AAPT2:-aapt2}"
zipalign="${ZIPALIGN:-zipalign}"
for tool in git gh "$apksigner" "$aapt2" "$zipalign"; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not installed (apksigner, aapt2, zipalign: Android SDK build-tools; or set APKSIGNER, AAPT2, ZIPALIGN)"
done
gh auth status > /dev/null 2>&1 || die "gh is not logged in to GitHub; run: gh auth login"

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

is_draft="$(gh release view "$tag" --repo "$REPO" --json isDraft --jq .isDraft)" ||
  die "release $tag not found"
[ "$is_draft" = true ] || die "release $tag is not a draft (already published?); refusing"
assets="$(gh release view "$tag" --repo "$REPO" --json assets --jq '.assets[].name')" ||
  die "could not list the assets of $tag"
has() { printf '%s\n' "$assets" | grep -qxF "$1"; }
has SHA256SUMS.sig && die "release $tag is already signed (SHA256SUMS.sig exists); refusing"
has "$signed" && die "release $tag already has $signed; to redo it, delete that asset first (gh release delete-asset $tag $signed --repo $REPO) and check SHA256SUMS"
has "$unsigned" || die "release $tag has no $unsigned"
has "$unsigned_aab" || die "release $tag has no $unsigned_aab (the release workflow builds it); refusing"

sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-apk.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$tmp/dl" "$tmp/out" "$tmp/check"
gh release download "$tag" --repo "$REPO" -p SHA256SUMS -p "$unsigned" -D "$tmp/dl" > /dev/null ||
  die "could not download SHA256SUMS and $unsigned of $tag"
sums="$tmp/dl/SHA256SUMS"
[ -f "$sums" ] || die "release $tag has no SHA256SUMS"
grep -Eqv '^[0-9a-f]{64}  [^ ]+$' "$sums" && die "SHA256SUMS of $tag has a malformed line; refusing"
awk '{print $2}' "$sums" | grep -qxF "$signed" && die "SHA256SUMS of $tag already lists $signed; refusing"
[ "$(awk -v f="$unsigned" '$2 == f' "$sums" | wc -l | tr -d ' ')" = 1 ] ||
  die "SHA256SUMS of $tag does not list $unsigned exactly once; refusing"
[ "$(awk -v f="$unsigned_aab" '$2 == f' "$sums" | wc -l | tr -d ' ')" = 1 ] ||
  die "SHA256SUMS of $tag does not list $unsigned_aab exactly once; refusing"
want="$(awk -v f="$unsigned" '$2 == f {print $1}' "$sums")"
got="$(sha256_file "$tmp/dl/$unsigned")"
[ "$got" = "$want" ] || die "$unsigned does not match SHA256SUMS (got $got, listed $want); refusing"
echo "$unsigned matches SHA256SUMS ($got)"

# Provenance, independent of the draft: the attestation release.yml made for this file.
# --cert-identity is exact (gh's --signer-workflow matches a prefix: release.yml.yml
# would pass); --source-digest binds it to the commit checked above.
att=(gh attestation verify "$tmp/dl/$unsigned" --repo "$REPO"
  --cert-identity "https://github.com/$REPO/.github/workflows/release.yml@refs/tags/$tag"
  --source-ref "refs/tags/$tag" --source-digest "$commit" --deny-self-hosted-runners)
if [ -n "$bundle" ]; then att+=(--bundle "$bundle"); fi
if [ -n "$trusted_root" ]; then att+=(--custom-trusted-root "$trusted_root"); fi
if ! "${att[@]}" > "$tmp/attestation.log" 2>&1; then
  cat "$tmp/attestation.log" >&2
  die "$unsigned has no valid attestation from release.yml at refs/tags/$tag, commit $commit (replaced on the draft?); nothing was signed"
fi
echo "attestation: built by release.yml from refs/tags/$tag at commit $commit"

# Identity: the permanent application id and this release's version.
badging="$("$aapt2" dump badging "$tmp/dl/$unsigned" 2> /dev/null | sed -n 1p)" ||
  die "aapt2 could not read $unsigned; nothing was signed"
apk_id="$(sed -nE "s/^package: name='([^']*)'.*/\1/p" <<< "$badging")"
apk_version="$(sed -nE "s/^package: .* versionName='([^']*)'.*/\1/p" <<< "$badging")"
[ "$apk_id" = "$APP_ID" ] || die "$unsigned is package '${apk_id:-?}', not $APP_ID; nothing was signed"
[ "$apk_version" = "$version" ] || die "$unsigned has versionName '${apk_version:-?}', not $version; nothing was signed"
# The versionCode rule (scripts/lib/version.sh code), as CI and sign-android-aab.sh check it.
apk_code="$(sed -nE "s/^package: .* versionCode='([^']*)'.*/\1/p" <<< "$badging")"
want_code="$("$root/scripts/lib/version.sh" code "$version")" || die "cannot derive the versionCode of $version"
[ "$apk_code" = "$want_code" ] ||
  die "$unsigned has versionCode ${apk_code:-?}, not $want_code (scripts/lib/version.sh code $version); nothing was signed"
echo "identity: $APP_ID $apk_version (versionCode $apk_code)"

echo "signing with $ks (apksigner asks for the keystore password)"
"$apksigner" sign --ks "$ks" ${alias_args[@]+"${alias_args[@]}"} \
  --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
  --out "$tmp/out/$signed" "$tmp/dl/$unsigned" || die "apksigner sign failed; nothing was uploaded"
[ -s "$tmp/out/$signed" ] || die "apksigner wrote no APK; nothing was uploaded"

"$apksigner" verify --verbose --print-certs "$tmp/out/$signed" > "$tmp/verify.txt" 2>&1 || {
  cat "$tmp/verify.txt" >&2
  die "apksigner verify failed; nothing was uploaded"
}
grep -qx 'Verified using v3 scheme (APK Signature Scheme v3): true' "$tmp/verify.txt" ||
  { cat "$tmp/verify.txt" >&2; die "not signed with the v3 scheme; nothing was uploaded"; }
grep -qx 'Number of signers: 1' "$tmp/verify.txt" ||
  { cat "$tmp/verify.txt" >&2; die "expected exactly one signer; nothing was uploaded"; }
cert="$(sed -nE 's/^Signer #1 certificate SHA-256 digest: ([0-9a-f]{64})$/\1/p' "$tmp/verify.txt")"
[ "$cert" = "$pin" ] ||
  die "the APK's signing certificate SHA-256 is '${cert:-none}', but keys/android-cert.sha256 holds $pin (wrong keystore or alias?); nothing was uploaded"
zipalign_log="$("$zipalign" -c -P 16 4 "$tmp/out/$signed" 2>&1)" || {
  printf '%s\n' "$zipalign_log" >&2
  die "the signed APK is not aligned (zipalign -c -P 16 4); nothing was uploaded"
}
echo "signed: v3, certificate SHA-256 $cert (= keys/android-cert.sha256), aligned"

# SHA256SUMS with the signed APK's line, sorted by file name like the workflow's. Both
# files are kept outside $tmp until the end: `gh release upload --clobber` deletes the old
# asset first, so a failed upload can leave the draft without SHA256SUMS.
keep="$(mktemp -d "${TMPDIR:-/tmp}/vault-apk-$tag.XXXXXX")"
mkdir "$keep/original" "$keep/new"
cp "$sums" "$keep/original/SHA256SUMS"
printf '%s  %s\n' "$(sha256_file "$tmp/out/$signed")" "$signed" >> "$sums"
LC_ALL=C sort -k2,2 "$sums" > "$keep/new/SHA256SUMS"
undo="to undo: gh release upload $tag '$keep/original/SHA256SUMS' --clobber --repo $REPO; gh release delete-asset $tag $signed --yes --repo $REPO; then run this again"

gh release upload "$tag" --repo "$REPO" "$tmp/out/$signed" > /dev/null || {
  rm -rf "${keep:?}"
  die "upload of $signed failed; SHA256SUMS is unchanged"
}
gh release upload "$tag" --repo "$REPO" --clobber "$keep/new/SHA256SUMS" > /dev/null ||
  die "upload of the new SHA256SUMS failed; the draft may have no SHA256SUMS now. The original and the new one are kept in $keep; $undo"
gh release download "$tag" --repo "$REPO" -p SHA256SUMS -D "$tmp/check" > /dev/null ||
  die "could not re-check SHA256SUMS of $tag (kept in $keep; $undo)"
cmp -s "$keep/new/SHA256SUMS" "$tmp/check/SHA256SUMS" ||
  die "the draft's SHA256SUMS is not the one just uploaded; investigate before signing (kept in $keep; $undo)"
cp "$keep/new/SHA256SUMS" "$tmp/out/SHA256SUMS"
rm -rf "${keep:?}"
echo "uploaded $signed; SHA256SUMS of $tag now:"
echo
cat "$tmp/out/SHA256SUMS"
echo
echo "next: scripts/sign-release.sh $tag <release-key>"
