import Foundation
import Observation
import PortholeProtocol
import SwiftUI

public enum KeyboardLayoutStyle: String, Codable, CaseIterable, Sendable {
    case mac
    case ios

    public var title: String {
        switch self {
        case .mac: return "Mac"
        case .ios: return "iOS"
        }
    }
}

public enum SurfaceInputMode: String, Codable, CaseIterable, Sendable {
    case auto
    case mouse
    case keyboard
    case iosKeyboard

    public var title: String {
        switch self {
        case .auto: return "Auto"
        case .mouse: return "Mouse"
        case .keyboard: return "Keyboard"
        case .iosKeyboard: return "iOS Keyboard"
        }
    }

    public var symbolName: String {
        switch self {
        case .auto: return "hand.point.up.braille"
        case .mouse: return "cursorarrow.motionlines"
        case .keyboard: return "keyboard"
        case .iosKeyboard: return "globe"
        }
    }
}

public enum ChromeTextScale: String, Codable, CaseIterable, Sendable {
    case larger
    case standard
    case moreSpace

    public var title: String {
        switch self {
        case .larger: return "Larger"
        case .standard: return "Default"
        case .moreSpace: return "More Space"
        }
    }

    public var dynamicTypeSize: DynamicTypeSize {
        switch self {
        case .larger: return .xLarge
        case .standard: return .large
        case .moreSpace: return .medium
        }
    }
}

@MainActor
@Observable
public final class ClientSettings {
    public var keyboardLayout: KeyboardLayoutStyle {
        didSet { UserDefaults.standard.set(keyboardLayout.rawValue, forKey: "client.keyboardLayout") }
    }
    public var defaultInputMode: SurfaceInputMode {
        didSet { UserDefaults.standard.set(defaultInputMode.rawValue, forKey: "client.defaultInputMode") }
    }
    public var trackpadSpeed: TrackpadSpeed {
        didSet { UserDefaults.standard.set(trackpadSpeed.rawValue, forKey: "client.trackpadSpeed") }
    }
    public var streamQuality: StreamQuality {
        didSet { UserDefaults.standard.set(streamQuality.rawValue, forKey: "client.streamQuality") }
    }
    public var textScale: ChromeTextScale {
        didSet { UserDefaults.standard.set(textScale.rawValue, forKey: "client.textScale") }
    }
    public var hapticsEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: "client.hapticsEnabled") }
    }
    public var faceIDToOpen: Bool {
        didSet { UserDefaults.standard.set(faceIDToOpen, forKey: "client.faceIDToOpen") }
    }
    /// Mic key drives Wispr Flow's push-to-talk on the Mac instead of the phone's mic. Default on.
    public var useWisprFlowOnMac: Bool {
        didSet { UserDefaults.standard.set(useWisprFlowOnMac, forKey: "client.useWisprFlowOnMac") }
    }

    public init() {
        let d = UserDefaults.standard
        self.keyboardLayout = KeyboardLayoutStyle(rawValue: d.string(forKey: "client.keyboardLayout") ?? "") ?? .mac
        self.defaultInputMode = SurfaceInputMode(rawValue: d.string(forKey: "client.defaultInputMode") ?? "") ?? .auto
        self.trackpadSpeed = TrackpadSpeed(rawValue: d.string(forKey: "client.trackpadSpeed") ?? "") ?? .standard
        self.streamQuality = StreamQuality(rawValue: d.string(forKey: "client.streamQuality") ?? "") ?? .auto
        self.textScale = ChromeTextScale(rawValue: d.string(forKey: "client.textScale") ?? "") ?? .standard
        if d.object(forKey: "client.hapticsEnabled") == nil {
            self.hapticsEnabled = true
        } else {
            self.hapticsEnabled = d.bool(forKey: "client.hapticsEnabled")
        }
        self.faceIDToOpen = d.bool(forKey: "client.faceIDToOpen")
        // One-time migration (Dec 2026): Wispr Flow on the Mac became the default, so existing
        // installs that had the old default (off) flip to on once. Later choices stick.
        if !d.bool(forKey: "client.wisprDefaultMigrated") {
            d.set(true, forKey: "client.useWisprFlowOnMac")
            d.set(true, forKey: "client.wisprDefaultMigrated")
        }
        self.useWisprFlowOnMac = d.bool(forKey: "client.useWisprFlowOnMac")
    }
}

public struct UserShortcut: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var label: String
    public var symbolName: String
    public var keyCode: UInt16
    public var modifiers: KeyModifiers
    /// `nil` means global ("Every app"); non-nil restricts to that Mac app bundle ID.
    public var appBundleID: String?
    public var appDisplayName: String?

    public init(
        id: UUID = UUID(),
        label: String,
        symbolName: String,
        keyCode: UInt16,
        modifiers: KeyModifiers,
        appBundleID: String? = nil,
        appDisplayName: String? = nil
    ) {
        self.id = id
        self.label = label
        self.symbolName = symbolName
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.appBundleID = appBundleID
        self.appDisplayName = appDisplayName
    }

    public static let curatedSymbols: [String] = [
        "camera.viewfinder",
        "doc.on.doc",
        "scissors",
        "arrow.uturn.backward",
        "magnifyingglass",
        "plus.square.on.square",
        "sidebar.left",
        "terminal",
        "play.fill",
        "bolt.fill",
        "bookmark.fill",
        "paintbrush.fill",
        "lock.fill",
        "sparkles",
        "square.and.arrow.up",
        "folder.fill",
        "globe",
        "command"
    ]
}

@MainActor
@Observable
public final class ShortcutStore {
    public private(set) var shortcuts: [UserShortcut] = []
    private let fileURL: URL

    public init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Porthole", isDirectory: true)
        self.fileURL = support.appendingPathComponent("shortcuts.json")
        load()
    }

    public func visibleShortcuts(frontAppBundleID: String?) -> [UserShortcut] {
        shortcuts.filter { item in
            guard let target = item.appBundleID else { return true }
            return target == frontAppBundleID
        }
    }

    public func add(_ shortcut: UserShortcut) {
        shortcuts.append(shortcut)
        save()
    }

    public func remove(id: UUID) {
        shortcuts.removeAll { $0.id == id }
        save()
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([UserShortcut].self, from: data)
        else {
            // Seed two sensible defaults on first launch (Screenshot ⇧⌘4, New Tab ⌘T)
            shortcuts = [
                UserShortcut(label: "⇧⌘4", symbolName: "camera.viewfinder", keyCode: 21, modifiers: [.shift, .command]),
                UserShortcut(label: "⌘T", symbolName: "plus.square.on.square", keyCode: 17, modifiers: [.command])
            ]
            return
        }
        shortcuts = decoded
    }

    private func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(shortcuts) {
            try? data.write(to: fileURL, options: [.atomic])
        }
    }
}
