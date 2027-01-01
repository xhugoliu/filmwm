import Testing
@testable import FilmWMCore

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

    @Test("Rigid-strip logical animation keeps exact 16px gaps across visible and newly-entering parked windows on every frame")
    func rigidStripKeepsExactGapsAcrossAllFrames() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),    // 1144
                StripColumn(id: 2, widthSpec: .proportion(0.61804)), // 1414
                StripColumn(id: 3, widthSpec: .proportion(0.5)),    // 1144 (initially parkedRight at 2303!)
            ],
            focusedID: 1
        )

        var engine = StripAnimationEngine(durationMs: 180)
        let p0 = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(p0[2].visibility == .parkedRight)
        engine.syncStatic(placements: p0, usableFrame: usable, parkingVisiblePx: 1)

        // Focus col 2 -> col 1 & col 2 slide left, col 3 enters from parkedRight.
        state.focus(id: 2)
        let p1 = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        engine.retarget(to: p1, usableFrame: usable, parkingVisiblePx: 1)
        #expect(engine.isAnimating == true)

        // Verify instant Frame-1 kick (~25% displacement on first 60Hz tick), exact 16px gap on EVERY tick,
        // and crisp finite-duration finish in <= 12 60Hz frames (no asymptotic tail!).
        var finished = false
        var tick = 0
        var firstTickDelta: Double = 0
        while !finished && tick < 20 {
            let (_, done) = engine.step(dt: 1.0 / 60.0)
            tick += 1
            let w1 = engine.windows[1]!.currentLogical
            let w2 = engine.windows[2]!.currentLogical
            let w3 = engine.windows[3]!.currentLogical

            if tick == 1 {
                firstTickDelta = abs(w2.x - p0[1].logicalFrame.x)
                let totalDelta = abs(p1[1].logicalFrame.x - p0[1].logicalFrame.x)
                #expect(firstTickDelta > totalDelta * 0.22)
            }

            // Logical gaps between adjacent windows MUST remain 16.0px (within sub-pixel precision) on every frame!
            #expect(abs((w2.x - w1.maxX) - 16.0) < 0.01)
            #expect(abs((w3.x - w2.maxX) - 16.0) < 0.01)

            // Whenever col 3 has entered the visible screen, its clamped screen gap to col 2 is exact 16px!
            let s2 = StripAnimationEngine.clampForScreen(logical: w2, usableFrame: usable, parkingVisiblePx: 1)
            let s3 = StripAnimationEngine.clampForScreen(logical: w3, usableFrame: usable, parkingVisiblePx: 1)
            if s3.x < usable.maxX - 1 {
                #expect(abs((s3.x - s2.maxX) - 16.0) <= 1.0)
            }
            finished = done
        }
        #expect(finished == true)
        #expect(tick <= 12)
        #expect(engine.windows[2]?.currentLogical == p1[1].logicalFrame)
        #expect(engine.windows[3]?.currentLogical == p1[2].logicalFrame)
    }

    @Test("Infinite wrap-around enters smoothly from travel edge with exact 16px neighbor gap")
    func wrapAroundEntersFromTravelEdgeCleanly() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),
                StripColumn(id: 2, widthSpec: .proportion(0.5)),
                StripColumn(id: 3, widthSpec: .proportion(0.5)),
                StripColumn(id: 4, widthSpec: .proportion(0.5)),
                StripColumn(id: 5, widthSpec: .proportion(0.5)),
            ],
            focusedID: 5
        )
        var engine = StripAnimationEngine(durationMs: 160)
        let p5 = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        engine.syncStatic(placements: p5, usableFrame: usable, parkingVisiblePx: 1)

        // Wrap right from col 5 -> col 1
        _ = state.focusAdjacent(.right, infiniteLoop: true)
        let p1 = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        engine.retarget(to: p1, usableFrame: usable, parkingVisiblePx: 1)

        // Col 1 starts right at right display edge (2304) and col 2 sits 16px behind it
        let start1 = engine.windows[1]!.currentLogical
        let start2 = engine.windows[2]!.currentLogical
        #expect(start1.x == usable.maxX)
        #expect(abs((start2.x - start1.maxX) - 16.0) < 0.01)

        // Step to completion
        var done = false
        var ticks = 0
        while !done && ticks < 80 {
            let (_, finished) = engine.step(dt: 1.0 / 60.0)
            done = finished
            ticks += 1
        }
        #expect(done == true)
        #expect(engine.windows[1]?.currentLogical == p1[0].logicalFrame)
    }

    @Test("FrameInterpolator eases out cleanly between endpoints")
    func instantAnimatorAndInterpolator() {
        let a = Rect(x: 0, y: 30, width: 500, height: 1000)
        let b = Rect(x: 100, y: 30, width: 700, height: 1000)
        #expect(FrameInterpolator.lerp(from: a, to: b, progress: 0) == a)
        #expect(FrameInterpolator.lerp(from: a, to: b, progress: 1) == b)
        #expect(FrameInterpolator.lerp(from: a, to: b, progress: 0.5).x > 50)
    }

    @Test("Constraint learning rejects parked and narrow displays, blocks offscreen maxWidth, and allows visible minWidth")
    func constraintLearningEligibilityGuards() {
        let state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.5)),    // parkedLeft
                StripColumn(id: 2, widthSpec: .proportion(0.5)),    // visible, partially off left edge
                StripColumn(id: 3, widthSpec: .proportion(0.5)),    // focused, centered on screen
                StripColumn(id: 4, widthSpec: .proportion(0.5)),    // visible, partially off right edge
                StripColumn(id: 5, widthSpec: .proportion(0.5)),    // parkedRight
            ],
            focusedID: 3
        )
        let placements = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)

        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: placements[0], usableFrame: usable) == false)
        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: placements[1], usableFrame: usable) == false)
        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: placements[2], usableFrame: usable) == true)
        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: placements[3], usableFrame: usable) == false)
        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: placements[4], usableFrame: usable) == false)

        // Min-width learning is allowed for partially-offscreen visible neighbors (to prevent overlap),
        // while parked columns remain ineligible for both bounds.
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: placements[0], usableFrame: usable) == false)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: placements[1], usableFrame: usable) == true)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: placements[2], usableFrame: usable) == true)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: placements[3], usableFrame: usable) == true)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: placements[4], usableFrame: usable) == false)

        // Fully on-screen visible neighbor is eligible for both bounds on a normal display.
        let narrowState = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .appInitial(400)),
                StripColumn(id: 2, widthSpec: .appInitial(600)),
            ],
            focusedID: 2
        )
        let narrowPlacements = StripLayoutEngine.layout(state: narrowState, usableFrame: usable, config: config)
        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: narrowPlacements[0], usableFrame: usable) == true)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: narrowPlacements[0], usableFrame: usable) == true)

        // Portrait/headless narrow display (< 800px) must NEVER learn persistent width constraints.
        let portraitDisplay = Rect(x: 0, y: 30, width: 540, height: 926)
        let portraitPlacements = StripLayoutEngine.layout(state: narrowState, usableFrame: portraitDisplay, config: config)
        #expect(StripLayoutEngine.canLearnWidthConstraint(placement: portraitPlacements[1], usableFrame: portraitDisplay) == false)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: portraitPlacements[1], usableFrame: portraitDisplay) == false)
    }

    @Test("Partially-offscreen left neighbor learns minWidth to eliminate overlap without poisoning maxWidth")
    func partiallyOffscreenNeighborLearnsMinWidthWithoutPoisoningMaxWidth() {
        // Mirrors Music (0.38195 -> 874px, actual min 980px) to the left of focused Antigravity (0.5 -> 1144px)
        // after a display resolution change cleared learned width constraints.
        var state = StripState(
            columns: [
                StripColumn(id: 1715, widthSpec: .proportion(0.38195)),
                StripColumn(id: 9412, widthSpec: .proportion(0.5)),
                StripColumn(id: 4759, widthSpec: .proportion(0.5)),
            ],
            focusedID: 9412
        )
        let initial = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(initial[0].targetFrame == Rect(x: -310, y: 30, width: 874, height: 1266))
        #expect(initial[0].visibility == .visible)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .maxWidth, placement: initial[0], usableFrame: usable) == false)
        #expect(StripLayoutEngine.canLearnWidthConstraint(kind: .minWidth, placement: initial[0], usableFrame: usable) == true)

        // Music stays 980px when requested 874px -> learns knownMinWidth = 980 and eliminates the 90px overlap.
        let musicLearned = state.recordSettledWidth(
            id: 1715,
            observedWidth: 980,
            requestedWidth: initial[0].targetFrame.width,
            allowMaxWidthLearning: false,
            allowMinWidthLearning: true
        )
        #expect(musicLearned == true)
        #expect(state.columns[0].knownMinWidth == 980)
        #expect(state.columns[0].knownMaxWidth == nil)

        // Partially-offscreen right neighbor clamped smaller by screen edge must NOT poison knownMaxWidth.
        let chromeLearned = state.recordSettledWidth(
            id: 4759,
            observedWidth: 900,
            requestedWidth: initial[2].targetFrame.width,
            allowMaxWidthLearning: false,
            allowMinWidthLearning: true
        )
        #expect(chromeLearned == false)
        #expect(state.columns[2].knownMaxWidth == nil)

        let healed = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(healed[0].targetFrame == Rect(x: -416, y: 30, width: 980, height: 1266))
        #expect(healed[1].targetFrame == Rect(x: 580, y: 30, width: 1144, height: 1266))
        #expect(healed[1].targetFrame.minX - healed[0].targetFrame.maxX == 16)
    }

    @Test("Short 60Hz easeOutCubic animations still emit final commit without waking unchanged parked windows")
    func shortEaseOutAnimationStillEmitsFinalCommitWithoutWakingParkedWindows() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .proportion(0.38195)), // 874
                StripColumn(id: 2, widthSpec: .proportion(0.5)),     // 1144 (focused)
                StripColumn(id: 3, widthSpec: .proportion(0.5)),     // 1144
                StripColumn(id: 4, widthSpec: .proportion(0.5)),     // 1144 (parkedRight)
            ],
            focusedID: 2
        )
        var engine = StripAnimationEngine(durationMs: 180)
        let p0 = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        #expect(p0[3].visibility == .parkedRight)
        engine.syncStatic(placements: p0, usableFrame: usable, parkingVisiblePx: 1)

        // Focus col 1 (delta = +1025px < 1230px): at 60Hz, tick 10 rounds to exact final pixels.
        state.focus(id: 1)
        let p1 = StripLayoutEngine.layout(state: state, usableFrame: usable, config: config)
        engine.retarget(to: p1, usableFrame: usable, parkingVisiblePx: 1)

        var allUpdates: [AnimationFrameUpdate] = []
        var finalUpdates: [AnimationFrameUpdate] = []
        var done = false
        var ticks = 0
        while !done && ticks < 20 {
            let (updates, finished) = engine.step(dt: 1.0 / 60.0)
            allUpdates.append(contentsOf: updates)
            if finished {
                finalUpdates = updates
            }
            done = finished
            ticks += 1
        }

        #expect(done == true)
        // Animated windows (1, 2, 3) MUST receive an authoritative isFinal=true commit on the final tick.
        let finalIDs = Set(finalUpdates.filter(\.isFinal).map(\.windowID))
        #expect(finalIDs == Set([1, 2, 3]))
        // Unchanged parkedRight window (4) MUST still emit 0 AX writes across the entire animation.
        #expect(allUpdates.contains(where: { $0.windowID == 4 }) == false)

        // Shrinking col 1 from 0.61804 (1414) -> 0.38195 (874, delta = 540px) also emits isFinal=true.
        let wideState = StripState(
            columns: [StripColumn(id: 1, widthSpec: .proportion(0.61804))],
            focusedID: 1
        )
        let pWide = StripLayoutEngine.layout(state: wideState, usableFrame: usable, config: config)
        engine.syncStatic(placements: pWide, usableFrame: usable, parkingVisiblePx: 1)
        let narrowState = StripState(
            columns: [StripColumn(id: 1, widthSpec: .proportion(0.38195))],
            focusedID: 1
        )
        let pNarrow = StripLayoutEngine.layout(state: narrowState, usableFrame: usable, config: config)
        engine.retarget(to: pNarrow, usableFrame: usable, parkingVisiblePx: 1)

        var shrinkFinal: [AnimationFrameUpdate] = []
        done = false
        ticks = 0
        while !done && ticks < 20 {
            let (updates, finished) = engine.step(dt: 1.0 / 60.0)
            if finished { shrinkFinal = updates }
            done = finished
            ticks += 1
        }
        #expect(shrinkFinal.count == 1)
        #expect(shrinkFinal[0].windowID == 1)
        #expect(shrinkFinal[0].isFinal == true)
        #expect(shrinkFinal[0].frame.width == 874)

        // When retargeting a brand-new window already at its target (`!engine.isAnimating`),
        // a single step immediately emits an authoritative `isFinal: true` commit.
        var freshEngine = StripAnimationEngine(durationMs: 180)
        freshEngine.retarget(to: pNarrow, usableFrame: usable, parkingVisiblePx: 1)
        #expect(freshEngine.isAnimating == false)
        let (staticUpdates, staticDone) = freshEngine.step(dt: 1.0 / 60.0)
        #expect(staticDone == true)
        #expect(staticUpdates.count == 1)
        #expect(staticUpdates[0].isFinal == true)
    }

    @Test("Constraint probe plans breakout tests for stale knownMaxWidth and knownMinWidth without disturbing normal windows")
    func constraintProbePlanningAndBreakout() {
        // Poisoned Antigravity-like column: fullWidth (2304) clamped by stale knownMaxWidth = 1119.
        let poisonedMax = StripColumn(id: 3788, widthSpec: .fullWidth, knownMaxWidth: 1119)
        let expandProbe = StripLayoutEngine.planConstraintProbe(for: poisonedMax, innerWidth: 2304, gap: 16)
        #expect(expandProbe != nil)
        #expect(expandProbe?.kind == .maxWidth)
        #expect(expandProbe?.boundWidth == 1119)
        #expect(expandProbe?.unconstrainedWidth == 2304)
        #expect(expandProbe?.probeWidth == 1143)
        #expect(expandProbe?.didBreakConstraint(observedWidth: 1143) == true)
        #expect(expandProbe?.didBreakConstraint(observedWidth: 1119) == false)

        // Doubly-locked Music-like column (min == max == 997, widthSpec = 0.5 -> 1144) probes maxWidth first.
        let lockedMusic = StripColumn(id: 1715, widthSpec: .proportion(0.5), knownMinWidth: 997, knownMaxWidth: 997)
        let musicProbe = StripLayoutEngine.planConstraintProbe(for: lockedMusic, innerWidth: 2304, gap: 16)
        #expect(musicProbe?.kind == .maxWidth)
        #expect(musicProbe?.probeWidth == 1021)
        #expect(musicProbe?.didBreakConstraint(observedWidth: 1021) == true)

        // Shrink clamp: proportion 0.38195 (874) clamped by knownMinWidth = 980.
        let minClamped = StripColumn(id: 4194, widthSpec: .proportion(0.38195), knownMinWidth: 980)
        let shrinkProbe = StripLayoutEngine.planConstraintProbe(for: minClamped, innerWidth: 2304, gap: 16)
        #expect(shrinkProbe?.kind == .minWidth)
        #expect(shrinkProbe?.boundWidth == 980)
        #expect(shrinkProbe?.probeWidth == 959)
        #expect(shrinkProbe?.didBreakConstraint(observedWidth: 959) == true)
        #expect(shrinkProbe?.didBreakConstraint(observedWidth: 980) == false)

        // Unclamped column produces no probe.
        let normal = StripColumn(id: 1, widthSpec: .proportion(0.5), knownMinWidth: 960)
        #expect(StripLayoutEngine.planConstraintProbe(for: normal, innerWidth: 2304, gap: 16) == nil)
    }

    @Test("Clearing and relaxing stale width constraints unlocks full width and never re-locks min == max")
    func clearingAndRelaxingStaleConstraints() {
        var state = StripState(
            columns: [
                StripColumn(id: 1, widthSpec: .fullWidth, knownMinWidth: 997, knownMaxWidth: 997),
                StripColumn(id: 2, widthSpec: .proportion(0.61804), knownMinWidth: 626, knownMaxWidth: 1099),
            ],
            focusedID: 1
        )

        // Clearing knownMaxWidth leaves legitimate knownMinWidth intact and unlocks fullWidth.
        #expect(state.clearMaxWidthConstraint(for: 1) == true)
        #expect(state.columns[0].knownMaxWidth == nil)
        #expect(state.columns[0].knownMinWidth == 997)
        #expect(StripLayoutEngine.resolveWidth(for: state.columns[0], innerWidth: 2304, gap: 16) == 2304)

        // Observing a window wider than an outdated knownMaxWidth clears knownMaxWidth instead of locking min == max.
        #expect(state.recordSettledWidth(id: 2, observedWidth: 1300, requestedWidth: 1144) == true)
        #expect(state.columns[1].knownMinWidth == 1300)
        #expect(state.columns[1].knownMaxWidth == nil)

        // Display geometry change clears all learned constraints cleanly.
        #expect(state.clearAllWidthConstraints() == true)
        #expect(state.columns[0].knownMinWidth == nil)
        #expect(state.columns[1].knownMinWidth == nil)
        #expect(state.clearAllWidthConstraints() == false)
    }

    @Test("WindowSyncReason merges without downgrading lifecycle priority and computes post-transition delay")
    func windowSyncReasonPolicy() {
        #expect(WindowSyncReason.event.shouldDeferWhileAnimating == true)
        #expect(WindowSyncReason.lifecycle.shouldDeferWhileAnimating == false)
        #expect(WindowSyncReason.display.shouldDeferWhileAnimating == false)

        #expect(WindowSyncReason.lifecycle.merged(with: .event) == .lifecycle)
        #expect(WindowSyncReason.event.merged(with: .lifecycle) == .lifecycle)
        #expect(WindowSyncReason.display.merged(with: .lifecycle) == .display)
        #expect(WindowSyncReason.startup.merged(with: .configReload) == .startup)

        #expect(WindowSyncReason.startup.shouldAnimateRelayout == false)
        #expect(WindowSyncReason.display.shouldAnimateRelayout == false)
        #expect(WindowSyncReason.lifecycle.shouldAnimateRelayout == true)
        #expect(WindowSyncReason.lifecycle.forcesRelayout == false)
        #expect(WindowSyncReason.configReload.forcesRelayout == true)

        #expect(WindowSyncReason.display.allowsConstraintVerification == true)
        #expect(WindowSyncReason.display.constraintVerificationDelay == 0.75)
        #expect(WindowSyncReason.startup.constraintVerificationDelay == 0.45)
        #expect(WindowSyncReason.event.constraintVerificationDelay == 0.18)

        #expect(WindowSyncReason.postTransitionReconcileDelay(animationEnabled: true, durationMs: 180) == 0.36)
        #expect(WindowSyncReason.postTransitionReconcileDelay(animationEnabled: false, durationMs: 180) == 0.36)
        #expect(abs(WindowSyncReason.postTransitionReconcileDelay(animationEnabled: true, durationMs: 300) - 0.44) < 0.001)

        #expect(WindowSyncReason.shouldPreserveOffSpaceStrip(discoveredTiledCount: 0, fullscreenWindowIDs: [148]) == true)
        #expect(WindowSyncReason.shouldPreserveOffSpaceStrip(discoveredTiledCount: 0, fullscreenWindowIDs: []) == false)
        #expect(WindowSyncReason.shouldPreserveOffSpaceStrip(discoveredTiledCount: 3, fullscreenWindowIDs: [148]) == false)
        #expect(WindowSyncReason.shouldPreserveOffSpaceStrip(discoveredTiledCount: 3, fullscreenWindowIDs: []) == false)
    }

    @Test("nextLiveWindowID skips stale tray columns across focus directions and wrap boundaries")
    func nextLiveWindowIDSkipsStaleColumns() {
        // [10, 20(focused), 30(stale), 40]
        var state = StripState(
            columns: [
                StripColumn(id: 10, widthSpec: .proportion(0.5)),
                StripColumn(id: 20, widthSpec: .proportion(0.5)),
                StripColumn(id: 30, widthSpec: .appInitial(1200)),
                StripColumn(id: 40, widthSpec: .proportion(0.5)),
            ],
            focusedID: 20
        )
        #expect(state.nextLiveWindowID(fromFocused: .right, infiniteLoop: true, excluding: [30]) == 40)
        #expect(state.nextLiveWindowID(fromFocused: .left, infiniteLoop: true, excluding: [30]) == 10)

        // Focused column itself is stale: right lands on 40, left lands on 20.
        state.focus(id: 30)
        #expect(state.nextLiveWindowID(fromFocused: .right, infiniteLoop: true, excluding: [30]) == 40)
        #expect(state.nextLiveWindowID(fromFocused: .left, infiniteLoop: true, excluding: [30]) == 20)

        // Trailing column is stale and focused: right wraps to 10 when looping, or falls back to 20 when non-looping.
        state.focus(id: 40)
        #expect(state.nextLiveWindowID(fromFocused: .right, infiniteLoop: true, excluding: [30, 40]) == 10)
        #expect(state.nextLiveWindowID(fromFocused: .right, infiniteLoop: false, excluding: [30, 40]) == 20)

        // Leading column is stale and focused: left wraps to 40 when looping, or falls back to 20 when non-looping.
        state.focus(id: 10)
        #expect(state.nextLiveWindowID(fromFocused: .left, infiniteLoop: true, excluding: [10]) == 40)
        #expect(state.nextLiveWindowID(fromFocused: .left, infiniteLoop: false, excluding: [10]) == 20)

        // All columns stale -> nil.
        #expect(state.nextLiveWindowID(fromFocused: .right, infiniteLoop: true, excluding: [10, 20, 30, 40]) == nil)
    }
}
