import AppKit
import Foundation
import FilmWMCore
import QuartzCore

/// Weak trampoline target for `CADisplayLink` so the display link never forms a retain cycle
/// with `DisplayLinkAnimator`.
@MainActor
private final class DisplayLinkTargetProxy: NSObject {
    private weak var owner: DisplayLinkAnimator?

    init(owner: DisplayLinkAnimator) {
        self.owner = owner
    }

    @objc func handleTick(_ link: CADisplayLink) {
        if let owner {
            owner.handleDisplayLink(link)
        } else {
            link.invalidate()
        }
    }
}

/// RAII owner of active VSync clock resources (`CADisplayLink`, fallback `Timer`, and App Nap
/// `.latencyCritical` activity token) so they are always torn down even if `stop()` is skipped.
private final class DisplayLinkClockResources {
    var displayLink: CADisplayLink?
    var fallbackTimer: Timer?
    var latencyActivity: NSObjectProtocol?

    var isActive: Bool {
        displayLink != nil || fallbackTimer != nil
    }

    func invalidate() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        if let activity = latencyActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyActivity = nil
        }
    }

    deinit {
        invalidate()
    }
}

/// Display-refresh-synced (VSync) rigid-strip animation driver backed by AppKit's `CADisplayLink`.
/// - Holds a `.latencyCritical` ProcessInfo activity only while animating so macOS App Nap never
///   throttles `.accessory` background ticks (eliminates 30ms jitter spikes).
/// - Steps using exact compositor `link.targetTimestamp` intervals (rock-steady 16.67ms at 60Hz / 8.33ms at 120Hz).
/// - Stops the display link and ends the activity the instant motion settles (0% idle CPU).
@MainActor
final class DisplayLinkAnimator {
    private var engine = StripAnimationEngine(durationMs: 200)
    private let clockResources = DisplayLinkClockResources()
    private var lastTargetTimestamp: CFTimeInterval = 0
    private var activeGeneration: UInt64 = 0
    private var batchInFlight: Bool = false
    private var batchStartedAt: CFTimeInterval = 0

    var onFrameBatch: (@MainActor (UInt64, [AnimationFrameUpdate], @escaping @MainActor () -> Void) -> Void)?
    var onSettled: (@MainActor (UInt64) -> Void)?

    var isAnimating: Bool {
        engine.isAnimating
    }

    func updateDurationMs(_ durationMs: Int) {
        engine.durationMs = max(40, durationMs)
    }

    func animate(
        generation: UInt64,
        to placements: [ColumnPlacement],
        usableFrame: Rect,
        parkingVisiblePx: Double,
        durationMs: Int
    ) {
        activeGeneration = generation
        engine.durationMs = max(40, durationMs)
        engine.retarget(
            to: placements,
            usableFrame: usableFrame,
            parkingVisiblePx: parkingVisiblePx
        )

        if engine.isAnimating {
            startClockIfNeeded()
        } else {
            let (updates, _) = engine.step(dt: nominalFrameDuration())
            if !updates.isEmpty {
                onFrameBatch?(generation, updates) {}
            }
            stopClock()
            onSettled?(generation)
        }
    }

    func syncStatic(
        placements: [ColumnPlacement],
        usableFrame: Rect,
        parkingVisiblePx: Double
    ) {
        stopClock()
        batchInFlight = false
        engine.syncStatic(
            placements: placements,
            usableFrame: usableFrame,
            parkingVisiblePx: parkingVisiblePx
        )
    }

    func stop() {
        stopClock()
        batchInFlight = false
        engine.clear()
    }

    private func nominalFrameDuration() -> Double {
        let fps = Double(max(60, NSScreen.main?.maximumFramesPerSecond ?? 60))
        return 1.0 / fps
    }

    private func startClockIfNeeded() {
        guard !clockResources.isActive else { return }

        // Prevent macOS App Nap / timer coalescing on background .accessory apps during animation.
        if clockResources.latencyActivity == nil {
            clockResources.latencyActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "FilmWM VSync window animation"
            )
        }

        lastTargetTimestamp = 0
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let proxy = DisplayLinkTargetProxy(owner: self)
            let link = screen.displayLink(target: proxy, selector: #selector(DisplayLinkTargetProxy.handleTick(_:)))
            link.add(to: .main, forMode: .common)
            clockResources.displayLink = link
        } else {
            let interval = nominalFrameDuration()
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleFallbackTick(dt: interval)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            clockResources.fallbackTimer = timer
        }
    }

    private func stopClock() {
        clockResources.invalidate()
        lastTargetTimestamp = 0
    }

    fileprivate func handleDisplayLink(_ link: CADisplayLink) {
        let targetTS = link.targetTimestamp
        let nominal = nominalFrameDuration()
        let dt: Double
        if lastTargetTimestamp > 0 {
            let raw = targetTS - lastTargetTimestamp
            // Clamp to avoid spikes after wake/stall while keeping exact VSync cadence.
            dt = min(nominal * 2.0, max(nominal * 0.5, raw))
        } else {
            dt = nominal
        }
        lastTargetTimestamp = targetTS
        tickWithDelta(dt)
    }

    private func handleFallbackTick(dt: Double) {
        tickWithDelta(dt)
    }

    private func tickWithDelta(_ dt: Double) {
        // Only hold back a frame if the prior batch is genuinely lagging past ~85% of a frame budget;
        // normal 1-4ms AX batches finish well before the next VSync and never drop frames.
        let now = CACurrentMediaTime()
        if batchInFlight && (now - batchStartedAt) < nominalFrameDuration() * 0.85 {
            return
        }

        let result = engine.step(dt: dt)
        let gen = activeGeneration

        if !result.updates.isEmpty {
            batchInFlight = true
            batchStartedAt = now
            onFrameBatch?(gen, result.updates) { [weak self] in
                guard let self, self.activeGeneration == gen else { return }
                self.batchInFlight = false
            }
        }

        if result.finished {
            stopClock()
            onSettled?(gen)
        }
    }
}
