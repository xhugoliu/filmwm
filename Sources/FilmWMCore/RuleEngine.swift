import Foundation

/// Normalized metadata snapshot of a macOS window used for layout disposition decisions.
public struct WindowMetadata: Codable, Equatable, Sendable {
    public let windowID: WindowID
    public let pid: Int32
    public let bundleID: String
    public let appName: String
    public let title: String
    public let axRole: String
    public let axSubrole: String
    public let frame: Rect
    public let isMinimized: Bool
    public let isFullscreen: Bool

    public init(
        windowID: WindowID,
        pid: Int32,
        bundleID: String,
        appName: String,
        title: String,
        axRole: String,
        axSubrole: String,
        frame: Rect,
        isMinimized: Bool = false,
        isFullscreen: Bool = false
    ) {
        self.windowID = windowID
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.axRole = axRole
        self.axSubrole = axSubrole
        self.frame = frame
        self.isMinimized = isMinimized
        self.isFullscreen = isFullscreen
    }
}

public enum WindowDisposition: String, Codable, Equatable, Sendable {
    case tile
    case float
    case ignore
}

/// Evaluates whether a window should join the horizontal tiling strip, stay floating, or be ignored.
public enum RuleEngine {
    /// Minimum geometry threshold below which surfaces are treated as utility strips/popups.
    public static let minimumTileableWidth: Double = 120
    public static let minimumTileableHeight: Double = 80

    public static func evaluate(
        _ window: WindowMetadata,
        rules: RulesConfig
    ) -> WindowDisposition {
        // Ignore minimized, native fullscreen, non-standard surfaces (sheets, dialogs, popovers, menus).
        if window.isMinimized || window.isFullscreen {
            return .ignore
        }
        if window.axRole != "AXWindow" {
            return .ignore
        }
        if window.frame.width < minimumTileableWidth || window.frame.height < minimumTileableHeight {
            return .ignore
        }

        // Priority 1: explicit float bundle ID list always wins.
        if !window.bundleID.isEmpty,
           rules.floatBundleIDs.contains(where: { $0.caseInsensitiveCompare(window.bundleID) == .orderedSame })
        {
            return .float
        }

        // Priority 2: ordered custom rules (first match wins).
        for rule in rules.rules {
            if matches(rule: rule, window: window) {
                return rule.layout == .float ? .float : .tile
            }
        }

        // Priority 3: default fallback — tile standard application windows, ignore auxiliary panels.
        if window.axSubrole == "AXStandardWindow" {
            return .tile
        }
        return .ignore
    }

    private static func matches(rule: WindowRule, window: WindowMetadata) -> Bool {
        if let expectedBundle = rule.bundleID, !expectedBundle.isEmpty {
            if window.bundleID.caseInsensitiveCompare(expectedBundle) != .orderedSame {
                return false
            }
        }
        if let expectedSubrole = rule.axSubrole, !expectedSubrole.isEmpty {
            if window.axSubrole != expectedSubrole {
                return false
            }
        }
        if let pattern = rule.titleRegex, !pattern.isEmpty {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                return false
            }
            let range = NSRange(window.title.startIndex..<window.title.endIndex, in: window.title)
            if regex.firstMatch(in: window.title, range: range) == nil {
                return false
            }
        }
        // Require at least one matcher field so an empty rule never accidentally matches everything.
        return !(rule.bundleID?.isEmpty ?? true)
            || !(rule.axSubrole?.isEmpty ?? true)
            || !(rule.titleRegex?.isEmpty ?? true)
    }
}
