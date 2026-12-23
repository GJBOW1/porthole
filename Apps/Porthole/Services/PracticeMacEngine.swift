import CoreGraphics
import Foundation
import Observation
import PortholeProtocol

/// Self-contained local pretend Mac desktop so Porthole is 100% interactive and demoable in the iOS Simulator with no network.
@MainActor
@Observable
public final class PracticeMacEngine {
    public var noteTitle: String = "Porthole Notes"
    public var noteBody: String = """
    Welcome to Practice Mac!

    • Tap keys below to type into this window.
    • Slide one finger across the keyboard to move the Mac pointer.
    • Touch, hold, and slide to drag.
    • Scroll with two fingers or two-finger tap to right-click.
    • Try the traffic lights, app chips, Spotlight, and Mission Control in the bar.
    """
    public var cursorX: Double = 0.52
    public var cursorY: Double = 0.48
    public var scrollOffsetY: Double = 0
    public var isWindowMinimized: Bool = false
    public var isWindowFullScreen: Bool = false
    public var isWindowClosed: Bool = false
    public var showingSpotlight: Bool = false
    public var spotlightQuery: String = ""
    public var showingMissionControl: Bool = false
    public var lastActionBadge: String? = nil

    public private(set) var frontAppBundleID: String = "com.apple.Notes"
    public private(set) var activeDisplayID: UInt32 = 1
    public let displays: [HostDisplayInfo] = [
        HostDisplayInfo(displayID: 1, name: "Built-in Retina Display", widthPoints: 1512, heightPoints: 982, isMain: true, isBuiltIn: true, isAwake: true),
        HostDisplayInfo(displayID: 2, name: "Studio Display", widthPoints: 2560, heightPoints: 1440, isMain: false, isBuiltIn: false, isAwake: true)
    ]
    public private(set) var apps: [RunningAppInfo] = [
        RunningAppInfo(name: "Notes", bundleID: "com.apple.Notes", isActive: true, displayID: 1),
        RunningAppInfo(name: "Safari", bundleID: "com.apple.Safari", isActive: false, displayID: 2),
        RunningAppInfo(name: "Terminal", bundleID: "com.apple.Terminal", isActive: false, displayID: 1)
    ]

    public init() {}

    public var hostState: HostStateSnapshot {
        let front = apps.first(where: { $0.isActive })
        let activeDisplay = displays.first(where: { $0.displayID == activeDisplayID }) ?? displays[0]
        return HostStateSnapshot(
            frontApp: front,
            runningApps: apps,
            cursorX: cursorX,
            cursorY: cursorY,
            displays: displays,
            activeDisplayID: activeDisplay.displayID,
            activeDisplayWidthPoints: Double(activeDisplay.widthPoints),
            activeDisplayHeightPoints: Double(activeDisplay.heightPoints)
        )
    }

    public func handle(_ message: PortholeMessage) {
        switch message {
        case .pointerMove(let dx, let dy):
            let activeDisplay = displays.first(where: { $0.displayID == activeDisplayID }) ?? displays[0]
            let w = max(1.0, Double(activeDisplay.widthPoints))
            let h = max(1.0, Double(activeDisplay.heightPoints))
            cursorX = min(max(cursorX + dx / w, 0.02), 0.98)
            cursorY = min(max(cursorY + dy / h, 0.03), 0.97)

        case .pointerAbsolute(let x, let y):
            cursorX = min(max(x, 0.02), 0.98)
            cursorY = min(max(y, 0.03), 0.97)

        case .mouseButton(let button, let down):
            guard down else { return }
            if showingMissionControl {
                showingMissionControl = false
                flashBadge("Exited Mission Control")
                return
            }
            if button == .right {
                flashBadge("Right Click")
            } else {
                if isWindowMinimized || isWindowClosed {
                    isWindowMinimized = false
                    isWindowClosed = false
                }
                flashBadge("Click")
            }

        case .scroll(_, let dy):
            scrollOffsetY = min(max(scrollOffsetY - dy * 0.6, 0), 300)

        case .key(let keyCode, let down, let modifiers):
            guard down else { return }
            applyKeyDown(keyCode: keyCode, modifiers: modifiers)

        case .shortcut(let keyCode, let modifiers):
            applyKeyDown(keyCode: keyCode, modifiers: modifiers)
            flashBadge(MacKeyCatalog.displayChord(keyCode: keyCode, modifiers: modifiers))

        case .text(let str):
            insertText(str)

        case .command(let cmd):
            applyCommand(cmd)

        case .selectDisplay(let displayID):
            if let match = displays.first(where: { $0.displayID == displayID }) {
                activeDisplayID = match.displayID
                cursorX = 0.5
                cursorY = 0.5
                flashBadge("Display: \(match.name)")
            }

        default:
            break
        }
    }

    private func applyCommand(_ cmd: HostCommand) {
        switch cmd {
        case .closeWindow:
            isWindowClosed = true
            flashBadge("⌘W Close Window")
        case .minimize:
            isWindowMinimized.toggle()
            flashBadge(isWindowMinimized ? "⌘M Minimized" : "Restored Window")
        case .fullScreen:
            isWindowFullScreen.toggle()
            isWindowClosed = false
            isWindowMinimized = false
            flashBadge(isWindowFullScreen ? "⌃⌘F Full Screen" : "Exited Full Screen")
        case .spotlight:
            showingSpotlight.toggle()
            showingMissionControl = false
            if showingSpotlight { spotlightQuery = "" }
        case .missionControl:
            showingMissionControl.toggle()
            showingSpotlight = false
        case .activateApp(let bundleID):
            var targetDisplayID: UInt32?
            for idx in apps.indices {
                let active = (apps[idx].bundleID == bundleID)
                apps[idx].isActive = active
                if active {
                    targetDisplayID = apps[idx].displayID
                }
            }
            frontAppBundleID = bundleID
            isWindowClosed = false
            isWindowMinimized = false
            showingMissionControl = false
            if let targetDisplayID,
               targetDisplayID != activeDisplayID,
               let match = displays.first(where: { $0.displayID == targetDisplayID }) {
                activeDisplayID = match.displayID
                cursorX = 0.5
                cursorY = 0.5
                flashBadge("Switched to \(match.name)")
            }
        }
    }

    private func applyKeyDown(keyCode: UInt16, modifiers: KeyModifiers) {
        if modifiers.contains(.command) {
            switch keyCode {
            case 13: applyCommand(.closeWindow); return
            case 46: applyCommand(.minimize); return
            case 49: applyCommand(.spotlight); return
            case 0: // Cmd+A clear/select demo
                flashBadge("⌘A Select All")
                return
            case 14: // Cmd+N reopen
                isWindowClosed = false
                isWindowMinimized = false
                noteBody = ""
                flashBadge("⌘N New Note")
                return
            default:
                flashBadge(MacKeyCatalog.displayChord(keyCode: keyCode, modifiers: modifiers))
                return
            }
        }

        if keyCode == 53 { // Esc
            showingSpotlight = false
            showingMissionControl = false
            return
        }

        if keyCode == 51 { // Delete / Backspace
            if showingSpotlight {
                if !spotlightQuery.isEmpty { spotlightQuery.removeLast() }
            } else if !noteBody.isEmpty {
                noteBody.removeLast()
            }
            return
        }

        if keyCode == 36 { // Return
            if showingSpotlight {
                showingSpotlight = false
                flashBadge("Opened \"\(spotlightQuery)\"")
            } else {
                insertText("\n")
            }
            return
        }

        if keyCode == 48 { // Tab
            insertText("    ")
            return
        }

        if keyCode == 49 { // Space
            insertText(" ")
            return
        }

        let shifted = modifiers.contains(.shift) || modifiers.contains(.capsLock)
        if let ch = character(for: keyCode, shifted: shifted) {
            insertText(ch)
        }
    }

    private func insertText(_ str: String) {
        if showingSpotlight {
            spotlightQuery.append(str)
        } else {
            isWindowClosed = false
            isWindowMinimized = false
            noteBody.append(str)
        }
    }

    private func flashBadge(_ text: String) {
        lastActionBadge = text
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if self?.lastActionBadge == text {
                self?.lastActionBadge = nil
            }
        }
    }

    private func character(for keyCode: UInt16, shifted: Bool) -> String? {
        for row in MacKeyCatalog.fullMacRows() {
            for key in row {
                if case .character(let primary, let shiftVal, let code) = key.role, code == keyCode {
                    return shifted ? (shiftVal ?? primary.uppercased()) : primary
                }
            }
        }
        return nil
    }
}
