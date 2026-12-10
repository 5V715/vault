# Play Release Chain Follow-ups (deferred minors) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Fix the minor findings deferred during the Play release chain work (PR #4), as the owner asked.

**Architecture:** Targeted fixes in the existing scripts, CI, Android debug code and docs; each with a test where the item is code.

**Tech Stack:** bash (scripts/, android/ci/), GitHub Actions, Kotlin/Compose (debug source set), Markdown docs.

**Spec:** `docs/superpowers/specs/2026-12-05-play-release-design.md` (unchanged); findings = deferred-minor lines of the play-release review ledger, reproduced below.

## Global Constraints

- Owner: maximum security; signing private keys never in CI or the repo; no secrets in logs/args/env; release builds keep today's permissions.
- Every script fix gets a test in scripts/test or android/ci selftests that fails without it; shellcheck clean; actionlint on touched workflows.
- Actions stay pinned by commit SHA; least-privilege permissions.

## Review Focus

1. Signing scripts must still fail closed on every refusal path after the changes (no new fail-open in mv/ln replacement or truststore handling).
2. CI matrix additions (JDK 17/25) must pin toolchains by version/SHA and not slow the default path unreasonably.

---

### Task 1: Signing and release scripts (scripts/, android/ci/)

- `scripts/test/version_test.sh` locale block: print a visible `NOTE:` when no affected locale is available, and fail on CI (`CI=true`) if neither an installed affected locale nor working `localedef` exists.
- Sign scripts: resolve `$0` through symlinks (`readlink -f`/portable equivalent) before computing the repo root; test running via a symlink.
- `android/ci/release-aab.sh`: use the portable `sha256_file` helper for the printed hash; assert the AAB's permissions with the same allowlist check `apk-assertions.sh` uses for the release APK (dump via bundletool) and a negative fixture.
- `scripts/sign-android-aab.sh`:
  - replace `mv -n` with an atomic no-clobber publish (`ln` then `rm`, refusing if the target exists) that reports a clear error;
  - re-hash the truststore PEM against the pin before importing it;
  - treat `META-INF/SIG-*` as already-signed;
  - the fixed truststore password stays (public cert only) but is documented in the script header.
- `scripts/test` `fake_apk` helper: no `echo 1` fallback when `version.sh` fails — fail the test.

### Task 2: CI coverage (.github/workflows/)

- Real-JDK step for `sign_android_aab_test.sh`: matrix over Temurin 17, 21, 25 via `actions/setup-java` (pinned SHA), each with the PATH check; also run with `LANG=de_DE.UTF-8` where the runner can generate it (`locale-gen`), otherwise print a NOTE.
- `bundleRelease` built twice per push (ci.yml Gradle step and reused workflow): build once and reuse the artifact, or drop the duplicate step, without losing the release-aab.sh check on every push.

### Task 3: Android debug local-network polish (android/app/src/debug, android/ci)

- `DebugLocalNetwork.kt:96`: use `LocalLifecycleOwner.current` instead of casting the context.
- `LocalNetworkPermissionTest`: replace the constants-only test with an assertion on the CI marker title (`DENIED_TITLE`) or drop it.
- `android/ci/check-apks-selftest.sh`: add a debug-dex fixture without the "Local network access is off" marker and an `expect_fail` for it.

### Task 4: Docs accuracy (docs/)

- `docs/install.md:216-217`: SHA256SUMS lists five archives, two APKs and the unsigned AAB.
- `docs/android.md:488`: "asks once per app start"; after two denials Android stops showing the dialog and only "Open settings" helps.
- `docs/privacy.md:20-21`: "release builds do not ask for local-network access".
- `docs/android-manual-checklist.md:103`: quote the visible notification titles ("Vault session running", "Pairing a browser", "N vault sessions"), not the channel name.
- `.github/workflows/release.yml`: re-wrap the ~110-char comment line (comment only).
