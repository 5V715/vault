# Android vault: create a vault straight from a scanned pairing code

Status: approved by the owner (2026-12-03, "Go as you recommend"); revised the same day
after the final review (owner chose "Open scanner after create"). Small change.

## Intent

A fresh install has no vault. The natural first step is scanning the browser's
pairing code, but the empty start screen hides "Scan a pairing code". The
"No vault for this app — create one?" path already exists, but after creating the
vault the user has to scan the same code a second time.

## Goals

- The empty start screen offers "Scan a pairing code" as its main button (above
  "Create a vault" / "Restore a vault").
- After creating a vault from a "No vault for this app" scan, the app opens the
  scanner straight away ("Vault ready. Scan the browser's new code."), so the next
  step is one look at the browser, not a trip through the menus.

## Non-goals / anti-goals

- Pairing never creates a vault by itself: creating stays an explicit, confirmed
  step (screen-lock prompt, recovery key, re-entry check) exactly as today.
- The app keeps no scanned code beyond the scan itself (no copy for later use):
  a pairing code is valid for 60 s (docs/protocol/vault.md), creating a vault takes
  minutes, so a kept code would be expired and dialing it would break the
  protocol's "useless after 60 s" assumption.
- No relaxation of the SAS comparison or approval screen.

## Approaches

- **Chosen (revision): after a create that started from a scan, open the scanner.**
  The browser shows a fresh code; the user scans it; the normal path follows
  (vault found → serve → SAS → approval). No code is kept, nothing old is dialed.
- Rejected (the first version): re-run `scan(code)` with the kept code after the
  create. The 60 s mailbox lifetime expires during create almost always, and the
  code would sit in memory (a heap dump) much longer than needed.
- Rejected: continue only within ~50 s of the scan (rarely reachable, same kept
  secret).

## Design

- `Screen.Create` gains `fromScan: Boolean` (no code). It is set when coming from
  the "No vault for this app" outcome with a valid identity.
- Create's done step with `fromScan`: goes straight to the scan screen, which then
  shows "Vault ready. Scan the browser's new code." above its usual text (Back →
  home). Without `fromScan`: today's done step.
- Empty start screen: "Scan a pairing code" shown for an empty list too, first.

## Left to the builder

Exact wording of the done step while continuing ("Vault created. Connecting to
the browser…"), test structure.
