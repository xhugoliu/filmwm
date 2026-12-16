import Foundation

public struct IPCRequest: Codable, Equatable, Sendable {
    public let command: String
    public let argument: String?

    public init(command: String, argument: String? = nil) {
        self.command = command
        self.argument = argument
    }
}

public struct WindowSnapshot: Codable, Equatable, Sendable {
    public let windowID: WindowID
    public let pid: Int32
    public let bundleID: String
    public let appName: String
    public let title: String
    public let columnIndex: Int?
    public let mode: String
    public let visibility: String
    public let isFocused: Bool
    public let frame: Rect

    public init(
        windowID: WindowID,
        pid: Int32,
        bundleID: String,
        appName: String,
        title: String,
        columnIndex: Int?,
        mode: String,
        visibility: String,
        isFocused: Bool,
        frame: Rect
    ) {
        self.windowID = windowID
        self.pid = pid
        self.bundleID = bundleID
        self.appName = appName
        self.title = title
        self.columnIndex = columnIndex
        self.mode = mode
        self.visibility = visibility
        self.isFocused = isFocused
        self.frame = frame
    }
}

public struct DisplaySnapshot: Codable, Equatable, Sendable {
    public let name: String
    public let frame: Rect
    public let usableFrame: Rect
    public let gap: Double
    public let outerTop: Double
    public let outerBottom: Double
    public let outerLeft: Double
    public let outerRight: Double

    public init(
        name: String,
        frame: Rect,
        usableFrame: Rect,
        gap: Double,
        outerTop: Double,
        outerBottom: Double,
        outerLeft: Double,
        outerRight: Double
    ) {
        self.name = name
        self.frame = frame
        self.usableFrame = usableFrame
        self.gap = gap
        self.outerTop = outerTop
        self.outerBottom = outerBottom
        self.outerLeft = outerLeft
        self.outerRight = outerRight
    }
}

public struct StatusPayload: Codable, Equatable, Sendable {
    public let version: String
    public let configPath: String
    public let accessibilityTrusted: Bool
    public let display: DisplaySnapshot?
    public let hotkeys: [String: String]
    public let windows: [WindowSnapshot]

    public init(
        version: String,
        configPath: String,
        accessibilityTrusted: Bool,
        display: DisplaySnapshot?,
        hotkeys: [String: String],
        windows: [WindowSnapshot]
    ) {
        self.version = version
        self.configPath = configPath
        self.accessibilityTrusted = accessibilityTrusted
        self.display = display
        self.hotkeys = hotkeys
        self.windows = windows
    }
}

public struct RulesPayload: Codable, Equatable, Sendable {
    public let floatBundleIDs: [String]
    public let rules: [WindowRule]

    public init(floatBundleIDs: [String], rules: [WindowRule]) {
        self.floatBundleIDs = floatBundleIDs
        self.rules = rules
    }
}

public struct IPCResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let message: String?
    public let status: StatusPayload?
    public let focused: WindowSnapshot?
    public let rules: RulesPayload?

    public init(
        ok: Bool,
        message: String? = nil,
        status: StatusPayload? = nil,
        focused: WindowSnapshot? = nil,
        rules: RulesPayload? = nil
    ) {
        self.ok = ok
        self.message = message
        self.status = status
        self.focused = focused
        self.rules = rules
    }
}
