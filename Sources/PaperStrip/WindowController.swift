import AppKit
import ApplicationServices
import Foundation
import PaperStripCore

@MainActor
final class WindowController {
    private var config: PaperStripConfig
    private let configWatcher: ConfigWatcher
    private let stateStore: StateStore
    private let writer = AXWindowWriter()
    private let instantAnimator = InstantLayoutAnimator()
    private let springAnimator = DisplayLinkAnimator()
    private var hotkeyManager: HotkeyManager?
    private var ipcServer: IPCServer?

    private var stripState = StripState()
    private var sessionMemory = StripSessionMemory()
    private var pendingStartupSnapshot: PersistedStripSnapshot?
    private var hasCompletedInitialSync: Bool = false
    private var liveWindows: [WindowID: LiveWindowRecord] = [:]
    private var lastPlacements: [WindowID: ColumnPlacement] = [:]
    private var floatingWindowIDs: Set<WindowID> = []
    private var observersByPID: [pid_t: AXObserver] = [:]

    private var syncDebounceWorkItem: DispatchWorkItem?
    private var settleCheckWorkItem: DispatchWorkItem?
    private var statePersistWorkItem: DispatchWorkItem?
    private var trustPollTimer: Timer?
    private var suppressedExternalFocusUntil: Date = .distantPast
    private var lastAppliedFrames: [WindowID: Rect] = [:]
    private var layoutGeneration: UInt64 = 0
    private var pendingJobsInGeneration: Int = 0
    private var jobObservedWidths: [WindowID: Double] = [:]
    private var currentGenerationAllowsVerification: Bool = false
    private var currentGenerationUsableFrame: Rect?
    private var pendingFocusTargetID: WindowID?

    private let syncQueue = DispatchQueue(label: "io.github.paperstrip.sync", qos: .userInitiated)
    private var isSyncInFlight: Bool = false
    private var pendingSyncReason: String?

    init(configPath: String, statePath: String = PaperStripPaths.stateFilePath()) {
        self.config = PaperStripConfig()
        self.stateStore = StateStore(statePath: statePath)
        var holder: WindowController?
        self.configWatcher = ConfigWatcher(configPath: configPath) { newConfig in
            holder?.applyConfig(newConfig)
        }
        holder = self

        self.writer.onJobCompleted = { [weak self] generation, windowID, requested, observed in
            Task { @MainActor [weak self] in
                self?.handleJobCompleted(
                    generation: generation,
                    windowID: windowID,
                    requested: requested,
                    observed: observed
                )
            }
        }

        self.springAnimator.onFrameBatch = { [weak self] generation, updates, done in
            self?.applyAnimationBatch(generation: generation, updates: updates, onBatchDone: done)
        }
        self.springAnimator.onSettled = { [weak self] generation in
            self?.handleAnimationSettled(generation: generation)
        }
    }

    func start() {
        config = configWatcher.loadInitialOrDefault()
        configWatcher.startWatching()
        pendingStartupSnapshot = stateStore.load()
        if let snap = pendingStartupSnapshot {
            Log.info(
                "Loaded persisted strip state (\(snap.columns.count) columns, \(snap.departed.count) departed)"
            )
        }

        let trusted = AXBridge.isAccessibilityTrusted(prompt: true)
        if !trusted {
            Log.warn("Accessibility permission not granted yet. Waiting for user approval in System Settings...")
            startTrustPolling()
        }

        hotkeyManager = HotkeyManager { [weak self] action in
            self?.perform(action: action)
        }
        hotkeyManager?.update(hotkeys: config.hotkeys)

        startIPCServer()
        subscribeToWorkspaceNotifications()
        if trusted {
            attachObserversToRunningApps()
            syncAllWindows(reason: "startup")
        }
    }

    func shutdown() {
        syncDebounceWorkItem?.cancel()
        settleCheckWorkItem?.cancel()
        statePersistWorkItem?.cancel()
        statePersistWorkItem = nil
        pendingFocusTargetID = nil
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        springAnimator.stop()
        hotkeyManager?.stop()
        hotkeyManager = nil
        configWatcher.stopWatching()
        ipcServer?.stop()
        persistStateNow()
        writer.cancelAllAndDrain()
        _ = rescueAllWindows(synchronous: true)
        for (_, observer) in observersByPID {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .defaultMode
            )
        }
        observersByPID.removeAll()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    private func startTrustPolling() {
        trustPollTimer?.invalidate()
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AXBridge.isAccessibilityTrusted(prompt: false) {
                    self.trustPollTimer?.invalidate()
                    self.trustPollTimer = nil
                    Log.info("Accessibility permission granted; activating window management.")
                    self.attachObserversToRunningApps()
                    self.syncAllWindows(reason: "trust-granted")
                }
            }
        }
    }

    // MARK: - Actions

    func perform(action: Action) {
        guard !stripState.isEmpty else {
            syncAllWindows(reason: "action-empty")
            return
        }

        let display = AXBridge.primaryDisplaySnapshot(layout: config.layout)
        let usableFrame = display?.usableFrame ?? Rect(x: 0, y: 30, width: 1920, height: 1050)
        let innerWidth = usableFrame.inset(
            top: config.layout.outerTop,
            bottom: config.layout.outerBottom,
            left: config.layout.outerLeft,
            right: config.layout.outerRight
        ).width

        switch action {
        case .focusLeft:
            guard let targetID = stripState.focusAdjacent(.left, infiniteLoop: config.layout.infiniteLoop) else { return }
            relayoutAndFocus(targetID: targetID, usableFrame: usableFrame)

        case .focusRight:
            guard let targetID = stripState.focusAdjacent(.right, infiniteLoop: config.layout.infiniteLoop) else { return }
            relayoutAndFocus(targetID: targetID, usableFrame: usableFrame)

        case .moveLeft:
            guard stripState.moveFocused(.left, infiniteLoop: config.layout.infiniteLoop) else { return }
            relayout(usableFrame: usableFrame)

        case .moveRight:
            guard stripState.moveFocused(.right, infiniteLoop: config.layout.infiniteLoop) else { return }
            relayout(usableFrame: usableFrame)

        case .cycleWidth:
            guard stripState.cycleFocusedWidth(
                presets: config.layout.widthPresets,
                innerWidth: innerWidth,
                gap: config.layout.gap
            ) != nil else { return }
            relayout(usableFrame: usableFrame)

        case .toggleFullWidth:
            guard stripState.toggleFocusedFullWidth() != nil else { return }
            relayout(usableFrame: usableFrame)
        }
    }

    private func relayoutAndFocus(targetID: WindowID, usableFrame: Rect) {
        suppressedExternalFocusUntil = Date().addingTimeInterval(0.35)
        if config.animation.enabled {
            // Defer app.activate() until the ~190ms slide settles so macOS app activation
            // never stalls the target window's AX thread mid-animation (keeps all 4 visible
            // windows moving in strict lockstep, and skips activating skipped-over apps).
            pendingFocusTargetID = targetID
            relayout(usableFrame: usableFrame)
        } else {
            pendingFocusTargetID = nil
            relayout(usableFrame: usableFrame)
            focusTargetWindow(targetID)
        }
    }

    private func focusTargetWindow(_ targetID: WindowID) {
        guard let record = liveWindows[targetID] else { return }
        let warpCenter: Point?
        if config.focus.moveMouseToFocused, let placement = lastPlacements[targetID] {
            warpCenter = Point(x: placement.targetFrame.midX, y: placement.targetFrame.midY)
        } else {
            warpCenter = nil
        }
        AXBridge.focusWindow(element: record.element, pid: record.metadata.pid, warpMouseTo: warpCenter)
    }

    private func relayout(
        usableFrame: Rect,
        animated: Bool = true,
        allowConstraintVerification: Bool = true
    ) {
        layoutGeneration &+= 1
        let gen = layoutGeneration
        settleCheckWorkItem?.cancel()
        jobObservedWidths.removeAll()
        currentGenerationAllowsVerification = allowConstraintVerification
        currentGenerationUsableFrame = usableFrame

        let placements = StripLayoutEngine.layout(
            state: stripState,
            usableFrame: usableFrame,
            config: config.layout
        )

        var newPlacements: [WindowID: ColumnPlacement] = [:]
        newPlacements.reserveCapacity(placements.count)
        for p in placements {
            newPlacements[p.id] = p
        }
        lastPlacements = newPlacements
        scheduleStatePersist()

        if animated && config.animation.enabled {
            pendingJobsInGeneration = 0
            // Unconditionally enforce AXEnhancedUserInterface = false across participating PIDs
            // (0.05ms/PID) because macOS 27 / Electron may silently flip it back to true on activation.
            let allPIDs = Set(placements.compactMap { liveWindows[$0.id]?.metadata.pid })
            if !allPIDs.isEmpty {
                writer.forceDisableEnhancedUI(for: allPIDs)
            }
            springAnimator.animate(
                generation: gen,
                to: placements,
                usableFrame: usableFrame,
                parkingVisiblePx: config.layout.parkingVisiblePx,
                durationMs: config.animation.durationMs
            )
            return
        }

        // Instant delivery (startup, rescue alignment, or `animation.enabled = false`).
        springAnimator.syncStatic(
            placements: placements,
            usableFrame: usableFrame,
            parkingVisiblePx: config.layout.parkingVisiblePx
        )
        if config.animation.enabled {
            let allPIDs = Set(placements.compactMap { liveWindows[$0.id]?.metadata.pid })
            if !allPIDs.isEmpty {
                writer.ensureEnhancedUISuppressed(for: allPIDs)
            }
        }

        let liveMap = liveWindows
        let writer = self.writer
        let prevFrames = lastAppliedFrames
        pendingJobsInGeneration = placements.reduce(0) { $0 + (liveMap[$1.id] != nil ? 1 : 0) }

        instantAnimator.deliver(from: prevFrames, to: placements) { targets in
            var jobs: [AXWindowWriter.WriteJob] = []
            jobs.reserveCapacity(targets.count)
            for (wid, frame) in targets {
                guard let record = liveMap[wid] else { continue }
                jobs.append(
                    AXWindowWriter.WriteJob(
                        generation: gen,
                        windowID: wid,
                        pid: record.metadata.pid,
                        element: record.element,
                        targetFrame: frame
                    )
                )
            }
            writer.enqueue(jobs)
        }

        for p in placements {
            lastAppliedFrames[p.id] = p.targetFrame
        }

        if allowConstraintVerification {
            scheduleSettledConstraintCheck(for: gen, usableFrame: usableFrame, delay: 0.45)
        }
    }

    private func applyAnimationBatch(
        generation: UInt64,
        updates: [AnimationFrameUpdate],
        onBatchDone: @escaping @MainActor () -> Void
    ) {
        guard generation == layoutGeneration else {
            onBatchDone()
            return
        }
        var jobs: [AXWindowWriter.WriteJob] = []
        jobs.reserveCapacity(updates.count)

        for u in updates {
            guard let record = liveWindows[u.windowID] else { continue }
            let prev = lastAppliedFrames[u.windowID]
            lastAppliedFrames[u.windowID] = u.frame
            jobs.append(
                AXWindowWriter.WriteJob(
                    generation: generation,
                    windowID: u.windowID,
                    pid: record.metadata.pid,
                    element: record.element,
                    targetFrame: u.frame,
                    previousFrame: prev,
                    positionOnly: u.positionOnly,
                    isIntermediate: !u.isFinal
                )
            )
        }
        writer.executeFrameBatch(jobs) {
            Task { @MainActor in
                onBatchDone()
            }
        }
    }

    private func handleAnimationSettled(generation: UInt64) {
        guard generation == layoutGeneration else { return }

        if let targetID = pendingFocusTargetID {
            pendingFocusTargetID = nil
            suppressedExternalFocusUntil = Date().addingTimeInterval(0.20)
            focusTargetWindow(targetID)
            if let pid = liveWindows[targetID]?.metadata.pid {
                writer.reassertEnhancedUISuppressed(for: pid)
            }
        }

        if currentGenerationAllowsVerification, let usable = currentGenerationUsableFrame {
            scheduleSettledConstraintCheck(for: generation, usableFrame: usable, delay: 0.18)
        }
    }

    private func handleJobCompleted(
        generation: UInt64,
        windowID: WindowID,
        requested: Rect,
        observed: Rect
    ) {
        // Ignore stale completions from superseded rapid keypresses.
        guard generation == layoutGeneration else { return }
        lastAppliedFrames[windowID] = observed
        jobObservedWidths[windowID] = observed.width

        if pendingJobsInGeneration > 0 {
            pendingJobsInGeneration -= 1
        }
        if pendingJobsInGeneration == 0,
           !springAnimator.isAnimating,
           currentGenerationAllowsVerification,
           let usable = currentGenerationUsableFrame
        {
            scheduleSettledConstraintCheck(for: generation, usableFrame: usable, delay: 0.16)
        }
    }

    /// Runs once after a layout generation has completely finished and settled to detect genuine
    /// fixed-width or min-width constrained windows (e.g. macOS System Settings or Music)
    /// without blocking the main thread or reacting to transient mid-resize frames.
    private func scheduleSettledConstraintCheck(
        for generation: UInt64,
        usableFrame: Rect,
        delay: TimeInterval
    ) {
        settleCheckWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.layoutGeneration == generation,
                  !self.springAnimator.isAnimating
            else { return }

            let candidates: [(WindowID, AXElementBox, Double, Double?)] = self.lastPlacements.compactMap { wid, placement in
                guard let record = self.liveWindows[wid] else { return nil }
                return (wid, record.element, placement.targetFrame.width, self.jobObservedWidths[wid])
            }
            guard !candidates.isEmpty else { return }

            self.syncQueue.async { [weak self] in
                var observations: [(WindowID, Rect, Double, Double?)] = []
                observations.reserveCapacity(candidates.count)
                for (wid, box, reqW, writeObs) in candidates {
                    if let actual = AXBridge.readFrame(of: box.element) {
                        observations.append((wid, actual, reqW, writeObs))
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.layoutGeneration == generation,
                          !self.springAnimator.isAnimating
                    else { return }
                    var anyConstraintUpdated = false
                    for (wid, actual, requestedWidth, writeObserved) in observations {
                        self.lastAppliedFrames[wid] = actual
                        if let writeObserved, abs(actual.width - writeObserved) > 2.5 {
                            continue
                        }
                        if self.stripState.recordSettledWidth(
                            id: wid,
                            observedWidth: actual.width,
                            requestedWidth: requestedWidth,
                            tolerance: 6.0
                        ) {
                            anyConstraintUpdated = true
                        }
                    }
                    if anyConstraintUpdated {
                        self.relayout(usableFrame: usableFrame, animated: true, allowConstraintVerification: false)
                    }
                }
            }
        }
        settleCheckWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Moves any parked or offscreen managed windows back cleanly onto the usable display area.
    @discardableResult
    func rescueAllWindows(synchronous: Bool) -> Int {
        guard AXBridge.isAccessibilityTrusted(prompt: false),
              let display = AXBridge.primaryDisplaySnapshot(layout: config.layout)
        else { return 0 }

        let usable = display.usableFrame
        var rescuedCount = 0

        for (wid, record) in liveWindows {
            let current = AXBridge.readFrame(of: record.element.element) ?? lastAppliedFrames[wid] ?? record.metadata.frame
            guard let safeFrame = StripLayoutEngine.rescueFrame(for: current, usableFrame: usable) else {
                continue
            }
            rescuedCount += 1
            if synchronous {
                _ = AXBridge.applyFrame(safeFrame, to: record.element.element, pid: record.metadata.pid)
                lastAppliedFrames[wid] = safeFrame
            } else {
                writer.enqueue([
                    AXWindowWriter.WriteJob(
                        generation: layoutGeneration,
                        windowID: wid,
                        pid: record.metadata.pid,
                        element: record.element,
                        targetFrame: safeFrame
                    )
                ])
                lastAppliedFrames[wid] = safeFrame
            }
        }
        return rescuedCount
    }

    // MARK: - Window Synchronization

    private func scheduleSync(delay: TimeInterval = 0.06) {
        syncDebounceWorkItem?.cancel()
        let effectiveDelay = springAnimator.isAnimating ? max(delay, 0.22) : delay
        let item = DispatchWorkItem { [weak self] in
            self?.syncAllWindows(reason: "event")
        }
        syncDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: item)
    }

    private struct AppSnapshot: Sendable {
        let pid: pid_t
        let bundleID: String
        let appName: String
    }

    /// Enumerates all regular applications' AX windows off the main thread (eliminating ~150ms
    /// main-thread stalls that would otherwise freeze VSync animation frames), then reconciles
    /// strip state on `@MainActor` and only triggers relayout when topology or focus actually changed.
    private func syncAllWindows(reason: String) {
        guard AXBridge.isAccessibilityTrusted(prompt: false) else { return }

        if springAnimator.isAnimating && reason == "event" {
            scheduleSync(delay: 0.22)
            return
        }

        if isSyncInFlight {
            pendingSyncReason = reason
            return
        }
        isSyncInFlight = true

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps: [AppSnapshot] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular,
                  !app.isHidden,
                  app.processIdentifier != ownPID
            else { return nil }
            let bundleID = app.bundleIdentifier ?? ""
            return AppSnapshot(
                pid: app.processIdentifier,
                bundleID: bundleID,
                appName: app.localizedName ?? bundleID
            )
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let rules = config.rules

        final class SyncCollector: @unchecked Sendable {
            private let lock = NSLock()
            var tiled: [WindowID: LiveWindowRecord] = [:]
            var floating: Set<WindowID> = []
            var all: [WindowID: LiveWindowRecord] = [:]

            func record(_ rec: LiveWindowRecord, disposition: WindowDisposition) {
                lock.lock()
                switch disposition {
                case .tile:
                    tiled[rec.metadata.windowID] = rec
                    all[rec.metadata.windowID] = rec
                case .float:
                    floating.insert(rec.metadata.windowID)
                    all[rec.metadata.windowID] = rec
                case .ignore:
                    break
                }
                lock.unlock()
            }
        }

        syncQueue.async { [weak self] in
            let collector = SyncCollector()

            // Enumerate each app in parallel so total scan takes ~max(app) instead of sum(apps).
            DispatchQueue.concurrentPerform(iterations: apps.count) { idx in
                let app = apps[idx]
                let records = AXBridge.enumerateWindows(
                    pid: app.pid,
                    bundleID: app.bundleID,
                    appName: app.appName
                )
                for record in records {
                    let disposition = RuleEngine.evaluate(record.metadata, rules: rules)
                    collector.record(record, disposition: disposition)
                }
            }

            let activeFrontWindowID = frontPID.flatMap { AXBridge.focusedWindowID(for: $0) }
            let finalTiled = collector.tiled
            let finalFloating = collector.floating
            let finalAll = collector.all

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSyncInFlight = false
                self.applySyncSnapshot(
                    reason: reason,
                    discoveredTiled: finalTiled,
                    discoveredFloating: finalFloating,
                    allLive: finalAll,
                    activeFrontWindowID: activeFrontWindowID
                )
                if let nextReason = self.pendingSyncReason {
                    self.pendingSyncReason = nil
                    self.syncAllWindows(reason: nextReason)
                }
            }
        }
    }

    private func applySyncSnapshot(
        reason: String,
        discoveredTiled: [WindowID: LiveWindowRecord],
        discoveredFloating: Set<WindowID>,
        allLive: [WindowID: LiveWindowRecord],
        activeFrontWindowID: WindowID?
    ) {
        let previousLiveWindows = liveWindows
        liveWindows = allLive
        floatingWindowIDs = discoveredFloating

        let now = Date().timeIntervalSince1970
        var topologyChanged = false

        if let startupSnapshot = pendingStartupSnapshot, stripState.isEmpty {
            pendingStartupSnapshot = nil
            let discoveredIdentities = discoveredTiled.values.map { rec in
                WindowIdentity(
                    windowID: rec.metadata.windowID,
                    bundleID: rec.metadata.bundleID,
                    title: rec.metadata.title,
                    initialWidth: rec.metadata.frame.width,
                    frameX: rec.metadata.frame.x
                )
            }
            stripState = sessionMemory.restoreOnStartup(
                snapshot: startupSnapshot,
                discovered: discoveredIdentities,
                defaultWidthMode: config.layout.defaultWidth,
                presets: config.layout.widthPresets,
                now: now
            )
            topologyChanged = !stripState.isEmpty
        } else {
            // Capture neighbor anchors before mutating stripState so multi-window closures keep order.
            let columnsBeforeRemoval = stripState.columns
            let removedIDs = columnsBeforeRemoval.map(\.id).filter { discoveredTiled[$0] == nil }
            if !removedIDs.isEmpty {
                var prevMetaByID: [WindowID: (bundleID: String, title: String)] = [:]
                prevMetaByID.reserveCapacity(removedIDs.count)
                for wid in removedIDs {
                    if let rec = previousLiveWindows[wid] {
                        prevMetaByID[wid] = (rec.metadata.bundleID, rec.metadata.title)
                    }
                }
                sessionMemory.recordRemovals(
                    removedIDs: removedIDs,
                    from: columnsBeforeRemoval,
                    metadataByID: prevMetaByID,
                    now: now
                )
                for wid in removedIDs {
                    if stripState.removeWindow(id: wid) {
                        topologyChanged = true
                    }
                    lastAppliedFrames.removeValue(forKey: wid)
                }
            }

            // Reconcile newly discovered windows (restoring departed slots before normal insertion).
            let wasEmpty = stripState.isEmpty
            let newIdentities: [WindowIdentity] = discoveredTiled.values
                .filter { stripState.index(of: $0.metadata.windowID) == nil }
                .map { rec in
                    WindowIdentity(
                        windowID: rec.metadata.windowID,
                        bundleID: rec.metadata.bundleID,
                        title: rec.metadata.title,
                        initialWidth: rec.metadata.frame.width,
                        frameX: rec.metadata.frame.x
                    )
                }

            if !newIdentities.isEmpty {
                topologyChanged = true
                var existingMetaByID: [WindowID: (bundleID: String, title: String)] = [:]
                for col in stripState.columns {
                    if let rec = liveWindows[col.id] ?? previousLiveWindows[col.id] {
                        existingMetaByID[col.id] = (rec.metadata.bundleID, rec.metadata.title)
                    }
                }
                sessionMemory.reconcileNewWindows(
                    newIdentities,
                    into: &stripState,
                    existingMetadataByID: existingMetaByID,
                    defaultWidthMode: config.layout.defaultWidth,
                    presets: config.layout.widthPresets,
                    activeFrontWindowID: activeFrontWindowID,
                    wasEmpty: wasEmpty,
                    now: now
                )
            }
        }

        hasCompletedInitialSync = true

        // Synchronize external focus changes (Cmd+Tab, clicking a window, opening a new window).
        var focusChanged = false
        if Date() >= suppressedExternalFocusUntil,
           !springAnimator.isAnimating,
           let frontWID = activeFrontWindowID,
           stripState.index(of: frontWID) != nil,
           stripState.focusedID != frontWID
        {
            stripState.focus(id: frontWID)
            focusChanged = true
        }

        scheduleStatePersist()

        let forceRelayout = (reason == "startup" || reason == "trust-granted" || reason == "config-reload" || reason == "display")
        guard topologyChanged || focusChanged || forceRelayout else {
            return
        }

        if let display = AXBridge.primaryDisplaySnapshot(layout: config.layout) {
            let shouldAnimate = (reason != "startup" && reason != "trust-granted")
            relayout(usableFrame: display.usableFrame, animated: shouldAnimate)
        }
    }

    private func scheduleStatePersist(delay: TimeInterval = 0.4) {
        guard hasCompletedInitialSync else { return }
        statePersistWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot = self.capturePersistedSnapshot()
            self.stateStore.saveAsync(snapshot)
        }
        statePersistWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func persistStateNow() {
        guard hasCompletedInitialSync else { return }
        statePersistWorkItem?.cancel()
        statePersistWorkItem = nil
        let snapshot = capturePersistedSnapshot()
        stateStore.saveSync(snapshot)
    }

    private func capturePersistedSnapshot() -> PersistedStripSnapshot {
        var metaByID: [WindowID: (bundleID: String, title: String)] = [:]
        metaByID.reserveCapacity(liveWindows.count)
        for (wid, rec) in liveWindows {
            metaByID[wid] = (rec.metadata.bundleID, rec.metadata.title)
        }
        return sessionMemory.makeSnapshot(
            state: stripState,
            metadataByID: metaByID,
            now: Date().timeIntervalSince1970
        )
    }

    private func applyConfig(_ newConfig: PaperStripConfig) {
        config = newConfig
        springAnimator.updateDurationMs(newConfig.animation.durationMs)
        if !newConfig.animation.enabled {
            springAnimator.stop()
            writer.restoreAllEnhancedUI()
        }
        hotkeyManager?.update(hotkeys: newConfig.hotkeys)
        syncAllWindows(reason: "config-reload")
    }

    // MARK: - Notifications & AXObservers

    private func subscribeToWorkspaceNotifications() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(
            self,
            selector: #selector(handleAppLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleAppTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleWorkspaceEvent(_:)),
            name: NSWorkspace.didHideApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleWorkspaceEvent(_:)),
            name: NSWorkspace.didUnhideApplicationNotification,
            object: nil
        )
        ws.addObserver(
            self,
            selector: #selector(handleWorkspaceEvent(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDisplayChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleAppLaunched(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.activationPolicy == .regular
        {
            attachObserver(for: app.processIdentifier)
        }
        scheduleSync(delay: 0.15)
    }

    @objc private func handleAppTerminated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            let pid = app.processIdentifier
            detachObserver(for: pid)
            writer.removePID(pid)
        }
        scheduleSync(delay: 0.05)
    }

    @objc private func handleAppActivated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           config.animation.enabled
        {
            writer.reassertEnhancedUISuppressed(for: app.processIdentifier)
        }
        if Date() < suppressedExternalFocusUntil {
            return
        }
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           let wid = AXBridge.focusedWindowID(for: app.processIdentifier),
           stripState.index(of: wid) != nil
        {
            if stripState.focusedID != wid {
                stripState.focus(id: wid)
                if let display = AXBridge.primaryDisplaySnapshot(layout: config.layout) {
                    relayout(usableFrame: display.usableFrame)
                }
                return
            }
        }
        scheduleSync(delay: 0.05)
    }

    @objc private func handleWorkspaceEvent(_ note: Notification) {
        scheduleSync(delay: 0.08)
    }

    @objc private func handleDisplayChanged(_ note: Notification) {
        syncAllWindows(reason: "display")
    }

    private func attachObserversToRunningApps() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular && app.processIdentifier != ownPID
        {
            attachObserver(for: app.processIdentifier)
        }
    }

    private func attachObserver(for pid: pid_t) {
        guard observersByPID[pid] == nil else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let controller = Unmanaged<WindowController>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            MainActor.assumeIsolated {
                controller.handleAXNotification(notifName)
            }
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let obs = observer else {
            return
        }

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXFocusedWindowChangedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
        ]
        for notif in notifications {
            AXObserverAddNotification(obs, appElement, notif as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observersByPID[pid] = obs
    }

    private func detachObserver(for pid: pid_t) {
        guard let obs = observersByPID.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    private func handleAXNotification(_ notification: String) {
        if notification == kAXFocusedWindowChangedNotification
            && (Date() < suppressedExternalFocusUntil || springAnimator.isAnimating)
        {
            return
        }
        scheduleSync(delay: 0.06)
    }

    // MARK: - IPC

    private func startIPCServer() {
        let socketPath = PaperStripPaths.socketPath()
        let server = IPCServer(socketPath: socketPath) { [weak self] request in
            await MainActor.run {
                guard let self else {
                    return IPCResponse(ok: false, message: "Daemon shutting down")
                }
                return self.handleIPCRequest(request)
            }
        }
        do {
            try server.start()
            ipcServer = server
        } catch {
            Log.error("Failed to start IPC server at \(socketPath): \(error.localizedDescription)")
        }
    }

    private func handleIPCRequest(_ req: IPCRequest) -> IPCResponse {
        switch req.command.lowercased() {
        case "ping":
            return IPCResponse(ok: true, message: "pong")

        case "version":
            return IPCResponse(ok: true, message: PaperStripPaths.appVersion)

        case "status":
            return IPCResponse(ok: true, status: buildStatusPayload())

        case "focused":
            let focused = buildWindowSnapshots().first(where: \.isFocused)
            return IPCResponse(ok: true, focused: focused)

        case "rules":
            return IPCResponse(
                ok: true,
                rules: RulesPayload(
                    floatBundleIDs: config.rules.floatBundleIDs,
                    rules: config.rules.rules
                )
            )

        case "reload":
            do {
                _ = try configWatcher.reloadNow()
                return IPCResponse(ok: true, message: "Config reloaded")
            } catch {
                return IPCResponse(ok: false, message: error.localizedDescription)
            }

        case "action":
            guard let raw = req.argument, let action = Action(rawValue: raw) else {
                let valid = Action.allCases.map(\.rawValue).joined(separator: ", ")
                return IPCResponse(ok: false, message: "Unknown action. Valid: \(valid)")
            }
            perform(action: action)
            return IPCResponse(ok: true, message: "Executed \(action.rawValue)")

        case "float":
            guard let bundleID = req.argument?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty
            else {
                return IPCResponse(ok: false, message: "Missing bundle ID")
            }
            do {
                _ = try configWatcher.updateFloatBundleIDs { existing in
                    if existing.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                        return existing
                    }
                    return existing + [bundleID]
                }
                return IPCResponse(ok: true, message: "Added float rule for \(bundleID)")
            } catch {
                return IPCResponse(ok: false, message: error.localizedDescription)
            }

        case "unfloat":
            guard let bundleID = req.argument?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty
            else {
                return IPCResponse(ok: false, message: "Missing bundle ID")
            }
            do {
                _ = try configWatcher.updateFloatBundleIDs { existing in
                    existing.filter { $0.caseInsensitiveCompare(bundleID) != .orderedSame }
                }
                return IPCResponse(ok: true, message: "Removed float rule for \(bundleID)")
            } catch {
                return IPCResponse(ok: false, message: error.localizedDescription)
            }

        case "rescue":
            let count = rescueAllWindows(synchronous: true)
            return IPCResponse(ok: true, message: "Rescued \(count) offscreen window(s)")

        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                NSApplication.shared.terminate(nil)
            }
            return IPCResponse(ok: true, message: "Shutting down")

        default:
            return IPCResponse(ok: false, message: "Unknown command '\(req.command)'")
        }
    }

    private func buildStatusPayload() -> StatusPayload {
        var hotkeyMap: [String: String] = [:]
        for (action, spec) in config.hotkeys {
            hotkeyMap[action.rawValue] = spec.canonicalString
        }
        return StatusPayload(
            version: PaperStripPaths.appVersion,
            configPath: configWatcher.configPath,
            accessibilityTrusted: AXBridge.isAccessibilityTrusted(prompt: false),
            display: AXBridge.primaryDisplaySnapshot(layout: config.layout),
            hotkeys: hotkeyMap,
            windows: buildWindowSnapshots()
        )
    }

    private func buildWindowSnapshots() -> [WindowSnapshot] {
        var snapshots: [WindowSnapshot] = []

        for (index, col) in stripState.columns.enumerated() {
            guard let record = liveWindows[col.id] else { continue }
            let placement = lastPlacements[col.id]
            let frame = lastAppliedFrames[col.id] ?? placement?.targetFrame ?? record.metadata.frame
            snapshots.append(
                WindowSnapshot(
                    windowID: col.id,
                    pid: record.metadata.pid,
                    bundleID: record.metadata.bundleID,
                    appName: record.metadata.appName,
                    title: record.metadata.title,
                    columnIndex: index + 1,
                    mode: "tiling",
                    visibility: placement?.visibility.rawValue ?? "visible",
                    isFocused: stripState.focusedID == col.id,
                    frame: frame
                )
            )
        }

        for wid in floatingWindowIDs.sorted() {
            guard let record = liveWindows[wid] else { continue }
            snapshots.append(
                WindowSnapshot(
                    windowID: wid,
                    pid: record.metadata.pid,
                    bundleID: record.metadata.bundleID,
                    appName: record.metadata.appName,
                    title: record.metadata.title,
                    columnIndex: nil,
                    mode: "floating",
                    visibility: "floating",
                    isFocused: false,
                    frame: record.metadata.frame
                )
            )
        }

        return snapshots
    }
}
