# vault Google Play release chain Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every release tag also yields an attested unsigned AAB that the owner signs offline with a Play upload key and uploads by hand, with a deterministic versionCode and a strict tag gate.

**Architecture:** A shared shell helper defines the tag gate and the versionCode rule; Gradle derives versionCode from versionName the same way; the release workflow builds and attests an unsigned AAB next to the unsigned APK and lists it in SHA256SUMS; a new offline script mirrors `sign-android-apk.sh` for the AAB with `jarsigner` and a pinned upload certificate; docs cover Play Console setup, the closed test, developer verification and the privacy policy.

**Tech Stack:** Bash (existing script style and test harness with fake `gh`/tools), GitHub Actions, Gradle Kotlin DSL (AGP), `bundletool` (pinned JAR + SHA-256), `jarsigner`/`keytool` (JDK).

**Spec:** `docs/superpowers/specs/2026-12-05-play-release-design.md`

## Global Constraints

- Signing keys only on the owner's offline machine: never in CI, the repository, logs or command-line arguments (passwords are prompted by the tools).
- Upload key ≠ sideload key: `keys/play-upload-cert.sha256` must differ from `keys/android-cert.sha256`; the AAB script refuses otherwise.
- Tag gate (every artifact): `v` + `scripts/lib/version.sh`'s `VERSION_RE`, i.e. `^v(0|[123456789][0123456789]{0,2}|1[0123456789]{3}|20[0123456789]{2})\.(0|[123456789][0123456789]?)\.(0|[123456789][0123456789]?)(-rc\.([123456789]|[12345678][0123456789]|9[012345678]))?$` (MAJOR 0–2099 keeps the versionCode under Play's maximum 2100000000; digits are listed, not ranges, so no locale can widen them; Kotlin uses the same pattern without anchors).
- versionCode = MAJOR·1 000 000 + MINOR·10 000 + PATCH·100 + N, N = rc number (1–98) or 99 for a final. Examples: `0.1.0-rc.2` → 10002, `0.1.0` → 10099, `0.2.0` → 20099, `1.0.0` → 1000099.
- Package `dev.silas.vault` on both channels; target API stays ≥ 36.
- The signed AAB is never published on GitHub; the unsigned AAB is a draft asset listed in `SHA256SUMS`.
- Pinned actions/tools by digest or SHA-256 as the existing workflows do; never force-push or amend pushed commits.
- MIT license headers (`# SPDX-License-Identifier: MIT`) on new scripts.

## Review Focus

- An AAB whose attestation is from another workflow, ref or commit, or whose local and remote tags differ, is refused before signing. Test: `sign_android_aab_test.sh` cases `wrong_identity`, `moved_remote_tag`, `wrong_source_digest`.
- The upload certificate pin equals the sideload pin, or is the placeholder: refused. Test: `sign_android_aab_test.sh` cases `pin_equals_sideload_pin`, `placeholder_pin`.
- A tag like `v0.1.100`, `v0.1.0-rc.0`, `v0.1.0-rc.99` or `v0.1.0-beta.1` is refused by every entry point (workflow, all three scripts). Test: `version_test.sh` table plus one refusal case per script test.
- A Gradle release build whose versionName violates the rule fails; a dev build with the checked-in versionName still works. Test: `android/ci/release-aab.sh` / `release-apk.sh` compare versionCode with `version.sh`; CI step on every push builds with the checked-in name.
- The keystore path inside the repository is refused (same rule as the APK script). Test: `keystore_inside_repo`.

---

### Task 1: Tag gate and versionCode rule

**Files:**
- Create: `scripts/lib/version.sh`, `scripts/test/version_test.sh`
- Modify: `.github/workflows/release.yml` (`check-key` validates the tag via `version.sh`), `scripts/sign-release.sh`, `scripts/sign-android-apk.sh` (replace `TAG_RE` with `version.sh`), `android/app/build.gradle.kts` (derive versionCode; versionName stays the single source), `android/ci/release-apk.sh` (versionCode must equal `version.sh code <version>`), `scripts/test/{sign_release_test,sign_android_apk_test,check_key_test}.sh` (one refusal case each), `docs/android.md` (versioning paragraph).

**Interfaces:**
- Produces `scripts/lib/version.sh` (sourced or executed): `version_valid <version>` (exit 0/1), `version_code <version>` (prints the integer; non-zero exit if invalid); executable form `scripts/lib/version.sh code <version>` / `valid <version>`.
- Gradle: `versionCode` computed from `versionName` with the same rule; an invalid versionName fails tasks `assembleRelease`/`bundleRelease` (dev `assembleDebug` unaffected only if the checked-in name is valid — it must be).

- [ ] Tests (`version_test.sh`): valid table (`0.1.0`→10099, `0.1.0-rc.1`→10001, `0.1.0-rc.98`→10098, `0.99.99`→999999, `1.0.0`→1000099, `12.3.4-rc.5`→12030405); invalid: `0.1.100`, `0.100.0`, `0.1.0-rc.0`, `0.1.0-rc.99`, `0.1.0-beta.1`, `01.1.0`, `0.1`, empty. Run, see fail.
- [ ] Implement `version.sh`; wire it into the three entry points; Gradle derivation; `release-apk.sh` check. The checked-in versionName stays `0.1.0` (derived code 10099 > the published 1).
- [ ] `scripts/test/*.sh` all pass; Android build is verified by CI on push (the controller pushes the branch).
- [ ] Commit.

### Task 2: Unsigned AAB in the release workflow

**Files:**
- Create: `android/ci/release-aab.sh`, `android/ci/bundletool.sha256` (pinned version + SHA-256 of the JAR).
- Modify: `.github/workflows/android-release-apk.yml` (also `bundleRelease`, run `release-aab.sh`, upload the AAB in the artifact), `.github/workflows/release.yml` (`attest-android-aab` job like `attest-android-apk`; `publish-draft` adds the AAB as asset and to `SHA256SUMS`; the `needs` guard step covers the new job), `scripts/sign-release.sh` and `scripts/sign-android-apk.sh` (expected-file lists include `vault-android-<version>-unsigned.aab`) and their tests, `scripts/test/fake-github`/`fake-gh` fixtures as needed, `android/app/build.gradle.kts` (no release signing config for bundles; `dependenciesInfo { includeInBundle = false }` unless Play needs it — state the choice).

**Interfaces:**
- Consumes `version.sh code` (Task 1).
- Produces asset `vault-android-<version>-unsigned.aab` on the draft, attested with identity `https://github.com/5V715/vault/.github/workflows/release.yml@refs/tags/<tag>`.
- `release-aab.sh <version> <out-dir>`: fetches nothing at runtime except the pinned bundletool JAR (verified by SHA-256), runs `bundletool dump manifest` and checks `package="dev.silas.vault"`, `versionName`, `versionCode`, and that the bundle carries no signature (`META-INF/*.RSA|*.EC|*.DSA` absent).

- [ ] Tests: `sign_release_test.sh` and `sign_android_apk_test.sh` updated for the new expected list (missing AAB → refused); a local check of `release-aab.sh` against a fixture is optional (bundletool needs Java) — CI is the gate.
- [ ] Implement; push branch; CI `release` dry behaviour is exercised only by a tag — the controller asks the owner before any tag. The `ci.yml` build should run `bundleRelease` too (cheap check that the AAB builds on every push).
- [ ] Commit.

### Task 3: Offline `sign-android-aab.sh`

**Files:**
- Create: `scripts/sign-android-aab.sh`, `scripts/test/sign_android_aab_test.sh`, `scripts/test/fake-jarsigner` (and fake `bundletool` if needed), `keys/play-upload-cert.sha256` (placeholder text, same style as `android-cert.sha256`).
- Modify: `docs/android.md` (upload key creation: `keytool -genkeypair … -alias vault-play-upload`; `keytool -exportcert … | sha256sum` into the pin file).

**Interfaces:**
- `scripts/sign-android-aab.sh [--bundle FILE [--trusted-root FILE]] <tag> <upload-keystore> [<alias>]` (default alias `vault-play-upload`).
- Steps exactly per spec "Offline script" (pins, download + hash, provenance incl. `--deny-self-hosted-runners`, `bundletool dump manifest`, `jarsigner -sigalg SHA256withRSA -digestalg SHA-256`, `jarsigner -verify -strict` + certificate SHA-256 = pin), output `vault-android-<version>-play.aab` in the current directory (refuse if the current directory is inside the repository), print its SHA-256 and the manual upload step. Works on a draft or published release; uploads nothing.

- [ ] Tests (fake gh/github/jarsigner/bundletool like the APK test): `happy_path`, `placeholder_pin`, `pin_equals_sideload_pin`, `keystore_inside_repo`, `output_dir_inside_repo`, `wrong_identity`, `wrong_source_digest`, `moved_remote_tag`, `hash_mismatch`, `wrong_package`, `wrong_version_code`, `already_signed_input`, `invalid_tag`, `published_release_ok`.
- [ ] Implement; all `scripts/test/*.sh` pass; shellcheck clean if the repo runs it.
- [ ] Commit.

### Task 4: Play and privacy documentation (+ local-network check)

**Files:**
- Create: `docs/play-store.md`, `docs/privacy.md`.
- Modify: `docs/android.md` (Releases: two chains, links), `README.md` (one line: Play and sideload channels).

**Content (owner decisions in the spec):**
- One-time: create the app in a **new personal** account; keep Google-generated app signing key (default); first upload of an upload-key-signed AAB registers the upload certificate; **closed testing track** with ≥ 12 testers opted in for 14 continuous days, then apply for production access; register `dev.silas.vault` for distribution outside Play (developer verification) with the sideload certificate `f953…`, proving ownership with an APK signed by the sideload key (key stays offline).
- Per release: tag → wait for draft → `sign-android-apk.sh`/`sign-release.sh` as today → `sign-android-aab.sh` → upload in Play Console (rc → closed track, final → production once unlocked).
- Prepared texts: FGS `specialUse` declaration (what the session service does, why the user perceives it, the ongoing notification, demo-video checklist), Data safety (no data collected or shared; data stays encrypted on the device and in the user's own replicas; network use only to the user's relay/replicas), content rating notes, privacy policy (`docs/privacy.md`, plain, accurate to the code: what is stored where, what the relay sees, no analytics).
- Local network: inspect the Rust/Kotlin networking (relay, replicas, LAN test certs `scripts/lan-cert.sh`) for connections to private addresses; record the finding in `docs/play-store.md` (whether Android 17's local-network permission/declaration applies) — if it applies, stop and report: adding the permission is a separate decision.

- [ ] Docs written; links checked (relative paths exist); facts cross-checked against the code and the spec.
- [ ] Commit; push; open PR (controller merges once CI is green and the final review is clean).
