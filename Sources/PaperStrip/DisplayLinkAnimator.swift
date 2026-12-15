import AppKit
import Foundation
import PaperStripCore
import QuartzCore

/// Display-refresh-synced (VSync) rigid-strip animation driver backed by AppKit's `CADisplayLink`.
/// - Holds a `.latencyCritical` ProcessInfo activity only while animating so macOS App Nap never
///   throttles `.accessory` background ticks (eliminates 30ms jitter spikes).
/// - Steps using exact compositor `link.targetTimestamp` intervals (rock-steady 16.67ms at 60Hz / 8.33ms at 120Hz).
/// - Stops the display link and ends the activity the instant motion settles (0% idle CPU).
@MainActor
final class DisplayLinkAnimator: NSObject {
    private var engine = StripAnimationEngine(durationMs: 200)
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var latencyActivity: NSObjectProtocol?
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
        guard displayLink == nil && fallbackTimer == nil else { return }

        // Prevent macOS App Nap / timer coalescing on background .accessory apps during animation.
        if latencyActivity == nil {
            latencyActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "PaperStrip VSync window animation"
            )
        }

        lastTargetTimestamp = 0
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let link = screen.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let interval = nominalFrameDuration()
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleFallbackTick(dt: interval)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    private func stopClock() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        lastTargetTimestamp = 0
        if let activity = latencyActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyActivity = nil
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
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
