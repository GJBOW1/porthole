import AppKit
import CoreGraphics
import Foundation
import PortholeProtocol
import PortholeTransport
import Synchronization

/// Production macOS HID input injector used by active Porthole sessions when Accessibility is granted.
/// Reuses a persistent `CGEventSource` and tracks sub-pixel pointer coordinates across bursts so back-to-back
/// coalesced moves never lose deltas waiting for WindowServer's asynchronous `CGEvent.location` readback.
public final class CGEventInputInjector: InputInjecting, @unchecked Sendable {
    private struct PointerState {
        var bounds: CGRect
        var position: CGPoint
        var lastInjectedMoveTime: TimeInterval = 0
        var leftDown: Bool = false
        var rightDown: Bool = false
        var middleDown: Bool = false
        var lastClickTime: TimeInterval = 0
        var lastClickPoint: CGPoint = .zero
        var clickCount: Int64 = 1
        var heldKeys: Set<UInt16> = []
        var heldHotkeys: Set<HotkeyHoldKind> = []
    }

    private let stateMutex: Mutex<PointerState>
    private let eventSource: CGEventSource?

    public init() {
        let initialBounds = CGDisplayBounds(CGMainDisplayID())
        let start = CGEvent(source: nil)?.location ?? CGPoint(x: initialBounds.midX, y: initialBounds.midY)
        self.stateMutex = Mutex(PointerState(bounds: initialBounds, position: start))
        self.eventSource = CGEventSource(stateID: .hidSystemState)
    }

    public func updateActiveBounds(_ rect: CGRect) {
        guard rect.width > 1, rect.height > 1 else { return }
        stateMutex.withLock { state in
            state.bounds = rect
            state.position.x = min(max(state.position.x, rect.minX), rect.maxX - 1)
            state.position.y = min(max(state.position.y, rect.minY), rect.maxY - 1)
        }
    }

    /// Centers the Mac cursor inside `rect` when switching monitors so input immediately drives the newly chosen screen.
    public func warpPointerToCenter(of rect: CGRect) {
        warpPointer(to: CGPoint(x: rect.midX, y: rect.midY), within: rect)
    }

    /// Warps the Mac cursor to `point` (clamped inside `rect`) and updates internal sub-pixel tracking bounds.
    public func warpPointer(to point: CGPoint, within rect: CGRect) {
        guard rect.width > 1, rect.height > 1 else { return }
        let target = CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX - 1),
            y: min(max(point.y, rect.minY), rect.maxY - 1)
        )
        stateMutex.withLock { state in
            state.bounds = rect
            state.position = target
            state.lastInjectedMoveTime = ProcessInfo.processInfo.systemUptime
        }
        CGWarpMouseCursorPosition(target)
        CGAssociateMouseAndMouseCursorPosition(1)
        postMouseEvent(type: .mouseMoved, position: target, button: .left, clickCount: 0, dx: 0, dy: 0)
    }

    public func currentPointerPosition() -> CGPoint {
        let fallback = stateMutex.withLock { $0.position }
        return currentQuartzCursor(fallback: fallback)
    }

    public func movePointerRelative(dx: Double, dy: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let (target, moveType, button, actualDX, actualDY) = stateMutex.withLock { state -> (CGPoint, CGEventType, CGMouseButton, Int64, Int64) in
            // Only re-seed from WindowServer when the phone hasn't injected a move in >250ms
            // (so physical Mac mouse movements are picked up without discarding in-flight injected deltas).
            let base: CGPoint
            if (now - state.lastInjectedMoveTime) > 0.25 {
                let quartz = currentQuartzCursor(fallback: state.position)
                if state.bounds.contains(quartz) {
                    base = quartz
                } else {
                    base = CGPoint(
                        x: min(max(quartz.x, state.bounds.minX), state.bounds.maxX - 1),
                        y: min(max(quartz.y, state.bounds.minY), state.bounds.maxY - 1)
                    )
                }
            } else {
                base = state.position
            }

            let b = state.bounds
            let nx = min(max(base.x + dx, b.minX), b.maxX - 1)
            let ny = min(max(base.y + dy, b.minY), b.maxY - 1)
            let pt = CGPoint(x: nx, y: ny)
            let intDX = Int64((pt.x - base.x).rounded())
            let intDY = Int64((pt.y - base.y).rounded())
            state.position = pt
            state.lastInjectedMoveTime = now

            if state.leftDown { return (pt, .leftMouseDragged, .left, intDX, intDY) }
            if state.rightDown { return (pt, .rightMouseDragged, .right, intDX, intDY) }
            if state.middleDown { return (pt, .otherMouseDragged, .center, intDX, intDY) }
            return (pt, .mouseMoved, .left, intDX, intDY)
        }
        postMouseEvent(type: moveType, position: target, button: button, clickCount: 0, dx: actualDX, dy: actualDY)
    }

    public func movePointerAbsolute(normalizedX: Double, normalizedY: Double) {
        let u = min(max(normalizedX, 0.0), 1.0)
        let v = min(max(normalizedY, 0.0), 1.0)
        let now = ProcessInfo.processInfo.systemUptime
        let (target, moveType, button) = stateMutex.withLock { state -> (CGPoint, CGEventType, CGMouseButton) in
            let b = state.bounds
            let pt = CGPoint(
                x: b.minX + CGFloat(u) * max(1, b.width - 1),
                y: b.minY + CGFloat(v) * max(1, b.height - 1)
            )
            state.position = pt
            state.lastInjectedMoveTime = now
            if state.leftDown { return (pt, .leftMouseDragged, .left) }
            if state.rightDown { return (pt, .rightMouseDragged, .right) }
            if state.middleDown { return (pt, .otherMouseDragged, .center) }
            return (pt, .mouseMoved, .left)
        }
        postMouseEvent(type: moveType, position: target, button: button, clickCount: 0, dx: 0, dy: 0)
    }

    public func setMouseButton(_ button: MouseButtonKind, isDown: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let doubleInterval = NSEvent.doubleClickInterval

        let (pt, eventType, cgButton, clicks) = stateMutex.withLock { state -> (CGPoint, CGEventType, CGMouseButton, Int64) in
            let pos: CGPoint
            if (now - state.lastInjectedMoveTime) > 0.25 {
                let q = currentQuartzCursor(fallback: state.position)
                pos = state.bounds.contains(q) ? q : state.position
            } else {
                pos = state.position
            }
            state.position = pos

            if isDown {
                let dist = hypot(pos.x - state.lastClickPoint.x, pos.y - state.lastClickPoint.y)
                if (now - state.lastClickTime) <= doubleInterval && dist <= 5.0 {
                    state.clickCount = min(3, state.clickCount + 1)
                } else {
                    state.clickCount = 1
                }
                state.lastClickTime = now
                state.lastClickPoint = pos
            }

            switch button {
            case .left:
                state.leftDown = isDown
                return (pos, isDown ? .leftMouseDown : .leftMouseUp, .left, state.clickCount)
            case .right:
                state.rightDown = isDown
                return (pos, isDown ? .rightMouseDown : .rightMouseUp, .right, state.clickCount)
            case .middle:
                state.middleDown = isDown
                return (pos, isDown ? .otherMouseDown : .otherMouseUp, .center, state.clickCount)
            }
        }

        postMouseEvent(type: eventType, position: pt, button: cgButton, clickCount: clicks, dx: 0, dy: 0)
    }

    public func scrollPixels(dx: Double, dy: Double) {
        guard let source = eventSource ?? CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .pixel,
                  wheelCount: 2,
                  wheel1: Int32(dy.rounded()),
                  wheel2: Int32(dx.rounded()),
                  wheel3: 0
              )
        else { return }
        event.post(tap: .cghidEventTap)
    }

    public func sendKey(keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers) {
        stateMutex.withLock { state in
            if isDown {
                state.heldKeys.insert(keyCode)
            } else {
                state.heldKeys.remove(keyCode)
            }
        }
        guard let source = eventSource ?? CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: isDown)
        else { return }
        event.flags = Self.cgFlags(from: modifiers)
        event.post(tap: .cghidEventTap)
    }

    public func insertUnicodeText(_ text: String) {
        guard !text.isEmpty, let source = eventSource ?? CGEventSource(stateID: .hidSystemState) else { return }
        let utf16 = Array(text.utf16)
        let chunkSize = 20
        var idx = 0
        while idx < utf16.count {
            let end = min(idx + chunkSize, utf16.count)
            var slice = Array(utf16[idx..<end])
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            idx = end
        }
    }

    private enum WisprChord {
        case fn
        case controlOption

        static var current: WisprChord {
            UserDefaults.standard.string(forKey: "wisprPTTHotkey") == "controlOption" ? .controlOption : .fn
        }
    }

    public func setHotkeyHold(_ kind: HotkeyHoldKind, isDown: Bool) {
        let shouldPost = stateMutex.withLock { state -> Bool in
            if isDown {
                guard !state.heldHotkeys.contains(kind) else { return false }
                state.heldHotkeys.insert(kind)
                return true
            } else {
                return state.heldHotkeys.remove(kind) != nil
            }
        }
        guard shouldPost else { return }
        switch kind {
        case .wisprFlowPushToTalk:
            postWisprChord(isDown: isDown)
        }
    }

    private func postWisprChord(isDown: Bool) {
        switch WisprChord.current {
        case .fn:
            postFlagsChanged(keyCode: 63, flags: isDown ? .maskSecondaryFn : [])
        case .controlOption:
            if isDown {
                postFlagsChanged(keyCode: 59, flags: .maskControl)
                postFlagsChanged(keyCode: 58, flags: [.maskControl, .maskAlternate])
            } else {
                postFlagsChanged(keyCode: 58, flags: .maskControl)
                postFlagsChanged(keyCode: 59, flags: [])
            }
        }
    }

    private func postFlagsChanged(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = eventSource ?? CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: !flags.isEmpty)
        else { return }
        event.type = .flagsChanged
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    public func triggerShortcut(keyCode: UInt16, modifiers: KeyModifiers) {
        sendKey(keyCode: keyCode, isDown: true, modifiers: modifiers)
        sendKey(keyCode: keyCode, isDown: false, modifiers: modifiers)
    }

    public func performCommand(_ command: HostCommand) {
        switch command {
        case .closeWindow:
            triggerShortcut(keyCode: 13, modifiers: [.command])
        case .minimize:
            triggerShortcut(keyCode: 46, modifiers: [.command])
        case .fullScreen:
            triggerShortcut(keyCode: 3, modifiers: [.control, .command])
        case .spotlight:
            triggerShortcut(keyCode: 49, modifiers: [.command])
        case .missionControl:
            let mcURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
            if FileManager.default.fileExists(atPath: mcURL.path) {
                NSWorkspace.shared.openApplication(at: mcURL, configuration: NSWorkspace.OpenConfiguration())
            } else {
                triggerShortcut(keyCode: 160, modifiers: [])
            }
        case .activateApp(let bundleID):
            DispatchQueue.main.async {
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                    _ = app.activate()
                }
            }
        }
    }

    public func releaseAllHeldInputs() {
        let hotkeysToRelease = stateMutex.withLock { state -> [HotkeyHoldKind] in
            let held = Array(state.heldHotkeys)
            state.heldHotkeys.removeAll()
            return held
        }
        for kind in hotkeysToRelease {
            if kind == .wisprFlowPushToTalk { postWisprChord(isDown: false) }
        }

        let cleanup = stateMutex.withLock { state -> (CGPoint, Bool, Bool, Bool, [UInt16]) in
            let l = state.leftDown
            let r = state.rightDown
            let m = state.middleDown
            let keys = Array(state.heldKeys)
            state.leftDown = false
            state.rightDown = false
            state.middleDown = false
            state.heldKeys.removeAll()
            return (state.position, l, r, m, keys)
        }

        if cleanup.1 { postMouseEvent(type: .leftMouseUp, position: cleanup.0, button: .left, clickCount: 1, dx: 0, dy: 0) }
        if cleanup.2 { postMouseEvent(type: .rightMouseUp, position: cleanup.0, button: .right, clickCount: 1, dx: 0, dy: 0) }
        if cleanup.3 { postMouseEvent(type: .otherMouseUp, position: cleanup.0, button: .center, clickCount: 1, dx: 0, dy: 0) }

        if let source = eventSource ?? CGEventSource(stateID: .hidSystemState) {
            for code in cleanup.4 {
                if let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) {
                    up.flags = []
                    up.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private func postMouseEvent(
        type: CGEventType,
        position: CGPoint,
        button: CGMouseButton,
        clickCount: Int64,
        dx: Int64,
        dy: Int64
    ) {
        guard let source = eventSource ?? CGEventSource(stateID: .hidSystemState),
              let event = CGEvent(
                  mouseEventSource: source,
                  mouseType: type,
                  mouseCursorPosition: position,
                  mouseButton: button
              )
        else { return }
        if clickCount > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickCount)
        }
        if dx != 0 || dy != 0 {
            event.setIntegerValueField(.mouseEventDeltaX, value: dx)
            event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        }
        event.post(tap: .cghidEventTap)
    }

    private func currentQuartzCursor(fallback: CGPoint) -> CGPoint {
        if let ev = CGEvent(source: nil) {
            return ev.location
        }
        return fallback
    }

    private static func cgFlags(from modifiers: KeyModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        if modifiers.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        return flags
    }
}
