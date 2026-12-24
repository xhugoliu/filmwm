import Foundation
import FilmWMCore

/// Per-PID isolated asynchronous Accessibility writer with frame coalescing.
/// Prevents a slow or unresponsive application from stalling layout updates for other windows.
final class AXWindowWriter: @unchecked Sendable {
    struct WriteJob: Sendable {
        let generation: UInt64
        let windowID: WindowID
        let pid: pid_t
        let element: AXElementBox
        let targetFrame: Rect
        let previousFrame: Rect?
        let positionOnly: Bool
        let isIntermediate: Bool

        init(
            generation: UInt64,
            windowID: WindowID,
            pid: pid_t,
            element: AXElementBox,
            targetFrame: Rect,
            previousFrame: Rect? = nil,
            positionOnly: Bool = false,
            isIntermediate: Bool = false
        ) {
            self.generation = generation
            self.windowID = windowID
            self.pid = pid
            self.element = element
            self.targetFrame = targetFrame
            self.previousFrame = previousFrame
            self.positionOnly = positionOnly
            self.isIntermediate = isIntermediate
        }
    }

    private let lock = NSLock()
    private var queuesByPID: [pid_t: DispatchQueue] = [:]
    private var pendingByWindow: [WindowID: WriteJob] = [:]
    private var scheduledPIDs: Set<pid_t> = []
    private var enhancedSuppressedPIDs: Set<pid_t> = []
    private var pendingReassertByPID: [pid_t: (token: UInt64, item: DispatchWorkItem)] = [:]
    private var nextReassertToken: UInt64 = 0
    private var isShutDown: Bool = false
    private var _onJobCompleted: (@Sendable (UInt64, WindowID, Rect, Rect?, Bool) -> Void)?

    var onJobCompleted: (@Sendable (UInt64, WindowID, Rect, Rect?, Bool) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onJobCompleted
        }
        set {
            lock.lock()
            _onJobCompleted = newValue
            lock.unlock()
        }
    }

    /// Persistently disables `AXEnhancedUserInterface` for managed tiling PIDs so Chromium/Electron/AppKit
    /// apps never stall for 30-40ms on Frame 1 or double-animate AXPosition calls.
    /// Restored cleanly on `endAnimationSession()` (called on shutdown / animation disable).
    func ensureEnhancedUISuppressed(for pids: Set<pid_t>) {
        var toDisable: [(pid_t, DispatchQueue)] = []

        lock.lock()
        guard !isShutDown else {
            lock.unlock()
            return
        }
        for pid in pids {
            let queue: DispatchQueue
            if let existing = queuesByPID[pid] {
                queue = existing
            } else {
                queue = DispatchQueue(
                    label: "io.github.filmwm.axwriter.pid.\(pid)",
                    qos: .userInteractive
                )
                queuesByPID[pid] = queue
            }
            if !enhancedSuppressedPIDs.contains(pid) {
                enhancedSuppressedPIDs.insert(pid)
                toDisable.append((pid, queue))
            }
        }
        lock.unlock()

        for (pid, queue) in toDisable {
            queue.async { [weak self] in
                let wasEnabled = AXBridge.disableEnhancedUserInterface(for: pid)
                if !wasEnabled {
                    self?.lock.lock()
                    self?.enhancedSuppressedPIDs.remove(pid)
                    self?.lock.unlock()
                }
            }
        }
    }

    /// Unconditionally sends `AXEnhancedUserInterface = false` on the given PIDs' queues
    /// (single ~0.05ms AX write per PID, bypassing stale cache because macOS 27 / Electron
    /// can silently flip `AXEnhancedUserInterface` back to `true` upon `app.activate()`).
    func forceDisableEnhancedUI(for pids: Set<pid_t>) {
        var targets: [(pid_t, DispatchQueue)] = []

        lock.lock()
        guard !isShutDown else {
            lock.unlock()
            return
        }
        for pid in pids {
            let queue: DispatchQueue
            if let existing = queuesByPID[pid] {
                queue = existing
            } else {
                queue = DispatchQueue(
                    label: "io.github.filmwm.axwriter.pid.\(pid)",
                    qos: .userInteractive
                )
                queuesByPID[pid] = queue
            }
            enhancedSuppressedPIDs.insert(pid)
            targets.append((pid, queue))
        }
        lock.unlock()

        for (pid, queue) in targets {
            queue.async {
                AXBridge.forceDisableEnhancedUserInterface(for: pid)
            }
        }
    }

    /// Re-asserts `AXEnhancedUserInterface = false` immediately and again after activation settles.
    /// Cancellable per PID so terminated apps or daemon shutdown never resurrect stale PID queues.
    func reassertEnhancedUISuppressed(for pid: pid_t) {
        lock.lock()
        guard !isShutDown else {
            lock.unlock()
            return
        }
        pendingReassertByPID.removeValue(forKey: pid)?.item.cancel()
        nextReassertToken &+= 1
        let token = nextReassertToken
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isCurrent = self.pendingReassertByPID[pid]?.token == token
            if isCurrent {
                self.pendingReassertByPID.removeValue(forKey: pid)
            }
            let shutDown = self.isShutDown
            self.lock.unlock()
            guard isCurrent, !shutDown else { return }
            self.forceDisableEnhancedUI(for: [pid])
        }
        pendingReassertByPID[pid] = (token, item)
        lock.unlock()

        forceDisableEnhancedUI(for: [pid])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    /// Restores `AXEnhancedUserInterface` for all PIDs suppressed by FilmWM (called on shutdown).
    func restoreAllEnhancedUI() {
        var toRestore: [(pid_t, DispatchQueue)] = []

        lock.lock()
        for pid in enhancedSuppressedPIDs {
            if let queue = queuesByPID[pid] {
                toRestore.append((pid, queue))
            }
        }
        enhancedSuppressedPIDs.removeAll()
        lock.unlock()

        for (pid, queue) in toRestore {
            queue.async {
                AXBridge.restoreEnhancedUserInterface(for: pid)
            }
        }
    }

    /// Executes a synchronized animation frame batch in parallel across per-PID queues
    /// with per-window coalescing: if a PID was briefly busy (e.g. during app activation),
    /// older superseded frames are automatically dropped so it jumps directly to the freshest
    /// synchronized strip position instead of replaying stale frames in slow motion.
    func executeFrameBatch(
        _ jobs: [WriteJob],
        onBatchFinished: @escaping @Sendable () -> Void
    ) {
        guard !jobs.isEmpty else {
            onBatchFinished()
            return
        }

        var pidsToSchedule: [(pid_t, DispatchQueue)] = []

        lock.lock()
        for job in jobs {
            // Overwrite any unstarted older job for this window (coalescing!).
            pendingByWindow[job.windowID] = job
            let queue: DispatchQueue
            if let existing = queuesByPID[job.pid] {
                queue = existing
            } else {
                queue = DispatchQueue(
                    label: "io.github.filmwm.axwriter.pid.\(job.pid)",
                    qos: .userInteractive
                )
                queuesByPID[job.pid] = queue
            }
            if !scheduledPIDs.contains(job.pid) {
                scheduledPIDs.insert(job.pid)
                pidsToSchedule.append((job.pid, queue))
            }
        }
        lock.unlock()

        let group = DispatchGroup()
        for (pid, queue) in pidsToSchedule {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                self?.drainLoop(for: pid)
            }
        }

        group.notify(queue: .main) {
            onBatchFinished()
        }
    }

    func enqueue(_ jobs: [WriteJob]) {
        guard !jobs.isEmpty else { return }

        var pidsToDrain: [pid_t] = []

        lock.lock()
        for job in jobs {
            pendingByWindow[job.windowID] = job
            if queuesByPID[job.pid] == nil {
                queuesByPID[job.pid] = DispatchQueue(
                    label: "io.github.filmwm.axwriter.pid.\(job.pid)",
                    qos: .userInteractive
                )
            }
            if !scheduledPIDs.contains(job.pid) {
                scheduledPIDs.insert(job.pid)
                pidsToDrain.append(job.pid)
            }
        }
        lock.unlock()

        for pid in pidsToDrain {
            scheduleDrain(for: pid)
        }
    }

    /// Runs a lightweight serialized width-constraint probe off `@MainActor` on the target PID's queue.
    func probeWidth(
        pid: pid_t,
        element: AXElementBox,
        targetWidth: Double,
        usableFrame: Rect,
        completion: @escaping @Sendable ((before: Rect, after: Rect)?) -> Void
    ) {
        lock.lock()
        let queue: DispatchQueue
        if let existing = queuesByPID[pid] {
            queue = existing
        } else {
            queue = DispatchQueue(
                label: "io.github.filmwm.axwriter.pid.\(pid)",
                qos: .userInteractive
            )
            queuesByPID[pid] = queue
        }
        enhancedSuppressedPIDs.insert(pid)
        lock.unlock()

        queue.async {
            let result = AXBridge.probeWidth(
                targetWidth,
                within: usableFrame,
                to: element.element,
                pid: pid
            )
            completion(result)
        }
    }

    func removePID(_ pid: pid_t) {
        lock.lock()
        pendingReassertByPID.removeValue(forKey: pid)?.item.cancel()
        pendingByWindow = pendingByWindow.filter { $0.value.pid != pid }
        queuesByPID.removeValue(forKey: pid)
        scheduledPIDs.remove(pid)
        enhancedSuppressedPIDs.remove(pid)
        lock.unlock()
    }

    /// Cancels all queued (not-yet-started) writes, restores any suppressed Enhanced UI flags,
    /// and waits briefly for active per-PID queues to drain.
    func cancelAllAndDrain() {
        lock.lock()
        isShutDown = true
        for (_, pending) in pendingReassertByPID {
            pending.item.cancel()
        }
        pendingReassertByPID.removeAll()
        pendingByWindow.removeAll()
        lock.unlock()

        restoreAllEnhancedUI()

        lock.lock()
        let queues = Array(queuesByPID.values)
        lock.unlock()

        let group = DispatchGroup()
        for q in queues {
            group.enter()
            q.async { group.leave() }
        }
        _ = group.wait(timeout: .now() + 0.5)
    }

    private func scheduleDrain(for pid: pid_t) {
        lock.lock()
        guard let queue = queuesByPID[pid] else {
            scheduledPIDs.remove(pid)
            lock.unlock()
            return
        }
        lock.unlock()

        queue.async { [weak self] in
            self?.drainLoop(for: pid)
        }
    }

    private func drainLoop(for pid: pid_t) {
        while true {
            var batch: [WriteJob] = []

            lock.lock()
            let matchingKeys = pendingByWindow.compactMap { (wid, job) -> WindowID? in
                job.pid == pid ? wid : nil
            }
            if matchingKeys.isEmpty {
                scheduledPIDs.remove(pid)
                lock.unlock()
                return
            }
            for key in matchingKeys {
                if let job = pendingByWindow.removeValue(forKey: key) {
                    batch.append(job)
                }
            }
            lock.unlock()

            for job in batch {
                if job.isIntermediate {
                    AXBridge.applyAnimationStep(
                        job.targetFrame,
                        previousFrame: job.previousFrame,
                        to: job.element.element,
                        positionOnly: job.positionOnly
                    )
                } else {
                    lock.lock()
                    let suppressed = enhancedSuppressedPIDs.contains(job.pid)
                    lock.unlock()
                    let result = AXBridge.applyFrameDetailed(
                        job.targetFrame,
                        to: job.element.element,
                        pid: job.pid,
                        manageEnhancedUI: !suppressed
                    )
                    onJobCompleted?(
                        job.generation,
                        job.windowID,
                        job.targetFrame,
                        result.observedFrame,
                        result.sizeVerified
                    )
                }
            }
        }
    }
}
