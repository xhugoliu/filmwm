#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates FilmWM's official macOS AppIcon.icns (and 512px PNG preview) using pure CoreGraphics.
// Design: Light porcelain squircle + floating matte-graphite 5-hole filmstrip + centered macOS traffic lights.

let args = Array(CommandLine.arguments.dropFirst())
let rootDir = args.first ?? FileManager.default.currentDirectoryPath
let assetsDir = (rootDir as NSString).appendingPathComponent("Assets")
let icnsOutPath = (assetsDir as NSString).appendingPathComponent("AppIcon.icns")
let pngPreviewPath = (assetsDir as NSString).appendingPathComponent("AppIcon.png")

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        components: [r / 255.0, g / 255.0, b / 255.0, a]
    )!
}

func hex(_ value: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
    rgba(
        CGFloat((value >> 16) & 0xFF),
        CGFloat((value >> 8) & 0xFF),
        CGFloat(value & 0xFF),
        alpha
    )
}

func macOSSquirclePath(in rect: CGRect) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX
    let cy = rect.midY
    let a = rect.width / 2.0
    let b = rect.height / 2.0
    let n: CGFloat = 4.6
    let steps = 360
    for i in 0...steps {
        let theta = CGFloat(i) * (2.0 * .pi) / CGFloat(steps)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = cx + a * (cosT >= 0 ? 1 : -1) * pow(abs(cosT), 2.0 / n)
        let y = cy + b * (sinT >= 0 ? 1 : -1) * pow(abs(sinT), 2.0 / n)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Filmstrip silhouette with straight top/bottom rails and clean geometric serrated left/right edges.
func serratedFilmstripPath(
    in rect: CGRect,
    notches: Int = 7,
    depth: CGFloat = 26,
    tipRadius: CGFloat = 7,
    cornerRadius: CGFloat = 10
) -> CGPath {
    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY
    let step = rect.height / CGFloat(notches)

    // Build ordered polygon vertices clockwise starting from top-left (Y-up coordinate space).
    var pts: [(CGPoint, CGFloat)] = []

    // Top edge: top-left -> top-right
    pts.append((CGPoint(x: minX, y: maxY), cornerRadius))
    pts.append((CGPoint(x: maxX, y: maxY), cornerRadius))

    // Right serrated edge: top -> bottom
    for i in 0..<notches {
        let valleyY = maxY - (CGFloat(i) + 0.5) * step
        pts.append((CGPoint(x: maxX - depth, y: valleyY), tipRadius))
        if i < notches - 1 {
            let peakY = maxY - CGFloat(i + 1) * step
            pts.append((CGPoint(x: maxX, y: peakY), tipRadius))
        }
    }

    // Bottom edge: bottom-right -> bottom-left
    pts.append((CGPoint(x: maxX, y: minY), cornerRadius))
    pts.append((CGPoint(x: minX, y: minY), cornerRadius))

    // Left serrated edge: bottom -> top
    for i in 0..<notches {
        let valleyY = minY + (CGFloat(i) + 0.5) * step
        pts.append((CGPoint(x: minX + depth, y: valleyY), tipRadius))
        if i < notches - 1 {
            let peakY = minY + CGFloat(i + 1) * step
            pts.append((CGPoint(x: minX, y: peakY), tipRadius))
        }
    }

    let path = CGMutablePath()
    let count = pts.count
    // Start at midpoint of the top edge so every vertex gets cleanly filleted via addArc.
    let startMid = CGPoint(x: (pts[0].0.x + pts[1].0.x) / 2.0, y: (pts[0].0.y + pts[1].0.y) / 2.0)
    path.move(to: startMid)
    for idx in 1...count {
        let curr = pts[idx % count]
        let next = pts[(idx + 1) % count]
        path.addArc(tangent1End: curr.0, tangent2End: next.0, radius: curr.1)
    }
    path.closeSubpath()
    return path
}

func fillLinearGradient(in ctx: CGContext, rect: CGRect, top: CGColor, bottom: CGColor) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: [top, bottom] as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
}

enum HoleStyle {
    case white, red, yellow, green

    var colors: (top: CGColor, bottom: CGColor) {
        switch self {
        case .white:  return (hex(0xF7F7F7), hex(0xEAEAEA))
        case .red:    return (hex(0xFF6B63), hex(0xF04B43))
        case .yellow: return (hex(0xFFCA42), hex(0xF2AA1B))
        case .green:  return (hex(0x36D650), hex(0x20B537))
        }
    }

    var glow: CGColor? {
        switch self {
        case .white:  return nil
        case .red:    return rgba(255, 95, 87, 0.35)
        case .yellow: return rgba(254, 188, 46, 0.32)
        case .green:  return rgba(40, 200, 64, 0.32)
        }
    }
}

func drawFiveSprockets(
    in ctx: CGContext,
    stripRect: CGRect,
    yCenter: CGFloat,
    diameter: CGFloat,
    horizontalInset: CGFloat,
    centeredTrafficLights: Bool
) {
    let count = 5
    let usableW = stripRect.width - horizontalInset * 2.0
    let spacing = (usableW - diameter * CGFloat(count)) / CGFloat(count - 1)

    for i in 0..<count {
        let x = stripRect.minX + horizontalInset + CGFloat(i) * (diameter + spacing)
        let circleRect = CGRect(x: x, y: yCenter - diameter / 2.0, width: diameter, height: diameter)
        let style: HoleStyle
        if centeredTrafficLights {
            switch i {
            case 1: style = .red
            case 2: style = .yellow
            case 3: style = .green
            default: style = .white
            }
        } else {
            style = .white
        }

        let colors = style.colors

        if let glow = style.glow {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 10, color: glow)
            ctx.setFillColor(colors.top)
            ctx.fillEllipse(in: circleRect)
            ctx.restoreGState()
        }

        ctx.saveGState()
        ctx.addEllipse(in: circleRect)
        ctx.clip()
        fillLinearGradient(in: ctx, rect: circleRect, top: colors.top, bottom: colors.bottom)

        if case .white = style {
            ctx.setStrokeColor(rgba(0, 0, 0, 0.22))
            ctx.setLineWidth(diameter * 0.11)
            ctx.strokeEllipse(in: circleRect.offsetBy(dx: 0, dy: -diameter * 0.06))
        } else {
            ctx.setStrokeColor(rgba(255, 255, 255, 0.26))
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: circleRect.insetBy(dx: 1.5, dy: 1.5))
        }
        ctx.restoreGState()
    }
}

/// Renders the official macOS HIG FilmWM app icon onto a transparent square canvas of `pixelSize`.
func renderIcon(pixelSize: Int) -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: pixelSize * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Normalize coordinate space to Apple's 1024x1024 HIG grid.
    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    // Official macOS HIG app icon body: 824x824 squircle centered at (100, 100).
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = macOSSquirclePath(in: bodyRect)

    // Apple HIG soft ambient + downward key shadow on transparent canvas.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: rgba(0, 0, 0, 0.22))
    ctx.addPath(squircle)
    ctx.setFillColor(hex(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: rgba(0, 0, 0, 0.11))
    ctx.addPath(squircle)
    ctx.setFillColor(hex(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    // Draw interior scaled cleanly into bodyRect (local 0..1024 design coordinates).
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let bodyScale = bodyRect.width / 1024.0
    ctx.saveGState()
    ctx.translateBy(x: bodyRect.minX, y: bodyRect.minY)
    ctx.scaleBy(x: bodyScale, y: bodyScale)

    let full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    fillLinearGradient(in: ctx, rect: full, top: hex(0xFFFFFF), bottom: hex(0xF0F0F0))

    // Horizontal filmstrip segment with straight top/bottom rails and serrated left/right cut edges.
    let stripW: CGFloat = 716
    let stripH: CGFloat = 568
    let stripRect = CGRect(x: (1024 - stripW) / 2.0, y: (1024 - stripH) / 2.0, width: stripW, height: stripH)
    let stripPath = serratedFilmstripPath(in: stripRect, notches: 7, depth: 26, tipRadius: 6, cornerRadius: 10)

    // Elevation shadow under floating neutral matte-charcoal filmstrip.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: rgba(0, 0, 0, 0.24))
    ctx.addPath(stripPath)
    ctx.setFillColor(hex(0x242424))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(stripPath)
    ctx.clip()
    fillLinearGradient(in: ctx, rect: stripRect, top: hex(0x343434), bottom: hex(0x202020))

    let centerW: CGFloat = 416
    let centerH: CGFloat = 334
    let centerMinX = (1024 - centerW) / 2.0
    let centerMinY = (1024 - centerH) / 2.0
    let centerMaxY = centerMinY + centerH
    let topRailY = (stripRect.maxY + centerMaxY) / 2.0
    let botRailY = (stripRect.minY + centerMinY) / 2.0

    drawFiveSprockets(
        in: ctx, stripRect: stripRect, yCenter: topRailY,
        diameter: 50, horizontalInset: 74, centeredTrafficLights: true
    )
    drawFiveSprockets(
        in: ctx, stripRect: stripRect, yCenter: botRailY,
        diameter: 50, horizontalInset: 74, centeredTrafficLights: false
    )

    // Left & right matte #AAAAAA neighboring frames peeking smoothly inside the strip.
    let sideH: CGFloat = 298
    let sideY = (1024 - sideH) / 2.0
    let sideW: CGFloat = 240
    let gap: CGFloat = 30
    let leftRect = CGRect(x: centerMinX - gap - sideW, y: sideY, width: sideW, height: sideH)
    let rightRect = CGRect(x: centerMinX + centerW + gap, y: sideY, width: sideW, height: sideH)

    for side in [leftRect, rightRect] {
        let p = roundedRectPath(side, radius: 28)
        ctx.saveGState()
        ctx.addPath(p)
        ctx.setFillColor(hex(0xAAAAAA))
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.restoreGState() // end strip clip

    // Subtle crisp dark-metal rim around floating graphite strip.
    ctx.saveGState()
    ctx.addPath(stripPath)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.14))
    ctx.setLineWidth(2.5)
    ctx.strokePath()
    ctx.restoreGState()

    // Elevated center matte #CCCCCC active window frame.
    let centerRect = CGRect(x: centerMinX, y: centerMinY, width: centerW, height: centerH)
    let centerPath = roundedRectPath(centerRect, radius: 38)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgba(0, 0, 0, 0.36))
    ctx.addPath(centerPath)
    ctx.setFillColor(hex(0xCCCCCC))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(centerPath)
    ctx.setFillColor(hex(0xCCCCCC))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(centerPath)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.30))
    ctx.setLineWidth(2.0)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState() // end body transform

    // Crisp Apple HIG inner specular highlight rim.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.88))
    ctx.setLineWidth(4.0)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState() // end squircle clip

    // Ultra-fine outer hairline so light squircle stays defined on white Finder backgrounds.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(rgba(0, 0, 0, 0.10))
    ctx.setLineWidth(2.0)
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to path: String) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "FilmWMIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try data.write(to: URL(fileURLWithPath: path))
}

let fm = FileManager.default
try fm.createDirectory(atPath: assetsDir, withIntermediateDirectories: true)

let tmpDir = NSTemporaryDirectory() + "filmwm-iconset-\(UUID().uuidString)"
let iconsetDir = (tmpDir as NSString).appendingPathComponent("AppIcon.iconset")
try fm.createDirectory(atPath: iconsetDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(atPath: tmpDir) }

let slots: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

var cached: [Int: CGImage] = [:]
for (name, size) in slots {
    let img = cached[size] ?? renderIcon(pixelSize: size)
    cached[size] = img
    try writePNG(img, to: (iconsetDir as NSString).appendingPathComponent(name))
}

// Save 512px transparent PNG preview for README / docs.
if let preview = cached[512] {
    try writePNG(preview, to: pngPreviewPath)
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir, "-o", icnsOutPath]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("Error: iconutil exited with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}

print("Generated \(icnsOutPath) and \(pngPreviewPath)")
