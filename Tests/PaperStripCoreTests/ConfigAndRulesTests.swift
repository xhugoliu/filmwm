import Testing
@testable import PaperStripCore

@Suite("Config, Hotkeys, and Window Rules")
struct ConfigAndRulesTests {
    @Test("Parses hotkey aliases and rejects invalid definitions")
    func hotkeyParsingAndAliases() throws {
        let a = try HotkeySpec.parse("ctrl+alt+n")
        #expect(a.canonicalString == "Control+Option+N")
        #expect(a.keyCode == 0x2D)

        let b = try HotkeySpec.parse("Command + Shift + Left")
        #expect(b.canonicalString == "Shift+Command+Left")
        #expect(b.keyCode == 0x7B)

        #expect(throws: ConfigError.self) {
            _ = try HotkeySpec.parse("N")
        }
        #expect(throws: ConfigError.self) {
            _ = try HotkeySpec.parse("Control+UnknownKey")
        }
    }

    @Test("Unassigned hotkeys are skipped while unspecified keys keep defaults")
    func unassignedHotkeySkipped() throws {
        let toml = """
        [hotkeys]
        focus_left = "none"
        focus_right = "Control+Option+N"
        """
        let cfg = try PaperStripConfig.parse(toml: toml)
        #expect(cfg.hotkeys[.focusLeft] == nil)
        #expect(cfg.hotkeys[.focusRight]?.canonicalString == "Control+Option+N")
        #expect(cfg.hotkeys[.cycleWidth]?.canonicalString == "Control+Option+R")
    }

    @Test("Enforces rule priority and ignores dialogs, minimized, and tiny windows")
    func rulePriorityAndFiltering() {
        let rules = RulesConfig(
            floatBundleIDs: ["com.apple.calculator"],
            rules: [
                WindowRule(bundleID: "com.google.Chrome", titleRegex: "Picture in Picture", layout: .float),
                WindowRule(bundleID: "com.apple.calculator", layout: .tile),
            ]
        )

        let standardChrome = WindowMetadata(
            windowID: 1, pid: 100, bundleID: "com.google.Chrome", appName: "Chrome",
            title: "Docs", axRole: "AXWindow", axSubrole: "AXStandardWindow",
            frame: Rect(x: 0, y: 30, width: 1000, height: 800)
        )
        #expect(RuleEngine.evaluate(standardChrome, rules: rules) == .tile)

        let pipChrome = WindowMetadata(
            windowID: 2, pid: 100, bundleID: "com.google.Chrome", appName: "Chrome",
            title: "Picture in Picture", axRole: "AXWindow", axSubrole: "AXStandardWindow",
            frame: Rect(x: 0, y: 30, width: 400, height: 300)
        )
        #expect(RuleEngine.evaluate(pipChrome, rules: rules) == .float)

        let calc = WindowMetadata(
            windowID: 3, pid: 101, bundleID: "com.apple.calculator", appName: "Calculator",
            title: "Calculator", axRole: "AXWindow", axSubrole: "AXStandardWindow",
            frame: Rect(x: 0, y: 30, width: 300, height: 400)
        )
        #expect(RuleEngine.evaluate(calc, rules: rules) == .float)

        let dialog = WindowMetadata(
            windowID: 4, pid: 102, bundleID: "com.apple.finder", appName: "Finder",
            title: "Open", axRole: "AXWindow", axSubrole: "AXDialog",
            frame: Rect(x: 0, y: 30, width: 600, height: 400)
        )
        #expect(RuleEngine.evaluate(dialog, rules: rules) == .ignore)

        let minimized = WindowMetadata(
            windowID: 5, pid: 103, bundleID: "com.apple.Music", appName: "Music",
            title: "Music", axRole: "AXWindow", axSubrole: "AXStandardWindow",
            frame: Rect(x: 0, y: 30, width: 900, height: 700), isMinimized: true
        )
        #expect(RuleEngine.evaluate(minimized, rules: rules) == .ignore)

        let tiny = WindowMetadata(
            windowID: 6, pid: 104, bundleID: "com.example.Helper", appName: "Helper",
            title: "Tip", axRole: "AXWindow", axSubrole: "AXStandardWindow",
            frame: Rect(x: 0, y: 30, width: 80, height: 40)
        )
        #expect(RuleEngine.evaluate(tiny, rules: rules) == .ignore)
    }
}
