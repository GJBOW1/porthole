import CoreGraphics
import Foundation
import PortholeProtocol
import Synchronization

public protocol InputInjecting: Sendable {
    func updateActiveBounds(_ rect: CGRect)
    func movePointerRelative(dx: Double, dy: Double)
    func movePointerAbsolute(normalizedX: Double, normalizedY: Double)
    func setMouseButton(_ button: MouseButtonKind, isDown: Bool)
    func scrollPixels(dx: Double, dy: Double)
    func sendKey(keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers)
    func insertUnicodeText(_ text: String)
    func triggerShortcut(keyCode: UInt16, modifiers: KeyModifiers)
    /// Press (`isDown`) or release a host-side hotkey that the phone is holding, e.g. Wispr Flow push-to-talk.
    func setHotkeyHold(_ kind: HotkeyHoldKind, isDown: Bool)
    func performCommand(_ command: HostCommand)
    func releaseAllHeldInputs()
}

/// Safe in-memory mock used by tests so real CGEvents are never posted during automated runs.
public final class MockInputInjector: InputInjecting, Sendable {
    public enum RecordedEvent: Equatable, Sendable {
        case moveRelative(dx: Double, dy: Double)
        case moveAbsolute(x: Double, y: Double)
        case button(MouseButtonKind, Bool)
        case scroll(dx: Double, dy: Double)
        case key(UInt16, Bool, KeyModifiers)
        case text(String)
        case shortcut(UInt16, KeyModifiers)
        case hotkeyHold(HotkeyHoldKind, Bool)
        case command(HostCommand)
        case releasedAll
    }

    private let eventsMutex = Mutex<[RecordedEvent]>([])

    public init() {}

    public var recordedEvents: [RecordedEvent] {
        eventsMutex.withLock { $0 }
    }

    public func updateActiveBounds(_ rect: CGRect) {}
    public func movePointerRelative(dx: Double, dy: Double) { eventsMutex.withLock { $0.append(.moveRelative(dx: dx, dy: dy)) } }
    public func movePointerAbsolute(normalizedX: Double, normalizedY: Double) { eventsMutex.withLock { $0.append(.moveAbsolute(x: normalizedX, y: normalizedY)) } }
    public func setMouseButton(_ button: MouseButtonKind, isDown: Bool) { eventsMutex.withLock { $0.append(.button(button, isDown)) } }
    public func scrollPixels(dx: Double, dy: Double) { eventsMutex.withLock { $0.append(.scroll(dx: dx, dy: dy)) } }
    public func sendKey(keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers) { eventsMutex.withLock { $0.append(.key(keyCode, isDown, modifiers)) } }
    public func insertUnicodeText(_ text: String) { eventsMutex.withLock { $0.append(.text(text)) } }
    public func triggerShortcut(keyCode: UInt16, modifiers: KeyModifiers) { eventsMutex.withLock { $0.append(.shortcut(keyCode, modifiers)) } }
    public func setHotkeyHold(_ kind: HotkeyHoldKind, isDown: Bool) { eventsMutex.withLock { $0.append(.hotkeyHold(kind, isDown)) } }
    public func performCommand(_ command: HostCommand) { eventsMutex.withLock { $0.append(.command(command)) } }
    public func releaseAllHeldInputs() { eventsMutex.withLock { $0.append(.releasedAll) } }
}

/// Enforces host-side approval gating before dispatching inbound input messages to an `InputInjecting` implementation.
public enum HostSessionInputGate {
    /// Injects an inbound input message if and only if `connection.isApproved` is true.
    /// Returns `true` if an input event was injected, `false` if dropped or non-input.
    @discardableResult
    public static func dispatchIfApproved(
        _ message: PortholeMessage,
        from connection: PortholeConnection,
        into injector: InputInjecting
    ) -> Bool {
        guard connection.isApproved else { return false }
        return dispatch(message, into: injector)
    }

    /// Maps an inbound input message onto the injector (no approval check — callers must gate first).
    /// Returns `true` for input messages, `false` for everything else.
    @discardableResult
    public static func dispatch(_ message: PortholeMessage, into injector: InputInjecting) -> Bool {
        switch message {
        case .pointerMove(let dx, let dy):
            injector.movePointerRelative(dx: dx, dy: dy)
            return true
        case .pointerAbsolute(let x, let y):
            injector.movePointerAbsolute(normalizedX: x, normalizedY: y)
            return true
        case .mouseButton(let btn, let down):
            injector.setMouseButton(btn, isDown: down)
            return true
        case .scroll(let dx, let dy):
            injector.scrollPixels(dx: dx, dy: dy)
            return true
        case .key(let code, let down, let mods):
            injector.sendKey(keyCode: code, isDown: down, modifiers: mods)
            return true
        case .text(let str):
            injector.insertUnicodeText(str)
            return true
        case .shortcut(let code, let mods):
            injector.triggerShortcut(keyCode: code, modifiers: mods)
            return true
        case .hotkeyHold(let kind, let down):
            injector.setHotkeyHold(kind, isDown: down)
            return true
        case .command(let cmd):
            injector.performCommand(cmd)
            return true
        default:
            return false
        }
    }
}
