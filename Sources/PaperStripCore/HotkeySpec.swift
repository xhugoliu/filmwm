import Foundation

/// Keyboard actions exposed by PaperStrip.
public enum Action: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case focusLeft = "focus_left"
    case focusRight = "focus_right"
    case moveLeft = "move_left"
    case moveRight = "move_right"
    case cycleWidth = "cycle_width"
    case toggleFullWidth = "toggle_full_width"
}

/// Platform-independent hotkey modifier bitmask.
public struct ModifierFlags: OptionSet, Codable, Equatable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let control = ModifierFlags(rawValue: 1 << 0)
    public static let option = ModifierFlags(rawValue: 1 << 1)
    public static let shift = ModifierFlags(rawValue: 1 << 2)
    public static let command = ModifierFlags(rawValue: 1 << 3)
}

/// Parsed global hotkey chord using standard macOS ANSI virtual key codes.
public struct HotkeySpec: Codable, Equatable, Hashable, Sendable {
    public let modifiers: ModifierFlags
    public let keyCode: UInt32
    public let keyName: String

    public init(modifiers: ModifierFlags, keyCode: UInt32, keyName: String) {
        self.modifiers = modifiers
        self.keyCode = keyCode
        self.keyName = keyName
    }

    public var canonicalString: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("Control") }
        if modifiers.contains(.option) { parts.append("Option") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append("Command") }
        parts.append(keyName)
        return parts.joined(separator: "+")
    }

    public static func parse(_ raw: String) throws -> HotkeySpec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConfigError.invalidHotkey(raw, reason: "Empty hotkey string")
        }

        let tokens = trimmed.split(separator: "+").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard !tokens.isEmpty else {
            throw ConfigError.invalidHotkey(raw, reason: "Missing key")
        }

        var modifiers: ModifierFlags = []
        var keyToken: String?

        for (index, token) in tokens.enumerated() {
            let isLast = index == tokens.count - 1
            switch token {
            case "ctrl", "control":
                modifiers.insert(.control)
            case "opt", "option", "alt":
                modifiers.insert(.option)
            case "shift":
                modifiers.insert(.shift)
            case "cmd", "command", "super", "meta":
                modifiers.insert(.command)
            default:
                if isLast {
                    keyToken = token
                } else {
                    throw ConfigError.invalidHotkey(raw, reason: "Unknown modifier '\(token)'")
                }
            }
        }

        guard let finalKey = keyToken else {
            throw ConfigError.invalidHotkey(raw, reason: "No primary key specified")
        }
        guard !modifiers.isEmpty else {
            throw ConfigError.invalidHotkey(raw, reason: "At least one modifier is required")
        }
        guard let mapped = keyCodeMap[finalKey] else {
            throw ConfigError.invalidHotkey(raw, reason: "Unsupported key '\(finalKey)'")
        }

        return HotkeySpec(modifiers: modifiers, keyCode: mapped.code, keyName: mapped.canonical)
    }

    // Standard macOS virtual key codes (HIToolbox Events.h ANSI layout constants).
    private static let keyCodeMap: [String: (code: UInt32, canonical: String)] = [
        "a": (0x00, "A"), "s": (0x01, "S"), "d": (0x02, "D"), "f": (0x03, "F"),
        "h": (0x04, "H"), "g": (0x05, "G"), "z": (0x06, "Z"), "x": (0x07, "X"),
        "c": (0x08, "C"), "v": (0x09, "V"), "b": (0x0B, "B"), "q": (0x0C, "Q"),
        "w": (0x0D, "W"), "e": (0x0E, "E"), "r": (0x0F, "R"), "y": (0x10, "Y"),
        "t": (0x11, "T"), "1": (0x12, "1"), "2": (0x13, "2"), "3": (0x14, "3"),
        "4": (0x15, "4"), "6": (0x16, "6"), "5": (0x17, "5"), "=": (0x18, "="),
        "9": (0x19, "9"), "7": (0x1A, "7"), "-": (0x1B, "-"), "8": (0x1C, "8"),
        "0": (0x1D, "0"), "]": (0x1E, "]"), "o": (0x1F, "O"), "u": (0x20, "U"),
        "[": (0x21, "["), "i": (0x22, "I"), "p": (0x23, "P"), "return": (0x24, "Return"),
        "enter": (0x24, "Return"), "l": (0x25, "L"), "j": (0x26, "J"), "'": (0x27, "'"),
        "k": (0x28, "K"), ";": (0x29, ";"), "\\": (0x2A, "\\"), ",": (0x2B, ","),
        "/": (0x2C, "/"), "n": (0x2D, "N"), "m": (0x2E, "M"), ".": (0x2F, "."),
        "tab": (0x30, "Tab"), "space": (0x31, "Space"), "`": (0x32, "`"),
        "delete": (0x33, "Delete"), "backspace": (0x33, "Delete"), "escape": (0x35, "Escape"),
        "esc": (0x35, "Escape"),
        "left": (0x7B, "Left"), "right": (0x7C, "Right"),
        "down": (0x7D, "Down"), "up": (0x7E, "Up"),
        "f1": (0x7A, "F1"), "f2": (0x78, "F2"), "f3": (0x63, "F3"), "f4": (0x76, "F4"),
        "f5": (0x60, "F5"), "f6": (0x61, "F6"), "f7": (0x62, "F7"), "f8": (0x64, "F8"),
        "f9": (0x65, "F9"), "f10": (0x6D, "F10"), "f11": (0x67, "F11"), "f12": (0x6F, "F12"),
    ]
}
