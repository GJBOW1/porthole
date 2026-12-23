import AppKit
import CoreGraphics
import Foundation

/// Covers physical displays with borderless black windows at `.screenSaver` level while a session is active.
/// Exposes their `CGWindowID`s so `CaptureService` excludes them via `SCContentFilter(display:excludingWindows:)`,
/// and sets `ignoresMouseEvents = true` so clicks still reach underlying Mac windows.
@MainActor
public final class PrivacyCurtainController {
    private var windows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?
    public var onWindowIDsChanged: ((Set<CGWindowID>) -> Void)?

    public init() {}

    public var isShowing: Bool {
        !windows.isEmpty
    }

    public var activeWindowIDs: Set<CGWindowID> {
        var set = Set<CGWindowID>()
        for window in windows where window.windowNumber > 0 {
            set.insert(CGWindowID(window.windowNumber))
        }
        return set
    }

    public func show() {
        rebuildWindows()
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isShowing else { return }
                    self.rebuildWindows()
                }
            }
        }
    }

    public func hide() {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
            screenObserver = nil
        }
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        onWindowIDsChanged?([])
    }

    private func rebuildWindows() {
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()

        for screen in NSScreen.screens {
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.isReleasedWhenClosed = false
            window.backgroundColor = .black
            window.isOpaque = true
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = .screenSaver
            window.sharingType = .none
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.orderFrontRegardless()
            windows.append(window)
        }
        onWindowIDsChanged?(activeWindowIDs)
    }
}
