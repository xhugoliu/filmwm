import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generates a crisp, deterministic, zero-dependency animated GIF demo of FilmWM
// driven directly by FilmWMCore's real StripState, StripLayoutEngine, and StripAnimationEngine.

@main
struct DemoGenerator {
    struct WindowTheme {
        let id: WindowID
        let title: String
        let numberLabel: String
        let bodyHex: UInt32
        let titleBarHex: UInt32
        let accentHex: UInt32
        let unfocusedBodyHex: UInt32
        let unfocusedTitleBarHex: UInt32
        let initialWidth: ColumnWidthSpec
    }

    enum DemoAction {
        case focusLeft
        case focusRight
        case moveLeft
        case moveRight
        case cycleWidth
        case toggleFullWidth
    }

    struct ScriptStep {
        let action: DemoAction
        let keys: [String]
        let label: String
        let detail: String?
        let durationMs: Int
        let holdSeconds: Double
    }

    struct RenderedFrame {
        let image: CGImage
        let delay: Double
        let tag: String?
    }

    // MARK: - Canvas & Layout Geometry

    static let canvasWidth = 960
    static let canvasHeight = 560
    static let menuBarHeight: Double = 26
    static let footerHeight: Double = 58
    static let desktopHeight: Double = Double(canvasHeight) - footerHeight // 502
    static let usableFrame = Rect(
        x: 0,
        y: menuBarHeight,
        width: Double(canvasWidth),
        height: desktopHeight - menuBarHeight // 476
    )

    static let layoutConfig = LayoutConfig(
        gap: 12,
        outerTop: 0,
        outerBottom: 0,
        outerLeft: 0,
        outerRight: 0,
        infiniteLoop: true,
        defaultWidth: .app,
        widthPresets: [0.38195, 0.5, 0.61804],
        parkingVisiblePx: 1
    )

    static let themes: [WindowTheme] = [
        WindowTheme(
            id: 1,
            title: "Window 1",
            numberLabel: "1",
            bodyHex: 0xF5F9FF,
            titleBarHex: 0xE8F1FE,
            accentHex: 0x2563EB,
            unfocusedBodyHex: 0xEDF2F8,
            unfocusedTitleBarHex: 0xE2E9F3,
            initialWidth: .proportion(0.5)
        ),
        WindowTheme(
            id: 2,
            title: "Window 2",
            numberLabel: "2",
            bodyHex: 0xF2FBF7,
            titleBarHex: 0xE2F6EC,
            accentHex: 0x059669,
            unfocusedBodyHex: 0xEBF4F0,
            unfocusedTitleBarHex: 0xDFECE6,
            initialWidth: .proportion(0.5)
        ),
        WindowTheme(
            id: 3,
            title: "Window 3",
            numberLabel: "3",
            bodyHex: 0xFFFBF2,
            titleBarHex: 0xFEF2DA,
            accentHex: 0xD97706,
            unfocusedBodyHex: 0xF5F0E6,
            unfocusedTitleBarHex: 0xEDE4D4,
            initialWidth: .proportion(0.38195)
        ),
        WindowTheme(
            id: 4,
            title: "Window 4",
            numberLabel: "4",
            bodyHex: 0xF9F6FF,
            titleBarHex: 0xEFE8FE,
            accentHex: 0x7C3AED,
            unfocusedBodyHex: 0xF1EEF7,
            unfocusedTitleBarHex: 0xE7E2F2,
            initialWidth: .proportion(0.61804)
        ),
    ]

    static let themeByID: [WindowID: WindowTheme] = Dictionary(
        uniqueKeysWithValues: themes.map { ($0.id, $0) }
    )

    // Seamless 13-step loop covering all 6 default hotkeys + infinite wrap-around.
    // Starts and ends at [1, 2, 3, 4], focused = 2 (50%).
    static let storyboard: [ScriptStep] = [
        ScriptStep(action: .focusLeft, keys: ["⌃", "⌥", "B"], label: "Focus Left", detail: nil, durationMs: 280, holdSeconds: 0.65),
        ScriptStep(action: .focusRight, keys: ["⌃", "⌥", "N"], label: "Focus Right", detail: nil, durationMs: 280, holdSeconds: 0.55),
        ScriptStep(action: .focusRight, keys: ["⌃", "⌥", "N"], label: "Focus Right", detail: nil, durationMs: 280, holdSeconds: 0.65),
        ScriptStep(action: .focusRight, keys: ["⌃", "⌥", "N"], label: "Focus Right", detail: nil, durationMs: 280, holdSeconds: 0.65),
        ScriptStep(action: .focusRight, keys: ["⌃", "⌥", "N"], label: "Focus Right", detail: "Infinite Loop", durationMs: 320, holdSeconds: 0.85),
        ScriptStep(action: .focusRight, keys: ["⌃", "⌥", "N"], label: "Focus Right", detail: nil, durationMs: 280, holdSeconds: 0.55),
        ScriptStep(action: .moveRight, keys: ["⌃", "⌥", "M"], label: "Move Column Right", detail: "Reorder", durationMs: 300, holdSeconds: 0.85),
        ScriptStep(action: .moveLeft, keys: ["⌃", "⌥", "V"], label: "Move Column Left", detail: "Reorder", durationMs: 300, holdSeconds: 0.75),
        ScriptStep(action: .cycleWidth, keys: ["⌃", "⌥", "R"], label: "Cycle Width", detail: "61.8%", durationMs: 280, holdSeconds: 0.75),
        ScriptStep(action: .cycleWidth, keys: ["⌃", "⌥", "R"], label: "Cycle Width", detail: "38.2%", durationMs: 280, holdSeconds: 0.75),
        ScriptStep(action: .cycleWidth, keys: ["⌃", "⌥", "R"], label: "Cycle Width", detail: "50%", durationMs: 280, holdSeconds: 0.60),
        ScriptStep(action: .toggleFullWidth, keys: ["⌃", "⌥", "F"], label: "Full Width", detail: "100%", durationMs: 300, holdSeconds: 0.90),
        ScriptStep(action: .toggleFullWidth, keys: ["⌃", "⌥", "F"], label: "Restore Width", detail: "50%", durationMs: 300, holdSeconds: 0.65),
    ]

    // MARK: - Entry Point

    static func main() throws {
        var outputPath = "Assets/demo.gif"
        var keyframesDir: String?
        var stepIntervalMs = 30

        let args = Array(CommandLine.arguments.dropFirst())
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--output", "-o":
                if idx + 1 < args.count {
                    outputPath = args[idx + 1]
                    idx += 2
                } else {
                    idx += 1
                }
            case "--dump-keyframes":
                if idx + 1 < args.count {
                    keyframesDir = args[idx + 1]
                    idx += 2
                } else {
                    idx += 1
                }
            case "--frame-ms":
                if idx + 1 < args.count, let v = Int(args[idx + 1]), v >= 20, v <= 60 {
                    stepIntervalMs = v
                    idx += 2
                } else {
                    idx += 1
                }
            default:
                outputPath = args[idx]
                idx += 1
            }
        }

        let frames = generateFrames(frameStepMs: stepIntervalMs)

        let outURL = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try writeGIF(frames: frames, to: outURL)

        if let kfDir = keyframesDir {
            let kfURL = URL(fileURLWithPath: kfDir)
            try FileManager.default.createDirectory(at: kfURL, withIntermediateDirectories: true)
            for frame in frames {
                guard let tag = frame.tag else { continue }
                let pngURL = kfURL.appendingPathComponent("\(tag).png")
                try writePNG(frame.image, to: pngURL)
            }
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        let bytes = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let totalDuration = frames.reduce(0.0) { $0 + $1.delay }
        let kb = Double(bytes) / 1024.0
        print(
            String(
                format: "Generated %@ (%dx%d, %d frames, %.2fs loop, %.1f KB)",
                outURL.path,
                canvasWidth,
                canvasHeight,
                frames.count,
                totalDuration,
                kb
            )
        )
    }

    // MARK: - Simulation Loop (FilmWMCore)

    static func generateFrames(frameStepMs: Int) -> [RenderedFrame] {
        let initialColumns = themes.map { StripColumn(id: $0.id, widthSpec: $0.initialWidth) }
        var state = StripState(columns: initialColumns, focusedID: 2)
        var animator = StripAnimationEngine(durationMs: 280)

        let initialPlacements = StripLayoutEngine.layout(
            state: state,
            usableFrame: usableFrame,
            config: layoutConfig
        )
        animator.syncStatic(
            placements: initialPlacements,
            usableFrame: usableFrame,
            parkingVisiblePx: layoutConfig.parkingVisiblePx
        )

        var frames: [RenderedFrame] = []
        let dt = Double(frameStepMs) / 1000.0

        // Initial resting hero frame
        let startFrames = currentScreenFrames(from: animator)
        frames.append(
            RenderedFrame(
                image: renderCanvas(
                    state: state,
                    windowFrames: startFrames,
                    keys: [],
                    actionLabel: "Always Centered · Horizontal Filmstrip",
                    detailLabel: nil,
                    keyPressed: false
                ),
                delay: 0.80,
                tag: "00_start"
            )
        )

        let innerWidth = usableFrame.width - layoutConfig.outerLeft - layoutConfig.outerRight

        for (stepIdx, step) in storyboard.enumerated() {
            switch step.action {
            case .focusLeft:
                state.focusAdjacent(.left, infiniteLoop: layoutConfig.infiniteLoop)
            case .focusRight:
                state.focusAdjacent(.right, infiniteLoop: layoutConfig.infiniteLoop)
            case .moveLeft:
                state.moveFocused(.left, infiniteLoop: layoutConfig.infiniteLoop)
            case .moveRight:
                state.moveFocused(.right, infiniteLoop: layoutConfig.infiniteLoop)
            case .cycleWidth:
                state.cycleFocusedWidth(
                    presets: layoutConfig.widthPresets,
                    innerWidth: innerWidth,
                    gap: layoutConfig.gap
                )
            case .toggleFullWidth:
                state.toggleFocusedFullWidth(defaultFallbackRatio: 0.5)
            }

            let nextPlacements = StripLayoutEngine.layout(
                state: state,
                usableFrame: usableFrame,
                config: layoutConfig
            )
            animator.durationMs = step.durationMs
            animator.retarget(
                to: nextPlacements,
                usableFrame: usableFrame,
                parkingVisiblePx: layoutConfig.parkingVisiblePx
            )

            // Emit animation frames at exact frameStepMs cadence
            var animFrameCount = 0
            let expectedSteps = max(1, Int((Double(step.durationMs) / Double(frameStepMs)).rounded()))
            while animator.isAnimating {
                let (_, finished) = animator.step(dt: dt)
                let rectMap = currentScreenFrames(from: animator)
                animFrameCount += 1

                let midTag: String?
                if animFrameCount == max(1, expectedSteps / 2) && (stepIdx == 4 || stepIdx == 6) {
                    midTag = String(format: "%02d_mid_%@", stepIdx + 1, sanitizeTag(step.label))
                } else {
                    midTag = nil
                }

                if finished {
                    // Brief settled press-release transition frame (90ms)
                    frames.append(
                        RenderedFrame(
                            image: renderCanvas(
                                state: state,
                                windowFrames: rectMap,
                                keys: step.keys,
                                actionLabel: step.label,
                                detailLabel: step.detail,
                                keyPressed: true
                            ),
                            delay: 0.08,
                            tag: nil
                        )
                    )
                    // Settled resting frame (single variable-delay GIF frame!)
                    let settledTag: String?
                    if [0, 2, 4, 6, 8, 9, 11, 12].contains(stepIdx) {
                        settledTag = String(format: "%02d_%@", stepIdx + 1, sanitizeTag(step.label))
                    } else {
                        settledTag = nil
                    }
                    frames.append(
                        RenderedFrame(
                            image: renderCanvas(
                                state: state,
                                windowFrames: rectMap,
                                keys: step.keys,
                                actionLabel: step.label,
                                detailLabel: step.detail,
                                keyPressed: false
                            ),
                            delay: max(0.10, step.holdSeconds - 0.08),
                            tag: settledTag
                        )
                    )
                } else {
                    frames.append(
                        RenderedFrame(
                            image: renderCanvas(
                                state: state,
                                windowFrames: rectMap,
                                keys: step.keys,
                                actionLabel: step.label,
                                detailLabel: step.detail,
                                keyPressed: true
                            ),
                            delay: dt,
                            tag: midTag
                        )
                    )
                }
            }
        }

        // Verify seamless loop back to exact initial state
        assert(state.columns.map(\.id) == initialColumns.map(\.id), "Strip order must loop seamlessly")
        assert(state.focusedID == 2, "Focused window must loop seamlessly")
        return frames
    }

    static func currentScreenFrames(from animator: StripAnimationEngine) -> [WindowID: Rect] {
        var result: [WindowID: Rect] = [:]
        result.reserveCapacity(animator.windows.count)
        for (wid, anim) in animator.windows {
            result[wid] = StripAnimationEngine.clampForScreen(
                logical: anim.currentLogical,
                usableFrame: animator.usableFrame,
                parkingVisiblePx: animator.parkingVisiblePx
            )
        }
        return result
    }

    // MARK: - Rendering (CoreGraphics + AppKit Text, Top-Left Coordinates)

    static func renderCanvas(
        state: StripState,
        windowFrames: [WindowID: Rect],
        keys: [String],
        actionLabel: String,
        detailLabel: String?,
        keyPressed: Bool
    ) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: canvasWidth * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.interpolationQuality = .high

        // Flip to top-left origin (Quartz / FilmWMCore coordinates)
        ctx.translateBy(x: 0, y: CGFloat(canvasHeight))
        ctx.scaleBy(x: 1, y: -1)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        drawDesktopBackdrop(in: ctx)
        drawMenuBar(in: ctx, state: state)
        drawWindows(in: ctx, state: state, windowFrames: windowFrames)
        drawFooterBar(
            in: ctx,
            state: state,
            keys: keys,
            actionLabel: actionLabel,
            detailLabel: detailLabel,
            keyPressed: keyPressed
        )
        drawOuterCanvasFrame(in: ctx)

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()!
    }

    static func drawDesktopBackdrop(in ctx: CGContext) {
        let desktopRect = CGRect(x: 0, y: 0, width: CGFloat(canvasWidth), height: CGFloat(desktopHeight))
        ctx.setFillColor(hex(0xEEEEEE))
        ctx.fill(desktopRect)

        // Subtle sparse dot matrix on #EEEEEE wallpaper (flat colors = crisp GIF compression)
        ctx.setFillColor(rgba(15, 23, 42, 0.055))
        let spacing = 32
        for y in stride(from: Int(menuBarHeight) + 18, to: Int(desktopHeight) - 8, by: spacing) {
            for x in stride(from: 24, to: canvasWidth - 16, by: spacing) {
                ctx.fill(CGRect(x: CGFloat(x), y: CGFloat(y), width: 1.5, height: 1.5))
            }
        }
    }

    static func drawMenuBar(in ctx: CGContext, state: StripState) {
        let barRect = CGRect(x: 0, y: 0, width: CGFloat(canvasWidth), height: CGFloat(menuBarHeight))
        ctx.setFillColor(hex(0xF7F7F8))
        ctx.fill(barRect)

        // Bottom hairline
        ctx.setFillColor(hex(0xDCDCE0))
        ctx.fill(CGRect(x: 0, y: CGFloat(menuBarHeight) - 1, width: CGFloat(canvasWidth), height: 1))

        // Left: Minimal geometric mark + active window name (authentic macOS menu bar)
        let dotRect = CGRect(x: 15, y: 8.5, width: 9, height: 9)
        ctx.setFillColor(hex(0x1F232B))
        ctx.fillEllipse(in: dotRect)

        let activeTitle = state.focusedID.flatMap { themeByID[$0]?.title } ?? "Desktop"
        drawText(
            activeTitle,
            at: CGPoint(x: 34, y: 5.5),
            font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            color: nsColor(hex: 0x181A20)
        )

        let menuItems = ["File", "Edit", "View", "Window"]
        var mx: CGFloat = 108
        for item in menuItems {
            let size = drawText(
                item,
                at: CGPoint(x: mx, y: 5.5),
                font: NSFont.systemFont(ofSize: 12, weight: .regular),
                color: nsColor(hex: 0x525866)
            )
            mx += size.width + 16
        }

        // Right: Clean minimal clock
        let clockStr = "Fri 10:24"
        let clockFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let clockSize = measureText(clockStr, font: clockFont)
        drawText(
            clockStr,
            at: CGPoint(x: CGFloat(canvasWidth) - clockSize.width - 16, y: 6.0),
            font: clockFont,
            color: nsColor(hex: 0x3A404D)
        )
    }

    static func drawWindows(
        in ctx: CGContext,
        state: StripState,
        windowFrames: [WindowID: Rect]
    ) {
        ctx.saveGState()
        // Clip strictly to macOS desktop area below menu bar
        ctx.clip(
            to: CGRect(
                x: 0,
                y: CGFloat(menuBarHeight),
                width: CGFloat(canvasWidth),
                height: CGFloat(desktopHeight - menuBarHeight)
            )
        )

        let focusedID = state.focusedID
        // Draw unfocused windows first, then focused window on top (exact macOS Z-order)
        var drawOrder: [StripColumn] = state.columns.filter { $0.id != focusedID }
        if let focusedCol = state.columns.first(where: { $0.id == focusedID }) {
            drawOrder.append(focusedCol)
        }

        let innerWidth = usableFrame.width - layoutConfig.outerLeft - layoutConfig.outerRight

        for col in drawOrder {
            guard let frame = windowFrames[col.id], let theme = themeByID[col.id] else { continue }
            let isFocused = (col.id == focusedID)
            drawWindowCard(
                in: ctx,
                frame: frame,
                theme: theme,
                isFocused: isFocused,
                innerWidth: innerWidth
            )
        }

        ctx.restoreGState()
    }

    static func drawWindowCard(
        in ctx: CGContext,
        frame: Rect,
        theme: WindowTheme,
        isFocused: Bool,
        innerWidth: Double
    ) {
        let rect = CGRect(
            x: CGFloat(frame.x),
            y: CGFloat(frame.y),
            width: CGFloat(frame.width),
            height: CGFloat(frame.height)
        )

        // Skip completely offscreen windows
        if rect.maxX <= 0 || rect.minX >= CGFloat(canvasWidth) {
            return
        }

        let radius: CGFloat = 11
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // Soft drop shadow on light #EEEEEE canvas (device coordinates: negative Y = downward)
        ctx.saveGState()
        if isFocused {
            ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgba(15, 23, 42, 0.16))
        } else {
            ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 8, color: rgba(15, 23, 42, 0.08))
        }
        ctx.addPath(path)
        ctx.setFillColor(hex(isFocused ? theme.bodyHex : theme.unfocusedBodyHex))
        ctx.fillPath()
        ctx.restoreGState()

        // Clip inside rounded window rectangle
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        // Window body
        ctx.setFillColor(hex(isFocused ? theme.bodyHex : theme.unfocusedBodyHex))
        ctx.fill(rect)

        // macOS Title Bar
        let titleBarH: CGFloat = 32
        let titleBarRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: titleBarH)
        ctx.setFillColor(hex(isFocused ? theme.titleBarHex : theme.unfocusedTitleBarHex))
        ctx.fill(titleBarRect)

        // Title bar separator hairline
        ctx.setFillColor(rgba(15, 23, 42, isFocused ? 0.08 : 0.06))
        ctx.fill(CGRect(x: rect.minX, y: rect.minY + titleBarH, width: rect.width, height: 1))

        // macOS Traffic Lights (red, yellow, green when focused; authentic light-mode muted gray when unfocused)
        let dotDiameter: CGFloat = 10.5
        let dotY = rect.minY + titleBarH / 2.0 - dotDiameter / 2.0 + 0.5
        let dotColors: [CGColor] = isFocused
            ? [hex(0xFF5F57), hex(0xFEBC2E), hex(0x28C840)]
            : [hex(0xCDD2DC), hex(0xCDD2DC), hex(0xCDD2DC)]

        for (i, dotColor) in dotColors.enumerated() {
            let dotX = rect.minX + 14 + CGFloat(i) * 18
            let dotRect = CGRect(x: dotX, y: dotY, width: dotDiameter, height: dotDiameter)
            ctx.setFillColor(dotColor)
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(rgba(0, 0, 0, isFocused ? 0.14 : 0.08))
            ctx.setLineWidth(0.75)
            ctx.strokeEllipse(in: dotRect.insetBy(dx: 0.4, dy: 0.4))
        }

        // Centered window title in title bar
        let titleFont = NSFont.systemFont(ofSize: 12, weight: isFocused ? .semibold : .medium)
        let titleSize = measureText(theme.title, font: titleFont)
        let titleX = rect.midX - titleSize.width / 2.0
        if titleX > rect.minX + 74 {
            drawText(
                theme.title,
                at: CGPoint(x: titleX, y: rect.minY + (titleBarH - titleSize.height) / 2.0 + 0.5),
                font: titleFont,
                color: isFocused
                    ? nsColor(hex: 0x181A20, alpha: 0.92)
                    : nsColor(hex: 0x646B7A, alpha: 0.80)
            )
        }

        // Clean minimalist window center badge: numeral + live width percentage pill
        let bodyCenterY = rect.minY + titleBarH + (rect.height - titleBarH) / 2.0

        // Subtle badge circle behind numeral
        let badgeDiameter: CGFloat = 78
        let badgeRect = CGRect(
            x: rect.midX - badgeDiameter / 2.0,
            y: bodyCenterY - badgeDiameter / 2.0 - 16,
            width: badgeDiameter,
            height: badgeDiameter
        )
        ctx.setFillColor(hex(theme.accentHex, isFocused ? 0.12 : 0.07))
        ctx.fillEllipse(in: badgeRect)
        ctx.setStrokeColor(hex(theme.accentHex, isFocused ? 0.34 : 0.18))
        ctx.setLineWidth(1.25)
        ctx.strokeEllipse(in: badgeRect)

        let numFont = NSFont.systemFont(ofSize: 38, weight: .semibold)
        let numSize = measureText(theme.numberLabel, font: numFont)
        drawText(
            theme.numberLabel,
            at: CGPoint(x: rect.midX - numSize.width / 2.0, y: badgeRect.midY - numSize.height / 2.0),
            font: numFont,
            color: nsColor(hex: theme.accentHex, alpha: isFocused ? 0.96 : 0.56)
        )

        // Live width ratio pill below numeral
        let ratioText = formattedWidthPercent(width: frame.width, innerWidth: innerWidth, gap: layoutConfig.gap)
        let pillFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let pillTextSize = measureText(ratioText, font: pillFont)
        let pillW = pillTextSize.width + 20
        let pillH: CGFloat = 24
        let pillRect = CGRect(
            x: rect.midX - pillW / 2.0,
            y: badgeRect.maxY + 16,
            width: pillW,
            height: pillH
        )
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2.0, cornerHeight: pillH / 2.0, transform: nil)
        ctx.addPath(pillPath)
        ctx.setFillColor(rgba(255, 255, 255, isFocused ? 0.85 : 0.55))
        ctx.fillPath()
        ctx.addPath(pillPath)
        ctx.setStrokeColor(hex(theme.accentHex, isFocused ? 0.30 : 0.16))
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        drawText(
            ratioText,
            at: CGPoint(x: pillRect.midX - pillTextSize.width / 2.0, y: pillRect.midY - pillTextSize.height / 2.0),
            font: pillFont,
            color: isFocused
                ? nsColor(hex: 0x1F2937, alpha: 0.92)
                : nsColor(hex: 0x646B7A, alpha: 0.78)
        )

        ctx.restoreGState()

        // Crisp outer window border (inset by half stroke width so flush top/bottom/full-width edges never clip)
        ctx.saveGState()
        let strokeW: CGFloat = isFocused ? 1.5 : 1.0
        let borderRect = rect.insetBy(dx: strokeW / 2.0, dy: strokeW / 2.0)
        let borderRadius = max(0, radius - strokeW / 2.0)
        let borderPath = CGPath(roundedRect: borderRect, cornerWidth: borderRadius, cornerHeight: borderRadius, transform: nil)
        ctx.addPath(borderPath)
        if isFocused {
            ctx.setStrokeColor(hex(theme.accentHex, 0.65))
        } else {
            ctx.setStrokeColor(rgba(15, 23, 42, 0.12))
        }
        ctx.setLineWidth(strokeW)
        ctx.strokePath()
        ctx.restoreGState()
    }

    static func drawFooterBar(
        in ctx: CGContext,
        state: StripState,
        keys: [String],
        actionLabel: String,
        detailLabel: String?,
        keyPressed: Bool
    ) {
        let footerY = CGFloat(desktopHeight)
        let footerRect = CGRect(x: 0, y: footerY, width: CGFloat(canvasWidth), height: CGFloat(footerHeight))

        ctx.setFillColor(hex(0xF7F7F8))
        ctx.fill(footerRect)

        // Crisp divider line between macOS desktop and demo HUD footer
        ctx.setFillColor(hex(0xD8D8DE))
        ctx.fill(CGRect(x: 0, y: footerY, width: CGFloat(canvasWidth), height: 1))

        let midY = footerY + CGFloat(footerHeight) / 2.0

        // LEFT: Live Strip Order Minimap ([1][2][3][4])
        let mapLabelFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        let mapLabel = "STRIP"
        let mapLabelSize = measureText(mapLabel, font: mapLabelFont)
        drawText(
            mapLabel,
            at: CGPoint(x: 20, y: midY - mapLabelSize.height / 2.0),
            font: mapLabelFont,
            color: nsColor(hex: 0x6B7280)
        )

        var pillX: CGFloat = 20 + mapLabelSize.width + 12
        let miniH: CGFloat = 22
        let miniY = midY - miniH / 2.0
        for col in state.columns {
            guard let theme = themeByID[col.id] else { continue }
            let isFocused = (col.id == state.focusedID)
            let miniW: CGFloat
            switch col.widthSpec {
            case .fullWidth:
                miniW = 36
            case .proportion(let r) where r > 0.58:
                miniW = 30
            case .proportion(let r) where r < 0.42:
                miniW = 22
            default:
                miniW = 26
            }
            let r = CGRect(x: pillX, y: miniY, width: miniW, height: miniH)
            let p = CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(p)
            ctx.setFillColor(hex(theme.accentHex, isFocused ? 0.16 : 0.07))
            ctx.fillPath()
            ctx.addPath(p)
            ctx.setStrokeColor(hex(theme.accentHex, isFocused ? 0.90 : 0.30))
            ctx.setLineWidth(isFocused ? 1.5 : 1.0)
            ctx.strokePath()

            let f = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: isFocused ? .bold : .medium)
            let sz = measureText(theme.numberLabel, font: f)
            drawText(
                theme.numberLabel,
                at: CGPoint(x: r.midX - sz.width / 2.0, y: r.midY - sz.height / 2.0),
                font: f,
                color: nsColor(hex: theme.accentHex, alpha: isFocused ? 1.0 : 0.72)
            )
            pillX += miniW + 5
        }

        // CENTER: Hotkey Keycaps + Action Name + Optional Detail Pill
        let focusedAccent = state.focusedID.flatMap { themeByID[$0]?.accentHex } ?? 0x2563EB

        let keyFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let actionFont = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)

        let keyCapW: CGFloat = 26
        let keyCapH: CGFloat = 26
        let keyGap: CGFloat = 4
        let keysTotalW: CGFloat = keys.isEmpty ? 0 : CGFloat(keys.count) * keyCapW + CGFloat(keys.count - 1) * keyGap

        let actionSize = measureText(actionLabel, font: actionFont)
        let detailSize = detailLabel.map { measureText($0, font: detailFont) } ?? .zero
        let detailPillW: CGFloat = detailLabel != nil ? detailSize.width + 16 : 0

        let gapAfterKeys: CGFloat = keys.isEmpty ? 0 : 12
        let gapAfterAction: CGFloat = detailLabel != nil ? 10 : 0
        let totalCenterW = keysTotalW + gapAfterKeys + actionSize.width + gapAfterAction + detailPillW

        var cx = (CGFloat(canvasWidth) - totalCenterW) / 2.0

        // Draw keycaps
        for key in keys {
            let capRect = CGRect(x: cx, y: midY - keyCapH / 2.0, width: keyCapW, height: keyCapH)
            let capPath = CGPath(roundedRect: capRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.addPath(capPath)
            ctx.setFillColor(keyPressed ? hex(focusedAccent, 0.14) : hex(0xFFFFFF))
            ctx.fillPath()

            ctx.addPath(capPath)
            ctx.setStrokeColor(keyPressed ? hex(focusedAccent, 0.90) : hex(0xCFD3DC))
            ctx.setLineWidth(keyPressed ? 1.4 : 1.0)
            ctx.strokePath()

            let kSize = measureText(key, font: keyFont)
            drawText(
                key,
                at: CGPoint(x: capRect.midX - kSize.width / 2.0, y: capRect.midY - kSize.height / 2.0),
                font: keyFont,
                color: keyPressed
                    ? nsColor(hex: focusedAccent, alpha: 1.0)
                    : nsColor(hex: 0x1F2937, alpha: 0.94)
            )
            cx += keyCapW + keyGap
        }

        if !keys.isEmpty {
            cx += gapAfterKeys - keyGap
        }

        // Draw action title
        drawText(
            actionLabel,
            at: CGPoint(x: cx, y: midY - actionSize.height / 2.0),
            font: actionFont,
            color: nsColor(hex: 0x181A20, alpha: 0.96)
        )
        cx += actionSize.width

        // Optional detail badge (e.g. "61.8%", "Infinite Loop", "Reorder")
        if let detail = detailLabel {
            cx += gapAfterAction
            let dH: CGFloat = 22
            let dRect = CGRect(x: cx, y: midY - dH / 2.0, width: detailPillW, height: dH)
            let dPath = CGPath(roundedRect: dRect, cornerWidth: dH / 2.0, cornerHeight: dH / 2.0, transform: nil)
            ctx.addPath(dPath)
            ctx.setFillColor(hex(focusedAccent, 0.12))
            ctx.fillPath()
            ctx.addPath(dPath)
            ctx.setStrokeColor(hex(focusedAccent, 0.40))
            ctx.setLineWidth(1.0)
            ctx.strokePath()

            drawText(
                detail,
                at: CGPoint(x: dRect.midX - detailSize.width / 2.0, y: dRect.midY - detailSize.height / 2.0),
                font: detailFont,
                color: nsColor(hex: focusedAccent, alpha: 0.98)
            )
        }

        // RIGHT: Brand mark
        let brandText = "FilmWM"
        let brandFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let brandSize = measureText(brandText, font: brandFont)
        drawText(
            brandText,
            at: CGPoint(x: CGFloat(canvasWidth) - brandSize.width - 20, y: midY - brandSize.height / 2.0),
            font: brandFont,
            color: nsColor(hex: 0x6B7280)
        )
    }

    static func drawOuterCanvasFrame(in ctx: CGContext) {
        // Crisp 1px inner border so the light #EEEEEE canvas stays sharply defined on GitHub Light mode
        let rect = CGRect(x: 0.5, y: 0.5, width: CGFloat(canvasWidth) - 1, height: CGFloat(canvasHeight) - 1)
        ctx.setStrokeColor(rgba(15, 23, 42, 0.14))
        ctx.setLineWidth(1.0)
        ctx.stroke(rect)
    }

    // MARK: - Helpers

    static func formattedWidthPercent(width: Double, innerWidth: Double, gap: Double) -> String {
        if abs(width - innerWidth) <= 3.0 {
            return "100%"
        }
        let ratio = width / max(1.0, innerWidth - gap)
        if abs(ratio - 0.38195) < 0.012 {
            return "38.2%"
        }
        if abs(ratio - 0.5) < 0.012 {
            return "50%"
        }
        if abs(ratio - 0.61804) < 0.012 {
            return "61.8%"
        }
        return String(format: "%.0f%%", min(100.0, max(1.0, (width / innerWidth) * 100.0)))
    }

    static func sanitizeTag(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
        CGColor(
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            components: [r / 255.0, g / 255.0, b / 255.0, a]
        )!
    }

    static func hex(_ value: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
        rgba(
            CGFloat((value >> 16) & 0xFF),
            CGFloat((value >> 8) & 0xFF),
            CGFloat(value & 0xFF),
            alpha
        )
    }

    static func nsColor(hex value: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    static func measureText(_ text: String, font: NSFont) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        return (text as NSString).size(withAttributes: attrs)
    }

    @discardableResult
    static func drawText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let ns = text as NSString
        ns.draw(at: point, withAttributes: attrs)
        return ns.size(withAttributes: attrs)
    }

    // MARK: - ImageIO Encoding

    static func writeGIF(frames: [RenderedFrame], to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            frames.count,
            nil
        ) else {
            throw NSError(domain: "FilmWMDemo", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create GIF destination"])
        }

        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0,
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)

        for frame in frames {
            let quantizedDelay = max(0.02, (frame.delay * 100.0).rounded() / 100.0)
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: quantizedDelay,
                    kCGImagePropertyGIFUnclampedDelayTime: quantizedDelay,
                ]
            ]
            CGImageDestinationAddImage(dest, frame.image, frameProps as CFDictionary)
        }

        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "FilmWMDemo", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize GIF"])
        }
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "FilmWMDemo", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
        }
        try data.write(to: url)
    }
}
