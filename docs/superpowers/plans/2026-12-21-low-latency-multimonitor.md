# Low-Latency Trackpad & Multi-Monitor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate mouse/trackpad lag via 120 Hz client cursor prediction, delta coalescing, and ballistic acceleration, and eliminate multi-monitor black screens via IOKit display wake, full-display capture with frame caching, smart display defaults/fallback, and live monitor switching on iPhone and Mac.

**Architecture:** Shared pure models and algorithms (`HostDisplayInfo`, `DisplaySelectionPolicy`, `TrackpadBallistics`, `CursorPredictor`, `CoalescingInputSender`, `LatestFrameQueue`) live in `PortholeKit` (`PortholeProtocol` and `PortholeTransport`) with full deterministic unit tests. `PortholeHost` adds `DisplayWakeController`, multi-display `CaptureService` with cached-frame re-emission and 650 ms unresponsive-display fallback, low-latency `EncoderService`/`CGEventInputInjector`, and a menu-bar display picker. `Porthole` (iOS) wires optimistic cursor tracking, coalesced ballistic trackpad input, cached `AVSampleBufferDisplayLayer` replay, smart double-tap zoom, and a `CommandBar` monitor switcher.

**Tech Stack:** Swift 6, SwiftUI, ScreenCaptureKit, VideoToolbox, AVFoundation, CoreGraphics, IOKit (`IOPMLib`), Network.framework, Swift Testing (`swift test`), XcodeGen / `xcodebuild` / `devicectl`.

**Spec:** `docs/superpowers/specs/2026-12-21-low-latency-multimonitor-design.md`

## Global Constraints
- Swift 6 strict concurrency, macOS 26.0 / iOS 26.0, zero third-party dependencies.
- Zero capture, display wake, video, host-state, or input injection before host pairing approval (`connection.isApproved == true`).
- Backward-compatible `Codable` decoding on `HostStateSnapshot` when older peers omit new fields.

## Review Focus
- Backward compatibility: decoding legacy `HostStateSnapshot` JSON without `displays` / `activeDisplayID` / `activeDisplayWidthPoints` must succeed with safe defaults (`1920×1080`, empty `displays`).
- Zero/negative/huge touch `dt` in `TrackpadBallistics.accelerate` must never produce `NaN`, `Infinity`, or runaway jumps.
- Click ordering under coalescing: a `mouseButton` click arriving immediately after coalesced `pointerMove` deltas must flush the accumulated move *before* the click so clicks never land at pre-glide coordinates.
- Keyframe preservation under backpressure: `LatestFrameQueue` must never drop `VideoFormatInfo`, and superseding an unsent IDR keyframe must trigger `onDroppedKeyframe` so P-frames never arrive without a reference frame.
- Disconnected/sleeping monitor fallback: if a saved `preferredDisplayID` is no longer in the connected display list (or fails to emit frames), `DisplaySelectionPolicy` must select a valid live fallback (preferring Built-in Retina / awake primary).

---

### Task 1: Protocol Messages, Multi-Display Policy, Trackpad Ballistics & Cursor Predictor (`PortholeProtocol`)

**Files:**
- Create: `Packages/PortholeKit/Sources/PortholeProtocol/DisplayAndCursorModels.swift`
- Modify: `Packages/PortholeKit/Sources/PortholeProtocol/Messages.swift`
- Test: `Packages/PortholeKit/Tests/PortholeProtocolTests/PortholeProtocolTests.swift`

**Interfaces:**
- Produces:
  - `HostDisplayInfo(displayID: UInt32, name: String, widthPoints: Int, heightPoints: Int, isMain: Bool, isBuiltIn: Bool, isAwake: Bool)`
  - `DisplaySelectionPolicy.chooseDisplay(available: [HostDisplayInfo], preferredID: UInt32?, activeWindowDisplayID: UInt32?) -> HostDisplayInfo?`
  - `DisplaySelectionPolicy.fallbackDisplay(afterUnresponsiveID: UInt32, available: [HostDisplayInfo]) -> HostDisplayInfo?`
  - `TrackpadSpeed: String, Codable, CaseIterable, Sendable` (`.slow`, `.standard`, `.fast`)
  - `TrackpadBallistics.accelerate(dx: Double, dy: Double, dtSeconds: Double, speed: TrackpadSpeed) -> (dx: Double, dy: Double)`
  - `CursorPredictor` (`moveLocal(dx:dy:at:)`, `setLocalAbsolute(x:y:at:)`, `beginGlide(at:)`, `endGlide(at:)`, `reconcileHostCursor(x:y:at:)`, `updateDisplaySize(widthPoints:heightPoints:)`)
  - `PortholeMessage.selectDisplay(displayID: UInt32)` and `PortholeMessage.cursorPosition(x: Double, y: Double)`
  - `HostStateSnapshot` extended with `displays: [HostDisplayInfo]`, `activeDisplayID: UInt32?`, `activeDisplayWidthPoints: Double`, `activeDisplayHeightPoints: Double`

- [ ] **Step 1: Write failing tests in `PortholeProtocolTests.swift`** covering round-trip of `.selectDisplay` / `.cursorPosition` / extended `HostStateSnapshot`, legacy JSON backward compatibility, `DisplaySelectionPolicy` priority + fallback, `TrackpadBallistics` precision vs flick + bad `dt` safety, and `CursorPredictor` glide holdoff vs post-settle reconciliation.
- [ ] **Step 2: Run `swift test` in `Packages/PortholeKit` and verify compilation/test failure (RED).**
- [ ] **Step 3: Implement `DisplayAndCursorModels.swift` and update `Messages.swift`.**
- [ ] **Step 4: Run `swift test` in `Packages/PortholeKit` and verify PASS (GREEN).**

---

### Task 2: Coalescing Input Sender & Non-Dropping Latest-Frame Queue (`PortholeTransport`)

**Files:**
- Create: `Packages/PortholeKit/Sources/PortholeTransport/CoalescingInputSender.swift`
- Create: `Packages/PortholeKit/Sources/PortholeTransport/LatestFrameQueue.swift`
- Test: `Packages/PortholeKit/Tests/PortholeTransportTests/PortholeTransportTests.swift`

**Interfaces:**
- Consumes: `PortholeMessage`, `VideoFormatInfo`, `VideoFramePacket`
- Produces:
  - `CoalescingInputSender(sendHandler: @Sendable @escaping (PortholeMessage) async throws -> Void)` with `enqueue(_ message: PortholeMessage)` and `shutdown()`
  - `LatestFrameQueue(onDroppedKeyframe: @Sendable @escaping () -> Void, sendHandler: @Sendable @escaping (PortholeMessage) async throws -> Void)` with `enqueueFormat(_ format: VideoFormatInfo)`, `enqueueFrame(_ frame: VideoFramePacket)`, and `shutdown()`

- [ ] **Step 1: Write failing tests in `PortholeTransportTests.swift`** verifying (a) 20 rapid `pointerMove` calls while 1 send is in flight coalesce into exact sum and flush **before** a subsequent `mouseButton` click, and (b) `LatestFrameQueue` preserves `VideoFormatInfo` in order, replaces superseded P-frames, and fires `onDroppedKeyframe` if an unsent IDR frame is superseded.
- [ ] **Step 2: Run `swift test` in `Packages/PortholeKit` and verify failure (RED).**
- [ ] **Step 3: Implement `CoalescingInputSender.swift` and `LatestFrameQueue.swift`.**
- [ ] **Step 4: Run `swift test` in `Packages/PortholeKit` and verify all tests PASS (GREEN).**

---

### Task 3: Mac Host Display Wake, Multi-Monitor Capture, Frame Re-Emission & Low-Latency Input (`PortholeHost`)

**Files:**
- Create: `Apps/PortholeHost/Services/DisplayWakeController.swift`
- Modify: `Apps/PortholeHost/Services/CaptureService.swift`
- Modify: `Apps/PortholeHost/Services/EncoderService.swift`
- Modify: `Apps/PortholeHost/Services/InputInjector.swift`
- Modify: `Apps/PortholeHost/Services/HostStatePublisher.swift`
- Modify: `Apps/PortholeHost/Services/SessionController.swift`
- Modify: `Apps/PortholeHost/Views/HostMenuPopoverView.swift`

- [ ] **Step 1: Implement `DisplayWakeController.swift`** using `IOPMAssertionDeclareUserActivity` + `IOPMAssertionCreateWithName` (`kIOPMAssertionTypePreventUserIdleDisplaySleep`), activated only after session approval and released on `endActiveSession`.
- [ ] **Step 2: Upgrade `CaptureService.swift` and `EncoderService.swift`** for full uncropped multi-display enumeration/selection, persisted preferred display (`nil` = Auto), 650 ms zero-frame fallback to Built-in Retina/next display, cached `CVPixelBuffer` immediate IDR re-encoding on `requestKeyframe()`, and hardware low-latency VideoToolbox flags.
- [ ] **Step 3: Upgrade `InputInjector.swift`, `HostStatePublisher.swift`, `SessionController.swift`, and `HostMenuPopoverView.swift`** for persistent `CGEventSource`, smooth sub-pixel pointer tracking + cursor centering on display switch, 30 Hz `.cursorPosition` updates when moving, `LatestFrameQueue`, off-MainActor approved input dispatch, `.selectDisplay` handling, and menu-bar Display picker.
- [ ] **Step 4: Regenerate Xcode project (`xcodegen generate`) and build `PortholeHost` via `xcodebuild` to verify zero errors.**

---

### Task 4: iOS Client Predicted 120 Hz Cursor, Ballistic Trackpad, Monitor Switcher & Smart Zoom (`Porthole`)

**Files:**
- Modify: `Apps/Porthole/Models/ClientPreferences.swift`
- Modify: `Apps/Porthole/Services/PracticeMacEngine.swift`
- Modify: `Apps/Porthole/Services/ClientAppModel.swift`
- Modify: `Apps/Porthole/Services/VideoDecoderService.swift`
- Modify: `Apps/Porthole/Views/RemoteScreenView.swift`
- Modify: `Apps/Porthole/Views/MacKeyboardSurface.swift`
- Modify: `Apps/Porthole/Views/CommandBar.swift`
- Modify: `Apps/Porthole/Views/SettingsSheet.swift`
- Modify: `Apps/project.yml` (bump `CFBundleVersion` to `"3"`)

- [ ] **Step 1: Wire `TrackpadSpeed` in `ClientPreferences.swift` & `SettingsSheet.swift`, and multi-display support in `PracticeMacEngine.swift`.**
- [ ] **Step 2: Wire `CoalescingInputSender`, `CursorPredictor`, `.cursorPosition`, `.selectDisplay`, and `latestDisplaySample` caching in `ClientAppModel.swift` & `VideoDecoderService.swift`.**
- [ ] **Step 3: Update `RemoteScreenView.swift`, `MacKeyboardSurface.swift`, and `CommandBar.swift`** for immediate cached sample replay on mount/layout change, 120 Hz predicted cursor rendering, double-tap `1.0× ↔ 2.2×` smart zoom, ballistic touch acceleration with zero Mouse-mode dead zone, and the live Monitor Switcher chip.
- [ ] **Step 4: Run full `swift test`, `porthole-loopback`, and `xcodebuild` for both `PortholeHost` (macOS) and `Porthole` (iOS).**

---

### Task 5: Code Review, Mac Host Install & iPhone Deployment

- [ ] **Step 1: Run independent review / verification across all changed files and test suites.**
- [ ] **Step 2: Build signed `PortholeHost`, update `/Applications/Porthole Host.app`, and relaunch it on Gregg's Mac.**
- [ ] **Step 3: Build signed `Porthole` for Gregg's connected iPhone and install/launch via `xcrun devicectl`.**
