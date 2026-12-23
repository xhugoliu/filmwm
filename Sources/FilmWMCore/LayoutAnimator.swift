import Foundation

/// Abstraction for delivering window layout updates.
public protocol LayoutAnimator: Sendable {
    func deliver(
        from previousFrames: [WindowID: Rect],
        to placements: [ColumnPlacement],
        apply: @escaping @Sendable ([WindowID: Rect]) -> Void
    )
}

/// Immediate zero-latency delivery (used when `animation.enabled = false`).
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

/// Pure easing and interpolation primitives.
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

/// Animated logical coordinates for one window in the horizontal strip.
/// All columns advance under a single shared finite-duration `easeOutCubic` progress scalar `u`,
/// guaranteeing:
/// - Exact completion in `durationMs` (no asymptotic slow tail)
/// - Identical interpolation scalar across all 4+ windows -> exact `gap` spacing on every frame
/// - Seamless mid-flight retargeting from current logical position
public struct AnimatedLogicalWindow: Equatable, Sendable {
    public var startLogical: Rect
    public var currentLogical: Rect
    public var targetLogical: Rect
    public var lastEmittedScreen: Rect?
    /// Tracks whether at least one intermediate frame (`isFinal == false`) was emitted without
    /// a subsequent final authoritative commit (`isFinal == true`). Ensures `easeOutCubic`
    /// animations that round to the exact target integer frame on the penultimate tick still
    /// emit one final commit so `applyFrameDetailed` verifies settled size & position.
    public var needsFinalCommit: Bool

    public init(
        startLogical: Rect,
        currentLogical: Rect,
        targetLogical: Rect,
        lastEmittedScreen: Rect? = nil,
        needsFinalCommit: Bool = false
    ) {
        self.startLogical = startLogical
        self.currentLogical = currentLogical
        self.targetLogical = targetLogical
        self.lastEmittedScreen = lastEmittedScreen
        self.needsFinalCommit = needsFinalCommit
    }

    public var isAtTarget: Bool {
        abs(currentLogical.x - targetLogical.x) <= 0.5
            && abs(currentLogical.y - targetLogical.y) <= 0.5
            && abs(currentLogical.width - targetLogical.width) <= 0.5
            && abs(currentLogical.height - targetLogical.height) <= 0.5
    }

    public var isPositionOnly: Bool {
        abs(startLogical.width - targetLogical.width) <= 0.5
            && abs(startLogical.height - targetLogical.height) <= 0.5
    }

    public mutating func interpolate(factor u: Double) {
        if u >= 1.0 {
            currentLogical = targetLogical
            startLogical = targetLogical
            return
        }
        currentLogical.x = startLogical.x + (targetLogical.x - startLogical.x) * u
        currentLogical.y = startLogical.y + (targetLogical.y - startLogical.y) * u
        currentLogical.width = startLogical.width + (targetLogical.width - startLogical.width) * u
        currentLogical.height = startLogical.height + (targetLogical.height - startLogical.height) * u
    }
}

public struct AnimationFrameUpdate: Equatable, Sendable {
    public let windowID: WindowID
    public let frame: Rect
    public let positionOnly: Bool
    public let isFinal: Bool

    public init(windowID: WindowID, frame: Rect, positionOnly: Bool, isFinal: Bool) {
        self.windowID = windowID
        self.frame = frame
        self.positionOnly = positionOnly
        self.isFinal = isFinal
    }
}

/// Rigid-strip finite-duration logical animation engine (`easeOutCubic`).
/// Animates every column in unclamped logical strip space with ONE shared progress scalar
/// so neighboring windows stay locked at exact `gap` spacing on every single frame, then applies
/// 1px edge-parking on output and skips AX writes for unchanged parked windows.
public struct StripAnimationEngine: Equatable, Sendable {
    public private(set) var windows: [WindowID: AnimatedLogicalWindow] = [:]
    public var durationMs: Int
    public private(set) var elapsedSeconds: Double = 0
    public private(set) var active: Bool = false
    public private(set) var usableFrame: Rect = Rect(x: 0, y: 30, width: 1920, height: 1050)
    public private(set) var parkingVisiblePx: Double = 1

    public init(durationMs: Int = 180) {
        self.durationMs = max(40, durationMs)
    }

    public var isAnimating: Bool {
        active
    }

    public var durationSeconds: Double {
        max(0.04, Double(durationMs) / 1000.0)
    }

    /// Maps an unclamped logical frame to its on-screen / 1px-parked Quartz frame.
    public static func clampForScreen(
        logical: Rect,
        usableFrame: Rect,
        parkingVisiblePx: Double
    ) -> Rect {
        let px = min(32, max(1, parkingVisiblePx))
        let w = max(120, logical.width.rounded())
        let h = max(80, logical.height.rounded())
        let y = logical.y.rounded()
        let x = logical.x.rounded()

        if x + w <= usableFrame.minX + px {
            return Rect(x: (usableFrame.minX - w + px).rounded(), y: y, width: w, height: h)
        }
        if x >= usableFrame.maxX - px {
            return Rect(x: (usableFrame.maxX - px).rounded(), y: y, width: w, height: h)
        }
        return Rect(x: x, y: y, width: w, height: h)
    }

    /// Synchronizes internal logical positions without animating (e.g. cold startup or instant mode).
    public mutating func syncStatic(
        placements: [ColumnPlacement],
        usableFrame: Rect,
        parkingVisiblePx: Double
    ) {
        self.usableFrame = usableFrame
        self.parkingVisiblePx = parkingVisiblePx
        self.elapsedSeconds = 0
        self.active = false
        var next: [WindowID: AnimatedLogicalWindow] = [:]
        next.reserveCapacity(placements.count)
        for p in placements {
            next[p.id] = AnimatedLogicalWindow(
                startLogical: p.logicalFrame,
                currentLogical: p.logicalFrame,
                targetLogical: p.logicalFrame,
                lastEmittedScreen: p.targetFrame
            )
        }
        windows = next
    }

    /// Retargets all columns to new logical strip placements from their current logical positions.
    /// Preserves rigid-body strip alignment even during mid-flight retargets and infinite wrap-arounds.
    public mutating func retarget(
        to placements: [ColumnPlacement],
        usableFrame: Rect,
        parkingVisiblePx: Double
    ) {
        self.usableFrame = usableFrame
        self.parkingVisiblePx = parkingVisiblePx

        let validIDs = Set(placements.map(\.id))
        windows = windows.filter { validIDs.contains($0.key) }

        for p in placements {
            if var existing = windows[p.id] {
                existing.startLogical = existing.currentLogical
                existing.targetLogical = p.logicalFrame
                windows[p.id] = existing
            } else {
                windows[p.id] = AnimatedLogicalWindow(
                    startLogical: p.logicalFrame,
                    currentLogical: p.logicalFrame,
                    targetLogical: p.logicalFrame,
                    lastEmittedScreen: nil
                )
            }
        }

        // On an infinite wrap-around jump (focused column starts > 1.25 screen widths away),
        // bring the entering strip cleanly in from the travel direction's edge while keeping
        // exact rigid `gap` alignment between the entering focused column and its visible neighbors.
        if let focused = placements.first(where: { $0.visibility == .focused }),
           let state = windows[focused.id]
        {
            let dx = state.targetLogical.x - state.startLogical.x
            let threshold = usableFrame.width * 1.25
            if abs(dx) > threshold {
                let travel: Double
                if dx > 0 {
                    // Wrapped right (last -> first): enter smoothly from right edge.
                    travel = state.targetLogical.x - usableFrame.maxX
                } else {
                    // Wrapped left (first -> last): enter smoothly from left edge.
                    travel = state.targetLogical.x - (usableFrame.minX - state.targetLogical.width)
                }
                for p in placements {
                    if p.visibility == .focused || p.visibility == .visible {
                        var shifted = p.logicalFrame
                        shifted.x = p.logicalFrame.x - travel
                        windows[p.id]?.startLogical = shifted
                        windows[p.id]?.currentLogical = shifted
                    } else {
                        windows[p.id]?.startLogical = p.logicalFrame
                        windows[p.id]?.currentLogical = p.logicalFrame
                    }
                }
            }
        }

        elapsedSeconds = 0
        active = windows.values.contains(where: { !$0.isAtTarget })
    }

    /// Advances the shared finite-duration ease-out timeline by `dt` seconds.
    /// Emits updates ONLY for windows whose clamped screen frame actually changed, plus a single
    /// authoritative `isFinal: true` commit on completion for any window that emitted intermediate
    /// frames during this animation (so unchanged parked windows still emit 0 AX writes).
    public mutating func step(dt: Double) -> (updates: [AnimationFrameUpdate], finished: Bool) {
        let clampedDT = min(0.05, max(0.001, dt))
        let allFinished: Bool
        let u: Double
        if !active {
            allFinished = true
            u = 1.0
        } else {
            elapsedSeconds += clampedDT
            let progress = min(1.0, elapsedSeconds / durationSeconds)
            u = FrameInterpolator.easeOutCubic(progress)
            allFinished = progress >= 1.0
        }

        for wid in windows.keys {
            windows[wid]?.interpolate(factor: allFinished ? 1.0 : u)
        }
        if allFinished {
            active = false
        }

        var updates: [AnimationFrameUpdate] = []
        updates.reserveCapacity(windows.count)

        for wid in windows.keys.sorted() {
            guard var w = windows[wid] else { continue }
            let screenRect = Self.clampForScreen(
                logical: w.currentLogical,
                usableFrame: usableFrame,
                parkingVisiblePx: parkingVisiblePx
            )

            let screenChanged: Bool
            if let prev = w.lastEmittedScreen {
                screenChanged = !prev.isApproximatelyEqual(to: screenRect, tolerance: 0.5)
            } else {
                screenChanged = true
            }

            let shouldEmit = screenChanged
                || (allFinished && (w.lastEmittedScreen != screenRect || w.needsFinalCommit))

            if shouldEmit {
                let posOnly: Bool
                if let prev = w.lastEmittedScreen {
                    posOnly = abs(prev.width - screenRect.width) <= 0.5
                        && abs(prev.height - screenRect.height) <= 0.5
                } else {
                    posOnly = w.isPositionOnly
                }
                w.lastEmittedScreen = screenRect
                w.needsFinalCommit = !allFinished
                windows[wid] = w
                updates.append(
                    AnimationFrameUpdate(
                        windowID: wid,
                        frame: screenRect,
                        positionOnly: posOnly && !allFinished,
                        isFinal: allFinished
                    )
                )
            }
        }

        return (updates, allFinished)
    }

    public mutating func clear() {
        windows.removeAll()
        elapsedSeconds = 0
        active = false
    }
}
