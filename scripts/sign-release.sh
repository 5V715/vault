#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Signs and publishes a draft release (owner only, on the offline signing machine).
#
#   scripts/sign-release.sh <tag> <private-key-path>
#
# 1. Checks the trust root (keys/release.pub, keys/allowed_signers) is a real key, the
#    release <tag> is a draft and not yet signed, and the key lives outside the repository.
# 2. Downloads SHA256SUMS from the draft, checks it lists exactly the five archives of
#    <tag>, the unsigned and signed Android APKs (run scripts/sign-android-apk.sh first)
#    and the unsigned Android App Bundle (vault-android-<version>-unsigned.aab, for Google
#    Play), and that the draft holds no other asset. Checks the signed APK on the draft:
#    it matches its line, and apksigner verify --print-certs reports v3, one signer, and
#    the certificate keys/android-cert.sha256 pins, and aapt2 dump badging reports package
#    dev.silas.vault and versionName <version> (someone with write access could have
#    swapped the APK and its line since sign-android-apk.sh, even for another APK the
#    owner signed). Prints SHA256SUMS and asks for confirmation.
# 3. Signs it: ssh-keygen -Y sign -n vault-release (asks for the key's passphrase).
# 4. Verifies the signature against keys/allowed_signers, as the install scripts will.
# 5. Uploads SHA256SUMS.sig and publishes the release (gh release edit --draft=false).
# The private key is only ever passed to ssh-keygen by path: never printed, never copied.
# Needs gh, ssh-keygen, apksigner and aapt2 (SDK build tools; or set APKSIGNER, AAPT2). See
# docs/install.md and docs/android.md ("Releases").
set -euo pipefail

REPO=5V715/vault
TARGETS="aarch64-apple-darwin aarch64-unknown-linux-musl x86_64-apple-darwin x86_64-pc-windows-msvc x86_64-unknown-linux-musl"

die() {
  echo "sign-release.sh: error: $*" >&2
  exit 1
}

[ $# = 2 ] || { sed -n '5p' "$0" | sed 's/^# *//' >&2; exit 2; }
tag="$1"
key="$2"
# The repository root, from this script's own path only: a bare name (bash found the script
# in PATH, $0 has no directory) would resolve in the current directory, so it is refused;
# CDPATH is ignored. scripts/lib/version.sh and check-key.sh are taken from this root.
case "$0" in
  */*) ;;
  *) die "run this script by its path (e.g. scripts/sign-release.sh), not by bare name" ;;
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

"$root/scripts/check-key.sh" "$root" > /dev/null || exit 1

# The key: a regular file (not a symlink) outside the repository.
[ -e "$key" ] || die "no such key file: $key"
[ ! -L "$key" ] || die "the key path must not be a symlink: $key"
[ -f "$key" ] || die "not a regular file: $key"
key_dir="$(CDPATH='' cd -P -- "$(dirname -- "$key")" && pwd -P)"
key="$key_dir/$(basename -- "$key")"
case "$key_dir/" in
  "$root"/*) die "the private key must not be inside the repository ($root); keep it offline" ;;
esac

pin="$(tr -d ' \r\n' < "$root/keys/android-cert.sha256" 2> /dev/null || true)"
[[ "$pin" =~ ^[0-9a-f]{64}$ ]] ||
  die "Android signing certificate not set up: keys/android-cert.sha256 must hold the certificate's SHA-256 (see docs/android.md)"

apksigner="${APKSIGNER:-apksigner}"
aapt2="${AAPT2:-aapt2}"
for tool in gh ssh-keygen "$apksigner" "$aapt2"; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is required but not installed (apksigner, aapt2: Android SDK build-tools; or set APKSIGNER, AAPT2)"
done
gh auth status > /dev/null 2>&1 || die "gh is not logged in to GitHub; run: gh auth login"

is_draft="$(gh release view "$tag" --repo "$REPO" --json isDraft --jq .isDraft)" ||
  die "release $tag not found"
[ "$is_draft" = true ] || die "release $tag is not a draft (already published?); refusing"
assets="$(gh release view "$tag" --repo "$REPO" --json assets --jq '.assets[].name')" ||
  die "could not list the assets of $tag"
if printf '%s\n' "$assets" | grep -qx 'SHA256SUMS.sig'; then
  die "release $tag is already signed (SHA256SUMS.sig exists); refusing"
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/vault-sign.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$tmp/dl" "$tmp/check" "$tmp/apk"
gh release download "$tag" --repo "$REPO" -p SHA256SUMS -D "$tmp/dl" > /dev/null ||
  die "could not download SHA256SUMS of $tag"
sums="$tmp/dl/SHA256SUMS"
[ -f "$sums" ] || die "release $tag has no SHA256SUMS"

# Exactly the five archives, the two APKs and the unsigned AAB of this version, each once,
# each an asset of the release.
apk="vault-android-$version.apk"
aab="vault-android-$version-unsigned.aab"
listed="$(awk '{print $2}' "$sums" | LC_ALL=C sort)"
expected="vault-android-$version-unsigned.apk
$apk
$aab"
for t in $TARGETS; do
  ext=tar.gz
  case "$t" in *windows*) ext=zip ;; esac
  expected="$expected
vault-$version-$t.$ext"
done
expected="$(printf '%s\n' "$expected" | sed '/^$/d' | LC_ALL=C sort)"
if ! printf '%s\n' "$listed" | grep -qxF "$apk" && printf '%s\n' "$assets" | grep -qxF "vault-android-$version-unsigned.apk"; then
  die "SHA256SUMS of $tag does not list the signed APK $apk: sign it first (scripts/sign-android-apk.sh $tag <keystore>); refusing"
fi
if ! printf '%s\n' "$listed" | grep -qxF "$aab"; then
  die "SHA256SUMS of $tag does not list the unsigned AAB $aab (the release workflow adds it); refusing"
fi
if grep -Eqv '^[0-9a-f]{64}  [^ ]+$' "$sums" || [ "$listed" != "$expected" ]; then
  cat "$sums" >&2
  die "SHA256SUMS of $tag does not list exactly the five archives, the two APKs and the unsigned AAB of $version; refusing"
fi
for a in $listed; do
  printf '%s\n' "$assets" | grep -qxF "$a" || die "SHA256SUMS lists $a, which is not an asset of $tag"
done
# Nothing else would be published unsigned next to them.
extra="$(printf '%s\n' "$assets" | grep -vxF SHA256SUMS | grep -vxF -f <(printf '%s\n' "$listed") || true)"
[ -z "$extra" ] || die "release $tag has assets SHA256SUMS does not list: $(printf '%s' "$extra" | tr '\n' ' '); remove them first; refusing"

# The signed APK is the one asset uploaded by hand: it must be the file SHA256SUMS lists.
sha256_file() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
gh release download "$tag" --repo "$REPO" -p "$apk" -D "$tmp/apk" > /dev/null ||
  die "could not download $apk of $tag"
want="$(awk -v f="$apk" '$2 == f {print $1}' "$sums")"
got="$(sha256_file "$tmp/apk/$apk")"
[ "$got" = "$want" ] || die "$apk on the draft does not match SHA256SUMS (got $got, listed $want); refusing"
# And it is signed with the app's certificate (a matching line proves nothing on its own).
"$apksigner" verify --verbose --print-certs "$tmp/apk/$apk" > "$tmp/apk-verify.txt" 2>&1 || {
  cat "$tmp/apk-verify.txt" >&2
  die "$apk does not verify (apksigner); refusing"
}
grep -qx 'Verified using v3 scheme (APK Signature Scheme v3): true' "$tmp/apk-verify.txt" ||
  die "$apk is not signed with the v3 scheme; refusing"
grep -qx 'Number of signers: 1' "$tmp/apk-verify.txt" || die "$apk does not have exactly one signer; refusing"
cert="$(sed -nE 's/^Signer #1 certificate SHA-256 digest: ([0-9a-f]{64})$/\1/p' "$tmp/apk-verify.txt")"
[ "$cert" = "$pin" ] ||
  die "$apk is signed by certificate '${cert:-none}', not keys/android-cert.sha256 ($pin); refusing"
# And it is this release of this app (the owner's key also signed older releases).
badging="$("$aapt2" dump badging "$tmp/apk/$apk" 2> /dev/null | sed -n 1p)" || die "aapt2 could not read $apk; refusing"
apk_id="$(sed -nE "s/^package: name='([^']*)'.*/\\1/p" <<< "$badging")"
apk_version="$(sed -nE "s/^package: .* versionName='([^']*)'.*/\\1/p" <<< "$badging")"
[ "$apk_id" = dev.silas.vault ] || die "$apk is package '${apk_id:-?}', not dev.silas.vault; refusing"
[ "$apk_version" = "$version" ] || die "$apk has versionName '${apk_version:-?}', not $version; refusing"
echo "$apk: v3, signed by the pinned certificate $cert, dev.silas.vault $apk_version"

echo "SHA256SUMS of $tag (draft):"
echo
cat "$sums"
echo
printf 'Sign this with %s and publish %s? [y/N] ' "$key" "$tag"
answer=""
read -r answer || true
case "$answer" in
  y | Y) ;;
  *) die "not confirmed; nothing was signed or uploaded" ;;
esac

ssh-keygen -q -Y sign -f "$key" -n vault-release "$sums" > /dev/null || die "signing failed; nothing was uploaded"
sig="$sums.sig"
[ -f "$sig" ] || die "ssh-keygen wrote no signature; nothing was uploaded"
if ! ssh-keygen -Y verify -f "$root/keys/allowed_signers" -I release@vault -n vault-release \
  -s "$sig" < "$sums" > "$tmp/verify.log" 2>&1; then
  cat "$tmp/verify.log" >&2
  die "the new signature does not verify against keys/allowed_signers (wrong key?); nothing was uploaded"
fi
echo "signature verifies against keys/allowed_signers"

gh release upload "$tag" --repo "$REPO" "$sig" > /dev/null || die "upload of SHA256SUMS.sig failed; the release is still a draft"
# The draft's SHA256SUMS must still be the one that was signed before it goes public.
gh release download "$tag" --repo "$REPO" -p SHA256SUMS -D "$tmp/check" > /dev/null ||
  die "could not re-check SHA256SUMS; the release is still a draft"
cmp -s "$sums" "$tmp/check/SHA256SUMS" ||
  die "SHA256SUMS of $tag changed while signing; the release is still a draft, investigate before publishing"
gh release edit "$tag" --repo "$REPO" --draft=false > /dev/null || die "publishing failed; the release is signed but still a draft"
echo "published $tag (signed SHA256SUMS)"
