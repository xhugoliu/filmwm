import Foundation
import PaperStripCore

/// Per-PID isolated asynchronous Accessibility writer with frame coalescing.
/// Prevents a slow or unresponsive application from stalling layout updates for other windows.
final class AXWindowWriter: @unchecked Sendable {
    struct WriteJob: Sendable {
        let generation: UInt64
        let windowID: WindowID
        let pid: pid_t
        let element: AXElementBox
        let targetFrame: Rect
    }

    private let lock = NSLock()
    private var queuesByPID: [pid_t: DispatchQueue] = [:]
    private var pendingByWindow: [WindowID: WriteJob] = [:]
    private var scheduledPIDs: Set<pid_t> = []

    var onJobCompleted: (@Sendable (UInt64, WindowID, Rect, Rect) -> Void)?

    func enqueue(_ jobs: [WriteJob]) {
        guard !jobs.isEmpty else { return }

        var pidsToDrain: [pid_t] = []

        lock.lock()
        for job in jobs {
            pendingByWindow[job.windowID] = job
            if queuesByPID[job.pid] == nil {
                queuesByPID[job.pid] = DispatchQueue(
                    label: "io.github.paperstrip.axwriter.pid.\(job.pid)",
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

    func removePID(_ pid: pid_t) {
        lock.lock()
        pendingByWindow = pendingByWindow.filter { $0.value.pid != pid }
        queuesByPID.removeValue(forKey: pid)
        scheduledPIDs.remove(pid)
        lock.unlock()
    }

    /// Cancels all queued (not-yet-started) writes and waits briefly for active per-PID queues to drain.
    func cancelAllAndDrain() {
        lock.lock()
        pendingByWindow.removeAll()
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
                if let observed = AXBridge.applyFrame(job.targetFrame, to: job.element.element, pid: job.pid) {
                    onJobCompleted?(job.generation, job.windowID, job.targetFrame, observed)
                }
            }
        }
    }
}
