# vault: Google Play release chain (design)

Status: draft for owner approval (2026-12-05); builder check done and answered.

## Intent

Publish the Android app on Google Play **without handing any key to Google or to CI**.
Play users trust Google's app signature (Play App Signing is mandatory for new apps);
sideload users keep trusting only the owner's key (`keys/android-cert.sha256`, `f953…`),
which never leaves the offline machine. The two channels are deliberately separate.

## Goals

- Every `vX.Y.Z` tag also produces an **unsigned Android App Bundle (AAB)**, built by the
  existing release workflow from the tagged commit and covered by a GitHub artifact
  attestation, like the unsigned APK today.
- A new offline script `scripts/sign-android-aab.sh <tag> <upload-keystore> [alias]` verifies
  and signs it with the owner's **upload key** and writes `vault-android-<version>-play.aab`
  locally for a **manual upload** in the Play Console.
- A deterministic **versionCode** derived from versionName, enforced in CI, so both channels
  always agree and every Play upload is higher than the last.
- `docs/play-store.md`: one-time Play Console setup and every release step, with the
  declarations' texts (foreground service, data safety, privacy policy) prepared.

## Non-goals / anti-goals

- No app signing key (`f953…`) or upload key goes to Google, CI, or the repository. Google
  generates and holds the Play app signing key (Play's default for new apps); Google only
  ever sees **certificates** (the upload certificate, and the sideload certificate for
  developer verification), never a private key.
- No Play API credential anywhere (owner: manual upload for now).
- No change to the sideload chain's trust (APK key, signatures, checks) — only the expected
  file lists (the unsigned AAB joins `SHA256SUMS`), the tag gate and the versionCode rule.
- Not merging the channels: a Play install and a sideload install cannot update each other
  (different certificates). Documented, not engineered around.

## Constraints

- Owner's rules: signing keys only offline; no secrets in logs; never push or amend
  pushed commits; maximum security.
- Play: target API ≥ 36 (the app targets 37); AAB signed with the upload key; FGS
  `specialUse` needs a Play Console declaration with description and demo video; privacy
  policy and Data safety form required.
- Same applicationId `dev.silas.vault` on both channels (one app identity; the channel is
  chosen at install).

## Approaches

- **Chosen: Google-generated app signing key + offline upload key (option B).** Keys stay
  with the owner; sideload trust stays exclusive.
- Rejected: uploading the existing key via PEPK (option A) — Google would hold the sideload
  key; any Google-signed APK would update sideload installs.
- Rejected: Play API upload with a service account (owner: manual for now).

## Design

### CI (release workflow)
- New job `android-aab` (reusing `android-release-apk.yml`'s pinned toolchain and checks):
  `bundleRelease` with **no signing config**, `--no-build-cache`; checks with `bundletool
  dump manifest`: package `dev.silas.vault`, versionName = tag version, versionCode = the
  derived value; output `vault-android-<version>-unsigned.aab`.
- `attest-android-aab`: `actions/attest-build-provenance` for that file (same pinned action,
  same identity `release.yml@refs/tags/<tag>`).
- The unsigned AAB is a draft asset and is listed in `SHA256SUMS` (like the unsigned APK),
  so the signed release vouches for it. The signed AAB is **not** published on GitHub (it is
  only for Play; publishing it would add nothing).

### Offline script `scripts/sign-android-aab.sh`
Mirrors `sign-android-apk.sh` step by step:
1. `keys/play-upload-cert.sha256` holds a real value (64 lowercase hex), and it differs from
   `keys/android-cert.sha256` (upload key ≠ sideload key, enforced). Keystore outside the repo.
2. Download `SHA256SUMS` and the unsigned AAB (draft or published release); hash check.
3. Provenance: commit from the owner's **local** tag (`git tag -v` for signed tags), remote tag
   names the same commit, `gh attestation verify` with exact `--cert-identity`,
   `--source-digest`, `--deny-self-hosted-runners` (and `--bundle`/`--trusted-root` options as
   in the APK script). What it is: `bundletool dump manifest` → package, versionName,
   versionCode (derived).
4. Sign: `jarsigner -sigalg SHA256withRSA -digestalg SHA-256` with the upload keystore
   (asks for the password; never on the command line).
5. Verify: `jarsigner -verify -strict`; the signer certificate's SHA-256 equals
   `keys/play-upload-cert.sha256`.
6. Write `vault-android-<version>-play.aab` next to the working directory (outside the repo),
   print its SHA-256 and the next manual step. Uploads nothing.

### versionCode rule
`versionCode = MAJOR·1 000 000 + MINOR·10 000 + PATCH·100 + N`, where `N` = the rc number
(1–98) for `-rc.N` and 99 for a final release. Examples: `0.1.0-rc.2` → 10 002,
`0.1.0` → 10 099, `0.2.0` → 20 099. Computed in `build.gradle.kts` from `versionName` (one
place); CI and both signing scripts check it. 0.1.0 was published with versionCode 1; every
derived value is higher, so updates over it still work.

### Docs
- `docs/play-store.md`: Play Console one-time setup (create app, keep Google-generated key,
  first upload registers the upload certificate), per-release steps, prepared texts for the
  FGS `specialUse` declaration, Data safety answers (no data collected or shared; data stays
  encrypted on the device and in the user's own replicas), content rating, and the two
  channels' relationship.
- `docs/privacy.md`: the privacy policy (hostable from the repository).
- `docs/android.md`: release section links both chains; how to create the upload key and
  `keys/play-upload-cert.sha256`.

## To verify while planning
- Android 17 local network protection: does any vault path (LAN replicas, a LAN relay) reach
  private addresses? If so, the app needs the declared permission and a Play declaration.
- `bundletool` and `jarsigner` availability offline (pinned bundletool JAR with SHA-256).

## Owner decisions after the builder check

- **New personal Play account**: production is locked until a closed test has had ≥ 12
  testers opted in for 14 continuous days. The first release goes to a **closed testing
  track**; `docs/play-store.md` covers recruiting testers, the 14-day window and applying
  for production access. rc tags use the closed track from then on.
- **Register the sideload channel too** (Android developer verification): the same Play
  Console account registers `dev.silas.vault` for distribution outside Play with the
  sideload certificate `f953…`. Ownership is proven by uploading one APK signed with the
  sideload key (the private key never leaves the offline machine; Google gets only the
  public certificate). `docs/play-store.md` and `docs/android.md` describe the steps; this
  also changes the anti-goal wording: Google sees the upload certificate **and** the
  sideload certificate, never a private key.

## Builder-check calls (Claude's; owner can override)

- **Tag gate tightened for every artifact** (`release.yml` `check-key`, `sign-release.sh`,
  `sign-android-apk.sh`, the new script): `vX.Y.Z` or `vX.Y.Z-rc.N` with MINOR and PATCH
  0–99 and N 1–98; anything else (`-beta.1`, `-rc.0`, `0.1.100`) is refused before anything
  is built. `build.gradle.kts` fails a release build whose versionName doesn't fit, but dev
  builds (`ci.yml`) keep working with the checked-in versionName.
- **rc tags go to a Play testing track** (closed or internal, see `docs/play-store.md`); finals
  go to production once Play allows it.
- **Expected-file lists** in `sign-release.sh` and `sign-android-apk.sh` (and their tests) gain
  `vault-android-<version>-unsigned.aab`.
- **AAB signing is independent of publishing**: `sign-android-aab.sh` works on a draft or a
  published release and never modifies it.

## Left to the builder
CI job wiring details, test structure (fake gh / fake jarsigner like the APK script tests).
