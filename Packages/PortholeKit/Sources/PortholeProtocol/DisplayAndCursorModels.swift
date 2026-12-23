import Foundation
import Synchronization

public struct HostDisplayInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UInt32 { displayID }
    public var displayID: UInt32
    public var name: String
    public var widthPoints: Int
    public var heightPoints: Int
    public var isMain: Bool
    public var isBuiltIn: Bool
    public var isAwake: Bool

    public init(
        displayID: UInt32,
        name: String,
        widthPoints: Int,
        heightPoints: Int,
        isMain: Bool,
        isBuiltIn: Bool,
        isAwake: Bool = true
    ) {
        self.displayID = displayID
        self.name = name
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
        self.isAwake = isAwake
    }

    public var symbolName: String {
        isBuiltIn ? "laptopcomputer" : "display"
    }

    public var shortLabel: String {
        if isBuiltIn && name.localizedCaseInsensitiveContains("Built-in") {
            return "MacBook"
        }
        if name.count <= 16 {
            return name
        }
        return String(name.prefix(15)) + "…"
    }

    public var resolutionSummary: String {
        "\(widthPoints)×\(heightPoints)"
    }
}

public enum DisplaySelectionPolicy {
    /// Selects the best initial display to stream given connected displays, optional user preference,
    /// and optional display containing the frontmost active window.
    public static func chooseDisplay(
        available: [HostDisplayInfo],
        preferredID: UInt32?,
        activeWindowDisplayID: UInt32?
    ) -> HostDisplayInfo? {
        guard !available.isEmpty else { return nil }

        if let preferredID, let match = available.first(where: { $0.displayID == preferredID }) {
            return match
        }

        let awake = available.filter(\.isAwake)
        let pool = awake.isEmpty ? available : awake

        if let activeWindowDisplayID, let match = pool.first(where: { $0.displayID == activeWindowDisplayID }) {
            return match
        }
        if let main = pool.first(where: \.isMain) {
            return main
        }
        if let builtIn = pool.first(where: \.isBuiltIn) {
            return builtIn
        }
        return pool.first ?? available.first
    }

    /// Selects a fallback display when `afterUnresponsiveID` fails to emit frames (e.g., powered-off external monitor),
    /// preferring Built-in Retina first.
    public static func fallbackDisplay(
        afterUnresponsiveID: UInt32,
        available: [HostDisplayInfo]
    ) -> HostDisplayInfo? {
        let remaining = available.filter { $0.displayID != afterUnresponsiveID }
        guard !remaining.isEmpty else { return nil }

        return remaining.first(where: { $0.isBuiltIn && $0.isAwake })
            ?? remaining.first(where: \.isBuiltIn)
            ?? remaining.first(where: \.isAwake)
            ?? remaining.first(where: \.isMain)
            ?? remaining.first
    }
}

/// Quartz global display rectangle (in points, top-left origin of main display) used for mapping app windows to monitors.
public struct DisplayBoundsBox: Equatable, Sendable {
    public var displayID: UInt32
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(displayID: UInt32, x: Double, y: Double, width: Double, height: Double) {
        self.displayID = displayID
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Candidate window entry extracted from `CGWindowListCopyWindowInfo` in front-to-back WindowServer z-order.
public struct AppWindowCandidate: Equatable, Sendable {
    public var ownerPID: Int32
    public var layer: Int
    public var alpha: Double
    public var isOnScreen: Bool
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(
        ownerPID: Int32,
        layer: Int,
        alpha: Double,
        isOnScreen: Bool,
        x: Double,
        y: Double,
        width: Double,
        height: Double
    ) {
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.isOnScreen = isOnScreen
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct ResolvedAppWindowPlacement: Equatable, Sendable {
    public var displayID: UInt32
    public var centerX: Double
    public var centerY: Double
    public var windowX: Double
    public var windowY: Double
    public var windowWidth: Double
    public var windowHeight: Double

    public init(
        displayID: UInt32,
        centerX: Double,
        centerY: Double,
        windowX: Double,
        windowY: Double,
        windowWidth: Double,
        windowHeight: Double
    ) {
        self.displayID = displayID
        self.centerX = centerX
        self.centerY = centerY
        self.windowX = windowX
        self.windowY = windowY
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
    }
}

/// Resolves which physical monitor an application currently lives on from front-to-back WindowServer z-order.
public enum AppWindowDisplayResolver {
    public static func resolve(
        forPID pid: Int32,
        windows: [AppWindowCandidate],
        displays: [DisplayBoundsBox],
        requireOnScreen: Bool = false
    ) -> ResolvedAppWindowPlacement? {
        guard !displays.isEmpty else { return nil }

        let ownedAppWindows = windows.filter { win in
            win.ownerPID == pid
                && (win.layer == 0 || win.layer == -1 || win.layer == 3)
                && win.alpha > 0.05
                && win.width.isFinite
                && win.height.isFinite
                && win.x.isFinite
                && win.y.isFinite
        }
        guard !ownedAppWindows.isEmpty else { return nil }

        let isStandardLayer: (AppWindowCandidate) -> Bool = { $0.layer == 0 || $0.layer == -1 }
        let isAppKitOffscreenPlaceholder: (AppWindowCandidate) -> Bool = { win in
            !win.isOnScreen && abs(win.x) < 0.5 && abs(win.width - 500.0) < 0.5 && abs(win.height - 500.0) < 0.5
        }

        // Pass 1: Frontmost visible main window (standard layer 0 / -1 first, then floating layer 3)
        for win in ownedAppWindows where win.isOnScreen && isStandardLayer(win) && win.width >= 100 && win.height >= 80 {
            if let hit = matchDisplay(for: win, among: displays) {
                return hit
            }
        }
        for win in ownedAppWindows where win.isOnScreen && win.layer == 3 && win.width >= 160 && win.height >= 100 {
            if let hit = matchDisplay(for: win, among: displays) {
                return hit
            }
        }

        // Pass 2: Frontmost visible compact window (e.g. Calculator / MiniPlayer, width >= 48, height >= 48)
        for win in ownedAppWindows where win.isOnScreen && isStandardLayer(win) && win.width >= 48 && win.height >= 48 {
            if let hit = matchDisplay(for: win, among: displays) {
                return hit
            }
        }

        // Pass 3: Hidden (⌘H), minimized, or inactive-Space / Full-Screen-Space primary window
        // (skipping AppKit's unmapped x=0, 500×500 backing NSWindow placeholder)
        if !requireOnScreen {
            for win in ownedAppWindows where !win.isOnScreen && !isAppKitOffscreenPlaceholder(win) && isStandardLayer(win) && win.width >= 120 && win.height >= 90 {
                if let hit = matchDisplay(for: win, among: displays) {
                    return hit
                }
            }
            for win in ownedAppWindows where !win.isOnScreen && !isAppKitOffscreenPlaceholder(win) && win.layer == 3 && win.width >= 200 && win.height >= 140 {
                if let hit = matchDisplay(for: win, among: displays) {
                    return hit
                }
            }
        }

        return nil
    }

    public static func resolveAll(
        forPIDs pids: [Int32],
        windows: [AppWindowCandidate],
        displays: [DisplayBoundsBox]
    ) -> [Int32: UInt32] {
        guard !pids.isEmpty, !displays.isEmpty, !windows.isEmpty else { return [:] }
        var map: [Int32: UInt32] = [:]
        for pid in Set(pids) {
            if let placement = resolve(forPID: pid, windows: windows, displays: displays) {
                map[pid] = placement.displayID
            }
        }
        return map
    }

    private static func matchDisplay(
        for window: AppWindowCandidate,
        among displays: [DisplayBoundsBox]
    ) -> ResolvedAppWindowPlacement? {
        let winMinX = window.x
        let winMaxX = window.x + window.width
        let winMinY = window.y
        let winMaxY = window.y + window.height

        var bestDisplay: DisplayBoundsBox?
        var bestArea: Double = 0
        var bestOverlapRect: (minX: Double, maxX: Double, minY: Double, maxY: Double)?

        for disp in displays where disp.width > 1 && disp.height > 1 {
            let ixMin = max(winMinX, disp.x)
            let ixMax = min(winMaxX, disp.x + disp.width)
            let iyMin = max(winMinY, disp.y)
            let iyMax = min(winMaxY, disp.y + disp.height)
            let iw = ixMax - ixMin
            let ih = iyMax - iyMin
            guard iw > 0, ih > 0 else { continue }
            let area = iw * ih
            if area > bestArea {
                bestArea = area
                bestDisplay = disp
                bestOverlapRect = (ixMin, ixMax, iyMin, iyMax)
            }
        }

        guard let chosen = bestDisplay, let overlap = bestOverlapRect else {
            return nil
        }

        // Target the center of the visible overlap region on the winning display, inset safely inside display bounds
        let rawX = (overlap.minX + overlap.maxX) * 0.5
        let rawY = (overlap.minY + overlap.maxY) * 0.5
        let marginX = min(8.0, chosen.width * 0.25)
        let marginY = min(8.0, chosen.height * 0.25)
        let clampedX = min(max(rawX, chosen.x + marginX), chosen.x + chosen.width - marginX)
        let clampedY = min(max(rawY, chosen.y + marginY), chosen.y + chosen.height - marginY)

        return ResolvedAppWindowPlacement(
            displayID: chosen.displayID,
            centerX: clampedX,
            centerY: clampedY,
            windowX: window.x,
            windowY: window.y,
            windowWidth: window.width,
            windowHeight: window.height
        )
    }
}

public enum TrackpadSpeed: String, Codable, CaseIterable, Equatable, Sendable {
    case slow
    case standard
    case fast

    public var title: String {
        switch self {
        case .slow: return "Slow"
        case .standard: return "Default"
        case .fast: return "Fast"
        }
    }

    public var multiplier: Double {
        switch self {
        case .slow: return 0.72
        case .standard: return 1.00
        case .fast: return 1.38
        }
    }
}

public enum TrackpadBallistics {
    /// Applies a macOS-like velocity acceleration curve to raw touch deltas (in points):
    /// ~1.05× at low speed for sub-pixel precision, ramping smoothly up to 3.5× on fast flicks.
    public static func accelerate(
        dx: Double,
        dy: Double,
        dtSeconds: Double,
        speed: TrackpadSpeed = .standard
    ) -> (dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite else { return (0, 0) }
        let clampedDT: Double
        if dtSeconds.isFinite && dtSeconds > 0 {
            clampedDT = min(max(dtSeconds, 0.002), 0.050)
        } else {
            clampedDT = 1.0 / 120.0
        }

        let distance = hypot(dx, dy)
        let velocity = distance / clampedDT // points per second
        let t = min(max((velocity - 80.0) / 1800.0, 0.0), 1.0)
        let curved = t * (2.0 - t) // smooth quadratic ease-out
        let baseGain = 1.05 + 2.45 * curved
        let gain = baseGain * speed.multiplier
        return (dx * gain, dy * gain)
    }
}

/// Client-side optimistic cursor tracker delivering 0 ms perceived response during touch glides
/// while smoothly reconciling inbound host cursor updates once a local glide settles.
public struct CursorPredictor: Equatable, Sendable {
    public static let postGlideHoldoffSeconds: TimeInterval = 0.12

    public private(set) var x: Double
    public private(set) var y: Double
    public private(set) var widthPoints: Double
    public private(set) var heightPoints: Double
    public private(set) var isGliding: Bool = false
    public private(set) var lastLocalInputTime: TimeInterval = -1000

    public init(
        x: Double = 0.5,
        y: Double = 0.5,
        widthPoints: Double = 1920,
        heightPoints: Double = 1080
    ) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
        self.widthPoints = max(1.0, widthPoints)
        self.heightPoints = max(1.0, heightPoints)
    }

    public mutating func updateDisplaySize(widthPoints: Double, heightPoints: Double) {
        guard widthPoints.isFinite, heightPoints.isFinite, widthPoints > 1, heightPoints > 1 else { return }
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
    }

    public mutating func beginGlide(at time: TimeInterval) {
        isGliding = true
        lastLocalInputTime = time
    }

    public mutating func moveLocal(dx: Double, dy: Double, at time: TimeInterval) {
        guard dx.isFinite, dy.isFinite else { return }
        x = min(max(x + dx / max(1.0, widthPoints), 0.0), 1.0)
        y = min(max(y + dy / max(1.0, heightPoints), 0.0), 1.0)
        lastLocalInputTime = time
    }

    public mutating func setLocalAbsolute(x newX: Double, y newY: Double, at time: TimeInterval) {
        guard newX.isFinite, newY.isFinite else { return }
        x = min(max(newX, 0.0), 1.0)
        y = min(max(newY, 0.0), 1.0)
        lastLocalInputTime = time
    }

    public mutating func endGlide(at time: TimeInterval) {
        isGliding = false
        lastLocalInputTime = time
    }

    public mutating func reconcileHostCursor(x hostX: Double, y hostY: Double, at time: TimeInterval) {
        guard hostX.isFinite, hostY.isFinite else { return }
        guard !isGliding else { return }
        guard (time - lastLocalInputTime) >= Self.postGlideHoldoffSeconds else { return }
        x = min(max(hostX, 0.0), 1.0)
        y = min(max(hostY, 0.0), 1.0)
    }
}

/// Reference-typed thread-safe box wrapping `Synchronization.Mutex` so `@Observable` classes and `@Sendable` closures
/// can share lock-protected values without copying `~Copyable` `Mutex` storage.
public final class LockedBox<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    public init(_ initial: Value) {
        self.mutex = Mutex(initial)
    }

    public func get() -> Value {
        mutex.withLock { $0 }
    }

    public func set(_ newValue: Value) {
        mutex.withLock { $0 = newValue }
    }

    public func withLock<R: Sendable>(_ body: (inout Value) throws -> R) rethrows -> R {
        try mutex.withLock { value in
            try body(&value)
        }
    }
}
