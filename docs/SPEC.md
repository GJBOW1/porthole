# Porthole — Spec (v0.1, 2026-12-04)

Porthole is Gregg's own Mac remote-desktop app: an iPhone/iPad client that shows and drives a Mac, plus a small Mac menu-bar host. It matches the feature set, layout and feel of taco (Float Tech LLC, App Store id6831844861, Mac app 1.7.2) but uses its own name, icon, art and code, and replaces taco's classical crypto with a hybrid post-quantum channel.

Sources (read 2026-12-04, America/New_York): App Store listing (iTunes lookup, v1.7.2 notes, 6 iPhone + 6 iPad screenshots, 4.4★ from 5 ratings), taco.click home, /security, /iphone-duo (via Firecrawl), and the prior static DMG review at /workspace/taco-check (Info.plist/entitlements only; binary not decompiled). Nothing from taco's binary, art or copy is reused.

## 1. Product in one line
Your Mac on top, a Mac keyboard that is also a trackpad below. Pair once by QR, connect over Wi-Fi or your tailnet, encrypted end to end with post-quantum keys.

## 2. Screen-by-screen (iPhone / iPad client)

### 2.1 Home (device list)
- Title "Porthole". List of paired Macs: name, status dot (Online on Wi-Fi / Online on Tailscale / Offline), last connected. Tap to connect.
- Macs on the same Wi-Fi appear by themselves (Bonjour `_porthole._tcp`), shown under "Nearby" with an "Pair" action.
- "+" toolbar button: Scan QR (primary), or Enter address (MagicDNS name / 100.x / LAN IP) + 6-digit code.
- "Practice Mac" row: a built-in pretend Mac so the keyboard/trackpad can be tried with no Mac (also powers Simulator screenshots).
- Empty state: one sentence + "Scan the code on your Mac" button.
- Settings (gear): keyboard layout (Mac / iOS), input mode default (Auto / Mouse / Keyboard), quality (Auto / Low / Medium / High), text size (Larger / Default / More space), haptics, Face ID to open, "Forget this Mac".

### 2.2 Session (the main surface)
Layout top→bottom, same on iPhone (portrait), iPad, and iPhone Duo folded (top half = screen, bottom half = keys):
1. **Mac screen** — edge to edge, aspect-fit, pinch to zoom up to 5×, pan when zoomed. Local cursor overlay drawn from host cursor position.
2. **Command bar** ("hinge bar") — traffic-light buttons acting on the front window (close ⌘W, minimize ⌘M, full screen ⌃⌘F), then app/window chips (front app's windows, recent apps), Spotlight (⌘Space), Mission Control, user shortcut buttons (per-app or global), mode picker (Auto / Mouse / Keyboard / iOS keyboard 🌐), settings, disconnect.
3. **Fused keyboard + trackpad** — full Mac layout: number row, tab, caps, return, shifts, fn, ⌃ ⌥ ⌘ both sides, esc, arrows; "123" layer on iPhone widths. Behaviour:
   - Tap a key → types (key pop + light haptic). Tap with no key travel after a swipe → click where pointer is.
   - Slide a finger → pointer moves (keys fade to a trackpad look while moving).
   - Touch-hold-move → drag (haptic bump on pickup).
   - Two fingers → scroll; two-finger tap → right click.
   - Modifiers latch (tap ⌘ then C = ⌘C), double-tap locks.
   - Mic key (green): tap = hands-free dictation, hold = push-to-talk; on-device only (`requiresOnDeviceRecognition = true`), text is sent as Unicode text events.
4. **Hide keyboard**: swipe down on the keys or the ⌄ button → full-screen Mac with touch mode (tap = click, drag = drag, two-finger = scroll).

### 2.3 Fold-aware layout (iPhone Duo)
- Folded "laptop" posture: screen above the fold, keys + command bar below, nothing crosses the hinge. Detect via the scene's display/hinge geometry when the OS exposes it; fallback heuristic: aspect ratio ≥ 0.8 and two-pane safe area → split at the fold midline. Regular iPhone/iPad: same stack, split ~55/45 (iPad 65/35).
- Unfolded flat / closed / rotated: same layout, reflows live with no session drop.

### 2.4 Pairing / connect sheet
- Scan QR (VisionKit DataScanner). QR payload `porthole://pair?h=<host>&p=<port>&f=<fingerprint>#c=<one-time code>`.
- Manual: host + 6-digit code, then a Short Authentication String (SAS, 6 digits) shown on both screens to compare before trust is saved.
- Errors are plain: "This isn't the Mac you paired with" (fingerprint mismatch), "Code expired", "Mac is asleep or off Tailscale".

### 2.5 Shortcut editor
- "New button": press the shortcut on the Porthole keyboard (e.g. ⇧⌘4), pick an SF Symbol, choose "Every app" or one app. Two steps, done.

## 3. Mac host (menu-bar app)
- Menu-bar icon only (LSUIElement). Popover: status ("Ready on Wi-Fi and Tailscale" / "1 iPhone connected"), Pair new device (shows QR + 6-digit code, 10-minute expiry), paired devices (revoke), Open at Login toggle (SMAppService.mainApp), Privacy curtain toggle, Lock Mac when session ends, Quality cap, Quit.
- Permissions onboarding (first run, one card per permission, with "Open Settings" and live re-check): Screen Recording (CGPreflightScreenCaptureAccess / CGRequestScreenCaptureAccess), Accessibility (AXIsProcessTrustedWithOptions), Local Network (Bonjour prompt). Microphone not needed.
- Streams the main display (MVP) with ScreenCaptureKit; injects input with CGEvent; reports cursor position and front-app/window list for the command bar.
- Disconnect safety: 15 s without a heartbeat → end session, drop curtain, restore display.

## 4. Parity table

| taco feature | Porthole MVP | Later |
|---|---|---|
| Mac screen + fused keyboard/trackpad, one surface | ✅ | — |
| Tap/swipe/hold-drag/two-finger scroll/right-click/pinch 5× | ✅ | — |
| Mac layout with ⌘⌥⌃ fn esc arrows; iOS keyboard option | ✅ Mac layout; iOS keyboard via system keyboard | — |
| Mode picker Auto / Mouse / Keyboard | ✅ | — |
| Command bar: traffic lights, Spotlight, Mission Control | ✅ | — |
| Live window chips + recent apps (host-supplied list) | ⚠️ front app + running apps list | Live window thumbnails |
| Custom shortcut buttons (global / per-app) | ✅ global + per-app | Curated per-app presets |
| On-device dictation (tap/hold mic) | ✅ | — |
| Bonjour auto-discovery on Wi-Fi | ✅ | — |
| QR pairing with key pin; manual address + code | ✅ (+ SAS compare) | — |
| Reach Mac anywhere via Tailscale | ✅ (primary remote path) | — |
| Built-in internet relay (taco's signal server + Cloudflare TURN) | ❌ by design (Tailscale replaces it; no third-party server) | Optional DERP-only is already Tailscale's |
| "Screen the shape of your phone" (virtual display + text scaling + window stretch, restore on disconnect) | ⚠️ aspect-matched capture crop + zoom | Virtual display needs private CGVirtualDisplay API → phase 2, documented risk |
| Mac audio to phone, mute Mac speakers | ❌ | ScreenCaptureKit audio + AAC/Opus |
| Remote unlock with password, Privacy curtain, lock on end | ⚠️ curtain + lock-on-end | Remote unlock (password inside PQ channel, Keychain WhenUnlockedThisDeviceOnly) |
| Practice Mac (demo, no Mac) | ✅ | — |
| iPhone Duo folded laptop layout | ✅ (geometry + heuristic) | Real device tuning |
| iPad portrait/landscape | ✅ | — |
| Feedback composer, toasts, update notice, Sparkle | ❌ not needed for a personal build | — |
| License / trial / Keychain license | ❌ not needed | — |
| Encryption | **Hybrid PQ** (X-Wing = ML-KEM-768 + X25519; ML-DSA-65 + Ed25519 identities; AES-256-GCM) vs taco's Noise_XX_25519_AESGCM_SHA256 (classical only) | — |

## 5. Architecture

```
iPhone/iPad (Porthole)                         Mac (Porthole Host, menu bar)
┌──────────────────────────┐                  ┌──────────────────────────────┐
│ SwiftUI screens          │                  │ SwiftUI MenuBarExtra + setup │
│ RemoteView (AVSampleBuf- │  PQ channel      │ CaptureService (SCStream)    │
│  ferDisplayLayer)        │◀── video ────────│ EncoderService (VT HEVC LL)  │
│ Decoder (VTDecompression)│                  │                              │
│ InputSurface (keys+pad)  │─── input ───────▶│ InputInjector (CGEvent)      │
│ Dictation (Speech, local)│                  │ Pairing/TrustStore (Keychain)│
└────────────┬─────────────┘                  └──────────────┬───────────────┘
             │      PortholeKit (shared Swift package)        │
             │  PortholeCrypto: identity, handshake, records  │
             │  PortholeProtocol: messages, framing           │
             │  PortholeTransport: NWConnection/NWListener    │
             └────────── TCP :47800 over Wi-Fi or Tailscale (WireGuard) ──┘
```
- Swift 6, SwiftUI, iOS/iPadOS 26+, macOS 26+ (CryptoKit PQ APIs need 26). No third-party dependencies.
- Repo layout: `Packages/PortholeKit` (SwiftPM, unit tests), `Apps/project.yml` (XcodeGen) → `PortholeHost` (macOS) and `Porthole` (iOS), `Tools/porthole-loopback` (CLI end-to-end test), `docs/`.
- Discovery: NWListener advertises `_porthole._tcp` when local Wi-Fi connections are enabled; client NWBrowser. Remote: client dials the Mac's MagicDNS name (e.g. `my-mac.example.ts.net:47800`). Tailscale-only filtering (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, and loopback) is ON by default; "Allow connections from local Wi-Fi" is off by default.
- Video: SCStream (BGRA→420v, ≤60 fps, `queueDepth` 3, shows cursor off — cursor sent as position) → VTCompressionSession HEVC (H.264 fallback), RealTime, no frame reordering, `EnableLowLatencyRateControl`, keyframe every 2 s and on request, bitrate Low 3 / Medium 8 / High 16 Mbps, Auto adapts to RTT/queue. Client: VTDecompressionSession → CMSampleBuffer → AVSampleBufferDisplayLayer.
- Input: pointer move (relative + absolute), buttons, scroll (pixel deltas), key down/up by macOS virtual keycode + modifier flags, Unicode text insertion (dictation, iOS keyboard). Injected with `CGEvent.post(tap: .cghidEventTap)`.
- Control messages are small Codable structs; video frames are binary records. All of it inside the PQ channel.

## 6. Security design

### 6.1 Layers
1. **Tailscale (WireGuard)**: reachability, NAT traversal, device ACLs. Its key exchange is X25519 (classical) — good today, not quantum-safe.
2. **Porthole channel (inside the TCP stream)**: hybrid post-quantum, end to end between the two devices, independent of Tailscale or the LAN. This is the layer we trust.
3. **TLS 1.3 X25519MLKEM768**: applies only to ordinary HTTPS the apps might make (none in the MVP — there is no Porthole server). Apple's networking stack on iOS/macOS 26 negotiates X25519MLKEM768 by default; we don't disable it.

### 6.2 Identities and pairing
- Each device has a long-term **hybrid signing identity**: ML-DSA-65 (CryptoKit `MLDSA65`, Secure Enclave–backed when available) + Ed25519 (`Curve25519.Signing`). A signature is valid only if both verify.
- Stored in Keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, non-synchronizing.
- **Fingerprint** = first 16 bytes of SHA-256("porthole-id-v1" ‖ mldsaPub ‖ ed25519Pub), shown in groups of 4 base32 chars.
- QR pairing: the QR carries host address, port, host fingerprint, and a one-time 6-digit code (10-minute expiry, 5 tries, single use). The phone checks the host's fingerprint before revealing anything about itself, then displays "Confirm on your Mac" with the 6-digit **SAS** until the Mac approves.
- Manual pairing: address + code, then both screens show a 6-digit **SAS** derived from the handshake transcript; trust is saved only after the user confirms the SAS on the client AND approves the device on the Mac.
- Host approval required for every new device: the Mac never trusts a client's self-reported pairing mode (QR vs manual). Every first-time (unpinned) pairing requires explicit approval on the Mac — confirming the 6-digit SAS or clicking "Allow this device?" (default button = Don't Allow, showing device name and fingerprint, 60-second timeout) — before the peer is pinned and before any capture, video, host state, or input injection begins.
- After pairing, each side pins the other's public keys. Pinned reconnects need no code or prompt; a different key = hard stop.

### 6.3 Handshake (Porthole Wire v1)
Framing: 4-byte big-endian length + payload, max 4 MiB.
1. **ClientHello** `{ "PH1", version=1, clientRandom[32], ekPub = X-Wing (XWingMLKEM768X25519) one-time public key }`
2. **HostHello** `{ hostRandom[32], ct = X-Wing encapsulation to ekPub, hostIdentity (mldsaPub, edPub), sig = HybridSign(host, th2) }` where `th2 = SHA-384(ClientHello ‖ HostHello-without-sig)`.
   Client verifies sig and fingerprint (pinned or from QR) → `ss = X-Wing decapsulate(ct)`.
3. Key schedule: `HKDF<SHA384>(ikm: ss, salt: th2, info: "porthole-v1 keys", 128 B)` → `k_c2s`, `k_s2c`, `k_confirm`, `k_sas`. SAS = 6 digits from HKDF(k_sas, "sas").
4. **ClientAuth** (first encrypted record, c2s): `{ clientIdentity, sig = HybridSign(client, SHA-384(th2 ‖ "client-auth")), pairingProof? = HMAC-SHA256(HKDF(code), th2), deviceName }`.
   Host accepts immediately if client keys are already pinned; if unpinned and the pairing proof matches a live code, host defers pinning and gates all media/state/input until the user explicitly approves the new device on the Mac (60 s timeout). Otherwise closes.
5. **HostFinished** (first s2c record): `{ accepted, sessionParams }`. Both sides check `confirm = HMAC(k_confirm, th2)`.
- Forward secrecy: the X-Wing key is one-time per session and erased after decapsulation; long-term keys only sign.
- X-Wing is a hybrid KEM: it stays secure if *either* ML-KEM-768 or X25519 holds.

### 6.4 Records
- AES-256-GCM (Apple silicon hardware), per-direction keys, nonce = 4 zero bytes ‖ 64-bit big-endian counter, AAD = record type ‖ counter. Counter must be exactly the next value (TCP is ordered) — replays, reorders and drops are fatal.
- **Rekey** every 2^20 records or 5 minutes per direction: `k' = HKDF(k, "porthole-v1 rekey")`, signalled by a Rekey record; old key zeroed.
- Heartbeat every 2 s; 15 s silence ends the session.

### 6.5 Threat model (plain English)
| Threat | What stops it |
|---|---|
| Someone records your traffic today and decrypts it with a quantum computer later ("harvest now, decrypt later") | ML-KEM-768 inside X-Wing; Tailscale alone would not stop this |
| A stranger on café Wi-Fi or your LAN | Tailscale-only filter is ON by default (local Wi-Fi off unless explicitly enabled) + Porthole PQ channel; unpaired devices get nothing |
| A device someone sneaks onto your tailnet (or a compromised Tailscale control server) | Pinned keys: Porthole refuses any device you didn't pair, regardless of tailnet membership |
| Man-in-the-middle during first pairing | Every new device requires explicit approval on the Mac (6-digit SAS + device name + fingerprint, default = Don't Allow, 60 s timeout; client mode claims are never trusted), plus QR host-fingerprint verification or manual client SAS comparison |
| Pairing-code guessing | 6 digits, single use, 10 minutes, 5 tries, then the code dies |
| Replayed or tampered packets | AEAD with strict counters |
| Stolen phone | Keychain this-device-only keys; optional Face ID to open; revoke from Mac menu |
| Malware already on your Mac | Out of scope — it has the same powers Porthole does |
| Porthole itself (Screen Recording + Accessibility are powerful) | No server, no telemetry, logs never contain screen, keys or clipboard; you can revoke both permissions any time |

### 6.6 Trade-offs
- Bigger handshake (X-Wing pk 1216 B + ct 1120 B, ML-DSA-65 sig 3309 B) — one-time per connect, ~6 KB, under a few ms.
- No built-in internet relay: away from home needs Tailscale on both devices. That's a feature (no third-party server), and Tailscale's DERP relays carry only already-encrypted bytes.
- "Phone-shaped Mac screen" (taco's virtual display) needs a private API; MVP crops and zooms instead.

## 7. Design rules
Apple design principles + HIG: one focal thing per screen; system fonts, SF Symbols, materials; dark keyboard deck with concentric radii; no decorative gradients; Dynamic Type for chrome (not the keys); clear one-line errors; haptics that mean something. Own name (Porthole), own icon (a round window on a deep-blue squircle), no taco art or copy.
