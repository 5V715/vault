# Privacy policy: vault (Android app `dev.silas.vault`)

Last updated: 2026-12-05.

The vault app keeps the persistent data of web apps in an encrypted container on your phone.
This page says what the app stores, where, and who can see what. It describes the app's
source code in this repository (`5V715/vault`); the technical details are in
[`docs/android.md`](android.md).

## Short version

- The developer runs no server for this app and **receives no data from it**: no account, no
  analytics, no advertising, no crash reporting, no tracking, no third-party SDKs that send
  data anywhere.
- Your data lives **only in the encrypted container on your phone**, plus encrypted copies
  (replicas) on storage **you** configure.
- The app talks over the network only to the **relay** that the web app's pairing code names
  and to the **replicas** you add. Every connection uses TLS, except plain `http` to the
  phone itself (loopback), which the app accepts for development.
- On Android 17 and later, relays and replicas must be reachable at a **public address**;
  release builds do not ask for local-network access, so a LAN address times out.

## What the app stores, and where

All on your phone, in the app's private storage, excluded from every Android backup
(`allowBackup` is off and the data extraction rules exclude all data from cloud backup and
device transfer):

- **Vault containers**, one per web app and origin: your data, encrypted. The container's
  `header` file is **plaintext** and holds the vault's app id and origin and the
  recovery-wrapped root key; everything else in it is encrypted. The container's
  root key is wrapped by a key in the Android Keystore that needs your fingerprint or screen
  lock; the key never leaves the phone.
- **Per-vault sealed files** (sealed with a second Keystore key that needs no prompt but only
  works while the phone is unlocked): the replica credentials you typed (S3 access keys,
  WebDAV user and password), the vault's identity (app id and origin), settings, the last
  replication status and the anti-rollback record.
- **App settings** (lock timeouts and similar), also sealed.
- **The recovery key** is shown once for you to write down; the app does not keep it. Plain
  text and keys exist only in memory while a vault is unlocked.

Uninstalling the app, clearing its storage or a factory reset deletes all of this on the
phone. Nothing is recoverable from the developer, because the developer has none of it.
Replicas are **not** touched by that; you delete them yourself where you keep them.

## What goes over the network

The app has the `INTERNET` permission and uses it for two things only:

1. **The relay.** To serve a web app in your browser, the app and the browser meet through a
   relay named in the pairing QR code you scan (the web app chooses it). The app and browser
   encrypt everything end to end (Noise protocol) and compare a 6-digit code that you
   approve. The relay forwards encrypted frames. **The relay can see**: your phone's IP
   address and the browser's, a random mailbox id, when you connect and how much data
   moves. It **cannot** read the content. Whoever runs that relay may keep their own server
   logs; this app does not control them.
2. **Replicas.** If you add a replica (an S3-compatible bucket or a WebDAV folder), the app
   uploads and downloads the container's **encrypted** objects to it and signs in with the
   credentials you gave. **The replica's operator can see**: your IP address, your access
   key id (S3; the secret key is not sent, requests are signed with it) or WebDAV user and
   password, the names (`header`, `manifest`, `seg/<id>`, and `probe/<id>` capability
   probes), sizes and timing of the objects,
   and the container's **plaintext header**, which includes the vault's **app id and origin**
   (for example `vault-todo` and `https://todo.example`) and the recovery-wrapped root key.
   It cannot read your data without the recovery key or the phone.

The app contacts no other host. It does not use Google Play Services, so no data goes to
Google through the app itself. (Google Play, from which you may install the app, has its own
policy for the store.)

## Camera, notifications, biometrics

- **Camera** is used only to scan the pairing QR code. Frames are decoded on the device and
  not saved or sent anywhere.
- **Notifications:** while a browser is paired, an ongoing notification shows the app id and
  origin and a Stop action; on the lock screen it shows only a generic title.
- **Fingerprint / screen lock** are checked by Android; the app never receives your
  fingerprint or PIN, only whether the check passed.
- **Screenshots** of the app are blocked and the recent-apps preview is blank.

## What the app does not do

No analytics, no advertising, no crash or usage reporting, no accounts, no location, no
contacts, no profiling, no selling or sharing of data. The app has no logging of vault
contents.

## Retention and your choices

You decide what is kept: delete a vault in the app (**Delete vault**), uninstall the app, and
delete your replicas on your own storage. The developer holds nothing to delete.

## Children

The app is not directed at children.

## Other services

The web app you pair with is separate software with its own policy. The relay and replica
providers you choose have their own terms and logs.

## Changes and contact

Developer: Silas Schwarz (an individual; this is the name on the store listing). Changes are
made in this file in the repository (`docs/privacy.md`, published at
<https://github.com/5V715/vault/blob/main/docs/privacy.md>); its history shows what changed.
Questions: <vault@silas.dev>, or open an issue at <https://github.com/5V715/vault/issues>.
