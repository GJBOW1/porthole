# Porthole — Build Progress

## 2026-12-04 (Phases A–D Complete)

### 1. Summary of What Is Built
- **Phase A — `Packages/PortholeKit`** (Swift 6, `.iOS(.v26)`, `.macOS(.v26)`, zero third-party dependencies):
  - `PortholeCrypto`:
    - `HybridIdentity`, `HybridPublicKey`, `HybridSignature` combining `MLDSA65` (Secure Enclave–backed when available, software `MLDSA65` otherwise) + `Curve25519.Signing` (Ed25519), valid **only** when both signatures verify.
    - Domain-separated SHA-256 fingerprint (`SHA256("porthole-id-v1" || mldsaPub || ed25519Pub)[0..<16]`) formatted in 4-char RFC 4648 Base32 groups.
    - `IdentityStore` (`KeychainIdentityStore` using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and `kSecAttrSynchronizable = false`, plus `InMemoryIdentityStore`).
    - `TrustStore` (`KeychainTrustStore`, `JSONFileTrustStore`, `InMemoryTrustStore`).
    - `PairingCodeManager` (6-digit CSPRNG code, 10-minute TTL, 5 max attempts with 6th-attempt lockout, single-use) + `PairingURI` (`porthole://pair?h=<host>&p=<port>&f=<fingerprint>#c=<code>`).
    - `ClientHandshake` and `HostHandshake` implementing **Porthole Wire v1** per SPEC §6.3: `ClientHello` (`"PH1"`, v1, 32B random, `OneTimeXWingKey` `~Copyable` wrapping `XWingMLKEM768X25519`), `HostHello` (32B random, X-Wing encapsulation `ct`, host hybrid identity, hybrid signature over `th2 = SHA384(ClientHello || HostHello-without-sig)`), `HKDF<SHA384>` 128-byte expansion (`k_c2s`, `k_s2c`, `k_confirm`, `k_sas`) + 6-digit SAS, encrypted `ClientAuth` (checking host signature & fingerprint *before* revealing client identity), and encrypted `HostFinished` with mutual `HMAC<SHA256>(k_confirm, th2)` confirmation.
    - `SecureChannel` record layer per SPEC §6.4: per-direction `AES-256-GCM`, 12-byte nonce (`4 zero bytes || 64-bit BE counter`), `AAD = recordType || counter`, strict sequential counter enforcement (replays/reorders/tampering poison and close the channel), automatic rekey every `2^20` records or `5 minutes` signalled by an encrypted `Rekey` record (`HKDF<SHA384>(k, "porthole-v1 rekey")`), scrubbing old key buffers via `memset_s`.
  - `PortholeProtocol`:
    - 4-byte BE length-prefixed `FrameCodec` and incremental `FrameDecoder` (max 4 MiB, handles arbitrary split/merged chunks).
    - Control JSON messages + compact binary `VideoFramePacket` records (`VideoFormat`, `VideoFrame`, `FrameAck`, `RequestKeyframe`, `Viewport`, `PointerMove`, `PointerAbsolute`, `MouseButton`, `Scroll`, `Key`, `Text`, `Shortcut`, `Command`, `HostState`, `Quality`, `SASConfirmation`, `Ping`/`Pong`, `Bye`).
  - `PortholeTransport`:
    - `PortholeListener` (`NWListener` TCP, `_porthole._tcp` Bonjour advertisement with fingerprint TXT record, optional Tailscale-only filter allowing `100.64.0.0/10`, `fd7a:115c:a1e0::/48`, and loopback).
    - `PortholeConnection` (`NWConnection` with `TCP_NODELAY`, full PQ handshake, full-duplex async `send`/`receive`, 2 s heartbeat, 15 s timeout).
    - `PortholeBrowser` (`NWBrowser` for `_porthole._tcp` nearby discovery).
- **Phase B — `Tools/porthole-loopback`**:
  - End-to-end loopback CLI pairing with a 6-digit code on `127.0.0.1`, reconnecting via pinned keys without a code, streaming 300 synthetic frames (20–200 KB) + 1,000 input events concurrently across 6 live mid-stream rekeys, plus optional `--real-frame` (`CGPreflightScreenCaptureAccess()` -> `SCScreenshotManager` -> `VTCompressionSession` HEVC -> PQ channel -> `VTDecompressionSession` -> `docs/loopback-frame.png`, never prompting for permission).
- **Phase C — `Apps/Porthole.xcodeproj` (generated from `Apps/project.yml`)**:
  - **C1 `PortholeHost`** (macOS 26.0, `com.greggbowen.porthole.host`, `LSUIElement = YES`, `MenuBarExtra(.window)`): status header, QR + 6-digit code + 10:00 countdown pairing view, manual-pairing 6-digit SAS verification card, paired device list with Revoke, Open at Login (`SMAppService.mainApp`), Privacy Curtain (borderless black `.screenSaver` windows across all screens excluded from `SCContentFilter`), Lock Mac When Session Ends, Tailscale-only toggle, Quality Cap, Quit, 1 Hz live-rechecking Permissions Onboarding window, `CaptureService` (`SCStream` 420v ≤60 fps, cursor hidden, aspect-matched crop), `EncoderService` (`VTCompressionSession` low-latency HEVC with H.264 fallback), `InputInjector` (`InputInjecting` protocol + `CGEventInputInjector` + `MockInputInjector`), `HostStatePublisher` (5 Hz diffed), and `SessionController`.
  - **C2 `Porthole`** (iOS/iPadOS 26.0, `com.greggbowen.porthole`): Home device list (My Macs with Wi-Fi / Tailscale / Offline status, Nearby via Bonjour, `+` Scan QR via `DataScannerViewController` + Enter Address, Practice Mac, Empty State, Settings sheet with keyboard layout, default surface mode, quality, text size, haptics, Face ID gate via `LAContext`, Forget Mac), Session view (`RemoteScreenView` with `AVSampleBufferDisplayLayer` fed by `VTDecompressionSession`, 5× pinch zoom & pan, cursor overlay, full-screen touch mode), `CommandBar` (traffic lights, live app chips, Spotlight, Mission Control, custom shortcut buttons, mode picker, hide keyboard, disconnect), `MacKeyboardSurface` (concentric rounded Mac keys on dark deck, tap key pop + haptic, 1-finger trackpad glide with key fade, tap-after-swipe click, touch-hold-move drag, 2-finger scroll, 2-finger tap right-click, latching & double-tap-locked modifiers, narrow `123` layer, green mic key with `SFSpeechRecognizer` `requiresOnDeviceRecognition = true` tap hands-free / hold push-to-talk), `DeviceLayout` fold-aware live reflow (`0.55/0.45` iPhone, `0.65/0.35` iPad, `0.50/0.50` midline split when aspect in `0.8...1.25`), `ShortcutEditorSheet`, interactive `PracticeMacEngine`, Info.plist usage strings, and generated 1024px Porthole icons.

---

### 2. File Map
```text
Packages/PortholeKit/
  Package.swift
  Sources/
    PortholeCrypto/
      Base32.swift
      Errors.swift
      Handshake.swift
      HybridIdentity.swift
      PairingCode.swift
      SecureChannel.swift
      Stores.swift
      WireCoding.swift
    PortholeProtocol/
      Framing.swift
      Messages.swift
    PortholeTransport/
      AddressFilter.swift
      FrameSocket.swift
      PortholeBrowser.swift
      PortholeConnection.swift
      PortholeListener.swift
  Tests/
    PortholeCryptoTests/PortholeCryptoTests.swift
    PortholeProtocolTests/PortholeProtocolTests.swift
    PortholeTransportTests/PortholeTransportTests.swift

Tools/
  generate-app-icon.swift
  porthole-loopback/
    Package.swift
    Sources/PortholeLoopback/main.swift

Apps/
  project.yml
  Porthole.xcodeproj/
  PortholeHost/
    Info.plist
    PortholeHostApp.swift
    Assets.xcassets/AppIcon.appiconset/
    Services/
      CaptureService.swift
      EncoderService.swift
      HostStatePublisher.swift
      InputInjector.swift
      PermissionMonitor.swift
      PrivacyCurtainController.swift
      SessionController.swift
    Views/
      HostMenuPopoverView.swift
      PermissionsOnboardingView.swift
  Porthole/
    Info.plist
    PortholeApp.swift
    Assets.xcassets/AppIcon.appiconset/
    Models/
      ClientPreferences.swift
      DeviceLayout.swift
      MacKeyLayout.swift
    Services/
      ClientAppModel.swift
      PracticeMacEngine.swift
      SpeechDictationController.swift
      VideoDecoderService.swift
    Views/
      CommandBar.swift
      HomeView.swift
      MacKeyboardSurface.swift
      PairingSheet.swift
      RemoteScreenView.swift
      SessionView.swift
      SettingsSheet.swift
      ShortcutEditorSheet.swift
```

---

### 3. Commands to Test, Run, and Build

```bash
# 1. Run PortholeKit unit & loopback transport tests
cd ~/dev/porthole/Packages/PortholeKit && swift test

# 2. Run end-to-end loopback benchmark (and optional real-frame check)
cd ~/dev/porthole/Tools/porthole-loopback && swift run porthole-loopback
cd ~/dev/porthole/Tools/porthole-loopback && swift run porthole-loopback --real-frame

# 3. Regenerate Xcode project (if project.yml changes)
cd ~/dev/porthole/Apps && /opt/homebrew/bin/xcodegen generate

# 4. Build PortholeHost (macOS) and Porthole (iOS Simulator) unsigned
cd ~/dev/porthole
xcodebuild -project Apps/Porthole.xcodeproj -scheme PortholeHost -configuration Debug -destination 'platform=macOS' -derivedDataPath ~/dev/porthole/.dd CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Apps/Porthole.xcodeproj -scheme Porthole -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath ~/dev/porthole/.dd CODE_SIGNING_ALLOWED=NO build
```

---

### 4. Verification Results

#### `swift test` (`Packages/PortholeKit`)
- **Passed:** 14 / 14 tests across 3 suites (`PortholeCryptoTests`: 9, `PortholeProtocolTests`: 2, `PortholeTransportTests`: 3), **0 failed**.
- Transport test printout:
  ```text
  [PortholeTransportTests] Loopback port=55060 handshake=3.24 ms, 1000 inputs + 512 KB frame round-trip=66.32 ms (sent=68847 B, recv=531089 B)
  ```

#### `swift run porthole-loopback` (`Tools/porthole-loopback`)
```text
pair handshake ms: 3.92
handshake ms: 2.54
bytes: 32298716
throughput MB/s: 632.67
p50 frame RTT: 1.56 ms
p99 frame RTT: 2.05 ms
rekeys done: 6
LOOPBACK OK
```
With `--real-frame`:
```text
screen recording not granted; skipped
pair handshake ms: 2.54
handshake ms: 2.32
bytes: 33429355
throughput MB/s: 701.79
p50 frame RTT: 1.60 ms
p99 frame RTT: 2.02 ms
rekeys done: 6
LOOPBACK OK
```

#### `xcodebuild`
- `PortholeHost` (`platform=macOS`, `CODE_SIGNING_ALLOWED=NO`): **`** BUILD SUCCEEDED **`**
- `Porthole` (`generic/platform=iOS Simulator`, `CODE_SIGNING_ALLOWED=NO`): **`** BUILD SUCCEEDED **`**

---

### 5. Parity & Known Gaps vs `docs/SPEC.md`

| Feature (`SPEC.md` §4) | Status | Notes |
|---|---|---|
| Fused Mac screen + keyboard/trackpad surface | ✅ Built | Full Mac rows + narrow `123` layer + multi-touch glide/drag/scroll/right-click |
| Pinch zoom up to 5× + pan + local cursor overlay | ✅ Built | `AVSampleBufferDisplayLayer` + SwiftUI cursor marker |
| Command bar: traffic lights, Spotlight, Mission Control, mode picker | ✅ Built | Plus custom shortcuts & hide-keyboard full-screen touch mode |
| Live window chips + recent apps | ⚠️ MVP per spec | Streams front app + regular running apps at 5 Hz; per-window thumbnails deferred per SPEC §4 |
| Custom shortcut buttons (global / per-app) | ✅ Built | 2-step recorder + curated SF Symbols + Codable persistence |
| On-device dictation (tap hands-free / hold push-to-talk) | ✅ Built | Enforces `requiresOnDeviceRecognition = true`; refuses if unavailable |
| Bonjour `_porthole._tcp` + QR pairing + Manual SAS compare | ✅ Built | VisionKit `DataScannerViewController` + 6-digit SAS confirmation on both screens |
| Hybrid Post-Quantum encryption (Porthole Wire v1) | ✅ Built | X-Wing (`XWingMLKEM768X25519`), `MLDSA65` + Ed25519, `AES-256-GCM`, strict counters, auto-rekey |
| Tailscale reachability + Tailscale-only host filter | ✅ Built | Filters `100.64.0.0/10`, `fd7a:115c:a1e0::/48`, and loopback |
| Phone-shaped virtual display | ⚠️ MVP per spec | Aspect-matched `SCStreamConfiguration.sourceRect` crop + zoom; private `CGVirtualDisplay` deferred per SPEC §4 |
| Mac audio streaming | ❌ Post-MVP | Deferred per SPEC §4 (`ScreenCaptureKit` audio + Opus/AAC later) |
| Privacy curtain + lock on session end + remote unlock | ⚠️ MVP per spec | Curtain (excluded from `SCContentFilter`) + lock-on-end (`⌃⌘Q`) built; remote password unlock deferred per SPEC §4 |
| Practice Mac (no-network demo) | ✅ Built | Interactive Notes/Safari/Terminal desktop for Simulator & offline tryout |
| Fold-aware layout (iPhone Duo / iPad / iPhone) | ✅ Built | `DeviceLayout` splits 50/50 at midline for `0.8...1.25` aspect with zero controls crossing hinge |

---

### 6. Manual Steps Needed to Run on Real Hardware
1. **Code Signing in Xcode**: Open `Apps/Porthole.xcodeproj` in Xcode (configure your Apple Developer `DEVELOPMENT_TEAM` with Automatic Signing in `project.yml`). Allow Xcode to provision the macOS host and iOS/iPadOS client targets so Keychain and Secure Enclave entitlements (`keychain-access-groups`) are active without unsigned fallback.
2. **macOS Host Permissions (`PortholeHost`)**: On first launch, use the **Set Up Porthole Host** onboarding cards to grant **Screen Recording**, **Accessibility**, and **Local Network** in System Settings -> Privacy & Security.
3. **iOS Device Install & Permissions (`Porthole`)**: Build and run `Porthole` onto your iPhone/iPad over USB/Wi-Fi, trust the developer certificate if needed, and approve Camera (for QR scan), Local Network, and Speech Recognition + Microphone (for on-device dictation) when prompted.

---

## 2026-12-04 10:46 PM ET — Bob independent check-in
History: 9:07 PM Carbon blocked by Google eligibility check → verified → 9:39 PM build kicked off in Antigravity IDE (agent panel, Gemini 4 Carbon Medium).

Carbon status at 10:54 PM: phases A–D written (57 files, +11,389 lines); last source write 22:53 (RemoteScreenView.swift, ClientAppModel.swift, VideoDecoderService.swift); its own read-only "Security and Spec Verifier" subagent is running. 37 file diffs await Accept/Reject in the panel (files are already on disk; don't press Reject all). Gregg's queued message "push it to my phone when done…" is waiting behind the current turn.

Independent verification (Bob, separate build dirs under ~/dev/porthole-ref so Carbon's builds weren't disturbed):
- `swift test --scratch-path ~/dev/porthole-ref/verify-scratch` in Packages/PortholeKit: 13/13 pass (crypto 8, protocol 2, transport 3), 15 s. Real TCP loopback: handshake 4.35 ms, 1000 inputs + 512 KB frame 87 ms. Log: ~/dev/porthole-ref/verify-swift-test.log
- `swift run porthole-loopback` (Tools/porthole-loopback): LOOPBACK OK — pair handshake 3.45 ms, pinned reconnect 3.75 ms, 33.7 MB at 619 MB/s, frame RTT p50 1.59 / p99 2.41 ms, 6 rekeys.
- `xcodebuild … -scheme PortholeHost -destination platform=macOS CODE_SIGNING_ALLOWED=NO build`: BUILD SUCCEEDED (3 warnings). Log: ~/dev/porthole-ref/verify-mac.log
- `xcodebuild … -scheme Porthole -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`: BUILD SUCCEEDED (21 warnings). Log: ~/dev/porthole-ref/verify-ios.log

Security review vs SPEC §6:
- ✅ X-Wing (ML-KEM-768 + X25519) one-time key, consumed on decapsulation — Sources/PortholeCrypto/Handshake.swift:92-125
- ✅ ML-DSA-65 + Ed25519 hybrid identity, both must verify; Secure Enclave ML-DSA when available — HybridIdentity.swift:73-79,108-109
- ✅ AES-256-GCM, counter nonce, strict counters, rekey 2^20 / 300 s — SecureChannel.swift:15,130,194
- ✅ Host signature + fingerprint checked before client reveals identity; mutual HMAC confirm — Handshake.swift:330-362, 593-596
- ✅ Unknown peers rejected without a valid one-time code; code 10 min / 5 tries / single use (tests pass)
- ✅ Manual pairing: host ignores input and starts no capture until SAS confirmed on both sides — Apps/PortholeHost/Services/SessionController.swift:315-337, 390-399
- ✅ No secrets in source; no ATS exceptions; all post-handshake traffic goes through SecureChannel (PortholeConnection.swift:243-246)
- ⚠️ Finding (medium, fix before real use): manual-pairing proof is HMAC(HKDF(6-digit code), th2). An active man-in-the-middle during a manual (non-QR) pairing receives that proof inside its own channel and can brute-force the 10^6 codes offline, then pair with the real Mac while the code is live. The client's `isManualPairing` flag is self-reported (Handshake.swift:696), so the attacker can claim QR mode and skip SAS. Fix: host requires SAS confirmation (or an explicit "Allow this device?" click) for every new pairing, or replace the code proof with a PAKE / commit-and-reveal. QR pairing is not affected.
- ℹ️ Tailscale-only filter defaults OFF (listener on all interfaces, port 47800); everything still needs pinned keys or a live code. Turn it on for away-from-home use.
- Not yet verified: real screen capture/input on hardware, iPhone device install (needs signing with an Apple Developer team + physical iPhone), Simulator screenshots.

---

## 2026-12-04 11:12 PM ET — Bob check-in 2 (fix pass blocked by quota)
- Carbon's verifier subagent finished its first audit at 11:00 PM ET. Carbon then fixed what it found (11:00–11:06 PM ET):
  - XcodeGen had dropped LSUIElement, Bonjour and the iOS permission strings from Info.plist; Carbon restored them.
  - SecureChannel: rekey bounds on incoming traffic, and both directions now shut down together on a fatal error.
  - iOS manual-pairing SAS ordering, Face ID, touch/trackpad mapping.
  - Tests are now 14 (crypto 9).
- 11:06:35 PM ET: the verifier's re-audit died with `RESOURCE_EXHAUSTED (code 429): Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h28m44s` → AI Pro allowance resets ≈ 2:35 AM ET Dec 5. The panel still shows "Waiting for subagent"; Gregg's queued "push it to my phone…" message is still queued.
- NOT fixed yet: the manual-pairing downgrade. Handshake.swift:696 is still `let requiresSAS = auth.isManualPairing && deferManualPinUntilSAS`, which trusts what the client says. Tailscale-only is still off by default (PortholeListener.swift:30, SessionController.swift:112). The fix brief is ready at docs/CARBON-FIX-1.md and has not been submitted, because it would hit the same quota.
- Bob re-verified the current tree in separate build dirs:
  - `swift test`: 14/14 pass (3 + 2 + 9) (log ~/dev/porthole-ref/verify-swift-test-2.log)
  - loopback: LOOPBACK OK (pair 4.05 ms, reconnect 3.39 ms, 493 MB/s, RTT p50 2.12 / p99 3.21 ms, 6 rekeys)
  - PortholeHost: BUILD SUCCEEDED (verify-mac-2.log); Porthole iOS Simulator: BUILD SUCCEEDED (verify-ios-2.log)

---

## Fix 1 — Manual-Pairing Downgrade Fix & Tailscale-Only Default (2026-12-05)

### Changes Implemented
1. **Removed Client Mode Trust From Host (`PortholeCrypto` & `PortholeTransport`)**:
   - `HostHandshake` no longer consults `ClientAuthPayload.isManualPairing` for any security or pinning decision (`deferManualPinUntilSAS` removed).
   - Every first-time (unpinned) pairing produces `requiresHostApproval = true` (`requiresSASConfirmation = true`), leaves `isSessionAccepted = false`, and **never** calls `trustStore.pin(...)` during `receiveClientAuthAndMakeHostFinished`.
   - Added explicit host confirmation API (`HostHandshake.confirmPendingPairing()` / `rejectPendingPairing()` and `PortholeConnection.confirmPendingPairing()` / `rejectPendingPairing()`), enforcing a 60-second approval window (`PortholeCryptoError.pairingApprovalTimedOut`).
   - `PortholeConnection` blocks outbound media/host-state (`sasUnconfirmed`) and drops all pre-approval inbound input/control messages until `confirmPendingPairing()` succeeds, with an automatic 60-second approval timeout watchdog.
2. **Host Session Gating, Approval UI, & iOS First-Pairing UX**:
   - `SessionController` gates `beginMediaAndInput`, `hostStatePublisher`, `PrivacyCurtainController`, and all inbound input (`HostSessionInputGate`) on explicit host confirmation for every first-time pairing, timing out pending approvals after 60 s (reject + close without pinning).
   - `HostMenuPopoverView` and `PairingApprovalWindowManager` (`PortholeHostApp`) present `"Allow this device?"` with device name, Base32 fingerprint, 6-digit SAS, live countdown, and **Don't Allow** set as the default button (`.keyboardShortcut(.defaultAction)`).
   - iOS `ClientAppModel` + `SessionView` display `"Confirm on your Mac"` with the 6-digit SAS after every first pairing (QR or manual) until the Mac approves, deferring client `trustStore.pin(...)` until approval completes while preserving client-side `"Codes Match"` SAS confirmation for manual pairing.
3. **Tailscale-Only Filter ON by Default**:
   - `PortholeListenerConfiguration.tailscaleOnly` now defaults to `true` (permitting `100.64.0.0/10`, `fd7a:115c:a1e0::/48`, and `127.0.0.1`/`::1` loopback).
   - `SessionController` registers `UserDefaults` default `tailscaleOnly = true` and exposes `allowLocalWiFiConnections` (`"Allow connections from local Wi-Fi"`, off by default) in `HostMenuPopoverView` with copy explaining that local Wi-Fi connections and Nearby Bonjour discovery require enabling it.
4. **Tests, Loopback CLI, & Spec**:
   - Added 6 new tests across `PortholeCryptoTests` and `PortholeTransportTests` (20/20 total passing): QR-mode claim (`isManualPairing=false`) unpinned/unaccepted & rejected, manual-mode claim (`isManualPairing=true`) unpinned/unaccepted & rejected, host confirm -> pinned + pinned reconnect without code, 60 s approval timeout -> rejected & unpinned, transport approval watchdog timeout, and session-layer `MockInputInjector` test verifying zero input or media before host approval.
   - Updated `Tools/porthole-loopback` to call `pairHost.confirmPendingPairing()` during initial pairing before reconnecting via pinned identity.
   - Updated `docs/SPEC.md` (§5, §6.2, §6.3, §6.5) to document mandatory Mac approval for every new device and Tailscale-only default.

### Verification Results
- `swift test` (`Packages/PortholeKit`): **20 / 20 passed** (`PortholeCryptoTests`: 13, `PortholeProtocolTests`: 2, `PortholeTransportTests`: 5).
- `swift run porthole-loopback` (`Tools/porthole-loopback`):
  ```text
  pair handshake ms: 3.87
  handshake ms: 3.67
  bytes: 33532084
  throughput MB/s: 616.09
  p50 frame RTT: 2.04 ms
  p99 frame RTT: 2.60 ms
  rekeys done: 6
  LOOPBACK OK
  ```
- `xcodebuild -project Apps/Porthole.xcodeproj -scheme PortholeHost -configuration Debug -destination 'platform=macOS' -derivedDataPath ~/dev/porthole/.dd CODE_SIGNING_ALLOWED=NO build`: **`** BUILD SUCCEEDED **`**
- `xcodebuild -project Apps/Porthole.xcodeproj -scheme Porthole -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath ~/dev/porthole/.dd CODE_SIGNING_ALLOWED=NO build`: **`** BUILD SUCCEEDED **`**

---

## 2026-12-05 3:32 AM ET — Bob check-in 3 (Fix 1 verified)
- 2:55 AM ET: Carbon quota was back. A test prompt through `agy` answered "ready". The Mac screen was locked (Gregg asleep), so the Antigravity IDE panel couldn't be typed into. Bob ran docs/CARBON-FIX-1.md through Antigravity's own CLI instead (same AI Pro sign-in, Gemini 4 Carbon Medium, API-key env vars stripped). Started 2:56 AM, finished 3:26 AM ET with SUCCESS, about 332k tokens. Log: ~/dev/porthole-ref/carbon-fix1.jsonl. Pre-fix copy of Handshake.swift: ~/dev/porthole-ref/Handshake.swift.pre-fix1.
- The IDE panel's queued "push it to my phone when done…" message has NOT run. The IDE conversation is still stopped at its 11:06 PM quota error, and the panel offers "Enable Overages", which must not be clicked (it's metered).
- Bob's independent verification (separate build dirs):
  - `swift test`: 20/20 pass (crypto 13, protocol 2, transport 5) — ~/dev/porthole-ref/verify-swift-test-3.log
  - loopback: LOOPBACK OK (pair 4.12 ms, reconnect 3.15 ms, 625 MB/s, p50 1.74 / p99 2.38 ms, 6 rekeys)
  - PortholeHost macOS: BUILD SUCCEEDED (3 warnings); Porthole iOS Simulator: BUILD SUCCEEDED (21 warnings) — verify-mac-3.log / verify-ios-3.log
- Security re-review:
  - ✅ The host no longer trusts `isManualPairing`. It's kept only as a UI hint (Handshake.swift:101-106) and the host never reads it. A first-time peer is put in `.awaitingHostApproval`, nothing is pinned (Handshake.swift:774-806), and pinning happens only in `confirmPendingPairing()` (Handshake.swift:812-833), with a 60 s expiry.
  - ✅ Every new pairing needs "Allow this device?" on the Mac, showing device name, fingerprint and the 6-digit SAS, with Don't Allow as the default (HostMenuPopoverView.swift:309-336, PortholeHostApp.swift PairingApprovalWindowManager). Capture, video, host state and input all stay blocked until approval (SessionController.swift:373-410, 457-459, 506-526). The 60 s countdown auto-rejects (SessionController.swift:427-455).
  - ✅ Tests cover it: a client claiming QR or manual mode isn't pinned or accepted until the host confirms, rejection leaves the peer unpinned, a timeout leaves it unpinned, and MockInputInjector sees zero input and no media before approval.
  - ✅ Tailscale-only is on by default: PortholeListener.swift:30 `tailscaleOnly: Bool = true`; SessionController.swift:107-109 registers default true. The "Allow connections from local Wi-Fi" toggle is off by default (HostMenuPopoverView.swift:240). Loopback is still allowed, and the demo passes.
  - ℹ️ Residual risk: the code check is still a plain HMAC rather than a password-based key exchange (PAKE), so an attacker sitting in the middle of a typed-address pairing can still work out the code. They can no longer get pinned without Gregg clicking Allow on the Mac, and the Mac's dialog shows the SAS, which won't match what his phone shows. Comparing the codes is what matters.
  - ℹ️ Debug builds only: if the Keychain isn't available, the trust store falls back to an unsigned JSON file at ~/Library/Application Support/PortholeHost/trusted-peers.json (SessionController.swift:112-118). Release builds turn this off.
  - ℹ️ With Tailscale-only on, Nearby (Bonjour) discovery on home Wi-Fi won't connect unless the Wi-Fi toggle is on. This is by design and documented in the UI copy and SPEC.
- Not yet done: install on physical iPhone (needs unlocked phone + Apple Developer team signing), real-hardware test of capture/input, Simulator screenshots.
