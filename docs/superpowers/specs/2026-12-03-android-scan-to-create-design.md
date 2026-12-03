# Android vault: create a vault straight from a scanned pairing code

Status: approved by the owner (2026-12-03, "Go as you recommend"). Small change.

## Intent

A fresh install has no vault. The natural first step is scanning the browser's
pairing code, but the empty start screen hides "Scan a pairing code". The
"No vault for this app — create one?" path already exists, but after creating the
vault the user has to scan the same code a second time.

## Goals

- The empty start screen offers "Scan a pairing code" as its main button (above
  "Create a vault" / "Restore a vault").
- After creating a vault from a "No vault for this app" scan, pairing continues
  with the same code automatically (no second scan), provided the created vault's
  app id and origin are exactly the offer's.

## Non-goals / anti-goals

- Pairing never creates a vault by itself: creating stays an explicit, confirmed
  step (screen-lock prompt, recovery key, re-entry check) exactly as today.
- No new persistence: the scanned code lives only in memory (`remember`, not
  saveable state) between scan and the end of the create flow; it is dropped on
  Back, on Done without continuing, and after use.
- No relaxation of the SAS comparison or approval screen.

## Approaches

- **Chosen: re-run `PairingCoordinator.scan(code)` after a successful create.**
  "No vault for this app" ends before anything is dialed, so the code is unused;
  scanning it again after the create follows the normal path (vault found → serve
  → SAS → approval). No coordinator or FFI change.
- Rejected: keep the second manual scan (one more step for no security gain: the
  user still compares the code and approves).
- Rejected: a combined "create and pair" state in the pairing machine (more
  state, same outcome).

## Design

- `Screen.Create` gains an optional in-memory `code` (the scanned text), set only
  when coming from the "No vault for this app" / wrong-app outcome with a valid
  identity.
- Create's done step: if `code` is set and the created identity equals the offer's
  (the user may have edited the fields), call `pairing.scan(code)` and go to the
  pairing screen; otherwise show today's "The vault is ready. Scan a pairing code…".
- If the browser's code has expired meanwhile, the existing pairing failure text
  is shown; the user scans the browser's new code.
- Empty start screen: "Scan a pairing code" shown for an empty list too.

## Left to the builder

Exact wording of the done step while continuing ("Vault created. Connecting to
the browser…"), test structure.
