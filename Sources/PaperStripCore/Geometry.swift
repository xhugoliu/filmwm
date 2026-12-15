import Foundation

/// Platform-independent 2D point in logical screen points.
public struct Point: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Platform-independent 2D size in logical screen points.
public struct Size: Codable, Equatable, Hashable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// Platform-independent rectangle using top-left origin (Quartz / AX coordinate space).
public struct Rect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var origin: Point { Point(x: x, y: y) }
    public var size: Size { Size(width: width, height: height) }
    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var midX: Double { x + width / 2.0 }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midY: Double { y + height / 2.0 }

    public func isApproximatelyEqual(to other: Rect, tolerance: Double = 1.0) -> Bool {
        abs(x - other.x) <= tolerance
            && abs(y - other.y) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }

    public func inset(top: Double, bottom: Double, left: Double, right: Double) -> Rect {
        Rect(
            x: x + left,
            y: y + top,
            width: max(0, width - left - right),
            height: max(0, height - top - bottom)
        )
    }
}

/// Pure coordinate conversion helpers between AppKit (bottom-left origin, Y-up)
/// and Quartz / Accessibility API (top-left origin of primary display, Y-down).
public enum ScreenCoordinates {
    public static func appKitToQuartz(
        appKitFrame: Rect,
        primaryScreenHeight: Double
    ) -> Rect {
        Rect(
            x: appKitFrame.x,
            y: primaryScreenHeight - (appKitFrame.y + appKitFrame.height),
            width: appKitFrame.width,
            height: appKitFrame.height
        )
    }

    public static func quartzToAppKit(
        quartzFrame: Rect,
        primaryScreenHeight: Double
    ) -> Rect {
        Rect(
            x: quartzFrame.x,
            y: primaryScreenHeight - (quartzFrame.y + quartzFrame.height),
            width: quartzFrame.width,
            height: quartzFrame.height
        )
    }
}
