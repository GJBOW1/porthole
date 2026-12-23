import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import PortholeCrypto
import PortholeProtocol
import ScreenCaptureKit
import Synchronization

public struct CapturedFrameSample: @unchecked Sendable {
    public let sampleBuffer: CMSampleBuffer
}

private actor CaptureOperationGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        if busy {
            await withCheckedContinuation { cont in
                waiters.append(cont)
            }
        }
        busy = true
        defer {
            if waiters.isEmpty {
                busy = false
            } else {
                let next = waiters.removeFirst()
                next.resume()
            }
        }
        return try await operation()
    }
}

/// Streams a selected Mac display using ScreenCaptureKit (`420v`, up to 60 fps, cursor hidden),
/// capturing the full uncropped screen, excluding privacy-curtain windows, supporting live multi-monitor switching,
/// and automatically falling back to Built-in Retina / another live screen if an external display emits zero frames.
public final class CaptureService: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct RuntimeState: @unchecked Sendable {
        var stream: SCStream?
        var activeDisplay: SCDisplay?
        var excludedWindowIDs: Set<CGWindowID> = []
        var fallbackWatchdogTask: Task<Void, Never>?
    }

    private let callbackQueue = DispatchQueue(label: "com.greggbowen.porthole.capture", qos: .userInteractive)
    private let operationGate = CaptureOperationGate()
    private let runtimeBox = LockedBox(RuntimeState())

    private let activeCropMutex = Mutex<CGRect>(CGDisplayBounds(CGMainDisplayID()))
    private let activeDisplayIDMutex = Mutex<UInt32?>(nil)
    private let frameCounterMutex = Mutex<UInt64>(0)

    public var onVideoSample: (@Sendable (CapturedFrameSample) -> Void)?
    public var onStreamError: (@Sendable (Error) -> Void)?
    public var onActiveDisplayChanged: (@Sendable (UInt32, CGRect) -> Void)?

    public var activeCaptureRectInPoints: CGRect {
        activeCropMutex.withLock { $0 }
    }

    public var activeDisplayID: UInt32? {
        activeDisplayIDMutex.withLock { $0 }
    }

    /// Enumerates all connected displays with localized names, point dimensions, built-in/main flags, and sleep state.
    @MainActor
    public static func currentConnectedDisplays() -> [HostDisplayInfo] {
        let mainID = CGMainDisplayID()
        var results: [HostDisplayInfo] = []
        var seen = Set<UInt32>()

        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let id = num.uint32Value
            guard id != 0, seen.insert(id).inserted else { continue }
            let bounds = CGDisplayBounds(id)
            let w = max(1, Int(bounds.width.rounded()))
            let h = max(1, Int(bounds.height.rounded()))
            let rawName = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.isEmpty ? "Display \(results.count + 1)" : rawName
            results.append(
                HostDisplayInfo(
                    displayID: id,
                    name: name,
                    widthPoints: w,
                    heightPoints: h,
                    isMain: id == mainID,
                    isBuiltIn: CGDisplayIsBuiltin(id) != 0,
                    isAwake: CGDisplayIsAsleep(id) == 0
                )
            )
        }

        // Sort predictably: Built-in or Main first, then left-to-right by display ID / name
        results.sort { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            if lhs.isBuiltIn != rhs.isBuiltIn { return lhs.isBuiltIn }
            return lhs.displayID < rhs.displayID
        }
        return results
    }

    /// Finds the display containing the frontmost regular app's key window, or failing that, the Quartz cursor.
    @MainActor
    public static func activeUserDisplayID(among displays: [HostDisplayInfo]) -> UInt32? {
        guard !displays.isEmpty else { return nil }

        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let placement = locateAppWindow(forPID: frontPID, among: displays, requireOnScreen: true) {
            return placement.displayID
        }

        if let cursor = CGEvent(source: nil)?.location,
           let hit = displays.first(where: { CGDisplayBounds($0.displayID).contains(cursor) }) {
            return hit.displayID
        }
        return nil
    }

    @MainActor
    public static func displayBoundsBoxes(for displays: [HostDisplayInfo]) -> [DisplayBoundsBox] {
        displays.map { disp in
            let rect = CGDisplayBounds(disp.displayID)
            return DisplayBoundsBox(
                displayID: disp.displayID,
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height)
            )
        }
    }

    @MainActor
    public static func currentWindowCandidates(includeOffScreen: Bool) -> [AppWindowCandidate] {
        let options: CGWindowListOption = includeOffScreen
            ? [.excludeDesktopElements]
            : [.optionOnScreenOnly, .excludeDesktopElements]
        guard let winList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var candidates: [AppWindowCandidate] = []
        candidates.reserveCapacity(winList.count)
        for info in winList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let winRect = CGRect(dictionaryRepresentation: boundsDict)
            else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            let isOnScreen: Bool = includeOffScreen
                ? ((info[kCGWindowIsOnscreen as String] as? Bool) ?? false)
                : true
            candidates.append(
                AppWindowCandidate(
                    ownerPID: Int32(ownerPID),
                    layer: layer,
                    alpha: alpha,
                    isOnScreen: isOnScreen,
                    x: Double(winRect.origin.x),
                    y: Double(winRect.origin.y),
                    width: Double(winRect.size.width),
                    height: Double(winRect.size.height)
                )
            )
        }
        return candidates
    }

    /// Locates the target app's frontmost window across all connected monitors (including hidden/other-Space windows when `requireOnScreen == false`).
    @MainActor
    public static func locateAppWindow(
        forPID pid: pid_t,
        among displays: [HostDisplayInfo],
        requireOnScreen: Bool = false
    ) -> ResolvedAppWindowPlacement? {
        guard !displays.isEmpty else { return nil }
        let boxes = displayBoundsBoxes(for: displays)
        let windows = currentWindowCandidates(includeOffScreen: !requireOnScreen)
        return AppWindowDisplayResolver.resolve(
            forPID: Int32(pid),
            windows: windows,
            displays: boxes,
            requireOnScreen: requireOnScreen
        )
    }

    /// Maps each running app PID to the display ID containing its primary window in a single WindowServer query.
    @MainActor
    public static func resolveRunningAppDisplays(
        forPIDs pids: [pid_t],
        among displays: [HostDisplayInfo]
    ) -> [pid_t: UInt32] {
        guard !pids.isEmpty, !displays.isEmpty else { return [:] }
        let boxes = displayBoundsBoxes(for: displays)
        let windows = currentWindowCandidates(includeOffScreen: true)
        let resolved = AppWindowDisplayResolver.resolveAll(
            forPIDs: pids.map { Int32($0) },
            windows: windows,
            displays: boxes
        )
        var out: [pid_t: UInt32] = [:]
        out.reserveCapacity(resolved.count)
        for (pid32, dispID) in resolved {
            out[pid_t(pid32)] = dispID
        }
        return out
    }

    @discardableResult
    public func start(
        preferredDisplayID: UInt32?,
        excludedWindowIDs: Set<CGWindowID>,
        allowAutoFallback: Bool = true
    ) async throws -> UInt32 {
        try await operationGate.run {
            try await self.startSerialized(
                preferredDisplayID: preferredDisplayID,
                excludedWindowIDs: excludedWindowIDs,
                allowAutoFallback: allowAutoFallback
            )
        }
    }

    private func startSerialized(
        preferredDisplayID: UInt32?,
        excludedWindowIDs: Set<CGWindowID>,
        allowAutoFallback: Bool
    ) async throws -> UInt32 {
        await stopSerialized()

        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if content.displays.isEmpty {
            // Give freshly woken displays a brief moment to register with WindowServer
            try? await Task.sleep(nanoseconds: 250_000_000)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }

        let (hostDisplays, activeUserID, backingScales) = await MainActor.run {
            let list = Self.currentConnectedDisplays()
            let activeID = Self.activeUserDisplayID(among: list)
            var scales: [UInt32: CGFloat] = [:]
            for screen in NSScreen.screens {
                if let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                    scales[id] = screen.backingScaleFactor
                }
            }
            return (list, activeID, scales)
        }

        let shareableIDs = Set(content.displays.map(\.displayID))
        let shareableHostDisplays = hostDisplays.filter { shareableIDs.contains($0.displayID) }

        let chosenID = DisplaySelectionPolicy.chooseDisplay(
            available: shareableHostDisplays,
            preferredID: preferredDisplayID,
            activeWindowDisplayID: activeUserID
        )?.displayID

        guard let targetDisplay = chosenID.flatMap({ id in content.displays.first(where: { $0.displayID == id }) })
            ?? selectMainDisplay(from: content.displays)
        else {
            throw NSError(
                domain: "PortholeCapture",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active display found"]
            )
        }

        frameCounterMutex.withLock { $0 = 0 }

        let scale = backingScales[targetDisplay.displayID] ?? 2.0
        let filter = buildContentFilter(display: targetDisplay, allWindows: content.windows, excludedIDs: excludedWindowIDs)
        let config = buildConfiguration(display: targetDisplay, backingScale: scale)

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: callbackQueue)
        try await scStream.startCapture()
        runtimeBox.withLock { state in
            state.stream = scStream
            state.activeDisplay = targetDisplay
            state.excludedWindowIDs = excludedWindowIDs
        }
        activeDisplayIDMutex.withLock { $0 = targetDisplay.displayID }
        onActiveDisplayChanged?(targetDisplay.displayID, activeCaptureRectInPoints)

        // Always arm zero-frame fallback on initial session start (even when a saved preferredDisplayID is set)
        // so an unplugged/powered-off external monitor automatically falls back to Built-in Retina / an active screen.
        if allowAutoFallback && shareableHostDisplays.count > 1 {
            scheduleZeroFrameFallbackWatchdog(
                startedDisplayID: targetDisplay.displayID,
                available: shareableHostDisplays
            )
        }

        return targetDisplay.displayID
    }

    /// Switches capture live to `displayID` without tearing down the session.
    @discardableResult
    public func selectDisplay(displayID: UInt32) async throws -> CGRect {
        try await operationGate.run {
            try await self.selectDisplaySerialized(displayID: displayID)
        }
    }

    private func selectDisplaySerialized(displayID: UInt32) async throws -> CGRect {
        runtimeBox.withLock { state in
            state.fallbackWatchdogTask?.cancel()
            state.fallbackWatchdogTask = nil
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(
                domain: "PortholeCapture",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Selected display is not available"]
            )
        }

        let scale: CGFloat = await MainActor.run {
            for screen in NSScreen.screens {
                if let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                   id == displayID {
                    return screen.backingScaleFactor
                }
            }
            return 2.0
        }

        frameCounterMutex.withLock { $0 = 0 }
        let pair = runtimeBox.withLock { state -> RuntimeState in
            state.activeDisplay = target
            return state
        }
        let existingStream = pair.stream
        let excluded = pair.excludedWindowIDs
        activeDisplayIDMutex.withLock { $0 = target.displayID }

        let filter = buildContentFilter(display: target, allWindows: content.windows, excludedIDs: excluded)
        let config = buildConfiguration(display: target, backingScale: scale)

        if let existing = existingStream {
            do {
                try await existing.updateContentFilter(filter)
                try await existing.updateConfiguration(config)
                let rect = activeCaptureRectInPoints
                onActiveDisplayChanged?(target.displayID, rect)
                return rect
            } catch {
                // Fall through to clean stream recreation if ScreenCaptureKit rejects live display swap
            }
        }

        _ = try await startSerialized(
            preferredDisplayID: displayID,
            excludedWindowIDs: excluded,
            allowAutoFallback: false
        )
        return activeCaptureRectInPoints
    }

    public func updateExcludedWindows(_ ids: Set<CGWindowID>) async {
        await operationGate.run {
            let snap = self.runtimeBox.withLock { state -> RuntimeState in
                state.excludedWindowIDs = ids
                return state
            }
            guard let existingStream = snap.stream, let display = snap.activeDisplay else { return }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
                return
            }
            let filter = self.buildContentFilter(display: display, allWindows: content.windows, excludedIDs: ids)
            try? await existingStream.updateContentFilter(filter)
        }
    }

    public func stop() async {
        await operationGate.run {
            await self.stopSerialized()
        }
    }

    private func stopSerialized() async {
        let snap = runtimeBox.withLock { state -> RuntimeState in
            state.fallbackWatchdogTask?.cancel()
            state.fallbackWatchdogTask = nil
            let copy = state
            state.stream = nil
            state.activeDisplay = nil
            return copy
        }
        activeDisplayIDMutex.withLock { $0 = nil }
        if let current = snap.stream {
            try? await current.stopCapture()
        }
    }

    public func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        frameCounterMutex.withLock { $0 &+= 1 }
        onVideoSample?(CapturedFrameSample(sampleBuffer: sampleBuffer))
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onStreamError?(error)
    }

    private func scheduleZeroFrameFallbackWatchdog(
        startedDisplayID: UInt32,
        available: [HostDisplayInfo]
    ) {
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard let self, !Task.isCancelled else { return }
            let currentID = self.activeDisplayID
            let frames = self.frameCounterMutex.withLock { $0 }
            guard currentID == startedDisplayID, frames == 0 else { return }
            guard let fallback = DisplaySelectionPolicy.fallbackDisplay(
                afterUnresponsiveID: startedDisplayID,
                available: available
            ) else { return }
            _ = try? await self.selectDisplay(displayID: fallback.displayID)
        }
        runtimeBox.withLock { state in
            state.fallbackWatchdogTask?.cancel()
            state.fallbackWatchdogTask = task
        }
    }

    private func selectMainDisplay(from displays: [SCDisplay]) -> SCDisplay? {
        let mainID = CGMainDisplayID()
        return displays.first(where: { $0.displayID == mainID }) ?? displays.first
    }

    private func buildContentFilter(
        display: SCDisplay,
        allWindows: [SCWindow],
        excludedIDs: Set<CGWindowID>
    ) -> SCContentFilter {
        let excludedWindows = allWindows.filter { excludedIDs.contains($0.windowID) }
        return SCContentFilter(display: display, excludingWindows: excludedWindows)
    }

    private func buildConfiguration(display: SCDisplay, backingScale: CGFloat) -> SCStreamConfiguration {
        let displayBounds = CGDisplayBounds(display.displayID)
        let fullW = max(2.0, displayBounds.width)
        let fullH = max(2.0, displayBounds.height)

        activeCropMutex.withLock { $0 = displayBounds }

        // Capture full uncropped display, capped at 2560 px on longest edge with even dimensions for 4:2:0.
        let effectiveScale = max(1.0, min(2.0, backingScale))
        let rawOutW = fullW * effectiveScale
        let rawOutH = fullH * effectiveScale
        let maxDim: CGFloat = 2560.0
        let downscale = min(1.0, maxDim / max(rawOutW, rawOutH))
        let outW = max(2, Int((rawOutW * downscale) / 2.0) * 2)
        let outH = max(2, Int((rawOutH * downscale) / 2.0) * 2)

        let cfg = SCStreamConfiguration()
        cfg.sourceRect = CGRect(x: 0, y: 0, width: fullW, height: fullH)
        cfg.width = outW
        cfg.height = outH
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.queueDepth = 3
        cfg.showsCursor = false
        return cfg
    }
}
