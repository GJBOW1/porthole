import Foundation
import PortholeProtocol

public enum MacKeyRole: Equatable, Hashable, Sendable {
    case character(primary: String, shifted: String?, keyCode: UInt16)
    case action(label: String, symbol: String?, keyCode: UInt16)
    case modifier(label: String, symbol: String, flag: KeyModifiers, keyCode: UInt16)
    case layerToggle(label: String)
    case microphone
    /// Left/Right mouse button key: clicks at the current remote cursor.
    case mouseClick(MouseButtonKind)
    case arrowCluster
}

public struct MacKeySpec: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let role: MacKeyRole
    public let relativeWidth: Double

    public init(id: String, role: MacKeyRole, relativeWidth: Double = 1.0) {
        self.id = id
        self.role = role
        self.relativeWidth = relativeWidth
    }
}

/// Canonical macOS virtual keycodes (`Events.h` kVK_ANSI_* / kVK_*).
public enum MacKeyCatalog {
    public static func fullMacRows() -> [[MacKeySpec]] {
        [
            // Row 0: esc + number row + delete
            [
                .init(id: "esc", role: .action(label: "esc", symbol: nil, keyCode: 53), relativeWidth: 1.15),
                .init(id: "1", role: .character(primary: "1", shifted: "!", keyCode: 18)),
                .init(id: "2", role: .character(primary: "2", shifted: "@", keyCode: 19)),
                .init(id: "3", role: .character(primary: "3", shifted: "#", keyCode: 20)),
                .init(id: "4", role: .character(primary: "4", shifted: "$", keyCode: 21)),
                .init(id: "5", role: .character(primary: "5", shifted: "%", keyCode: 23)),
                .init(id: "6", role: .character(primary: "6", shifted: "^", keyCode: 22)),
                .init(id: "7", role: .character(primary: "7", shifted: "&", keyCode: 26)),
                .init(id: "8", role: .character(primary: "8", shifted: "*", keyCode: 28)),
                .init(id: "9", role: .character(primary: "9", shifted: "(", keyCode: 25)),
                .init(id: "0", role: .character(primary: "0", shifted: ")", keyCode: 29)),
                .init(id: "minus", role: .character(primary: "-", shifted: "_", keyCode: 27)),
                .init(id: "equal", role: .character(primary: "=", shifted: "+", keyCode: 24)),
                .init(id: "delete", role: .action(label: "delete", symbol: "delete.left", keyCode: 51), relativeWidth: 1.45)
            ],
            // Row 1: tab + QWERTY + brackets + backslash
            [
                .init(id: "tab", role: .action(label: "tab", symbol: "arrow.right.to.line", keyCode: 48), relativeWidth: 1.35),
                .init(id: "q", role: .character(primary: "q", shifted: "Q", keyCode: 12)),
                .init(id: "w", role: .character(primary: "w", shifted: "W", keyCode: 13)),
                .init(id: "e", role: .character(primary: "e", shifted: "E", keyCode: 14)),
                .init(id: "r", role: .character(primary: "r", shifted: "R", keyCode: 15)),
                .init(id: "t", role: .character(primary: "t", shifted: "T", keyCode: 17)),
                .init(id: "y", role: .character(primary: "y", shifted: "Y", keyCode: 16)),
                .init(id: "u", role: .character(primary: "u", shifted: "U", keyCode: 32)),
                .init(id: "i", role: .character(primary: "i", shifted: "I", keyCode: 34)),
                .init(id: "o", role: .character(primary: "o", shifted: "O", keyCode: 31)),
                .init(id: "p", role: .character(primary: "p", shifted: "P", keyCode: 35)),
                .init(id: "lbracket", role: .character(primary: "[", shifted: "{", keyCode: 33)),
                .init(id: "rbracket", role: .character(primary: "]", shifted: "}", keyCode: 30)),
                .init(id: "backslash", role: .character(primary: "\\", shifted: "|", keyCode: 42), relativeWidth: 1.15)
            ],
            // Row 2: caps + ASDF + return
            [
                .init(id: "caps", role: .modifier(label: "caps", symbol: "capslock", flag: .capsLock, keyCode: 57), relativeWidth: 1.65),
                .init(id: "a", role: .character(primary: "a", shifted: "A", keyCode: 0)),
                .init(id: "s", role: .character(primary: "s", shifted: "S", keyCode: 1)),
                .init(id: "d", role: .character(primary: "d", shifted: "D", keyCode: 2)),
                .init(id: "f", role: .character(primary: "f", shifted: "F", keyCode: 3)),
                .init(id: "g", role: .character(primary: "g", shifted: "G", keyCode: 5)),
                .init(id: "h", role: .character(primary: "h", shifted: "H", keyCode: 4)),
                .init(id: "j", role: .character(primary: "j", shifted: "J", keyCode: 38)),
                .init(id: "k", role: .character(primary: "k", shifted: "K", keyCode: 40)),
                .init(id: "l", role: .character(primary: "l", shifted: "L", keyCode: 37)),
                .init(id: "semicolon", role: .character(primary: ";", shifted: ":", keyCode: 41)),
                .init(id: "quote", role: .character(primary: "'", shifted: "\"", keyCode: 39)),
                .init(id: "return", role: .action(label: "return", symbol: "return", keyCode: 36), relativeWidth: 1.75)
            ],
            // Row 3: shift + ZXCV + right shift
            [
                .init(id: "lshift", role: .modifier(label: "shift", symbol: "shift", flag: .shift, keyCode: 56), relativeWidth: 2.15),
                .init(id: "z", role: .character(primary: "z", shifted: "Z", keyCode: 6)),
                .init(id: "x", role: .character(primary: "x", shifted: "X", keyCode: 7)),
                .init(id: "c", role: .character(primary: "c", shifted: "C", keyCode: 8)),
                .init(id: "v", role: .character(primary: "v", shifted: "V", keyCode: 9)),
                .init(id: "b", role: .character(primary: "b", shifted: "B", keyCode: 11)),
                .init(id: "n", role: .character(primary: "n", shifted: "N", keyCode: 45)),
                .init(id: "m", role: .character(primary: "m", shifted: "M", keyCode: 46)),
                .init(id: "comma", role: .character(primary: ",", shifted: "<", keyCode: 43)),
                .init(id: "period", role: .character(primary: ".", shifted: ">", keyCode: 47)),
                .init(id: "slash", role: .character(primary: "/", shifted: "?", keyCode: 44)),
                .init(id: "rshift", role: .modifier(label: "shift", symbol: "shift", flag: .shift, keyCode: 60), relativeWidth: 2.15)
            ],
            // Row 4: mic, fn, ctrl, opt, cmd, space, cmd, opt, arrows
            [
                .init(id: "mic", role: .microphone, relativeWidth: 1.15),
                .init(id: "fn", role: .modifier(label: "fn", symbol: "globe", flag: .function, keyCode: 63), relativeWidth: 1.0),
                .init(id: "lctrl", role: .modifier(label: "control", symbol: "control", flag: .control, keyCode: 59), relativeWidth: 1.05),
                .init(id: "lopt", role: .modifier(label: "option", symbol: "option", flag: .option, keyCode: 58), relativeWidth: 1.05),
                .init(id: "lcmd", role: .modifier(label: "command", symbol: "command", flag: .command, keyCode: 55), relativeWidth: 1.25),
                .init(id: "leftclick", role: .mouseClick(.left), relativeWidth: 1.0),
                .init(id: "space", role: .action(label: "", symbol: nil, keyCode: 49), relativeWidth: 2.5),
                .init(id: "rightclick", role: .mouseClick(.right), relativeWidth: 1.0),
                .init(id: "rcmd", role: .modifier(label: "command", symbol: "command", flag: .command, keyCode: 54), relativeWidth: 1.25),
                .init(id: "ropt", role: .modifier(label: "option", symbol: "option", flag: .option, keyCode: 61), relativeWidth: 1.0),
                .init(id: "arrows", role: .arrowCluster, relativeWidth: 2.4)
            ]
        ]
    }

    /// Compact phone width layout with dedicated "123" / "ABC" toggle so keys stay comfortable in portrait.
    public static func compactPhoneRows(showingNumbersLayer: Bool) -> [[MacKeySpec]] {
        if !showingNumbersLayer {
            return [
                [
                    .init(id: "1", role: .character(primary: "1", shifted: "!", keyCode: 18)),
                    .init(id: "2", role: .character(primary: "2", shifted: "@", keyCode: 19)),
                    .init(id: "3", role: .character(primary: "3", shifted: "#", keyCode: 20)),
                    .init(id: "4", role: .character(primary: "4", shifted: "$", keyCode: 21)),
                    .init(id: "5", role: .character(primary: "5", shifted: "%", keyCode: 23)),
                    .init(id: "6", role: .character(primary: "6", shifted: "^", keyCode: 22)),
                    .init(id: "7", role: .character(primary: "7", shifted: "&", keyCode: 26)),
                    .init(id: "8", role: .character(primary: "8", shifted: "*", keyCode: 28)),
                    .init(id: "9", role: .character(primary: "9", shifted: "(", keyCode: 25)),
                    .init(id: "0", role: .character(primary: "0", shifted: ")", keyCode: 29))
                ],
                [
                    .init(id: "q", role: .character(primary: "q", shifted: "Q", keyCode: 12)),
                    .init(id: "w", role: .character(primary: "w", shifted: "W", keyCode: 13)),
                    .init(id: "e", role: .character(primary: "e", shifted: "E", keyCode: 14)),
                    .init(id: "r", role: .character(primary: "r", shifted: "R", keyCode: 15)),
                    .init(id: "t", role: .character(primary: "t", shifted: "T", keyCode: 17)),
                    .init(id: "y", role: .character(primary: "y", shifted: "Y", keyCode: 16)),
                    .init(id: "u", role: .character(primary: "u", shifted: "U", keyCode: 32)),
                    .init(id: "i", role: .character(primary: "i", shifted: "I", keyCode: 34)),
                    .init(id: "o", role: .character(primary: "o", shifted: "O", keyCode: 31)),
                    .init(id: "p", role: .character(primary: "p", shifted: "P", keyCode: 35))
                ],
                [
                    .init(id: "tab", role: .action(label: "⇥", symbol: nil, keyCode: 48), relativeWidth: 1.05),
                    .init(id: "a", role: .character(primary: "a", shifted: "A", keyCode: 0)),
                    .init(id: "s", role: .character(primary: "s", shifted: "S", keyCode: 1)),
                    .init(id: "d", role: .character(primary: "d", shifted: "D", keyCode: 2)),
                    .init(id: "f", role: .character(primary: "f", shifted: "F", keyCode: 3)),
                    .init(id: "g", role: .character(primary: "g", shifted: "G", keyCode: 5)),
                    .init(id: "h", role: .character(primary: "h", shifted: "H", keyCode: 4)),
                    .init(id: "j", role: .character(primary: "j", shifted: "J", keyCode: 38)),
                    .init(id: "k", role: .character(primary: "k", shifted: "K", keyCode: 40)),
                    .init(id: "l", role: .character(primary: "l", shifted: "L", keyCode: 37)),
                    .init(id: "return", role: .action(label: "⏎", symbol: "return", keyCode: 36), relativeWidth: 1.25)
                ],
                [
                    .init(id: "lshift", role: .modifier(label: "shift", symbol: "shift", flag: .shift, keyCode: 56), relativeWidth: 1.35),
                    .init(id: "z", role: .character(primary: "z", shifted: "Z", keyCode: 6)),
                    .init(id: "x", role: .character(primary: "x", shifted: "X", keyCode: 7)),
                    .init(id: "c", role: .character(primary: "c", shifted: "C", keyCode: 8)),
                    .init(id: "v", role: .character(primary: "v", shifted: "V", keyCode: 9)),
                    .init(id: "b", role: .character(primary: "b", shifted: "B", keyCode: 11)),
                    .init(id: "n", role: .character(primary: "n", shifted: "N", keyCode: 45)),
                    .init(id: "m", role: .character(primary: "m", shifted: "M", keyCode: 46)),
                    .init(id: "delete", role: .action(label: "", symbol: "delete.left", keyCode: 51), relativeWidth: 1.35)
                ],
                [
                    .init(id: "mic", role: .microphone, relativeWidth: 1.15),
                    .init(id: "layer", role: .layerToggle(label: "123"), relativeWidth: 1.15),
                    .init(id: "lctrl", role: .modifier(label: "⌃", symbol: "control", flag: .control, keyCode: 59), relativeWidth: 1.0),
                    .init(id: "lopt", role: .modifier(label: "⌥", symbol: "option", flag: .option, keyCode: 58), relativeWidth: 1.0),
                    .init(id: "lcmd", role: .modifier(label: "⌘", symbol: "command", flag: .command, keyCode: 55), relativeWidth: 1.15),
                    .init(id: "leftclick", role: .mouseClick(.left), relativeWidth: 0.7),
                    .init(id: "space", role: .action(label: "", symbol: nil, keyCode: 49), relativeWidth: 1.5),
                    .init(id: "rightclick", role: .mouseClick(.right), relativeWidth: 0.7),
                    .init(id: "arrows", role: .arrowCluster, relativeWidth: 2.3)
                ]
            ]
        } else {
            return [
                [
                    .init(id: "esc", role: .action(label: "esc", symbol: nil, keyCode: 53), relativeWidth: 1.2),
                    .init(id: "grave", role: .character(primary: "`", shifted: "~", keyCode: 50)),
                    .init(id: "minus", role: .character(primary: "-", shifted: "_", keyCode: 27)),
                    .init(id: "equal", role: .character(primary: "=", shifted: "+", keyCode: 24)),
                    .init(id: "lbracket", role: .character(primary: "[", shifted: "{", keyCode: 33)),
                    .init(id: "rbracket", role: .character(primary: "]", shifted: "}", keyCode: 30)),
                    .init(id: "backslash", role: .character(primary: "\\", shifted: "|", keyCode: 42)),
                    .init(id: "semicolon", role: .character(primary: ";", shifted: ":", keyCode: 41)),
                    .init(id: "quote", role: .character(primary: "'", shifted: "\"", keyCode: 39))
                ],
                [
                    .init(id: "comma", role: .character(primary: ",", shifted: "<", keyCode: 43)),
                    .init(id: "period", role: .character(primary: ".", shifted: ">", keyCode: 47)),
                    .init(id: "slash", role: .character(primary: "/", shifted: "?", keyCode: 44)),
                    .init(id: "f1", role: .action(label: "F1", symbol: nil, keyCode: 122)),
                    .init(id: "f2", role: .action(label: "F2", symbol: nil, keyCode: 120)),
                    .init(id: "f3", role: .action(label: "F3", symbol: nil, keyCode: 99)),
                    .init(id: "f4", role: .action(label: "F4", symbol: nil, keyCode: 118)),
                    .init(id: "f5", role: .action(label: "F5", symbol: nil, keyCode: 96))
                ],
                [
                    .init(id: "caps", role: .modifier(label: "caps", symbol: "capslock", flag: .capsLock, keyCode: 57), relativeWidth: 1.4),
                    .init(id: "fn", role: .modifier(label: "fn", symbol: "globe", flag: .function, keyCode: 63), relativeWidth: 1.2),
                    .init(id: "home", role: .action(label: "↖", symbol: nil, keyCode: 115)),
                    .init(id: "end", role: .action(label: "↘", symbol: nil, keyCode: 119)),
                    .init(id: "pgup", role: .action(label: "⇞", symbol: nil, keyCode: 116)),
                    .init(id: "pgdn", role: .action(label: "⇟", symbol: nil, keyCode: 121)),
                    .init(id: "fwdDel", role: .action(label: "⌦", symbol: nil, keyCode: 117)),
                    .init(id: "return", role: .action(label: "⏎", symbol: "return", keyCode: 36), relativeWidth: 1.4)
                ],
                [
                    .init(id: "lshift", role: .modifier(label: "shift", symbol: "shift", flag: .shift, keyCode: 56), relativeWidth: 1.5),
                    .init(id: "1", role: .character(primary: "1", shifted: "!", keyCode: 18)),
                    .init(id: "2", role: .character(primary: "2", shifted: "@", keyCode: 19)),
                    .init(id: "3", role: .character(primary: "3", shifted: "#", keyCode: 20)),
                    .init(id: "4", role: .character(primary: "4", shifted: "$", keyCode: 21)),
                    .init(id: "5", role: .character(primary: "5", shifted: "%", keyCode: 23)),
                    .init(id: "delete", role: .action(label: "", symbol: "delete.left", keyCode: 51), relativeWidth: 1.5)
                ],
                [
                    .init(id: "mic", role: .microphone, relativeWidth: 1.15),
                    .init(id: "layer", role: .layerToggle(label: "ABC"), relativeWidth: 1.15),
                    .init(id: "lctrl", role: .modifier(label: "⌃", symbol: "control", flag: .control, keyCode: 59), relativeWidth: 1.0),
                    .init(id: "lopt", role: .modifier(label: "⌥", symbol: "option", flag: .option, keyCode: 58), relativeWidth: 1.0),
                    .init(id: "lcmd", role: .modifier(label: "⌘", symbol: "command", flag: .command, keyCode: 55), relativeWidth: 1.15),
                    .init(id: "leftclick", role: .mouseClick(.left), relativeWidth: 0.7),
                    .init(id: "space", role: .action(label: "", symbol: nil, keyCode: 49), relativeWidth: 1.5),
                    .init(id: "rightclick", role: .mouseClick(.right), relativeWidth: 0.7),
                    .init(id: "arrows", role: .arrowCluster, relativeWidth: 2.3)
                ]
            ]
        }
    }

    public static func displayChord(keyCode: UInt16, modifiers: KeyModifiers) -> String {
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        out += keyName(for: keyCode)
        return out
    }

    public static func keyName(for keyCode: UInt16) -> String {
        let map: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
            11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2",
            20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8",
            29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "↩", 37: "L",
            38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M",
            47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        return map[keyCode] ?? "Key\(keyCode)"
    }
}
