# Android scan-to-create Implementation Plan

> **Superseded in part (2026-12-03):** after the final review the owner chose "open the scanner after create"; the kept-code continuation and `ScanToCreate` below were not shipped. The spec is authoritative.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A fresh install can start with "Scan a pairing code", create the vault the code asks for, and continue pairing with the same code without a second scan.

**Architecture:** UI-only change in the Android app: the scanned text is kept in memory from the scan to the end of the create flow; after a successful create whose identity equals the offer's, the app calls the existing `PairingCoordinator.scan(code)` again. The decision is a pure function in `android/core` so it is unit-tested on the JVM.

**Tech Stack:** Kotlin, Jetpack Compose, JUnit (core), instrumented tests (app, CI emulators).

**Spec:** `docs/superpowers/specs/2026-12-03-android-scan-to-create-design.md`

## Global Constraints

- Pairing never creates a vault by itself; the create flow (screen-lock prompt, recovery key, re-entry) is unchanged.
- The scanned code is held only in `remember` state (never `rememberSaveable`, never persisted, never logged) and dropped on Back, on Done without continuing, and after use.
- Continue only if the created vault's app id and origin equal the offer's exactly (after `VaultIdentity` normalization).
- App id `dev.silas.vault`; existing tests stay green.

## Review Focus

- The user edits app id or origin in the prefilled form → no automatic pairing; today's "The vault is ready…" text. Test: `ScanToCreateTest.edited_identity_does_not_continue`.
- The browser's code expired while creating → the existing pairing failure outcome, no crash, user can scan again. Test: `PairingTest.continue_after_create_with_expired_offer_ends_with_failure` (if the harness can expire offers; else ledger why not).
- Back out of create (or cancelled screen-lock prompt) → code dropped, nothing dialed. Test: `ScanToCreateTest.no_code_does_not_continue` + manual checklist line.
- A second "create" from a wrong-app outcome (vault exists for another origin) behaves the same as no-vault. Test: `ScanToCreateTest.wrong_app_offer_continues_when_identity_matches`.
- Empty vault list shows "Scan a pairing code" first. Manual checklist line (no Compose UI tests in this project).

---

### Task 1: Scan-to-create

**Files:**
- Create: `android/core/src/main/kotlin/dev/silas/vault/core/ScanToCreate.kt`, `android/core/src/test/kotlin/dev/silas/vault/core/ScanToCreateTest.kt`
- Modify: `android/app/src/main/kotlin/dev/silas/vault/MainActivity.kt` (`Screen.Create(appId, origin, code: String? = null)`, keep last scanned text from `ScanScreen`), `android/app/src/main/kotlin/dev/silas/vault/ui/ScanScreen.kt` (`onStarted(text)`), `android/app/src/main/kotlin/dev/silas/vault/ui/CreateScreen.kt` (done step continues), `android/app/src/main/kotlin/dev/silas/vault/ui/VaultsScreen.kt` (scan button for empty list, first), `android/app/src/androidTest/kotlin/dev/silas/vault/pairing/PairingTest.kt`, `docs/android-manual-checklist.md`, `docs/android.md` (first-run description).

**Interfaces:**
- Produces `object ScanToCreate { fun continuation(code: String?, offer: Offer?, created: VaultIdentity): String? }`: returns `code` when both are non-null and `VaultIdentity.of(offer.appId, offer.origin)` is valid and equals `created`; else null.

- [ ] Tests (JVM): `ScanToCreateTest.{matching_identity_continues, edited_identity_does_not_continue, no_code_does_not_continue, invalid_offer_identity_does_not_continue, wrong_app_offer_continues_when_identity_matches}`; run `./gradlew :core:test` (from `android/`), see them fail, implement, pass.
- [ ] Wire the UI: done step shows "Vault created. Connecting to the browser…" and calls `pairing.scan(code)` → `Screen.Pairing` when `continuation` returns a code; otherwise today's text. Empty list: "Scan a pairing code" button first.
- [ ] Instrumented: `PairingTest.scan_create_then_continue_pairs` (harness: scan unknown app → NoVaultForApp; create vault for that identity; `scan(code)` again → a session reaches approval), and the expired-offer case from Review Focus.
- [ ] `./gradlew :core:test :app:assembleDebug lint` pass locally; instrumented tests run in CI.
- [ ] Manual checklist: fresh install → scan → create → pairing continues; edited identity → no continue; Back during create → nothing dialed.
- [ ] Commit, push branch `scan-to-create`, open PR (owner merges).
