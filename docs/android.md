# The Android vault app

The phone is the vault. The app keeps one encrypted container per web app and origin,
approves a browser after you compare a 6-digit code, serves the browser over the relay
while you use the web app, and replicates each vault to S3 or WebDAV. If the phone is not
reachable, the web app does not work: there is no copy of your data anywhere else that
the browser could use.

It is distributed on two channels, sideload (signed APK on GitHub, below) and Google Play
([`docs/play-store.md`](play-store.md)), and needs no Google Play Services. What it stores
and sends: [`docs/privacy.md`](privacy.md). Design:
[`docs/superpowers/specs/2026-11-20-android-vault-design.md`](superpowers/specs/2026-11-20-android-vault-design.md).
What a person has to check on a real phone, because the emulators in CI cannot:
[`docs/android-manual-checklist.md`](android-manual-checklist.md).
The launcher icon is an adaptive vector icon (phone outline with a keyhole, light on dark teal) with a monochrome layer for themed icons.

> **Application id.** The app is `dev.silas.vault` (owner decision 2026-11-27). This id
> is permanent once an APK is installed: Android updates an app only from an APK with
> the same id **and** the same signing certificate. A different id would be a different
> app: it could not read this one's vaults, which would have to be restored from a
> replica with the recovery key.

## Requirements

- Android 11 (API 30) or later, phone. Built for `arm64-v8a`, `armeabi-v7a` and
  `x86_64` in one APK.
- A **screen lock** (PIN, pattern or password). Every vault's unlock key is a Keystore
  key that needs it. A fingerprint is optional: every prompt accepts the fingerprint or
  the screen-lock PIN.
- Permissions, and nothing else (CI fails if the release APK asks for any other:
  `android/ci/apk-assertions.sh`):

  | Permission | Why |
  |---|---|
  | `INTERNET` | the relay (pairing, sessions) and the replicas, all TLS |
  | `ACCESS_NETWORK_STATE` | "Wi-Fi only" replication: is the network unmetered? |
  | `CAMERA` | scanning the pairing QR code (on the device, no Play Services) |
  | `USE_BIOMETRIC` | the fingerprint/PIN prompt that unwraps a vault's key |
  | `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_SPECIAL_USE` | the session service that keeps a paired browser served |
  | `POST_NOTIFICATIONS` | the session notification with its Stop action (Android 13+ asks) |
  | `RECEIVE_BOOT_COMPLETED` | background replication jobs survive a reboot (no boot receiver of the app's own) |
  | `dev.silas.vault.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION` | declared and used by AndroidX Core itself (signature level), not a user permission |

## Install

Releases of `5V715/vault` carry `vault-android-<version>.apk`, signed offline by the
owner. `vault-android-<version>-unsigned.apk` next to it is what CI built; it cannot be
installed and is there so the signed APK can be compared with it.

1. **Download and check the release**, as for the other tools
   ([`docs/install.md`](install.md), "You can check a release by hand"): the signature on
   `SHA256SUMS`, then the APK's hash.

   ```sh
   base=https://github.com/5V715/vault/releases/download/v1.2.3
   for f in SHA256SUMS SHA256SUMS.sig vault-android-1.2.3.apk; do curl --proto '=https' --tlsv1.2 -fsSLO "$base/$f"; done
   curl --proto '=https' --tlsv1.2 -fsSLO https://raw.githubusercontent.com/5V715/vault/v1.2.3/keys/allowed_signers
   ssh-keygen -Y verify -f allowed_signers -I release@vault -n vault-release -s SHA256SUMS.sig < SHA256SUMS
   sha256sum --check --ignore-missing SHA256SUMS
   ```

   (`--ignore-missing` skips the other release files you did not download; on macOS use
   `grep ' vault-android-1.2.3.apk$' SHA256SUMS | shasum -a 256 --check`.) The key in
   `allowed_signers` must match the release-key fingerprint the owner
   publishes outside this repository ([`docs/install.md`](install.md), "Verify the
   release key").

2. **Check the signing certificate.** With `apksigner` from the Android SDK build tools:

   ```sh
   apksigner verify --verbose --print-certs vault-android-1.2.3.apk
   ```

   It must say `Verifies`, `Verified using v3 scheme (APK Signature Scheme v3): true`,
   `Number of signers: 1`, and `Signer #1 certificate SHA-256 digest: <hex>`. (v1 and
   v2 say `false`: for an app that needs Android 9 or later `apksigner` writes only the
   v3 signature, which every such device checks.) That hex
   value must equal `keys/android-cert.sha256` in the repository **and** the
   fingerprint the owner publishes outside this repository. Android pins the certificate
   from the first install on: every update must carry the same one, so this check
   matters most for the first install.

3. **Sideload it.** Either `adb install vault-android-1.2.3.apk` from a computer (USB
   debugging on), or copy the APK to the phone and open it in the Files app, which asks
   you to allow "Install unknown apps" for that app. Revoke that permission again
   afterwards (Settings → Apps → Special app access → Install unknown apps).

**Updates** install over the old version (`adb install -r`, or open the new APK). The
vaults stay. An APK signed with another certificate is refused by Android; never
uninstall to get around that (see [What is lost on uninstall](#what-is-lost-on-uninstall)).

**Debug builds** (needed only for the LAN showcase below) come from CI: the `android-apks`
artifact of a `ci` run holds `app-debug.apk`. Each CI run signs it with a fresh debug key,
so a later debug APK cannot update an earlier one: Android insists on uninstalling first,
which deletes the vaults. Keep debug builds for test vaults. Debug and release builds have
the same application id, so only one of them can be installed at a time.

## Create a vault

A vault belongs to exactly one **app id and origin**, for example `vault-todo` at
`https://todo.example`. `https://192.168.1.20:8443` is a different origin and needs its
own vault.

1. **Create a vault**: type the app id and the origin. On a fresh install, start with
   **Scan a pairing code** instead: for an app that has no vault, "No vault for this app"
   offers to create one, pre-filled. Once it is created (screen lock, recovery key,
   re-entry) the scanner opens again ("Vault ready. Scan the browser's new code."): the
   browser's code is valid for only 60 s, so the app keeps none and you scan a new one.
   Pairing never creates a vault by itself.
2. Confirm with your fingerprint or screen lock. The app creates the container, then the
   vault's Keystore key, which wraps the container's root key.
3. The **recovery key** is shown once: 16 groups. Write it down on paper. Screenshots are
   blocked in the whole app (`FLAG_SECURE`), and the recent-apps thumbnail is blank.
4. Re-enter the 4 groups the app asks for. Only then is the vault complete; a vault
   whose creation is cancelled or interrupted is removed the next time the app starts.

Then add a replica (below): without one, losing the phone loses the vault.

## Pair a browser

1. In the web app, click **Connect to vault**: it shows a QR code. In the vault app,
   **Scan a pairing code** and point the camera at it (a laptop screen works). Only
   `vault-pair:v1:` codes are accepted; anything else says it is not a vault pairing
   code.
2. The phone shows the app id, the **origin** (check it), the relay host, the browser's
   device name and a 6-digit code. Approve only if the browser shows the same code:
   **Codes match — approve**, then your fingerprint or PIN. That one prompt unlocks the
   vault. **Deny** (or doing nothing for 60 s) refuses.
3. If the app warns that the pairing mailbox was taken by someone else, approval is
   blocked: someone raced the browser to the relay. Scan a new code.
4. The session runs: a notification ("Vault session running"; "Pairing a browser" before approval) with **Stop** stays while a browser
   is paired. On the lock screen it shows neither the app nor the origin.

Leaving the app while the approval is pending (the Home button, another app) denies it.
The fingerprint/PIN prompt itself does not count as leaving.

### When a vault locks

A locked vault holds no key in memory; the browser must pair again (scan and approve).

- **Stop** in the notification or in the app locks the vault at once.
- **Screen off** locks every vault (Settings: "Lock every vault when the screen turns
  off", on by default). With the setting off, a session goes on while the phone is
  locked. Its commits are written to the vault as usual, but the anti-rollback record
  (sealed with a key Android only lets the app use while the phone is unlocked) can't be
  updated then: the app keeps the new record in memory and saves it as soon as the phone
  is unlocked, even if the session has ended by then. If the app's process dies before
  that unlock, the record stays at what it was when the phone locked. The vault's data
  is not affected; only the rollback check is weaker until the next save.
- **Idle timeout** (Settings, default 15 min, 1 to 240 min): a
  session with no browser request for that long ends and locks. It is one setting for
  the whole app. A change applies to every session started afterwards and whenever no
  session runs; a session that is already running keeps the value it started with.
- **Any end of a session** locks its vault: the browser closed, the network dropped.
- **The app's process dies** (killed by the system, force-stopped, crashed): everything
  is locked. Nothing unlocked is ever written to disk, and the session service is not
  restarted by the system. Open the app and pair again.

## Pair with the to-do demo

The to-do example (`examples/todo`) is the reference web app; its app id is `vault-todo`.

### On your LAN (debug build)

For trying it at home without a public host: a debug build of the app, and the showcase
script on a computer in the same network ([`docs/getting-started.md`](getting-started.md),
"Test with your phone (LAN)").

1. `scripts/showcase.sh --lan` on the computer. It prints the page's origin
   (`https://<LAN IP>:8443`), the path of the local CA `ca.pem` and its SHA-256
   fingerprint.
2. Install a **debug** build of the app (above). The app's TLS (it is Rust code) trusts
   only its bundled public roots, never Android's certificate store, so installing the
   CA in Android's settings does not help the app. Instead: copy `ca.pem` to the phone,
   then at the bottom of the app's vault list (below **Settings**), under **Debug build:
   extra CA for the LAN showcase**, tap **Import a CA certificate (PEM)** and pick the
   file. It is sealed in the app's private storage and
   **applies from the next app start**: close the app (swipe it away in recent apps) and
   open it again. Remove it there when you are done. Release builds have no such
   setting and do not connect to the LAN relay (a certificate error).
3. Create a vault for `vault-todo` and exactly the origin the script printed.
4. Open the page in a browser that trusts the CA (the computer's, or the phone's own
   browser after installing `ca.pem` in Android's settings), **Connect to vault**, scan,
   compare, approve, then **Codes match** in the page.

**Android 17 or later:** apps that target API 37 (this one does) need the runtime
permission `ACCESS_LOCAL_NETWORK` (group Nearby devices) for LAN addresses. The **debug**
build declares it and asks once per app start, when the vault list first shows and the permission is not yet
granted; allow it. If you deny it, the list shows "Local network access is off"
with **Ask again** and **Open settings**, and a LAN relay or replica would only time out.
After two denials Android stops showing the dialog, so **Ask again** does nothing visible
and only **Open settings** (Nearby devices) helps. Release builds do not have the permission
([`docs/play-store.md`](play-store.md), "Android 17 local network protection").

The vault is bound to the IP: if the computer's address changes, so does the origin,
and the vault for the old one no longer pairs. Give the computer a DHCP reservation.

### Deployed (release build)

The `vault-todo-demo` image (`ghcr.io/5v715/vault-todo-demo`, published by `ci` from
`main`) serves the page and its relay behind a TLS reverse proxy with a Let's Encrypt
certificate: [`docs/deploy-todo-demo.md`](deploy-todo-demo.md). A release build trusts
that certificate as it is (public roots). Create a vault for `vault-todo` and the
deployed origin (for example `https://todo.example`), open the page anywhere, scan.

## Replication

**Replicas and relays must have a public address.** On Android 17 or later a replica (or
relay) on a LAN or other private address (192.168.x.x, 10.x.x.x, a `.local` name) times out
in a release build; use a host reachable on the internet, such as a cloud bucket or a server
with a public name. Debug builds ask for local network access on Android 17 or later (see
"On your LAN") and can reach such addresses once it is allowed.

Each vault replicates to one or more targets: an **S3-compatible bucket** (endpoint,
region, bucket, optional prefix, access key; path-style URLs for MinIO and most
self-hosted servers) or **WebDAV** (for example a Nextcloud folder: collection URL, user,
app password). Add them in the vault's detail screen.

- **What leaves the phone** is the container's ciphertext. Background replication uses
  only the manifest key, which cannot read vault data.
- **The replica credentials** are not in the container: they are sealed with the vault's
  *background* Keystore key, which needs no fingerprint but only works while the phone is
  unlocked (`setUnlockedDeviceRequired`). Whoever could misuse that key (with control of
  the unlocked phone) could read the replica credentials, but never vault contents.
- **When it runs** (Android's JobScheduler; the app keeps no job database of its own):
  - every 6 hours, a persisted job per vault that survives reboots (any network, or
    unmetered only with **Wi-Fi only**);
  - right after each session ends;
  - **Replicate now** in the vault's screen, at once (it ignores Wi-Fi only and clears a
    "needs your attention" stop);
  - after a failure: retries 30 s later, doubling up to 6 hours.
- **What delays it**: a running session (replication starts when it ends), a locked
  phone (jobs wait until you unlock it), no network or no Wi-Fi with Wi-Fi only.
  Android stops a job after about 10 minutes; a large first upload continues in the next
  run. Android also spaces out jobs of apps that are rarely opened (standby buckets) and
  some vendors stop them altogether (see [Battery settings](#battery-settings)). The
  vault's screen shows the last run and the last success, and warns when there was no
  successful replication for 24 hours.
- **Needs your attention**: the replicas hold different versions of the vault, or a
  replica is older than the phone's record (rollback), or the key does not fit. Background
  replication stops for that vault until you act (fix the replica, then Replicate now).

The vault's screen also shows its stats (size and segments while a session runs, last
replication, sequence number) and has **Compact now**: after your fingerprint or PIN the
vault is unlocked only to rewrite it without dead data, then locked again. It is refused
while a session or a replication uses the vault.

## Recovery

**Restore a vault** brings a vault back from a replica, on a new phone or after an
uninstall: pick S3 or WebDAV, type the replica's credentials, then the recovery key. The
whole vault is downloaded; cancelling keeps nothing. The vault's app id and origin come
from the replica. The replica's sequence number becomes the phone's anti-rollback floor
(trust on first restore). The credentials you typed are sealed as the vault's first
replica.

### Re-wrap with the recovery key

Removing the phone's screen lock (or switching to "None"/"Swipe") makes Android delete
every key that needs it: each vault's unlock key is gone, while the container is intact.
The vault then shows **Re-wrap with recovery key**: set a screen lock again, open the
vault with the recovery key, and the app protects it with a new key.

Adding or removing a **fingerprint** does not invalidate anything: the key also accepts
the PIN, which is needed to enroll a fingerprint anyway.

## What is lost on uninstall

Uninstalling the app, **Clear storage** in the app's settings, a factory reset, or moving
to a new phone deletes every local vault: the containers, their wrapped keys, the
anti-rollback records, the sealed replica credentials and the settings. None of it is in
any backup (`allowBackup=false`, data extraction rules exclude everything), and the
Keystore keys never leave the phone.

What you need to get a vault back: **the recovery key** (paper) and **the replica's
address and credentials** (they are only on the phone otherwise). Restore as above.

**Delete vault** (vault screen; fingerprint/PIN plus typing the app id) deletes one vault
from the phone. Replicas are not touched.

## Battery settings

A session runs in a foreground service with a notification, which Android keeps alive
with the screen off. Doze still restricts network for other apps, and many vendors kill
background apps regardless, which ends sessions and stops background replication. The
browser side handles a dropped session safely (it asks to pair again). If sessions or
replication stop on your phone, set the app to unrestricted battery use:

- **Android (Pixel, stock):** Settings → Apps → Vault → App battery usage → **Unrestricted**.
- **Samsung (One UI):** the same, plus Settings → Battery → Background usage limits →
  **Never sleeping apps** → add Vault; make sure it is not in "Sleeping apps" or "Deep
  sleeping apps".
- **Xiaomi / Redmi / POCO (MIUI, HyperOS):** app info → **Autostart** on; Battery saver →
  **No restrictions**; in recent apps, pull the app's card down to lock it.
- **Huawei / Honor:** Settings → Battery → App launch → Vault → **Manage manually** with
  auto-launch, secondary launch and run in background on.
- **OnePlus / OPPO / realme (ColorOS, OxygenOS):** app info → Battery → **Allow background
  activity** (and turn off "optimize"), lock the app in recent apps.

Menu names change between versions; <https://dontkillmyapp.com> keeps current
instructions per vendor. On Android 13 and later the app asks for the notification permission when you open the
scanner. Without it the session still runs, but its notification (and its Stop action)
is hidden: allow it.

## Security notes and limits

- Plaintext vault data, root keys, recovery keys and replica credentials exist only in
  memory, in the Keystore, or encrypted (container, sealed files). No logs, no backups,
  no screenshots. The native library wipes every block of memory it frees, including
  the buffers that carry keys between Kotlin and Rust; the app wipes its own key arrays
  after use. Strings (recovery keys, replica passwords) and copies inside the Java
  runtime can't be wiped reliably: they live until the garbage collector reuses them.
- The plaintext root key is produced only after the fingerprint/PIN prompt that
  protects it has passed (create, restore, re-wrap), and is wrapped and wiped at once.
  A re-wrap therefore asks for the prompt before it checks the recovery key.
- Each vault has two Keystore keys: the **unlock key** (AES-256-GCM, a fingerprint or
  PIN for every use, only while the phone is unlocked, StrongBox when the phone has it
  and accepts the parameters, else the TEE) wraps the container's root key; the
  **background key** (no prompt, only while the phone is unlocked) seals the
  anti-rollback record and the replica credentials. Which one the hardware backs is not
  shown in the app (manual checklist).
- The anti-rollback record is a sealed file that is not bound to a counter: someone who
  can write the app's private storage (root, a compromised OS) can put back an older
  record together with an older container. That attacker is outside what the app
  defends against. The record (and the per-replica marks in it) only ever moves
  forward: every handle of a vault shares one copy in memory, each save merges with what
  is on disk, and a vault is given to the next session, replication or compaction only
  after its record is saved. A save that fails while the phone is locked is kept in
  memory and retried at the next unlock (see "When a vault locks").
- Debug builds trust user-installed CAs for Android's own networking and the one
  imported CA for the app's TLS; they also contain test hooks. Use them for test vaults
  only. CI checks that release APKs contain none of this, trust only system CAs, permit
  no cleartext and export only the launcher activity (`android/ci/check-apks.sh`).

## Releases (owner)

The `release` workflow builds the unsigned APK and the unsigned App Bundle (AAB) for a tag.
There are **two chains with two different keys**:

- **Sideload:** the owner signs the APK offline with the sideload key, then signs
  `SHA256SUMS` ("Every release" below). The order matters: `SHA256SUMS` is signed **last**,
  so its signature covers the signed APK that is published, not only CI's unsigned one.
- **Google Play:** the owner signs the AAB offline with a separate **upload key** and uploads
  it in the Play Console by hand ("Google Play bundle (offline)" below). Google re-signs the
  app with its own app signing key, so a Play install and a sideload install cannot update
  each other. The one-time Play setup (closed test, developer verification of the sideload
  certificate) and the texts the Console asks for are in
  [`docs/play-store.md`](play-store.md).

Both Android scripts (`sign-android-apk.sh`, `sign-android-aab.sh`) run on the draft
**before** `sign-release.sh`: `sign-release.sh` signs `SHA256SUMS` and so vouches for every
asset's hash, so the attested Android artifacts are verified first.

### Versions

A release tag is `vX.Y.Z` or, for a release candidate, `vX.Y.Z-rc.N`: no leading zeros,
MINOR and PATCH 0–99, N 1–98 (MAJOR 0–2099). Anything else (`-beta.1`, `-rc.0`,
`0.1.100`) is refused by the `release` workflow before anything is built, and by both
signing scripts. The version is set in one place, `appVersionName` in
`android/app/build.gradle.kts`; the APK's `versionCode` is derived from it:
`MAJOR·1 000 000 + MINOR·10 000 + PATCH·100 + N`, with N the rc number, or 99 for a
final release. So `0.1.0-rc.2` → 10 002, `0.1.0` → 10 099, `0.2.0` → 20 099: every rc
sorts below its release, every release below the next version. (0.1.0 was published with
versionCode 1; every derived value is higher, so updates over it work.) The rule lives in
`scripts/lib/version.sh` (`scripts/lib/version.sh code 0.1.0` prints 10099); the build
fails for a versionName outside it, and CI checks that the APK's versionCode is the
derived one.

### Before the first release (once)

1. (Done: the application id is `dev.silas.vault`, see the note at the top.)
2. **Protect the release tags** (owner, in the repository settings; nothing in this
   repository changes them): a tag ruleset for `refs/tags/v*` that blocks updates and
   deletions and restricts creation to you (Settings → Rules → Rulesets → New tag
   ruleset: target `v*`, "Restrict creations", "Restrict updates", "Restrict deletions",
   no bypass for others). Without it, anyone with write access can move a `v*` tag, and
   `release.yml` would then build and attest *their* commit under the tag's name. The
   signing script catches that (below), but the ruleset stops it first.
3. Create the signing keystore **offline**, on the signing machine, with a strong
   password, and back it up (losing it means no updates: users would have to uninstall,
   losing their vaults, and restore). For example:

   ```sh
   keytool -genkeypair -keystore /media/offline/vault-android.p12 -storetype PKCS12 \
     -alias vault-android -keyalg RSA -keysize 4096 -validity 36500 -dname "CN=vault android"
   ```

4. Commit the certificate's SHA-256 (the value `apksigner` reports), lower-case hex, one
   line:

   ```sh
   keytool -exportcert -keystore /media/offline/vault-android.p12 -alias vault-android | sha256sum | cut -d' ' -f1 > keys/android-cert.sha256
   ```

   Publish the same value outside this repository, next to the release-key fingerprint.
   Until the file holds a real value, `scripts/sign-android-apk.sh` refuses to sign.
5. **Dry-run the release chain on a pre-release tag** before the first real one. CI
   runs the signing scripts only against a fake GitHub, so the real attestation check
   (`gh attestation verify` with `--cert-identity`, `--source-ref`, `--source-digest`)
   has never run until a tag exists; it fails closed, but a mistake would only show at
   the first release. On a commit whose `versionName` is, say, `0.1.0-rc.1`:
   1. push the tag `v0.1.0-rc.1` (signed, as for a release) and wait for the `release`
      workflow's draft;
   2. run `scripts/sign-android-apk.sh v0.1.0-rc.1 /media/offline/vault-android.p12`
      as in "Every release", step 3. It must pass the attestation, package and version
      checks, sign, and upload `vault-android-0.1.0-rc.1.apk`. (If the keystore does not
      exist yet, run it with a throwaway copy made like step 3's: everything up to the
      certificate pin must pass; the pin check then refuses, as it should.)
   3. optionally, once the upload key and `keys/play-upload-cert.sha256` exist (step 6),
      exercise the bundle's attestation check before the first Play upload: from a
      directory **outside** the clone, run
      `<clone>/scripts/sign-android-aab.sh v0.1.0-rc.1 /media/offline/vault-play-upload.p12`
      (see "Google Play bundle (offline)"). It must pass the attestation, package, version
      and versionCode checks and write `vault-android-0.1.0-rc.1-play.aab` there; it
      uploads nothing (delete the file if you do not upload it);
   4. optionally, after the two Android scripts (the order of "Every release"), run
      `scripts/sign-release.sh v0.1.0-rc.1 <release key>` and install the APK on a test
      phone;
   5. delete the draft (`gh release delete v0.1.0-rc.1 --yes --repo 5V715/vault`). The tag
      stays (the ruleset blocks deletions); it is a pre-release and is never published.
6. For Google Play: create the **upload key** offline, on the signing machine, in its own
   keystore, with a strong password, and back it up. It is a different key from the
   sideload key of step 3 (the scripts refuse the same certificate): Play re-signs the
   app with its own app signing key, and the upload key only proves to Play that a bundle
   comes from you. Losing it is recoverable (Play support can register a new upload
   key), but keep it as safe as the sideload keystore:

   ```sh
   keytool -genkeypair -keystore /media/offline/vault-play-upload.p12 -storetype PKCS12 \
     -alias vault-play-upload -keyalg RSA -keysize 4096 -validity 36500 -dname "CN=vault play upload"
   ```

   Commit the upload certificate's SHA-256, lower-case hex, one line (on macOS use
   `shasum -a 256` for `sha256sum`):

   ```sh
   keytool -exportcert -keystore /media/offline/vault-play-upload.p12 -alias vault-play-upload | sha256sum | cut -d' ' -f1 > keys/play-upload-cert.sha256
   ```

   It must differ from `keys/android-cert.sha256`. Until the file holds a real value,
   `scripts/sign-android-aab.sh` refuses to sign. The first bundle you upload to the Play
   Console registers this certificate as the app's upload certificate; check that the
   upload key certificate SHA-256 the Console then shows (App integrity, app signing)
   equals the file.

### Every release

1. Set `appVersionName` to the release version (the tag without `v`) in
   `android/app/build.gradle.kts`; `versionCode` follows (see "Versions"). The workflow
   refuses a tag whose version does not equal the APK's `versionName`.
2. Tag the commit you reviewed and push the tag, preferably a signed tag
   (`git tag -s v1.2.3 -m v1.2.3 && git push origin v1.2.3`; with SSH signing set
   `gpg.format=ssh` and, so that `git tag -v` can check it, `gpg.ssh.allowedSignersFile`). The `release` workflow builds
   the tools and, through `.github/workflows/android-release-apk.yml`, the APK with all
   three ABIs from a clean state (no Gradle cache, `--no-build-cache`), runs the APK
   checks (application id `dev.silas.vault`, versionName = tag), creates a GitHub
   **artifact attestation** for `vault-android-1.2.3-unsigned.apk` and one for
   `vault-android-1.2.3-unsigned.aab` (jobs `attest-android-apk` and `attest-android-aab`,
   the only jobs of the workflow allowed to mint one), and creates a **draft** holding the
   archives, the unsigned APK, the unsigned AAB and `SHA256SUMS` over all of them. (`ci`
   runs the same APK workflow on every push.)
3. On the signing machine. It needs `gh` (logged in) and, from the SDK build tools 35 or
   later, `apksigner`, `aapt2` and `zipalign` (set `APKSIGNER`, `AAPT2`, `ZIPALIGN` to their
   paths if they are not on `PATH`). The keystore stays offline; `gh` needs the network
   to talk to the draft and, by default, to check the attestation:

   ```sh
   scripts/sign-android-apk.sh v1.2.3 /media/offline/vault-android.p12 [alias]
   ```

   To check the attestation from files fetched beforehand instead (for example on
   another machine), download the bundle and Sigstore's trust root first and pass them:

   ```sh
   gh attestation download vault-android-1.2.3-unsigned.apk -R 5V715/vault   # writes sha256:<digest>.jsonl
   gh attestation trusted-root > trusted_root.jsonl
   scripts/sign-android-apk.sh --bundle sha256:<digest>.jsonl --trusted-root trusted_root.jsonl \
     v1.2.3 /media/offline/vault-android.p12
   ```

   Run it from your own clone, which holds your tag. It refuses unless the release is an
   unsigned draft without a signed APK and `keys/android-cert.sha256` is set. Before
   signing anything it:
   - takes the commit from **your local tag** `v1.2.3`. A signed tag must verify with
     `git tag -v` (it refuses if it does not, e.g. no `gpg.ssh.allowedSignersFile`); for
     an unsigned tag it says that only your clone's tag vouches for the commit and prints
     it, so check it is the commit you reviewed;
   - requires the remote tag `v1.2.3` to name the same commit (a moved tag is refused);
   - checks the unsigned APK against `SHA256SUMS`;
   - verifies where it comes from, independently of the draft (whose assets anyone with
     write access could replace together with their `SHA256SUMS` line), bound to that
     commit and to the exact workflow identity:
     `gh attestation verify <apk> -R 5V715/vault --cert-identity
     https://github.com/5V715/vault/.github/workflows/release.yml@refs/tags/v1.2.3
     --source-ref refs/tags/v1.2.3 --source-digest <commit> --deny-self-hosted-runners`
     (`--signer-workflow` would also accept a look-alike such as `release.yml.yml`);
   - and checks what it is: `aapt2 dump badging` must say package `dev.silas.vault`,
     versionName `1.2.3` and the derived versionCode (see "Versions").

   Then it signs with
   `apksigner sign --ks <keystore> --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false`
   (apksigner asks for the keystore password; with minSdk 30 it writes only the v3
   signature), runs `apksigner verify --print-certs` and requires v3, one signer and the
   pinned certificate, and checks the alignment (`zipalign -c -P 16 4`: 16 KB pages for
   the native libraries). Only then does it upload `vault-android-1.2.3.apk`, replace
   `SHA256SUMS` with one that also lists it, and check the draft serves that file.
4. Sign the bundle for Google Play, on the draft, from a directory outside the clone, as
   in "Google Play bundle (offline)" below:
   `<clone>/scripts/sign-android-aab.sh v1.2.3 /media/offline/vault-play-upload.p12`. It
   verifies the bundle's attestation, changes nothing on the draft and writes
   `vault-android-1.2.3-play.aab` for the Play Console (uploaded by hand, after step 5).
   Run it **before** step 5: `sign-release.sh` signs `SHA256SUMS` and so vouches for every
   asset's hash, so the attested Android artifacts are verified first.
5. Then sign and publish as for every release ([`docs/install.md`](install.md),
   "Release procedure"). `sign-release.sh` now also needs `apksigner` and `aapt2`:

   ```sh
   scripts/sign-release.sh v1.2.3 /media/offline/vault-release
   ```

   It requires `SHA256SUMS` to list exactly the five archives, both APKs and the unsigned
   AAB, and the draft to hold no other asset (beside `SHA256SUMS`). It checks that the signed APK on
   the draft is the one listed **and** that `apksigner verify --print-certs` shows v3,
   one signer and the pinned certificate, and that `aapt2` shows package `dev.silas.vault`
   and versionName `1.2.3` (a swap of the APK and its line since step 3, even for another
   APK you signed, is refused), before it asks you to sign. It needs `aapt2` too.
6. Install the published APK on a phone over the previous release (the update path) and
   go through the release part of the [manual checklist](android-manual-checklist.md).

If step 3 fails while uploading, it says what is on the draft:
- the signed APK upload failed: nothing changed, run it again;
- the `SHA256SUMS` upload failed: `gh release upload --clobber` deletes the old file
  first, so the draft may have no `SHA256SUMS`. The script keeps the original and the new
  one in a directory it names and prints the commands to undo:
  `gh release upload v1.2.3 <kept>/original/SHA256SUMS --clobber --repo 5V715/vault`,
  then `gh release delete-asset v1.2.3 vault-android-1.2.3.apk --yes --repo 5V715/vault`,
  then run step 3 again.

### Google Play bundle (offline)

The `release` workflow also puts an unsigned App Bundle on the release,
`vault-android-1.2.3-unsigned.aab`, listed in `SHA256SUMS` and attested like the APK. The
owner signs it offline with the upload key (see "Before the first release", step 6) and
uploads it to the Play Console by hand. Run it on the draft, before `sign-release.sh`
("Every release", step 4); it also works on a published release, and changes neither: the
script uploads nothing. It needs `gh` (logged in),
`unzip` and a JDK (`java`, `jarsigner`, `keytool`; set `JAVA`, `JARSIGNER`, `KEYTOOL` if
they are not on `PATH`). Run it from your own clone, which holds your tag, but from a
current directory **outside** the clone: the signed bundle is written there.

```sh
cd /media/offline/play
~/src/vault/scripts/sign-android-aab.sh v1.2.3 /media/offline/vault-play-upload.p12 [alias]
```

`--bundle` and `--trusted-root` work as for `sign-android-apk.sh` (download the bundle for
`vault-android-1.2.3-unsigned.aab`). Before signing anything it:
- checks `keys/play-upload-cert.sha256` is set and differs from `keys/android-cert.sha256`,
  that the keystore and the current directory are outside the clone, and that
  `vault-android-1.2.3-play.aab` does not exist there yet;
- takes the commit from your local tag, requires the remote tag to name it, checks the
  bundle against `SHA256SUMS` and verifies its attestation exactly as the APK script does
  (`--cert-identity …/release.yml@refs/tags/v1.2.3`, `--source-digest <commit>`,
  `--deny-self-hosted-runners`);
- runs the pinned bundletool (`android/ci/bundletool.sha256`; downloaded from its GitHub
  release, or `BUNDLETOOL_JAR=<path>`; either way it refuses a JAR whose SHA-256 differs)
  `dump manifest`: package `dev.silas.vault`, versionName `1.2.3` and the derived
  versionCode (see "Versions"), and refuses a bundle that is already signed.

Then it signs a copy in a private temporary directory with
`jarsigner -sigalg SHA256withRSA -digestalg SHA-256` (jarsigner asks for the password; it
is never on a command line or in the environment), requires one signer whose certificate
SHA-256 equals `keys/play-upload-cert.sha256` and `jarsigner -verify -strict` with that
certificate as the trust anchor, and only then writes `vault-android-1.2.3-play.aab` and
prints its SHA-256. Upload that file in the Play Console (an rc tag to a testing track;
[`docs/play-store.md`](play-store.md), "Every release"). The `-verify` step uses a throwaway
truststore in the script's temporary directory with a **fixed password on the `keytool` and
`jarsigner` command lines**; that is acceptable because it holds only the public upload
certificate. The keystore password with the private key is never on a command line.
While it writes, the script briefly creates a partial file
`.vault-android-1.2.3-play.aab.XXXXXX` (random suffix) in the output directory, then
creates the final name exclusively (an existing file, link or directory of that name is
never replaced or written through; no hard links are needed, so a FAT32/exFAT USB stick
works). On any failure the partial file, and a final file this run had created, are
removed: nothing is left behind.
`scripts/test/sign_android_aab_test.sh` tests it against the fake GitHub, with fake
`jarsigner`/`keytool` and, in CI on Linux, the JDK's.

`sign-android-apk.sh` and `sign-release.sh` are tested against a fake GitHub (`scripts/test/sign_android_apk_test.sh`,
`scripts/test/sign_release_test.sh`); CI also runs the signing procedure with the real
`apksigner`, `aapt2` and `zipalign` on each built APK, with a throwaway keystore (the
attestation check there runs against the fake GitHub: real attestations exist only for
tags).

## Building

`android/` is a Gradle project (Kotlin DSL; pinned versions in
`android/gradle/libs.versions.toml`, dependency verification in
`android/gradle/verification-metadata.xml`). It needs the Android SDK platform and build
tools, the pinned NDK, Rust with the Android targets and the pinned `cargo-ndk`; the
`.github/actions/android-toolchain` action shows the exact setup. Run Gradle through
`android/ci/gradle.sh` (strict dependency verification):

```sh
android/ci/gradle.sh :core:test assembleDebug assembleRelease
```

`:core` is plain Kotlin/JVM (state machines, policies) and its tests run anywhere with a
JDK. The instrumented tests run on emulators in CI (`android-emulator` job, API 30 and
36) against a host-side relay and browser stand-in.
