<p align="center">
  <img src="docs/assets/porthole-banner.svg" alt="Porthole — Post-Quantum Mac Remote Desktop for iPhone and iPad" width="100%" />
</p>

# Porthole

**Porthole** is a native Swift 6 remote-desktop client for iPhone and iPad paired with a lightweight macOS menu-bar host. It puts your live Mac display on top and a fused full Mac keyboard + multi-touch trackpad below, encrypted end-to-end with a hybrid post-quantum channel over Tailscale or local Wi-Fi—with zero relay servers and zero third-party dependencies.

---

## Highlights (`v0.2.0`)

### Instant 120 Hz Trackpad & Fused Mac Keyboard
- **One Surface for Typing and Pointing:** Full Mac key layout (`esc`, number row, `tab`, `caps`, `shift`, `fn`, `⌃`, `⌥`, `⌘` on both sides, arrow cluster, and narrow-width `123` layer). Tap a key to type with key-pop feedback and haptics; glide a finger anywhere across the deck to fade the keys into a multi-touch trackpad.
- **Zero-Lag Cursor Feel:** Client-side **120 Hz cursor prediction** updates the pointer synchronously on touch while **coalesced input deltas** and **30 Hz active host cursor reconciliation** keep motion smooth without `Task` backlog or post-swipe drift.
- **Ballistic Acceleration:** macOS-style velocity gain curve (`1.05×` fine precision up to `3.6×` fast flicks) with configurable **Trackpad Speed** (`Slow`, `Default`, `Fast`).
- **Full Trackpad Gestures & Dictation:** Tap-after-glide left-click, touch-hold-move drag, two-finger scroll, two-finger tap right-click, latching and double-tap-locked modifiers, custom global or per-app shortcut chips, and on-device speech dictation (`SFSpeechRecognizer` with `requiresOnDeviceRecognition = true`).

### Multi-Monitor Support & App-Pill Monitor Follow
- **Never Opens to a Black Screen:** Automatically declares local user activity via IOKit (`IOPMAssertionDeclareUserActivity`) upon session approval to wake sleeping displays, caches the latest `CVImageBuffer` so static desktops immediately re-emit an IDR keyframe, and falls back to the Built-in Retina display within `650 ms` if an external display is powered off.
- **Full Uncropped HEVC Streaming:** Captures the full selected display via `ScreenCaptureKit` (`420v`, up to 60 fps) and encodes low-latency real-time HEVC via `VideoToolbox` (with H.264 fallback). Supports `2.2×` double-tap smart zoom and up to `5×` pinch-to-zoom.
- **Live Monitor Switcher:** Switch between connected displays live from the iPhone/iPad Command Bar or select a preferred display (`Auto` or any monitor) from the Mac menu-bar popover.
- **App-Pill Automatic Monitor Follow:** Tapping any running app pill in the Command Bar resolves which physical monitor currently hosts that app's window, switches Porthole to that monitor immediately, unhides/activates the app, and places the pointer inside the window.

### Hybrid Post-Quantum End-to-End Security (`Porthole Wire v1`)
- **Hybrid Post-Quantum Key Exchange:** Ephemeral one-time **X-Wing** (`ML-KEM-768` + `X25519` via CryptoKit `XWingMLKEM768X25519`) consumed immediately upon decapsulation for forward secrecy, expanded via `HKDF-SHA384`.
- **Hybrid Device Identities:** Long-term **ML-DSA-65** (Secure Enclave–backed when available) + **Ed25519** signing identities stored in Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, non-synchronizing). Every handshake signature requires **both** post-quantum and classical verification to pass.
- **Authenticated Record Layer:** Directional **AES-256-GCM** with strict monotonic 64-bit counters, `AAD = recordType || counter`, and automatic mid-stream rekeying every `2^20` records or `5 minutes` (with old key material scrubbed via `memset_s`).
- **Mandatory Mac Approval & Tailscale-Only Default:** Every first-time pairing requires explicit `"Allow this device?"` confirmation and 6-digit Short Authentication String (SAS) verification on the Mac before trust is pinned or any screen capture/input begins. Inbound connections default to **Tailscale-only** (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, and loopback), with an explicit opt-in toggle for local Wi-Fi Bonjour (`_porthole._tcp`) discovery and automatic client reconnect fallback to your saved host address.

### Fold-Aware Layout, Privacy & Practice Mac
- **Adaptive Split Posture:** Automatically adapts screen/keyboard proportions across iPhone (`55/45`), iPad (`65/35`), foldable near-square postures (`50/50` midline split with no controls crossing the fold), and collapsible full-screen touch mode.
- **Host Privacy Controls:** Optional **Privacy Curtain** (blacks out physical monitors while streaming, excluded from `ScreenCaptureKit`), **Lock Mac When Session Ends**, **15-second heartbeat watchdog**, and optional **Face ID** lock on iOS.
- **Practice Mac:** Built-in offline multi-display simulated Mac desktop so you can test the fused keyboard, trackpad, and monitor switcher without connecting to a host.

---

## Architecture

```text
iPhone / iPad (Porthole)                         Mac (Porthole Host — menu bar)
┌────────────────────────────┐                   ┌──────────────────────────────┐
│ SwiftUI Session & Home     │                   │ SwiftUI MenuBarExtra + Setup │
│ RemoteScreenView (AVSBDL)  │   Porthole Wire   │ CaptureService (SCStream)    │
│ VideoDecoder (VideoToolbox)│◀──── HEVC video ──│ EncoderService (VT HEVC LL)  │
│ MacKeyboardSurface (120Hz) │───── HID input ──▶│ InputInjector (CGEvent)      │
│ SpeechDictation (On-Device)│◀──── HostState ───│ DisplayWake + AppResolver    │
└──────────────┬─────────────┘                   └──────────────┬───────────────┘
               │         PortholeKit (Swift 6 Package)          │
               │   PortholeCrypto: X-Wing, ML-DSA-65 + Ed25519  │
               │   PortholeProtocol: Framing, Messages, Policy  │
               │   PortholeTransport: NWListener / NWConnection │
               └───────── TCP :47800 over Tailscale or Wi-Fi ───┘
```

---

## Repository Structure

```text
Packages/PortholeKit/           Shared SwiftPM package (zero external dependencies)
  Sources/PortholeCrypto/       X-Wing KEM, ML-DSA-65 + Ed25519 identities, Wire v1 handshake, AES-GCM records
  Sources/PortholeProtocol/     Length-prefixed framing, control/video codecs, display & cursor models
  Sources/PortholeTransport/    Network.framework sockets, Tailscale filter, Bonjour, coalescing queues
  Tests/                        Swift Testing suites (crypto, protocol, and live TCP loopback)

Apps/
  project.yml                   XcodeGen specification for macOS and iOS targets
  PortholeHost/                 macOS menu-bar host app
  Porthole/                     iOS / iPadOS client app

Tools/
  porthole-loopback/            CLI end-to-end handshake, throughput, and rekey benchmark
  generate-app-icon.swift       Procedural CoreGraphics icon generator for iOS and macOS asset catalogs

docs/
  SPEC.md                       Product and Porthole Wire v1 cryptographic specification
```

---

## Requirements

- **OS:** macOS 26.0+ and iOS / iPadOS 26.0+ (required for native Apple CryptoKit post-quantum primitives `XWingMLKEM768X25519` and `MLDSA65`)
- **Toolchain:** Xcode 26+ with Swift 6
- **Remote Networking (Recommended):** [Tailscale](https://tailscale.com) signed into your tailnet on both Mac and iPhone/iPad (no port forwarding or third-party relays required)
- **Project Generation (Optional):** [`xcodegen`](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) when modifying `Apps/project.yml`

---

## Testing & Building

### 1. Run Unit & Loopback Tests

```bash
swift test -c release --package-path Packages/PortholeKit
```

### 2. Run the End-to-End Loopback Benchmark

Pairs a local host and client over `127.0.0.1`, reconnects using pinned hybrid keys, and streams 300 synthetic frames + 1,000 input events across multiple live mid-stream rekeys:

```bash
swift run --package-path Tools/porthole-loopback porthole-loopback
```

Pass `--real-frame` (when Screen Recording is already granted to your terminal) to capture one real `ScreenCaptureKit` frame, encode/decode HEVC across the post-quantum channel, and verify pixel output.

### 3. Build macOS Host & iOS Client

For unsigned verification builds:

```bash
xcodebuild -project Apps/Porthole.xcodeproj \
  -scheme PortholeHost \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project Apps/Porthole.xcodeproj \
  -scheme Porthole \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

For real hardware deployment:
1. Update `DEVELOPMENT_TEAM` and `bundleIdPrefix` in `Apps/project.yml` to match your Apple Developer account, then run `xcodegen generate` inside `Apps/` (or select your team under **Signing & Capabilities** in `Apps/Porthole.xcodeproj`).
2. Build and copy `Porthole Host.app` to `/Applications` on your Mac.
3. Build and run the `Porthole` scheme on your connected iPhone or iPad.

---

## Pairing & First Session

1. **Grant macOS Permissions:** Launch **Porthole Host** on your Mac. Use the onboarding cards to grant **Screen Recording**, **Accessibility**, and **Local Network** permissions in **System Settings → Privacy & Security**.
2. **Start Pairing on Mac:** Click the Porthole icon in the macOS menu bar and select **Pair New Device**. A one-time QR code and 6-digit pairing code (valid for 10 minutes) will appear.
   - By default, **Porthole Host** accepts connections only from your Tailscale network (e.g., `my-mac.example.ts.net` or your `100.x.y.z` Tailscale IPv4 address).
   - To pair or discover over home Wi-Fi via Bonjour (`_porthole._tcp`), enable **Allow connections from local Wi-Fi** in the menu-bar popover.
3. **Connect from iPhone / iPad:** Open **Porthole**, tap **+**, and scan the QR code (or choose **Enter Address** to type your Mac's Tailscale MagicDNS hostname/IP and 6-digit code).
4. **Confirm on Mac:** Verify that the 6-digit Short Authentication String (SAS) matches on both screens and click **Allow** in the Mac confirmation prompt. Future connections authenticate automatically using pinned hybrid post-quantum keys.
