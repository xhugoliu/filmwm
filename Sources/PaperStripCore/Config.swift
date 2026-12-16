import Foundation

public enum ConfigError: Error, LocalizedError, Equatable, Sendable {
    case invalidHotkey(String, reason: String)
    case invalidValue(field: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidHotkey(let raw, let reason):
            return "Invalid hotkey '\(raw)': \(reason)"
        case .invalidValue(let field, let message):
            return "Invalid config value for '\(field)': \(message)"
        }
    }
}

public enum DefaultWidthMode: String, Codable, Equatable, Sendable {
    case app
    case preset
}

public struct LayoutConfig: Codable, Equatable, Sendable {
    public var gap: Double
    public var outerTop: Double
    public var outerBottom: Double
    public var outerLeft: Double
    public var outerRight: Double
    public var infiniteLoop: Bool
    public var defaultWidth: DefaultWidthMode
    public var widthPresets: [Double]
    public var parkingVisiblePx: Double

    public init(
        gap: Double = 16,
        outerTop: Double = 0,
        outerBottom: Double = 0,
        outerLeft: Double = 0,
        outerRight: Double = 0,
        infiniteLoop: Bool = true,
        defaultWidth: DefaultWidthMode = .app,
        widthPresets: [Double] = [0.38195, 0.5, 0.61804],
        parkingVisiblePx: Double = 1
    ) {
        self.gap = gap
        self.outerTop = outerTop
        self.outerBottom = outerBottom
        self.outerLeft = outerLeft
        self.outerRight = outerRight
        self.infiniteLoop = infiniteLoop
        self.defaultWidth = defaultWidth
        self.widthPresets = widthPresets
        self.parkingVisiblePx = parkingVisiblePx
    }
}

public struct FocusConfig: Codable, Equatable, Sendable {
    public var moveMouseToFocused: Bool

    public init(moveMouseToFocused: Bool = false) {
        self.moveMouseToFocused = moveMouseToFocused
    }
}

public struct AnimationConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var durationMs: Int

    public init(enabled: Bool = true, durationMs: Int = 180) {
        self.enabled = enabled
        self.durationMs = durationMs
    }
}

public enum RuleLayout: String, Codable, Equatable, Sendable {
    case tile
    case float
}

public struct WindowRule: Codable, Equatable, Sendable {
    public var bundleID: String?
    public var titleRegex: String?
    public var axSubrole: String?
    public var layout: RuleLayout

    public init(
        bundleID: String? = nil,
        titleRegex: String? = nil,
        axSubrole: String? = nil,
        layout: RuleLayout
    ) {
        self.bundleID = bundleID
        self.titleRegex = titleRegex
        self.axSubrole = axSubrole
        self.layout = layout
    }
}

public struct RulesConfig: Codable, Equatable, Sendable {
    public var floatBundleIDs: [String]
    public var rules: [WindowRule]

    public init(floatBundleIDs: [String] = [], rules: [WindowRule] = []) {
        self.floatBundleIDs = floatBundleIDs
        self.rules = rules
    }
}

public struct PaperStripConfig: Codable, Equatable, Sendable {
    public var layout: LayoutConfig
    public var focus: FocusConfig
    public var animation: AnimationConfig
    public var hotkeys: [Action: HotkeySpec]
    public var rules: RulesConfig

    public init(
        layout: LayoutConfig = LayoutConfig(),
        focus: FocusConfig = FocusConfig(),
        animation: AnimationConfig = AnimationConfig(),
        hotkeys: [Action: HotkeySpec] = PaperStripConfig.defaultHotkeys,
        rules: RulesConfig = RulesConfig()
    ) {
        self.layout = layout
        self.focus = focus
        self.animation = animation
        self.hotkeys = hotkeys
        self.rules = rules
    }

    public static let defaultHotkeys: [Action: HotkeySpec] = [
        .focusLeft: HotkeySpec(modifiers: [.control, .option], keyCode: 0x0B, keyName: "B"),
        .focusRight: HotkeySpec(modifiers: [.control, .option], keyCode: 0x2D, keyName: "N"),
        .moveLeft: HotkeySpec(modifiers: [.control, .option], keyCode: 0x09, keyName: "V"),
        .moveRight: HotkeySpec(modifiers: [.control, .option], keyCode: 0x2E, keyName: "M"),
        .cycleWidth: HotkeySpec(modifiers: [.control, .option], keyCode: 0x0F, keyName: "R"),
        .toggleFullWidth: HotkeySpec(modifiers: [.control, .option], keyCode: 0x03, keyName: "F"),
    ]

    public static func parse(toml: String) throws -> PaperStripConfig {
        let root = try MinimalTOMLParser.parse(toml)
        var config = PaperStripConfig()

        if let layoutTable = root["layout"]?.tableValue {
            if let v = layoutTable["gap"]?.doubleValue {
                guard v >= 0 else {
                    throw ConfigError.invalidValue(field: "layout.gap", message: "Must be >= 0")
                }
                config.layout.gap = v
            }
            if let v = layoutTable["outer_top"]?.doubleValue { config.layout.outerTop = max(0, v) }
            if let v = layoutTable["outer_bottom"]?.doubleValue { config.layout.outerBottom = max(0, v) }
            if let v = layoutTable["outer_left"]?.doubleValue { config.layout.outerLeft = max(0, v) }
            if let v = layoutTable["outer_right"]?.doubleValue { config.layout.outerRight = max(0, v) }
            if let v = layoutTable["infinite_loop"]?.boolValue { config.layout.infiniteLoop = v }
            if let raw = layoutTable["default_width"]?.stringValue {
                guard let mode = DefaultWidthMode(rawValue: raw.lowercased()) else {
                    throw ConfigError.invalidValue(
                        field: "layout.default_width",
                        message: "Expected 'app' or 'preset', got '\(raw)'"
                    )
                }
                config.layout.defaultWidth = mode
            }
            if let arr = layoutTable["width_presets"]?.arrayValue {
                let ratios = arr.compactMap(\.doubleValue)
                guard !ratios.isEmpty, ratios.allSatisfy({ $0 >= 0.05 && $0 <= 1.0 }) else {
                    throw ConfigError.invalidValue(
                        field: "layout.width_presets",
                        message: "Each preset must be in 0.05...1.0"
                    )
                }
                config.layout.widthPresets = ratios.sorted()
            }
            if let v = layoutTable["parking_visible_px"]?.doubleValue {
                guard v >= 1 && v <= 32 else {
                    throw ConfigError.invalidValue(
                        field: "layout.parking_visible_px",
                        message: "Must be between 1 and 32"
                    )
                }
                config.layout.parkingVisiblePx = v
            }
        }

        if let focusTable = root["focus"]?.tableValue {
            if let v = focusTable["move_mouse_to_focused"]?.boolValue {
                config.focus.moveMouseToFocused = v
            }
        }

        if let animTable = root["animation"]?.tableValue {
            if let v = animTable["enabled"]?.boolValue { config.animation.enabled = v }
            if let v = animTable["duration_ms"]?.intValue {
                config.animation.durationMs = max(0, v)
            }
        }

        if let hotkeysTable = root["hotkeys"]?.tableValue {
            var parsedHotkeys: [Action: HotkeySpec] = [:]
            for action in Action.allCases {
                if let rawValue = hotkeysTable[action.rawValue]?.stringValue {
                    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || trimmed.lowercased() == "none" || trimmed.lowercased() == "unassigned" {
                        continue
                    }
                    parsedHotkeys[action] = try HotkeySpec.parse(trimmed)
                } else if let defaultBinding = PaperStripConfig.defaultHotkeys[action] {
                    parsedHotkeys[action] = defaultBinding
                }
            }
            config.hotkeys = parsedHotkeys
        }

        if let rulesTable = root["rules"]?.tableValue {
            if let arr = rulesTable["float_bundle_ids"]?.arrayValue {
                config.rules.floatBundleIDs = arr.compactMap(\.stringValue)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
        }

        // Support both `[[rule]]` at root and `[[rules.rule]]`
        let ruleEntries = root["rule"]?.arrayValue ?? root["rules"]?.tableValue?["rule"]?.arrayValue ?? []
        var customRules: [WindowRule] = []
        for entry in ruleEntries {
            guard let tbl = entry.tableValue else { continue }
            let rawLayout = tbl["layout"]?.stringValue?.lowercased() ?? "float"
            guard let layout = RuleLayout(rawValue: rawLayout) else {
                throw ConfigError.invalidValue(
                    field: "rule.layout",
                    message: "Expected 'tile' or 'float', got '\(rawLayout)'"
                )
            }
            if let regex = tbl["title_regex"]?.stringValue {
                do {
                    _ = try NSRegularExpression(pattern: regex)
                } catch {
                    throw ConfigError.invalidValue(
                        field: "rule.title_regex",
                        message: "Invalid regex '\(regex)': \(error.localizedDescription)"
                    )
                }
            }
            customRules.append(
                WindowRule(
                    bundleID: tbl["bundle_id"]?.stringValue,
                    titleRegex: tbl["title_regex"]?.stringValue,
                    axSubrole: tbl["ax_subrole"]?.stringValue,
                    layout: layout
                )
            )
        }
        config.rules.rules = customRules

        return config
    }

    /// Canonical TOML template generated on first run if no config exists.
    public static func defaultTOMLTemplate() -> String {
        """
        # PaperStrip configuration
        # Save this file to trigger automatic hot-reload.

        [layout]
        gap = 16
        outer_top = 0
        outer_bottom = 0
        outer_left = 0
        outer_right = 0
        infinite_loop = true
        default_width = "app"
        width_presets = [0.38195, 0.5, 0.61804]
        parking_visible_px = 1

        [focus]
        move_mouse_to_focused = false

        [animation]
        enabled = true
        duration_ms = 180

        [hotkeys]
        focus_left = "Control+Option+B"
        focus_right = "Control+Option+N"
        move_left = "Control+Option+V"
        move_right = "Control+Option+M"
        cycle_width = "Control+Option+R"
        toggle_full_width = "Control+Option+F"

        [rules]
        float_bundle_ids = []
        """
    }
}

public enum PaperStripPaths {
    public static let appVersion = "0.1.0"

    public static func configDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return (xdg as NSString).appendingPathComponent("paperstrip")
        }
        return (homeDirectory as NSString).appendingPathComponent(".config/paperstrip")
    }

    public static func configFilePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        if let explicit = environment["PAPERSTRIP_CONFIG"], !explicit.isEmpty {
            return explicit
        }
        return (configDirectory(environment: environment, homeDirectory: homeDirectory) as NSString)
            .appendingPathComponent("config.toml")
    }

    public static func socketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        uid: UInt32 = getuid()
    ) -> String {
        if let explicit = environment["PAPERSTRIP_SOCKET"], !explicit.isEmpty {
            return explicit
        }
        let cacheCandidate = (homeDirectory as NSString)
            .appendingPathComponent("Library/Caches/paperstrip/ipc.sock")
        // macOS sockaddr_un.sun_path max length is 104 bytes including NUL terminator.
        if cacheCandidate.utf8.count < 96 {
            return cacheCandidate
        }
        return "/tmp/paperstrip-\(uid).sock"
    }

    public static func stateFilePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        if let explicit = environment["PAPERSTRIP_STATE"], !explicit.isEmpty {
            return explicit
        }
        if let xdgState = environment["XDG_STATE_HOME"], !xdgState.isEmpty {
            return ((xdgState as NSString).appendingPathComponent("paperstrip") as NSString)
                .appendingPathComponent("state.json")
        }
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/paperstrip/state.json")
    }
}
