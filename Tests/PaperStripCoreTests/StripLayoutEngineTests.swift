import Testing
@testable import PaperStripCore

@Suite("Strip Layout Engine")
struct StripLayoutEngineTests {
    // Mirrors 2304x1296 display with 30px menu bar (usable Quartz y=30, h=1266).
    let usable = Rect(x: 0, y: 30, width: 2304, height: 1266)
    let config = LayoutConfig(
        gap: 16,
        outerTop: 0,
        outerBottom: 0,
        outerLeft: 0,
        outerRight: 0,
        infiniteLoop: true,
        defaultWidth: .app,
        widthPresets: [0.38195, 0.5, 0.61804],
        parkingVisiblePx: 1
    )

    @Test("Converts AppKit coordinates to Quartz coordinates accurately")
    func appKitToQuartzConversion() {
        let primaryQuartz = ScreenCoordinates.appKitToQuartz(
            appKitFrame: Rect(x: 0, y: 0, width: 2304, height: 1266),
            primaryScreenHeight: 1296
        )
        #expect(primaryQuartz == Rect(x: 0, y: 30, width: 2304, height: 1266))

        let withDock = ScreenCoordinates.appKitToQuartz(
            appKitFrame: Rect(x: 0, y: 60, width: 2304, height: 1206),
            primaryScreenHeight: 1296
        )
        #expect(withDock == Rect(x: 0, y: 30, width: 2304, height: 1206))

        let roundTrip = ScreenCoordinates.quartzToAppKit(
            quartzFrame: withDock,
            primaryScreenHeight: 1296
        )
        #expect(roundTrip == Rect(x: 0, y: 60, width: 2304, height: 1206))
    }

    @Test("Strictly centers focused column even when two 50% windows fit on screen")
    func twoHalfWidthWindowsAlwaysCenterFocusedWindow() {
        var state = StripState()
        state.insertWindow(id: 1, initialWidth: 1144, defaultWidthMode: .preset, presets: [0.5])
        state.insertWindow(id: 2, initialWidth: 1144, defaultWidthMode: .preset, presets: [0.5])
        state.focus(id: 1)

        let placements = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(placements.count == 2)

        // (2304 - 16) * 0.5 = 1144. Focused window strictly centered: (2304 - 1144) / 2 = 580.
        #expect(placements[0].targetFrame == Rect(x: 580, y: 30, width: 1144, height: 1266))
        #expect(placements[0].visibility == .focused)

        // Neighbor sits 16px to the right: 580 + 1144 + 16 = 1740.
        #expect(placements[1].targetFrame == Rect(x: 1740, y: 30, width: 1144, height: 1266))
        #expect(placements[1].visibility == .visible)
    }

    @Test("Golden ratio presets plus inner gap fill exact display width")
    func goldenRatioPresetsSumCleanlyWithGap() {
        let small = StripLayoutEngine.resolveWidth(
            for: StripColumn(id: 1, widthSpec: .proportion(0.38195)),
            innerWidth: 2304,
            gap: 16
        )
        let half = StripLayoutEngine.resolveWidth(
            for: StripColumn(id: 2, widthSpec: .proportion(0.5)),
            innerWidth: 2304,
            gap: 16
        )
        let large = StripLayoutEngine.resolveWidth(
            for: StripColumn(id: 3, widthSpec: .proportion(0.61804)),
            innerWidth: 2304,
            gap: 16
        )
        #expect(small == 874)
        #expect(half == 1144)
        #expect(large == 1414)
        #expect(small + 16 + large == 2304)
        #expect(half + 16 + half == 2304)
    }

    @Test("Parks offscreen columns at 1px screen edge while keeping neighbors spaced")
    func offscreenWindowsParkAtOnePixelEdge() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .appInitial(980)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.61804)),
                StripColumn(id: 4, widthSpec: .proportion(0.5)),
                StripColumn(id: 5, widthSpec: .proportion(0.5)),
            ],
            focusedID: 3
        )
        let placements = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)

        #expect(placements[2].targetFrame.x == 445)
        #expect(placements[2].visibility == .focused)

        #expect(placements[1].targetFrame.x == -715)
        #expect(placements[1].visibility == .visible)

        #expect(placements[0].targetFrame.x == -979)
        #expect(placements[0].visibility == .parkedLeft)

        #expect(placements[3].targetFrame.x == 1875)
        #expect(placements[3].visibility == .visible)

        #expect(placements[4].targetFrame.x == 2303)
        #expect(placements[4].visibility == .parkedRight)

        state.focus(id: 5)
        #expect(state.focusAdjacent(.right, infiniteLoop: true) == 1)
        #expect(state.focusAdjacent(.left, infiniteLoop: true) == 5)
    }

    @Test("Moves columns with wrap-around, cycles presets, and toggles full width")
    func moveColumnAndCycleAndFullWidthToggle() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .appInitial(980)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.61804)),
            ],
            focusedID: 1
        )

        #expect(state.moveFocused(.left, infiniteLoop: true) == true)
        #expect(state.columns.map(\.id) == [2, 3, 1])

        #expect(state.moveFocused(.right, infiniteLoop: true) == true)
        #expect(state.columns.map(\.id) == [1, 2, 3])

        #expect(
            state.cycleFocusedWidth(presets: config.widthPresets, innerWidth: 2304, gap: 16)
                == .proportion(0.5)
        )
        #expect(
            state.cycleFocusedWidth(presets: config.widthPresets, innerWidth: 2304, gap: 16)
                == .proportion(0.61804)
        )
        #expect(
            state.cycleFocusedWidth(presets: config.widthPresets, innerWidth: 2304, gap: 16)
                == .proportion(0.38195)
        )

        #expect(state.toggleFocusedFullWidth() == .fullWidth)
        let fullPlacements = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(fullPlacements[0].targetFrame == Rect(x: 0, y: 30, width: 2304, height: 1266))

        #expect(state.toggleFocusedFullWidth() == .proportion(0.38195))
    }

    @Test("Fixed-width window readback preserves exact symmetrical 16px gaps even across R/F presses")
    func fixedWidthWindowFeedbackKeepsSymmetricalGaps() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
            ],
            focusedID: 2
        )

        // System Settings refuses 1144 and settles at 740 -> learns knownMaxWidth = 740.
        let changed = state.recordSettledWidth(id: 2, observedWidth: 740, requestedWidth: 1144)
        #expect(changed == true)
        #expect(state.columns[1].knownMaxWidth == 740)

        let placements = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        let left = placements[0].logicalFrame
        let center = placements[1].logicalFrame
        let right = placements[2].logicalFrame

        #expect(center.width == 740)
        #expect(center.x - left.maxX == 16)
        #expect(right.x - center.maxX == 16)
        #expect(abs(center.minX - (usable.maxX - center.maxX)) <= 1.0)

        // Pressing Ctrl+Opt+F or Ctrl+Opt+R on fixed-width window must NOT reopen a huge gap!
        _ = state.toggleFocusedFullWidth()
        let fullAttempt = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(fullAttempt[1].logicalFrame.width == 740)
        #expect(fullAttempt[1].logicalFrame.x - fullAttempt[0].logicalFrame.maxX == 16)
        #expect(fullAttempt[2].logicalFrame.x - fullAttempt[1].logicalFrame.maxX == 16)
    }

    @Test("Rapid width cycling and full-width toggling stay deterministic even under min-width clamping")
    func rapidCycleAndFullWidthWithMinWidthClamping() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.38195)),
            ],
            focusedID: 1
        )
        // Music refuses 874 and clamps to 980 -> learns knownMinWidth = 980.
        #expect(state.recordSettledWidth(id: 1, observedWidth: 980, requestedWidth: 874) == true)
        #expect(state.columns[0].knownMinWidth == 980)

        // Even though observed width was clamped to 980 (> 874), cycling steps deterministically 0 -> 1 -> 2 -> 0
        #expect(state.cycleFocusedWidth(presets: config.widthPresets, innerWidth: 2304, gap: 16) == .proportion(0.5))
        #expect(StripLayoutEngine.resolveWidth(for: state.columns[0], innerWidth: 2304, gap: 16) == 1144)

        // Rapid F -> F -> F -> F cleanly alternates full width and 0.5
        #expect(state.toggleFocusedFullWidth() == .fullWidth)
        #expect(state.toggleFocusedFullWidth() == .proportion(0.5))
        #expect(state.toggleFocusedFullWidth() == .fullWidth)
        // Pressing R while fullWidth resets cleanly to smallest preset, still respecting knownMinWidth = 980
        #expect(state.cycleFocusedWidth(presets: config.widthPresets, innerWidth: 2304, gap: 16) == .proportion(0.38195))
        #expect(StripLayoutEngine.resolveWidth(for: state.columns[0], innerWidth: 2304, gap: 16) == 980)
        #expect(state.toggleFocusedFullWidth() == .fullWidth)
        #expect(state.toggleFocusedFullWidth() == .proportion(0.38195))
    }

    @Test("Rescue frame pulls parked offscreen windows back centered inside usable display")
    func rescueFramePullsParkedWindowsBackOnScreen() {
        let parkedLeft = Rect(x: -1143, y: 30, width: 1144, height: 1266)
        let rescuedLeft = StripLayoutEngine.rescueFrame(for: parkedLeft, usableFrame: usable)
        #expect(rescuedLeft == Rect(x: 580, y: 30, width: 1144, height: 1266))

        let parkedRight = Rect(x: 2303, y: 30, width: 740, height: 1266)
        let rescuedRight = StripLayoutEngine.rescueFrame(for: parkedRight, usableFrame: usable)
        #expect(rescuedRight == Rect(x: 782, y: 30, width: 740, height: 1266))

        // Already centered window does not need rescue.
        let centered = Rect(x: 443, y: 30, width: 1418, height: 1266)
        #expect(StripLayoutEngine.rescueFrame(for: centered, usableFrame: usable) == nil)
    }

    @Test("FrameInterpolator eases out cleanly between endpoints")
    func instantAnimatorAndInterpolator() {
        let a = Rect(x: 0, y: 30, width: 500, height: 1000)
        let b = Rect(x: 100, y: 30, width: 700, height: 1000)
        #expect(FrameInterpolator.lerp(from: a, to: b, progress: 0) == a)
        #expect(FrameInterpolator.lerp(from: a, to: b, progress: 1) == b)
        #expect(FrameInterpolator.lerp(from: a, to: b, progress: 0.5).x > 50)
    }
}
