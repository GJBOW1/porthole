# Carbon fix brief 1 — manual-pairing downgrade + Tailscale-only default

Same hard rules as docs/CARBON-BRIEF.md (work only in ~/dev/porthole, no git commit/push, no package installs, no tailscale commands, never post CGEvents or request Screen Recording during tests).

## Problem (medium severity, found in review 2026-12-04)
Manual (typed address + code) pairing sends `pairingProof = HMAC(HKDF(code), th2)` inside the channel. An active man-in-the-middle during a manual pairing terminates the client's channel, receives that proof, brute-forces the 10^6 codes offline, then connects to the real Mac and pairs while the code is still live. Worse, `ClientAuthPayload.isManualPairing` is self-reported by the client and the host only defers pinning when it is true (Packages/PortholeKit/Sources/PortholeCrypto/Handshake.swift ~line 696: `let requiresSAS = auth.isManualPairing && deferManualPinUntilSAS`), so the attacker just claims QR mode and gets pinned with no SAS.

## Required fix
1. The host must NEVER trust the client's manual-vs-QR claim. Remove `isManualPairing` from the host's trust decision entirely (keep the field only if needed for UI hints, but it must not change security behaviour).
2. Every FIRST-TIME pairing (peer not already pinned) requires host-side confirmation on the Mac before the peer is pinned and before ANY capture, video, host-state, or input injection: either the user confirms the 6-digit SAS matches on both screens, or clicks an explicit "Allow this device?" (default button = Don't Allow) in the host menu/popover/alert that shows the device name and fingerprint. Pinned reconnects are unchanged.
   - In `HostHandshake`, first-time pairing must always produce `requiresSASConfirmation/requiresHostApproval = true` and must not call `trustStore.pin`. Pinning happens only via an explicit host confirmation API (e.g. `confirmPendingPairing(...)`).
   - In `SessionController` (Apps/PortholeHost/Services/SessionController.swift), gate `beginMediaAndInput`, `hostStatePublisher`, and all inbound input handling on that host-side confirmation for every first-time pairing, regardless of what the client claims. Timeout pending approvals after 60 s → reject and close. Keep the client-side SAS confirm too.
   - iOS client: after a first pairing (QR or manual), show "Confirm on your Mac" with the SAS until the host accepts.
3. Tests (Swift Testing, in PortholeCryptoTests or a new suite):
   - A client with a valid code that claims QR mode (isManualPairing=false) is NOT pinned and gets no accepted session until the host confirms; host rejection → not pinned.
   - Same for a client claiming manual mode.
   - Host confirm → pinned; reconnect pinned without code works.
   - Pending approval timeout → rejected, not pinned.
   - Session layer (if testable with MockInputInjector): no input is injected before host approval.
   Keep ALL existing tests passing; update any test that relied on immediate pinning after QR pairing. Update Tools/porthole-loopback to perform the host-side confirmation programmatically so it still prints LOOPBACK OK.
4. Tailscale-only filter ON by default: `PortholeListenerConfiguration.tailscaleOnly` default true and SessionController's stored default true (UserDefaults register default), with a clear host setting labelled "Allow connections from local Wi-Fi" (off by default) explaining that Wi-Fi discovery needs it. Loopback (127.0.0.1/::1) must stay allowed so tests and the loopback demo pass. If that breaks the loopback demo, keep it off and explain why in PROGRESS.md.
5. Update docs/SPEC.md §6.2/§6.5 to say every new device needs approval on the Mac, and append a short "Fix 1" section to docs/PROGRESS.md (append, don't rewrite the file).

## Verify before finishing
- `swift test` in Packages/PortholeKit — all pass
- `swift run porthole-loopback` in Tools/porthole-loopback — LOOPBACK OK
- both xcodebuild builds from CARBON-BRIEF.md (CODE_SIGNING_ALLOWED=NO) — BUILD SUCCEEDED
Print a short summary: tests passed, loopback output, build results, files changed.
