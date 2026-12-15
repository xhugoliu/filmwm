import Testing
@testable import PaperStripCore

@Suite("Minimal TOML Parser")
struct MinimalTOMLTests {
    @Test("Parses full default template with exact defaults")
    func parseFullDefaultTemplate() throws {
        let config = try PaperStripConfig.parse(toml: PaperStripConfig.defaultTOMLTemplate())
        #expect(config.layout.gap == 16)
        #expect(config.layout.outerTop == 0)
        #expect(config.layout.outerBottom == 0)
        #expect(config.layout.outerLeft == 0)
        #expect(config.layout.outerRight == 0)
        #expect(config.layout.infiniteLoop == true)
        #expect(config.layout.defaultWidth == .app)
        #expect(config.layout.widthPresets == [0.38195, 0.5, 0.61804])
        #expect(config.layout.parkingVisiblePx == 1)
        #expect(config.focus.moveMouseToFocused == false)
        #expect(config.animation.enabled == true)
        #expect(config.animation.durationMs == 180)
        #expect(config.hotkeys.count == 6)
        #expect(config.hotkeys[.focusLeft]?.canonicalString == "Control+Option+B")
        #expect(config.hotkeys[.focusRight]?.canonicalString == "Control+Option+N")
        #expect(config.hotkeys[.moveLeft]?.canonicalString == "Control+Option+V")
        #expect(config.hotkeys[.moveRight]?.canonicalString == "Control+Option+M")
        #expect(config.hotkeys[.cycleWidth]?.canonicalString == "Control+Option+R")
        #expect(config.hotkeys[.toggleFullWidth]?.canonicalString == "Control+Option+F")
        #expect(config.rules.floatBundleIDs.isEmpty)
        #expect(config.rules.rules.isEmpty)
    }

    @Test("Handles multiline arrays, inline comments, strings with #, and [[rule]] tables")
    func multilineArraysCommentsAndArrayOfTables() throws {
        let toml = """
        # Top comment
        [layout]
        gap = 12 # inline comment
        width_presets = [
            0.61804, # out of order -> sorted automatically
            0.38195,
            0.5,
        ]

        [rules]
        float_bundle_ids = [
            "com.apple.calculator", # inline comment
            "com.example.App#1",
        ]

        [[rule]]
        bundle_id = "com.apple.Safari"
        title_regex = 'Settings|Preferences'
        layout = "float"

        [[rule]]
        bundle_id = "com.apple.finder"
        layout = "tile"
        """

        let config = try PaperStripConfig.parse(toml: toml)
        #expect(config.layout.gap == 12)
        #expect(config.layout.widthPresets == [0.38195, 0.5, 0.61804])
        #expect(config.rules.floatBundleIDs == ["com.apple.calculator", "com.example.App#1"])
        #expect(config.rules.rules.count == 2)
        #expect(config.rules.rules[0].bundleID == "com.apple.Safari")
        #expect(config.rules.rules[0].titleRegex == "Settings|Preferences")
        #expect(config.rules.rules[0].layout == .float)
        #expect(config.rules.rules[1].bundleID == "com.apple.finder")
        #expect(config.rules.rules[1].layout == .tile)
    }

    @Test("Reports exact line number on syntax errors")
    func invalidSyntaxReportsLineNumber() {
        let bad = """
        [layout]
        gap = 16
        this_is_broken
        """
        do {
            _ = try MinimalTOMLParser.parse(bad)
            Issue.record("Expected TOMLParseError to be thrown")
        } catch let error as TOMLParseError {
            #expect(error.line == 3)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
