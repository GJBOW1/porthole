# Low-Latency Trackpad & Multi-Monitor Support — Design

Date: 2026-12-21

## Intent & Why
Porthole is Gregg's iPhone/iPad remote desktop for his MacBook Pro (connected to two external monitors: **LG Ultra HD** and **Odyssey G5**). Two real-hardware friction points currently hurt everyday use:
1. **Black screen / wrong default display on connect:** Idle displays sleep (`CGDisplayIsAsleep == true`), `SessionController` never wakes displays, `CaptureService` center-crops 53% off widescreen displays in portrait and lacks any monitor picker or fallback when an external monitor is off/idle, `SessionController`'s `AsyncStream.bufferingNewest(8)` can drop `VideoFormatInfo`/IDR frames, and `RemoteScreenView` drops the initial decoded frame if it arrives before the `UIView` mounts on a static desktop.
2. **Laggy mouse response:** `CaptureService` hides the hardware cursor while `HostStatePublisher` polls cursor position at 5 Hz (200 ms) behind video frames, iPhone waits for the round-trip instead of moving the cursor locally on touch, every `touchesMoved` spawns an uncoalesced `Task` over `AsyncSerializer`, and `MacKeyboardSurface` uses a flat `1.65×` gain with a 9 pt dead zone.

## Goals, Non-Goals & Anti-Goals
- **Goals:**
  - Instant (~0 ms perceived) cursor response on iPhone/iPad with macOS-style ballistic acceleration, delta coalescing, and configurable trackpad speed.
  - Never open to a black screen: wake displays on connect, cache and re-emit frames across static desktops and view transitions, stream full uncropped displays with smart double-tap zoom, default intelligently across multi-monitor setups, and provide a live **Monitor Switcher** on both iPhone (`CommandBar`) and Mac (`HostMenuPopoverView`).
  - Install the updated `Porthole Host.app` on this Mac and deploy the updated `Porthole` app to Gregg's iPhone.
- **Non-Goals:** Private `CGVirtualDisplay` phone-shaped virtual displays or separate UDP media/input channels.
- **Anti-Goals:** Breaking post-quantum security gating (zero capture, display wake, or input injection before host pairing approval), cursor rubber-banding backward mid-swipe, or cropping away the left/right edges of widescreen monitors so menus/windows become unreachable.

## Constraints
- Swift 6 strict concurrency, macOS 26 / iOS 26, zero third-party dependencies.
- Backward-compatible `Codable` defaults on `HostStateSnapshot` so existing tests and protocol peers decode cleanly.

## Approaches Considered
1. **Picked — Client-predicted 120 Hz cursor + coalesced ballistic input + full multi-monitor pipeline:** Move local cursor immediately on touch using real active-display point bounds, coalesce pointer/scroll deltas while a send is in flight, add ballistic acceleration + Trackpad Speed setting, reconcile smoothly with 30 Hz host cursor updates during motion, wake displays via IOKit, stream full uncropped monitor with frame caching + non-dropping format/IDR queue, and add live monitor switching + smart remembered defaults.
2. **Hardware cursor burned into video (`showsCursor = true`) + display picker:** Simpler, but every mouse move still lags by network + HEVC encode/decode round-trip (40–90 ms) and blurs in motion.
3. **Separate UDP datagram channel for mouse/cursor:** Requires a second post-quantum datagram cipher layer and extra Tailscale port plumbing for no perceptible gain over local cursor prediction + coalesced `TCP_NODELAY`.

## Design

### 1. Multi-Monitor Selection, Display Wake & Never-Black Pipeline (Gregg's requirement: smart primary default + live monitor switching; builder calls noted)
- **Display Wake (`DisplayWakeController` — builder call):** While an approved session is active, declare local user activity via `IOPMAssertionDeclareUserActivity` on connect/switch and hold a `kIOPMAssertionTypePreventUserIdleDisplaySleep` IOKit assertion (released cleanly on `endActiveSession`).
- **Display Inventory & Smart Default (`CaptureService` + `HostStateSnapshot`):**
  - Publish `[HostDisplayInfo]` (`displayID`, `name` from `NSScreen.localizedName`, `widthPoints`, `heightPoints`, `isMain`, `isBuiltIn`) plus `activeDisplayID` in `HostStateSnapshot`.
  - Default order (builder call): (1) user's remembered preferred display ID if currently online, (2) display containing the frontmost active app window or cursor if awake, (3) `CGMainDisplayID()` (`NSScreen.main`), (4) `Built-in Retina Display`. If the chosen external display produces no frame within 600 ms after wake, automatically fall back to the next live display (preferring Built-in Retina).
- **Live Monitor Switcher:**
  - Add `.selectDisplay(displayID: UInt32)` to `PortholeMessage`.
  - **iPhone `CommandBar`:** Show a monitor picker menu chip whenever `displays.count > 1` (e.g. `LG Ultra HD`, `Built-in Retina Display`, `Odyssey G5`, checkmark on active), switching `SCStream` live, persisting the choice, centering the cursor on the new display, and forcing an immediate IDR keyframe. (Practice Mac exposes 2 virtual displays so the switcher works in Simulator/tests too.)
  - **Mac `HostMenuPopoverView`:** Add a "Display" picker (`Auto` or any connected monitor) so the default can also be chosen from the Mac menu bar.
- **Full Uncropped Display & Double-Tap Smart Zoom (builder call):**
  - Capture the full selected display (`sourceRect = full display bounds`) so widescreen monitors are never side-cropped in portrait; double-tap in `RemoteScreenView` toggles `1.0× ↔ 2.2×` zoom centered on the tap/cursor (or resets to `1.0×` whenever already zoomed).
- **Zero-Black-Screen Frame Delivery (builder call):**
  - Cache the latest `CVPixelBuffer` in `CaptureService`/`EncoderService` so `requestKeyframe()` immediately re-encodes an IDR frame + `VideoFormatInfo` even when a desktop is 100% static (`SCStream` idle).
  - Replace `SessionController`'s `AsyncStream.bufferingNewest(8)` with a frame transmitter that **never** drops `VideoFormatInfo`, drops only superseded queued video frames (keeping latency to ≤1 frame in queue), and triggers a fresh keyframe if an IDR frame is ever superseded.
  - Cache `latestDisplaySample` in `ActiveClientSession` and enqueue directly to `AVSampleBufferDisplayLayer.sampleBufferRenderer` upon `makeUIView`/`updateUIView` so late-mounting or toggling keyboard visibility renders immediately without waiting for the next Mac pixel change.

### 2. Instant Trackpad & Cursor Responsiveness (builder calls)
- **Optimistic 120 Hz Local Cursor (`ActiveClientSession` + `RemoteScreenView`):**
  - Maintain `predictedCursorX` / `predictedCursorY` updated synchronously on touch move using `(dx / activeDisplayWidthPoints, dy / activeDisplayHeightPoints)`. Ignore stale inbound host cursor echoes while a local finger glide is active (and for 120 ms after glide ends), then smoothly adopt host cursor updates (30 Hz while cursor moves on Mac, 5 Hz when idle).
- **Coalesced Input Sender (`ActiveClientSession`):**
  - Accumulate `pointerMove(dx, dy)` and `scroll(dx, dy)` deltas in a coalescing sender loop: while one TCP send is in flight, incoming touch deltas sum into a single pending delta flushed immediately when the previous send completes—eliminating `Task` backlog and post-swipe cursor drift. Discrete events (clicks, keys) flush any pending pointer delta first so click coordinates are exact.
- **Ballistic Acceleration & Sensitivity (`MacKeyboardSurface` + `ClientSettings`):**
  - Add a macOS-like velocity acceleration curve (`gain` scaling smoothly from `1.05×` for slow precision up to `3.6×` on fast flicks, multiplied by a user-adjustable **Trackpad Speed** setting in `SettingsSheet`: Slow / Default / Fast).
  - In `.mouse` mode, begin pointer movement immediately with zero dead zone and no typing delay; in `.auto` mode, tighten slide threshold from `9 pt` to `5.5 pt` without discarding initial direction feel.
- **Low-Overhead Host Injection & Encoding:**
  - Reuse a persistent `CGEventSource` in `CGEventInputInjector`, track sub-pixel pointer position internally (syncing external physical mouse movement cleanly), dispatch approved input off `@MainActor` directly on receive, and set `kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality` and `MaxFrameDelayCount = 0` on `EncoderService`.

## Left to the Builder
- Exact ballistic curve constants, `HostDisplayInfo` SF Symbols (`laptopcomputer` vs `display`), unit/integration tests for delta coalescing, multi-monitor selection, and static-frame keyframe re-emission, plus rebuilding `/Applications/Porthole Host.app` and deploying `Porthole` to Gregg's iPhone via `xcodebuild` / `xcrun devicectl`.
