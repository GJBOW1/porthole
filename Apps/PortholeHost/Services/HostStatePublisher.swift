import AppKit
import CoreGraphics
import Foundation
import PortholeProtocol

/// Publishes lightweight 30 Hz `.cursorPosition(x, y)` updates while the Mac cursor is moving,
/// and 4 Hz diffed `HostStateSnapshot` updates (frontmost app, running apps, connected displays, active display).
@MainActor
public final class HostStatePublisher {
    private var timerTask: Task<Void, Never>?
    private var lastPublishedSnapshot: HostStateSnapshot?
    private var lastSentCursorX: Double = -1
    private var lastSentCursorY: Double = -1
    private var tickCounter: Int = 0

    public var activeCropProvider: (() -> CGRect)?
    public var activeDisplayIDProvider: (() -> UInt32?)?
    public var onSnapshot: ((HostStateSnapshot) -> Void)?
    public var onCursorMoved: ((Double, Double) -> Void)?

    public init() {}

    public func start() {
        stop()
        lastPublishedSnapshot = nil
        lastSentCursorX = -1
        lastSentCursorY = -1
        tickCounter = 0

        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(nanoseconds: 33_000_000) // ~30 Hz cursor sampling
            }
        }
    }

    public func stop() {
        timerTask?.cancel()
        timerTask = nil
        lastPublishedSnapshot = nil
    }

    /// Immediately emits an updated `HostStateSnapshot` (e.g. right after switching monitors).
    public func publishNow() {
        sampleFullStateIfChanged(force: true)
    }

    private func tick() {
        let (cx, cy, bounds) = currentNormalizedCursor()
        let cursorMoved = abs(cx - lastSentCursorX) >= 0.0004 || abs(cy - lastSentCursorY) >= 0.0004

        if tickCounter % 8 == 0 {
            sampleFullStateIfChanged(force: false, precomputedCursor: (cx, cy, bounds), cursorMoved: cursorMoved)
        } else if cursorMoved {
            lastSentCursorX = cx
            lastSentCursorY = cy
            onCursorMoved?(cx, cy)
        }
        tickCounter &+= 1
    }

    private func currentNormalizedCursor() -> (Double, Double, CGRect) {
        let bounds = activeCropProvider?() ?? CGDisplayBounds(CGMainDisplayID())
        let cursor = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let rawX = bounds.width > 1 ? Double((cursor.x - bounds.minX) / bounds.width) : 0.5
        let rawY = bounds.height > 1 ? Double((cursor.y - bounds.minY) / bounds.height) : 0.5
        let clampedX = (min(max(rawX, 0.0), 1.0) * 4000.0).rounded() / 4000.0
        let clampedY = (min(max(rawY, 0.0), 1.0) * 4000.0).rounded() / 4000.0
        return (clampedX, clampedY, bounds)
    }

    private func sampleFullStateIfChanged(
        force: Bool,
        precomputedCursor: (Double, Double, CGRect)? = nil,
        cursorMoved: Bool = false
    ) {
        let workspace = NSWorkspace.shared
        let displays = CaptureService.currentConnectedDisplays()
        let regularApps = workspace.runningApplications.filter { app in
            guard app.activationPolicy == .regular,
                  let bid = app.bundleIdentifier,
                  !bid.hasPrefix("com.greggbowen.porthole.host")
            else {
                return false
            }
            return true
        }
        let pidToDisplay = CaptureService.resolveRunningAppDisplays(
            forPIDs: regularApps.map(\.processIdentifier),
            among: displays
        )

        let front = workspace.frontmostApplication
        let frontInfo: RunningAppInfo? = front.flatMap { app in
            guard let bid = app.bundleIdentifier else { return nil }
            let name = app.localizedName ?? bid
            return RunningAppInfo(
                name: name,
                bundleID: bid,
                isActive: true,
                displayID: pidToDisplay[app.processIdentifier]
            )
        }

        var apps: [RunningAppInfo] = []
        apps.reserveCapacity(regularApps.count)
        for app in regularApps {
            guard let bid = app.bundleIdentifier else { continue }
            let name = app.localizedName ?? bid
            let active = (bid == frontInfo?.bundleID)
            apps.append(
                RunningAppInfo(
                    name: name,
                    bundleID: bid,
                    isActive: active,
                    displayID: pidToDisplay[app.processIdentifier]
                )
            )
        }
        apps.sort { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        let (cx, cy, bounds) = precomputedCursor ?? currentNormalizedCursor()
        let activeDisplayID = activeDisplayIDProvider?()

        let snapshot = HostStateSnapshot(
            frontApp: frontInfo,
            runningApps: apps,
            cursorX: cx,
            cursorY: cy,
            displays: displays,
            activeDisplayID: activeDisplayID,
            activeDisplayWidthPoints: max(1.0, Double(bounds.width)),
            activeDisplayHeightPoints: max(1.0, Double(bounds.height))
        )

        if !force {
            // Avoid sending full app+display snapshots if only sub-pixel cursor changed (send lightweight cursorPosition instead)
            if var prev = lastPublishedSnapshot {
                prev.cursorX = snapshot.cursorX
                prev.cursorY = snapshot.cursorY
                if prev == snapshot {
                    if cursorMoved {
                        lastSentCursorX = cx
                        lastSentCursorY = cy
                        onCursorMoved?(cx, cy)
                    }
                    return
                }
            }
        }

        lastPublishedSnapshot = snapshot
        lastSentCursorX = cx
        lastSentCursorY = cy
        onSnapshot?(snapshot)
    }
}
