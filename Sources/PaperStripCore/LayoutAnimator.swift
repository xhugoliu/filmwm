import Foundation

/// Abstraction for delivering window layout updates.
/// MVP uses `InstantLayoutAnimator`; future versions can plug in a CVDisplayLink spring/ease animator
/// without changing `StripLayoutEngine` or `WindowController`.
public protocol LayoutAnimator: Sendable {
    func deliver(
        from previousFrames: [WindowID: Rect],
        to placements: [ColumnPlacement],
        apply: @escaping @Sendable ([WindowID: Rect]) -> Void
    )
}

/// Immediate zero-latency delivery (default for MVP).
public struct InstantLayoutAnimator: LayoutAnimator {
    public init() {}

    public func deliver(
        from previousFrames: [WindowID: Rect],
        to placements: [ColumnPlacement],
        apply: @escaping @Sendable ([WindowID: Rect]) -> Void
    ) {
        var targets: [WindowID: Rect] = [:]
        targets.reserveCapacity(placements.count)
        for placement in placements {
            targets[placement.id] = placement.targetFrame
        }
        apply(targets)
    }
}

/// Pure easing and interpolation primitives reserved for animated transitions.
public enum FrameInterpolator {
    public static func easeOutCubic(_ t: Double) -> Double {
        let clamped = min(1.0, max(0.0, t))
        let inv = 1.0 - clamped
        return 1.0 - inv * inv * inv
    }

    public static func lerp(from a: Rect, to b: Rect, progress t: Double) -> Rect {
        let p = easeOutCubic(t)
        return Rect(
            x: (a.x + (b.x - a.x) * p).rounded(),
            y: (a.y + (b.y - a.y) * p).rounded(),
            width: (a.width + (b.width - a.width) * p).rounded(),
            height: (a.height + (b.height - a.height) * p).rounded()
        )
    }
}
