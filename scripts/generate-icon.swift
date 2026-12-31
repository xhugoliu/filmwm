#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates FilmWM's official macOS AppIcon.icns (and 512px PNG preview) using pure CoreGraphics.
// Design: Light porcelain squircle + full-bleed 3D cylindrical matte-graphite filmstrip
// + equal-height #EEEEEE frames + 35mm rectangular sprockets with centered macOS traffic lights.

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

/// Samples a rounded rectangle in local filmstrip space `(u, v)` into densely spaced points
/// so smooth 3D cylindrical projection preserves crisp, facet-free curves.
func sampleRoundedRect(uMin: CGFloat, uMax: CGFloat, vMin: CGFloat, vMax: CGFloat, radius: CGFloat) -> [CGPoint] {
    let r = min(radius, (uMax - uMin) / 2.0, (vMax - vMin) / 2.0)
    var pts: [CGPoint] = []
    let arcSteps = 14
    let edgeStep: CGFloat = 8.0

    func addLine(_ a: CGPoint, _ b: CGPoint) {
        let dist = hypot(b.x - a.x, b.y - a.y)
        let n = max(1, Int(ceil(dist / edgeStep)))
        for i in 1...n {
            let t = CGFloat(i) / CGFloat(n)
            pts.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
    }

    func addArc(center: CGPoint, startAngle: CGFloat, endAngle: CGFloat) {
        for i in 1...arcSteps {
            let t = CGFloat(i) / CGFloat(arcSteps)
            let ang = startAngle + (endAngle - startAngle) * t
            pts.append(CGPoint(x: center.x + r * cos(ang), y: center.y + r * sin(ang)))
        }
    }

    let p0 = CGPoint(x: uMin + r, y: vMax)
    pts.append(p0)
    addLine(p0, CGPoint(x: uMax - r, y: vMax))
    addArc(center: CGPoint(x: uMax - r, y: vMax - r), startAngle: .pi / 2, endAngle: 0)
    addLine(CGPoint(x: uMax, y: vMax - r), CGPoint(x: uMax, y: vMin + r))
    addArc(center: CGPoint(x: uMax - r, y: vMin + r), startAngle: 0, endAngle: -.pi / 2)
    addLine(CGPoint(x: uMax - r, y: vMin), CGPoint(x: uMin + r, y: vMin))
    addArc(center: CGPoint(x: uMin + r, y: vMin + r), startAngle: -.pi / 2, endAngle: -.pi)
    addLine(CGPoint(x: uMin, y: vMin + r), CGPoint(x: uMin, y: vMax - r))
    addArc(center: CGPoint(x: uMin + r, y: vMax - r), startAngle: .pi, endAngle: .pi / 2)
    return pts
}

/// Projects strip-local `(u, v)` coordinates onto a gentle 3D vertical cylinder facing the viewer.
func cylinderWarp(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
    let radius: CGFloat = 760.0
    let cameraZ: CGFloat = 1520.0
    let phi = max(-.pi * 0.44, min(.pi * 0.44, u / radius))
    let x3 = radius * sin(phi)
    let z3 = radius * (1.0 - cos(phi))
    let persp = cameraZ / (cameraZ + z3 * 1.10)
    let sx = 512.0 + x3 * persp * 1.14
    let sy = 512.0 + v * persp * 1.04 - z3 * 0.08
    return CGPoint(x: sx, y: sy)
}

func makeWarpedPath(points: [CGPoint]) -> CGPath {
    let path = CGMutablePath()
    for (idx, pt) in points.enumerated() {
        let wp = cylinderWarp(pt.x, pt.y)
        if idx == 0 {
            path.move(to: wp)
        } else {
            path.addLine(to: wp)
        }
    }
    path.closeSubpath()
    return path
}

func makeWarpedStripPath(uMin: CGFloat, uMax: CGFloat, halfH: CGFloat) -> CGPath {
    let steps = 160
    let path = CGMutablePath()
    for i in 0...steps {
        let u = uMin + (uMax - uMin) * CGFloat(i) / CGFloat(steps)
        let p = cylinderWarp(u, halfH)
        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    for i in (0...steps).reversed() {
        let u = uMin + (uMax - uMin) * CGFloat(i) / CGFloat(steps)
        path.addLine(to: cylinderWarp(u, -halfH))
    }
    path.closeSubpath()
    return path
}

func makeWarpedCurveLine(uMin: CGFloat, uMax: CGFloat, v: CGFloat) -> CGPath {
    let steps = 160
    let path = CGMutablePath()
    for i in 0...steps {
        let u = uMin + (uMax - uMin) * CGFloat(i) / CGFloat(steps)
        let p = cylinderWarp(u, v)
        if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    return path
}

enum HoleStyle {
    case white, red, yellow, green

    var colors: (top: CGColor, bottom: CGColor) {
        switch self {
        case .white:  return (hex(0xF6F6F7), hex(0xE6E6EA))
        case .red:    return (hex(0xFF6B63), hex(0xEE463E))
        case .yellow: return (hex(0xFFCA42), hex(0xF0A616))
        case .green:  return (hex(0x36D650), hex(0x1EB135))
        }
    }

    var glow: CGColor? {
        switch self {
        case .white:  return nil
        case .red:    return rgba(255, 95, 87, 0.36)
        case .yellow: return rgba(254, 188, 46, 0.32)
        case .green:  return rgba(40, 200, 64, 0.32)
        }
    }

    var isTrafficLight: Bool {
        switch self {
        case .white: return false
        default: return true
        }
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
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 32, color: rgba(0, 0, 0, 0.24))
    ctx.addPath(squircle)
    ctx.setFillColor(hex(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 10, color: rgba(0, 0, 0, 0.12))
    ctx.addPath(squircle)
    ctx.setFillColor(hex(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to outer squircle.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let bodyScale = bodyRect.width / 1024.0
    ctx.saveGState()
    ctx.translateBy(x: bodyRect.minX, y: bodyRect.minY)
    ctx.scaleBy(x: bodyScale, y: bodyScale)

    let full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    fillLinearGradient(in: ctx, rect: full, top: hex(0xFFFFFF), bottom: hex(0xEFEFF1))

    // Porcelain inner specular rim drawn beneath the edge-to-edge filmstrip so it doesn't cross dark edges.
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.88))
    ctx.setLineWidth(4.0)
    ctx.strokePath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.translateBy(x: bodyRect.minX, y: bodyRect.minY)
    ctx.scaleBy(x: bodyScale, y: bodyScale)

    // Full-bleed 3D cylindrical horizontal filmstrip band.
    let stripHalfH: CGFloat = 276
    let uExtent: CGFloat = 1020
    let stripPath = makeWarpedStripPath(uMin: -uExtent, uMax: uExtent, halfH: stripHalfH)

    // Elevation shadow cast by the curved filmstrip onto the porcelain backdrop.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: rgba(0, 0, 0, 0.25))
    ctx.addPath(stripPath)
    ctx.setFillColor(hex(0x222222))
    ctx.fillPath()
    ctx.restoreGState()

    // Filmstrip interior.
    ctx.saveGState()
    ctx.addPath(stripPath)
    ctx.clip()

    fillLinearGradient(in: ctx, rect: full, top: hex(0x343436), bottom: hex(0x1D1D1F))

    // Subtle cylindrical lighting sheen across the curved dark-graphite strip.
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let stripSheen = CGGradient(
        colorsSpace: cs,
        colors: [rgba(0, 0, 0, 0.34), rgba(255, 255, 255, 0.09), rgba(0, 0, 0, 0.34)] as CFArray,
        locations: [0.0, 0.50, 1.0]
    )!
    ctx.drawLinearGradient(stripSheen, start: CGPoint(x: 0, y: 512), end: CGPoint(x: 1024, y: 512), options: [])

    // Subtle top/bottom specular bevel along the curved rails.
    ctx.saveGState()
    ctx.addPath(makeWarpedCurveLine(uMin: -uExtent, uMax: uExtent, v: stripHalfH - 1.5))
    ctx.setStrokeColor(rgba(255, 255, 255, 0.16))
    ctx.setLineWidth(2.5)
    ctx.strokePath()
    ctx.addPath(makeWarpedCurveLine(uMin: -uExtent, uMax: uExtent, v: -stripHalfH + 1.5))
    ctx.setStrokeColor(rgba(0, 0, 0, 0.30))
    ctx.setLineWidth(2.5)
    ctx.strokePath()
    ctx.restoreGState()

    // Three equal-height pure #EEEEEE window frames wrapped onto the 3D cylinder.
    let winHalfH: CGFloat = 164
    let centerW: CGFloat = 446
    let sideW: CGFloat = 446
    let gap: CGFloat = 34
    let winRadius: CGFloat = 36

    let winRanges: [(CGFloat, CGFloat)] = [
        (-centerW / 2.0 - gap - sideW, -centerW / 2.0 - gap),
        (-centerW / 2.0, centerW / 2.0),
        (centerW / 2.0 + gap, centerW / 2.0 + gap + sideW),
    ]

    let cylTint = CGGradient(
        colorsSpace: cs,
        colors: [rgba(0, 0, 0, 0.14), rgba(0, 0, 0, 0.0), rgba(0, 0, 0, 0.0), rgba(0, 0, 0, 0.14)] as CFArray,
        locations: [0.0, 0.26, 0.74, 1.0]
    )!

    for (uMin, uMax) in winRanges {
        let pts = sampleRoundedRect(uMin: uMin, uMax: uMax, vMin: -winHalfH, vMax: winHalfH, radius: winRadius)
        let wp = makeWarpedPath(points: pts)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: rgba(0, 0, 0, 0.28))
        ctx.addPath(wp)
        ctx.setFillColor(hex(0xEEEEEE))
        ctx.fillPath()
        ctx.restoreGState()

        // Gentle wrap shading near the outer edges to reinforce cylindrical curvature.
        ctx.saveGState()
        ctx.addPath(wp)
        ctx.clip()
        ctx.drawLinearGradient(cylTint, start: CGPoint(x: 0, y: 512), end: CGPoint(x: 1024, y: 512), options: [])
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(wp)
        ctx.setStrokeColor(rgba(255, 255, 255, 0.36))
        ctx.setLineWidth(1.8)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // 35mm rounded-rectangle sprockets warped cleanly onto the top & bottom curved rails.
    let railV = (stripHalfH + winHalfH) / 2.0
    let spW: CGFloat = 56
    let spH: CGFloat = 39
    let spR: CGFloat = 11
    let spStep: CGFloat = 148
    let spHalfCount = 4

    for isTop in [true, false] {
        let vCenter = isTop ? railV : -railV
        for idx in (-spHalfCount)...spHalfCount {
            let uCenter = CGFloat(idx) * spStep
            let style: HoleStyle
            if isTop {
                switch idx {
                case -1: style = .red
                case 0:  style = .yellow
                case 1:  style = .green
                default: style = .white
                }
            } else {
                style = .white
            }

            let pts = sampleRoundedRect(
                uMin: uCenter - spW / 2.0,
                uMax: uCenter + spW / 2.0,
                vMin: vCenter - spH / 2.0,
                vMax: vCenter + spH / 2.0,
                radius: spR
            )
            let p = makeWarpedPath(points: pts)
            let bounds = p.boundingBoxOfPath
            let colors = style.colors

            if let glow = style.glow {
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 12, color: glow)
                ctx.addPath(p)
                ctx.setFillColor(colors.top)
                ctx.fillPath()
                ctx.restoreGState()
            }

            ctx.saveGState()
            ctx.addPath(p)
            ctx.clip()
            fillLinearGradient(in: ctx, rect: bounds, top: colors.top, bottom: colors.bottom)

            if style.isTrafficLight {
                ctx.setStrokeColor(rgba(255, 255, 255, 0.28))
                ctx.setLineWidth(2.4)
                ctx.addPath(p)
                ctx.strokePath()
            } else {
                ctx.translateBy(x: 0, y: -2.8)
                ctx.setStrokeColor(rgba(0, 0, 0, 0.22))
                ctx.setLineWidth(4.5)
                ctx.addPath(p)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
    }

    ctx.restoreGState() // end strip clip
    ctx.restoreGState() // end body transform

    // Unified subtle inner glass rim.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.20))
    ctx.setLineWidth(3.0)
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
