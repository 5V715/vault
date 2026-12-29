# iPhone vault app — design

Owner: "start on the vault app for iPhones", "same functionality as the android vault app", then
"Build it that way but investigate on options for a more stable connection" (2026-12-29), approving:
native app; the session ends when the vault leaves the screen (short grace); screen kept on and dimmed
while a session runs; session resume added afterwards; TestFlight first, App Store later.

Reference for behaviour and wording: `2026-11-20-android-vault-design.md` and `docs/android.md`.
Where this document is silent, the iPhone app does what the Android app does.

## Intent
The iPhone can be the vault: hold each web app's encrypted container, approve browsers after a code
comparison, serve them over the relay, and replicate to S3 or WebDAV.

## Goals (stage 1)
1. Feature parity with Android: create, one-time recovery key with 4-group re-entry, restore from a
   replica, re-wrap with the recovery key, scan, approve or deny, "No vault for this app" -> create,
   several vaults, replicas (S3, WebDAV), Wi-Fi only, Replicate now, stats, Compact now, delete vault,
   idle timeout.
2. A session works for as long as the vault app is on screen: idle timer disabled, screen dimmed by the
   app after a short time without touches, brightness restored on touch, end or leaving.
3. Leaving the app or locking the phone: a pending approval is denied at once. An active session gets
   the UIApplication background-task grace (about 30 s, whatever iOS grants); back in time, it goes on.
   Otherwise the vault locks, wipes the CRK and ends the session before iOS suspends the app. With
   "Lock when the phone locks" on (default), a phone lock skips the grace.
4. The relay protocol, container format and replicas are unchanged: a vault can move between Android
   and iPhone through a replica and the recovery key.

## Goals (stage 2, own design and PRs): session resume
See "Connection stability". Not built in stage 1; nothing in stage 1 may depend on it.

## Non-goals
iPad layout beyond what SwiftUI gives, Apple Watch, iCloud sync, push notifications, multi-app vaults.

## Anti-goals
- Background modes used for something they are not meant for (audio, location, VoIP, VPN).
- Plaintext vault data, CRK, recovery key or replica credentials outside memory, the Keychain or the
  encrypted container. No logs, no iCloud or computer backup, no app-switcher snapshot of any screen.
- Approving a session without user presence and an explicit code comparison.
- Third-party analytics or SDKs. The owner's signing keys in CI or the repository.

## Connection stability: what was examined
| Option | Verdict |
|---|---|
| App in the foreground, screen kept awake | **Stage 1.** The only supported way to stay connected without a time limit. |
| UIApplication background task | **Stage 1.** Short grace for quick app switches. |
| **Session resume** | **Stage 2, recommended.** Does not keep the connection; makes losing it cheap. Also repairs Wi-Fi to mobile switches and relay restarts, which end sessions on Android today. |
| BGContinuedProcessingTask (iOS 26) | **Device experiment only.** Meant for finite work with progress, not an open session. Apple called pausing on a locked device a bug, said it should be fixed in 26.1; a developer still saw it on 26.2 beta 3. May serve replication, which is finite work. |
| Silent or visible push to wake the app | Rejected for now. Needs an APNs key on a server and tells Apple when the vault is wanted. |
| VPN (packet tunnel) extension | Rejected. Runs in the background, but Apple does not support it for non-VPN use, it occupies the VPN slot, and has a tight memory limit. |
| Local Push Connectivity | Rejected. Named Wi-Fi networks only, special entitlement, meant for calls and message alerts. |
| Audio, location, VoIP modes | Rejected. Misuse (App Review 2.5.4). |

Resume, in outline (to be designed separately): browser and vault keep a one-time resume secret in RAM
only, bound to the vault, app, origin and session. The vault wipes the CRK when it goes away; coming
back needs Face ID/passcode again and a fresh handshake authenticated by that secret, then a new secret.
Bounded lifetime. While paused the browser hides its content and accepts no input; unacknowledged work
is discarded as on a disconnect today. If either side lost its RAM, pair by QR as now. This relaxes
"every session is paired fresh" (owner accepted the direction on 2026-12-29).

## Architecture
- `ios/` in `5V715/vault`: SwiftUI app, plus a Swift package `VaultCore` with no UIKit/Security imports
  (pairing state machine, supervisor, validation, replication policy), ported from the Kotlin `:core`
  with the same test cases.
- `vault-ffi` is reused; UniFFI generates the Swift bindings in CI (never committed). It gains a
  `staticlib` for `aarch64-apple-ios`, `aarch64-apple-ios-sim`, packed as an XCFramework. New Rust API
  only if Swift cannot use the existing one.
- Bundle id `dev.silas.vault`; iOS 17 or later (my call).

## Keys and storage
- **CRK:** wrapped by a per-vault Secure Enclave P-256 key; access control `userPresence` +
  `privateKeyUsage`, `WhenPasscodeSetThisDeviceOnly`. Each approval, compact, delete asks for Face ID,
  Touch ID or the passcode. Removing the passcode destroys the key -> "Re-wrap with recovery key".
- **Background key** (manifest key, replica credentials, anti-rollback record): Keychain,
  `ThisDeviceOnly`, not synchronizable. Accessibility is **the owner's open decision** below.
- **Files:** Application Support, excluded from backup, with file protection matching the background key.
- Keychain items can outlive an uninstall: on first launch without app data, delete this app's items.
- iOS cannot block screenshots: cover every screen when inactive, hide secrets while the screen is
  recorded or mirrored, and warn on the recovery-key screen.
- Release builds trust only the bundled roots; debug builds may import one CA, as on Android.

## Replication
Right after a session while the app still runs, on Replicate now, when the app opens, and through
BGTaskScheduler when iOS allows. Interrupted uploads continue in the next run. Same outcomes and
24-hour warning as Android.

**Open owner decision:** iOS runs long background work mostly at night on a locked phone.
(a) Background key readable after the first unlock since boot: nightly replication works; an attacker
who breaks into a locked but running phone could reach replica credentials, never vault contents.
(b) Only while unlocked, as Android: stricter; replication mostly happens when the app is opened.

## Build, signing, distribution
CI on a GitHub macOS runner builds unsigned, runs the Swift and simulator tests and an end-to-end
pairing with the relay and `vault-client`. The owner archives, signs and uploads from his Mac.
Needs: Mac with Xcode, an iPhone, a paid Apple Developer account. App Store texts, privacy details and
the encryption export declaration come with the store step.

## Testing
VaultCore unit tests; simulator tests for storage, lifecycle and pairing. Only on a real iPhone (manual
checklist): Secure Enclave, Face ID, camera, grace period, dimming, background replication, and the
BGContinuedProcessingTask experiment.

## Risks
- iOS gives no exact grace time: lock on the expiration handler, never on an assumed 30 s.
- UniFFI async cancellation in Swift must deny approvals as in Kotlin: test first.
- App Review may question a foreground-only server: explain pairing in the review notes with a demo.
