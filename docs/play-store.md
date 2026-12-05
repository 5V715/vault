# Google Play release (owner)

How the Android app gets onto Google Play without handing any key to Google or to CI, and
the texts the Play Console asks for. Design:
[`docs/superpowers/specs/2026-12-05-play-release-design.md`](superpowers/specs/2026-12-05-play-release-design.md).
Signing, versions and the offline scripts: [`docs/android.md`](android.md), "Releases
(owner)". The privacy policy: [`docs/privacy.md`](privacy.md).

Console menus and form wording change; treat the names below as a guide and follow what the
Console shows. Anything marked "check" has to be confirmed there.

## Two channels, two certificates

| | Sideload (GitHub release) | Google Play |
|---|---|---|
| File | `vault-android-<version>.apk` | `vault-android-<version>-play.aab` (not published on GitHub) |
| Signed by | the owner's sideload key, offline (`keys/android-cert.sha256`, `f953ed2864b991c8da5ed0ae93b85a0ae289beb5d9b04751b6914905c852935e`) | **Google's app signing key** on the installed APKs; the owner's **upload key** only signs the bundle on its way to Play |
| Who trusts what | users check the owner's certificate | users trust Google's signature |
| Same application id | `dev.silas.vault` | `dev.silas.vault` |

- Google generates and holds the app signing key (Play's default for new apps). No private
  key of the owner is given to Google, to CI or to the repository. Google only ever sees
  **certificates**: the upload certificate, and the sideload certificate for developer
  verification (below).
- A Play install and a sideload install **cannot update each other** (different
  certificates; Android refuses the update). Switching channel means uninstalling, which
  deletes every local vault: restore from a replica with the recovery key first.
  Documented, not engineered around.
- The `versionCode` rule is the same for both
  ([`docs/android.md`](android.md), "Versions"), so every Play upload is higher than the last.

## One-time setup

1. **Upload key and certificate hash.** Create the upload key offline and commit
   `keys/play-upload-cert.sha256`: [`docs/android.md`](android.md), "Before the first
   release", step 6. Do not repeat it here; the signing script refuses until the file holds
   a real value that differs from `keys/android-cert.sha256`.
2. **Play Console account.** Create a **new personal** developer account (owner decision).
   Personal accounts are subject to Google's identity verification and, for new accounts,
   the closed-test requirement below.
3. **Create the app** `dev.silas.vault`. Choose Play App Signing and **keep the
   Google-generated app signing key** (the default). Do not upload any private key and do not
   use the PEPK export.
4. **First upload.** Upload the first `vault-android-<version>-play.aab` (made as in "Every
   release") to a closed testing track. That first upload registers the upload certificate.
   Then check in the Console (Test and release, App integrity, app signing) that the
   **upload key certificate SHA-256** equals `keys/play-upload-cert.sha256`. If it does not,
   stop and find out why before going on.
5. **App content forms**, with the texts below: privacy policy URL, Data safety, foreground
   service declaration, content rating, target audience, and the other declarations the
   Console lists. The privacy policy needs a public URL: host `docs/privacy.md` from the
   repository (for example its rendered page on GitHub at the tagged commit; check that the
   page is reachable without signing in) and enter that URL.
6. **Developer verification for the sideload channel.** Register `dev.silas.vault` for
   distribution **outside** Play in the same Console account (Android developer
   verification), with the sideload certificate SHA-256
   `f953ed2864b991c8da5ed0ae93b85a0ae289beb5d9b04751b6914905c852935e`. Ownership of the
   package name is proven by uploading **one APK signed with the sideload key**: use a
   release's `vault-android-<version>.apk` (the output of `sign-android-apk.sh`, also on the
   GitHub release). The private key stays on the offline machine; only the signed APK goes
   to the Console. Google gets the public certificate, never the key. Check in the Console what exactly it asks for and by
   when; the steps are Google's and may change.

### Closed testing, then production (new personal account)

A new personal account cannot publish to production at once (check the current rule in the
Console). Owner decision: the first release goes to a **closed testing track**.

1. Create a closed testing track and an email list (or Google Group) of testers. You need
   **at least 12 testers who have opted in** and stay opted in.
2. Testers open the track's opt-in link with the Google account on their phone and accept;
   they do not need to use the app, but the count is of testers opted in.
3. Keep **at least 12 opted in for 14 continuous days**. Dropping below 12 restarts the
   count (check the Console's counter). Recruit more than 12 to have margin.
4. When the Console allows it, **apply for production access** (it asks how testing went and
   about the app); Google then reviews it. Until it is granted, release only to the closed
   track.
5. From then on: **rc tags (`vX.Y.Z-rc.N`) go to the closed track, final tags to
   production.** The rc number is part of the `versionCode` (see "Versions" in `docs/android.md`), so
   an rc always sorts below its final release.

## Every release

1. Tag and let CI build, exactly as in [`docs/android.md`](android.md), "Every release",
   steps 1 and 2. Wait for the **draft** with `vault-android-<version>-unsigned.aab`,
   `-unsigned.apk` and `SHA256SUMS`.
2. Sign the sideload chain as today: `scripts/sign-android-apk.sh <tag> <sideload keystore>`,
   then `scripts/sign-release.sh <tag> <release key>` (step 3 and 4 there).
3. Sign the bundle for Play, offline, from a folder **outside** the clone:

   ```sh
   cd /media/offline/play
   ~/src/vault/scripts/sign-android-aab.sh v1.2.3 /media/offline/vault-play-upload.p12
   ```

   It verifies tag, attestation and manifest, signs with the upload key (the password is
   typed at the prompt), checks the upload certificate against
   `keys/play-upload-cert.sha256` and writes `vault-android-1.2.3-play.aab` there, printing
   its SHA-256. It uploads nothing. Details: [`docs/android.md`](android.md), "Google Play
   bundle (offline)".
4. In the Play Console create a release on the right track (rc: closed testing; final:
   production, once Google has granted it), upload the `-play.aab`, paste release notes and
   roll it out. Confirm the Console's `versionCode` and `versionName` match the tag.
5. Install from the Play track on a test phone and walk through the
   [manual checklist](android-manual-checklist.md).

### The script's truststore

`sign-android-aab.sh` checks its result with `jarsigner -verify -strict`, with the upload
certificate as the only trust anchor. For that it builds a throwaway PKCS12 truststore in
its private temporary directory, protected by a **fixed password that is on the `keytool`
and `jarsigner` command line** (`vault-public-truststore`, in the script). That is
acceptable because the truststore holds only the **public** upload certificate (taken from
the signed bundle and compared with `keys/play-upload-cert.sha256`); the password protects
nothing secret. The **keystore password** with the private key is never on a command line or
in the environment: `jarsigner` asks for it at the prompt.

## Texts for the Console

### Foreground service declaration (`specialUse`)

The session service (`dev.silas.vault.pairing.SessionService`, manifest
`foregroundServiceType="specialUse"`, subtype property as in `AndroidManifest.xml`).

- **Subtype / description:** "Encrypted storage session for a paired browser: while the user
  works in a web app paired with this phone, the vault serves that browser over a relay. The
  notification shows the app and origin and a Stop action that locks the vault."
- **What the service does:** while a browser is paired, the service keeps the app's process
  alive and the vault's session open: it answers the browser's read and write requests
  (end-to-end encrypted through the relay) from the encrypted container on the phone. It is
  started only after the user scanned the browser's pairing code and approved it with a
  fingerprint or the screen-lock PIN.
- **Why a standard type does not fit:** the app is not media, location, data sync, a phone
  call or another listed type. The work is a user-visible, interactive storage session for
  another device's browser, and it must stay reachable while the screen is off or another
  app is in front. (Check the list of types in the Console form at submission time.)
- **Why the user perceives it:** the user starts it by pairing and sees it all the time: an
  ongoing notification "Vault sessions" (not dismissable while it runs) shows the app and
  origin, and has a **Stop** action. On the lock screen only a generic title shows, not the
  app or origin.
- **How it ends:** Stop in the notification or in the app; the browser closing; the network
  dropping; the idle timeout (default 15 minutes without a browser request, 1 to 240
  minutes in Settings); the screen turning off (default on, can be switched off in
  Settings). Ending it locks the vault. The system never restarts it (`START_NOT_STICKY`).
- **Permissions involved:** `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_SPECIAL_USE`,
  `POST_NOTIFICATIONS`.

Demo video checklist (the Console asks for a link to a video, for example unlisted):

- [ ] Fresh install of the Play build; show the app opening.
- [ ] Create or open a vault; show a web app's "Connect to vault" QR code and scan it with
      the app.
- [ ] Show the approval screen: app id, origin, relay host, the 6-digit code that matches
      the browser; approve with fingerprint or PIN.
- [ ] Show the ongoing notification "Vault sessions" with the app and origin and the Stop
      action, and the foreground service running while using the web app (create or edit an
      item in it).
- [ ] Turn the screen off and on: show that the session ends and the vault locks (default
      setting), or, with the setting off, that it keeps serving.
- [ ] Press **Stop** in the notification: the notification disappears and the browser asks to
      pair again.
- [ ] Say or caption: what the service is for, that the user starts and stops it, that it
      holds no data outside the encrypted container.
- [ ] Android 14 or later device (the declaration applies to the `specialUse` type there);
      show the notification permission prompt too.

### Data safety

Answers, matching [`docs/privacy.md`](privacy.md) and the code (re-check both if the app's
networking, permissions or storage change):

- **Does the app collect or share any of the required user data types?** No.
- **Data collected:** none. **Data shared:** none.
- **Why that is accurate:** the app has no account, no server of its own, no analytics, no
  advertising and no crash reporting (no such libraries in `android/app/build.gradle.kts`).
  Persistent data lives only in the encrypted container on the phone. The app connects only
  to the relay and the replicas the **user** configures; what leaves the phone for a
  replica is the container's ciphertext (plus its plaintext header with the vault's app id
  and origin label), and for the relay encrypted frames.
- **Is all of the user data encrypted in transit?** Yes: TLS for every connection (cleartext
  is off in release builds, `usesCleartextTraffic="false"`; plain `http` is accepted only for
  loopback in the Rust code), and the relay traffic is additionally Noise-encrypted
  end to end.
- **Can users ask for their data to be deleted?** The app keeps no data on a server of the
  developer. Users delete a vault in the app (Delete vault) or by uninstalling; replicas are
  on the user's own storage and are deleted there. No account to delete.
- **Security practices:** data is encrypted at rest (container, Keystore-wrapped keys);
  no backup of any kind (`allowBackup=false`, data extraction rules exclude all domains);
  screenshots blocked (`FLAG_SECURE`).

Open question for the owner (check the Console's definitions when answering): the user's own
relay and replica servers see the phone's IP address, timing and sizes, and the replica holds
the plaintext header (app id and origin label of the vault). Google's form treats data sent
to a server you do not run, at the user's own direction, and data the developer cannot read,
differently from data "collected"; the answers above follow that reading and the
conservative position of "no data collected by or shared with the developer or any third
party the developer chose". If the Console's wording makes that doubtful, the
documentation above says exactly what the servers see, so the answer can be adjusted
without changing the policy.

### Content rating (IARC questionnaire)

The app is a utility (encrypted storage). Expected answers: category Utility; no violence,
no sexual content, no profanity, no gambling, no controlled substances; **no user-generated
content shared with other users** (the app stores the user's own data and shares it with
nobody); no user-to-user communication; no location sharing; no digital purchases and no
ads. The user's own browser web app writes data into the vault, but the app does not
publish or show it to anyone else. Answer the Console's questionnaire truthfully on its
current wording. Target audience: not directed at children (the app needs a screen lock and
is for adults who run their own relay and replicas); owner to confirm the age groups.

### Other declarations

- **Ads:** no. **Account required:** no (no login). **Financial or health features:** no.
- **Permissions in the Console:** `CAMERA` (scanning the pairing QR code on the device; the
  app declares the camera feature as not required), `INTERNET`, `ACCESS_NETWORK_STATE`,
  `USE_BIOMETRIC`, `POST_NOTIFICATIONS`, `RECEIVE_BOOT_COMPLETED`, the two foreground
  service permissions. Explanations as in [`docs/android.md`](android.md), "Requirements".
- **Government apps, news, COVID-19 apps:** no.

## Android 17 local network protection (finding)

**Question:** does the vault app reach private/LAN addresses, so that Android 17's local
network permission (`ACCESS_LOCAL_NETWORK`) applies? **Finding: yes, it can, and nothing in
the manifest handles it. No permission and no manifest change was made; adding it is the
owner's decision.**

What Android 17 does (developer.android.com, "Local network permission" and "Local network
definition", read 2026-12-05): from Android 17 (API 37) local network protections are
enforced for apps that **target** 37 or higher; apps targeting 36 or lower keep implicit
access through `INTERNET`. The app targets 37 (spec, "Constraints"), so it is enforced for
this app. Traffic to local network addresses (outgoing TCP connections included) then needs
the runtime permission `ACCESS_LOCAL_NETWORK`, part of the `NEARBY_DEVICES` group; without it
a TCP connection typically times out. The restriction sits in the networking stack, so it
covers all networking APIs, native code included. The ranges listed as local: 10.0.0.0/8,
172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 (CGNAT), 169.254.0.0/16, IPv6 link-local and
directly connected routes, multicast and the IPv4 broadcast address; `.local` names need
the permission too. The pages do not say whether loopback counts, nor how a **hostname that
resolves to a private address** is treated (only `.local` is stated).

What the app does (code):

- **Replica URLs** (S3 endpoint, WebDAV URL) are user-typed. The only checks are https (plain
  http only for loopback), a host, no userinfo, no query or fragment
  (`android/core/src/main/kotlin/dev/silas/vault/core/ReplicationJobs.kt`, `ReplicaAddress`;
  `vault-container/src/backend/http.rs`, `is_loopback_host`). **Nothing blocks a private
  address.** A user with a NAS or Nextcloud at home reached by a name that carries a publicly
  trusted certificate (for example a Let's Encrypt certificate for a name that resolves to
  `192.168.x.y`) works today and would need the permission on Android 17.
- **The relay URL** comes from the browser's pairing QR code: https/wss to any host, plain
  http/ws only for loopback (`vault-proto/src/msg.rs`, `validate_relay_url`). A relay on the
  LAN is possible in the same way; it is the case the LAN showcase uses.
- **Trust:** release builds trust only the bundled public roots in the Rust code and system
  CAs on the Android side, no user CAs (`android/app/src/release/kotlin/dev/silas/vault/DebugCa.kt`,
  `network_security_config.xml`). A LAN address with only a private CA (what
  `scripts/lan-cert.sh` makes) works **only in debug builds** (the imported extra CA); the
  release app fails on it with a certificate error. `scripts/lan-cert.sh` itself only creates
  certificates for an IPv4 address and runs on the computer; it does not connect anywhere.
- **Loopback** (`http://127.0.0.1`, `localhost`) is accepted for replicas and the relay URL;
  whether Android 17 counts loopback as local network is not stated in the docs read. It is
  an edge case (a server on the phone itself).
- No discovery code: the app does no mDNS/NSD, no multicast and opens no listening socket.

What this means:

- Without the permission, on Android 17 with this app's target SDK, a replica or relay on a
  private address times out. Public hosts (the deployed relay, a cloud bucket) are not
  affected. The **debug** LAN showcase ([`docs/android.md`](android.md), "On your LAN") is
  affected on Android 17 too, because debug builds have the same target SDK.
- Adding `ACCESS_LOCAL_NETWORK` would change the permission list that
  `android/ci/apk-assertions.sh` enforces, the Requirements table, the Data safety and
  privacy text, and, per the design spec, probably a Play declaration for it (check the
  Console). It is also a permission that fires a prompt the first time a LAN host is used,
  and the hardened design currently asks for no such thing. **Options for the owner:** (a) add
  `ACCESS_LOCAL_NETWORK` and handle the denied case in the UI (replication error "allow
  local network access"); (b) leave it out and document that replicas and relays must be
  reachable by a public address, which is today's de facto behaviour for most users; (c)
  lower the target SDK (not an option: Play needs API 36+ now, and the app targets 37).
- Not verified on a device: whether a hostname with a public certificate resolving to a
  private address is blocked on Android 17. Test on an Android 17 device or emulator with a
  LAN MinIO behind such a name before deciding.
