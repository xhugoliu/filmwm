import AppKit
import ApplicationServices
import Foundation
import FilmWMCore

/// RAII owner of a per-PID `AXObserver` registered on the main run loop.
/// Keeps the callback `refcon` bound to this box and guarantees full notification removal plus
/// `CFRunLoopSource` detachment and invalidation on both explicit `invalidate()` and `deinit`.
private final class AXAppObserver {
    private static let monitoredNotifications: [String] = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
    ]

    private let appElement: AXUIElement
    private var observer: AXObserver?
    private var onNotification: (@MainActor (String) -> Void)?

    init?(pid: pid_t, onNotification: @escaping @MainActor (String) -> Void) {
        self.appElement = AXUIElementCreateApplication(pid)
        self.onNotification = onNotification

        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let handler = Unmanaged<AXAppObserver>.fromOpaque(refcon).takeUnretainedValue().onNotification
            let notifName = notification as String
            MainActor.assumeIsolated {
                handler?(notifName)
            }
        }

        guard AXObserverCreate(pid, callback, &created) == .success, let obs = created else {
            return nil
        }
        self.observer = obs

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notif in Self.monitoredNotifications {
            AXObserverAddNotification(obs, appElement, notif as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    func invalidate() {
        guard let obs = observer else { return }
        observer = nil
        onNotification = nil
        for notif in Self.monitoredNotifications {
            _ = AXObserverRemoveNotification(obs, appElement, notif as CFString)
        }
        let source = AXObserverGetRunLoopSource(obs)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        CFRunLoopSourceInvalidate(source)
    }

    deinit {
        invalidate()
    }
}

@MainActor
final class WindowController {
    private var config: FilmWMConfig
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
    private var observersByPID: [pid_t: AXAppObserver] = [:]
    private var policyObservationsByPID: [pid_t: RetainedObservation<NSRunningApplication>] = [:]

    private var syncDebounceWorkItem: DispatchWorkItem?
    private var postTransitionSyncWorkItem: DispatchWorkItem?
    private var scheduledSyncReason: WindowSyncReason?
    private var settleCheckWorkItem: DispatchWorkItem?
    private var statePersistWorkItem: DispatchWorkItem?
    private var trustPollObservation: RetainedObservation<Timer>?
    private var suppressedExternalFocusUntil: Date = .distantPast
    private var lastAppliedFrames: [WindowID: Rect] = [:]
    private var layoutGeneration: UInt64 = 0
    private var pendingJobsInGeneration: Int = 0
    private var jobObservedWidths: [WindowID: Double] = [:]
    private var currentGenerationAllowsVerification: Bool = false
    private var currentGenerationVerificationDelay: TimeInterval = 0.18
    private var currentGenerationUsableFrame: Rect?
    private var pendingFocusTargetID: WindowID?
    private var verifiedConstraintKeys: Set<String> = []
    private var pendingPostSettleProbeID: WindowID?
    private var lastKnownDisplaySize: Size?

    private let syncQueue = DispatchQueue(label: "io.github.filmwm.sync", qos: .userInitiated)
    private var isSyncInFlight: Bool = false
    private var pendingSyncReason: WindowSyncReason?

    init(configPath: String, statePath: String = FilmWMPaths.stateFilePath()) {
        self.config = FilmWMConfig()
        self.stateStore = StateStore(statePath: statePath)
        weak var holder: WindowController?
        self.configWatcher = ConfigWatcher(configPath: configPath) { newConfig in
            holder?.applyConfig(newConfig)
        }
        holder = self

        self.writer.onJobCompleted = { [weak self] generation, windowID, requested, observed, sizeVerified in
            Task { @MainActor [weak self] in
                self?.handleJobCompleted(
                    generation: generation,
                    windowID: windowID,
                    requested: requested,
                    observed: observed,
                    sizeVerified: sizeVerified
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
            syncAllWindows(reason: .startup)
        }
    }

    func shutdown() {
        syncDebounceWorkItem?.cancel()
        syncDebounceWorkItem = nil
        postTransitionSyncWorkItem?.cancel()
        postTransitionSyncWorkItem = nil
        scheduledSyncReason = nil
        pendingSyncReason = nil
        settleCheckWorkItem?.cancel()
        statePersistWorkItem?.cancel()
        statePersistWorkItem = nil
        pendingFocusTargetID = nil
        pendingPostSettleProbeID = nil
        trustPollObservation?.invalidate()
        trustPollObservation = nil
        springAnimator.stop()
        hotkeyManager?.stop()
        hotkeyManager = nil
        configWatcher.stopWatching()
        ipcServer?.stop()
        persistStateNow()
        writer.cancelAllAndDrain()
        _ = rescueAllWindows(synchronous: true)
        for (_, observer) in observersByPID {
            observer.invalidate()
        }
        observersByPID.removeAll()
        for (_, observation) in policyObservationsByPID {
            observation.invalidate()
        }
        policyObservationsByPID.removeAll()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    private func startTrustPolling() {
        trustPollObservation?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AXBridge.isAccessibilityTrusted(prompt: false) {
                    self.trustPollObservation?.invalidate()
                    self.trustPollObservation = nil
                    Log.info("Accessibility permission granted; activating window management.")
                    self.attachObserversToRunningApps()
                    self.syncAllWindows(reason: .trustGranted)
                }
            }
        }
        trustPollObservation = RetainedObservation(target: timer) {
            timer.invalidate()
        }
    }

    // MARK: - Actions

    func perform(action: Action) {
        guard !stripState.isEmpty else {
            syncAllWindows(reason: .actionEmpty)
            return
        }

        guard let display = AXBridge.primaryDisplaySnapshot(layout: config.layout) else { return }
        let usableFrame = display.usableFrame
        let innerWidth = usableFrame.inset(
            top: config.layout.outerTop,
            bottom: config.layout.outerBottom,
            left: config.layout.outerLeft,
            right: config.layout.outerRight
        ).width

        // Fast in-memory liveness check (zero AX IPC): if a tray app already switched back to
        // `.accessory` or hid/terminated before async sync completed, drop its ghost slot first
        // so hotkey navigation never lands on a blank placeholder.
        let staleIDs = inactiveManagedWindowIDs()
        if !staleIDs.isEmpty {
            let staleSet = Set(staleIDs)
            let precomputedFocusTarget: WindowID?
            switch action {
            case .focusLeft:
                precomputedFocusTarget = stripState.nextLiveWindowID(
                    fromFocused: .left,
                    infiniteLoop: config.layout.infiniteLoop,
                    excluding: staleSet
                )
            case .focusRight:
                precomputedFocusTarget = stripState.nextLiveWindowID(
                    fromFocused: .right,
                    infiniteLoop: config.layout.infiniteLoop,
                    excluding: staleSet
                )
            case .moveLeft, .moveRight, .cycleWidth, .toggleFullWidth:
                precomputedFocusTarget = nil
            }

            removeColumnsImmediately(staleIDs)
            syncAllWindows(reason: .lifecycle)

            guard !stripState.isEmpty else { return }
            if case .focusLeft = action, let targetID = precomputedFocusTarget {
                stripState.focus(id: targetID)
                relayoutAndFocus(targetID: targetID, usableFrame: usableFrame)
                return
            }
            if case .focusRight = action, let targetID = precomputedFocusTarget {
                stripState.focus(id: targetID)
                relayoutAndFocus(targetID: targetID, usableFrame: usableFrame)
                return
            }
        }

        switch action {
        case .focusLeft:
            guard let targetID = stripState.focusAdjacent(.left, infiniteLoop: config.layout.infiniteLoop) else { return }
            relayoutAndFocus(targetID: targetID, usableFrame: usableFrame)

        case .focusRight:
            guard let targetID = stripState.focusAdjacent(.right, infiniteLoop: config.layout.infiniteLoop) else { return }
            relayoutAndFocus(targetID: targetID, usableFrame: usableFrame)

        case .moveLeft:
            if stripState.moveFocused(.left, infiniteLoop: config.layout.infiniteLoop) || !staleIDs.isEmpty {
                relayout(usableFrame: usableFrame)
            }

        case .moveRight:
            if stripState.moveFocused(.right, infiniteLoop: config.layout.infiniteLoop) || !staleIDs.isEmpty {
                relayout(usableFrame: usableFrame)
            }

        case .cycleWidth:
            if stripState.cycleFocusedWidth(
                presets: config.layout.widthPresets,
                innerWidth: innerWidth,
                gap: config.layout.gap
            ) != nil {
                relayoutAfterExplicitWidthChange(usableFrame: usableFrame)
            } else if !staleIDs.isEmpty {
                relayout(usableFrame: usableFrame)
            }

        case .toggleFullWidth:
            if stripState.toggleFocusedFullWidth() != nil {
                relayoutAfterExplicitWidthChange(usableFrame: usableFrame)
            } else if !staleIDs.isEmpty {
                relayout(usableFrame: usableFrame)
            }
        }
    }

    private func relayoutAfterExplicitWidthChange(usableFrame: Rect) {
        guard let focusedID = stripState.focusedID,
              let col = stripState.columns.first(where: { $0.id == focusedID })
        else {
            relayout(usableFrame: usableFrame)
            return
        }

        let innerWidth = usableFrame.inset(
            top: config.layout.outerTop,
            bottom: config.layout.outerBottom,
            left: config.layout.outerLeft,
            right: config.layout.outerRight
        ).width

        guard let probe = StripLayoutEngine.planConstraintProbe(
            for: col,
            innerWidth: innerWidth,
            gap: config.layout.gap
        ) else {
            pendingPostSettleProbeID = nil
            relayout(usableFrame: usableFrame)
            return
        }

        let currentWidth = lastAppliedFrames[focusedID]?.width
            ?? liveWindows[focusedID]?.metadata.frame.width
            ?? probe.boundWidth
        let shouldProbeImmediately = !config.animation.enabled
            || abs(currentWidth - probe.boundWidth) <= 40.0

        if shouldProbeImmediately {
            pendingPostSettleProbeID = nil
            runConstraintProbe(probe, usableFrame: usableFrame, alwaysRelayoutAfter: true)
        } else {
            // Animate smoothly to the current learned bound first, then probe past it once settled.
            pendingPostSettleProbeID = focusedID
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
        guard isManagedAppActive(pid: record.metadata.pid) else {
            syncAllWindows(reason: .lifecycle)
            return
        }
        let warpCenter: Point?
        if config.focus.moveMouseToFocused, let placement = lastPlacements[targetID] {
            warpCenter = Point(x: placement.targetFrame.midX, y: placement.targetFrame.midY)
        } else {
            warpCenter = nil
        }
        AXBridge.focusWindow(element: record.element, pid: record.metadata.pid, warpMouseTo: warpCenter)
    }

    private func isManagedAppActive(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated && !app.isHidden && app.activationPolicy == .regular
    }

    private func hasManagedWindows(for pid: pid_t) -> Bool {
        stripState.columns.contains { liveWindows[$0.id]?.metadata.pid == pid }
            || liveWindows.values.contains { $0.metadata.pid == pid }
    }

    private func inactiveManagedWindowIDs() -> [WindowID] {
        var pidActiveCache: [pid_t: Bool] = [:]
        var stale: [WindowID] = []
        for col in stripState.columns {
            guard let record = liveWindows[col.id] else { continue }
            let pid = record.metadata.pid
            let active: Bool
            if let cached = pidActiveCache[pid] {
                active = cached
            } else {
                active = isManagedAppActive(pid: pid)
                pidActiveCache[pid] = active
            }
            if !active {
                stale.append(col.id)
            }
        }
        return stale
    }

    private func removeColumnsImmediately(_ removedIDs: [WindowID]) {
        guard !removedIDs.isEmpty else { return }
        let columnsBeforeRemoval = stripState.columns
        var prevMetaByID: [WindowID: (bundleID: String, title: String)] = [:]
        prevMetaByID.reserveCapacity(removedIDs.count)
        for wid in removedIDs {
            if let rec = liveWindows[wid] {
                prevMetaByID[wid] = (rec.metadata.bundleID, rec.metadata.title)
            }
        }
        sessionMemory.recordRemovals(
            removedIDs: removedIDs,
            from: columnsBeforeRemoval,
            metadataByID: prevMetaByID,
            now: Date().timeIntervalSince1970
        )
        for wid in removedIDs {
            _ = stripState.removeWindow(id: wid)
            liveWindows.removeValue(forKey: wid)
            lastAppliedFrames.removeValue(forKey: wid)
            lastPlacements.removeValue(forKey: wid)
            pruneVerifiedConstraints(for: wid)
        }
        scheduleStatePersist()
    }

    private func relayout(
        usableFrame: Rect,
        animated: Bool = true,
        allowConstraintVerification: Bool = true,
        verificationDelay: TimeInterval = 0.18
    ) {
        layoutGeneration &+= 1
        let gen = layoutGeneration
        settleCheckWorkItem?.cancel()
        jobObservedWidths.removeAll()
        currentGenerationAllowsVerification = allowConstraintVerification
        currentGenerationVerificationDelay = verificationDelay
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
            scheduleSettledConstraintCheck(
                for: gen,
                usableFrame: usableFrame,
                delay: max(0.45, verificationDelay)
            )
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
            if u.isFinal {
                pendingJobsInGeneration += 1
            }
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

        // Wait until all final-frame AX writes finish before probing or verifying constraints.
        guard pendingJobsInGeneration == 0 else { return }

        if let usable = currentGenerationUsableFrame,
           maybeProbeFocusedConstraint(usableFrame: usable)
        {
            return
        }

        if currentGenerationAllowsVerification,
           !jobObservedWidths.isEmpty,
           let usable = currentGenerationUsableFrame
        {
            scheduleSettledConstraintCheck(
                for: generation,
                usableFrame: usable,
                delay: currentGenerationVerificationDelay
            )
        }
    }

    private func handleJobCompleted(
        generation: UInt64,
        windowID: WindowID,
        requested: Rect,
        observed: Rect?,
        sizeVerified: Bool
    ) {
        // Ignore stale completions from superseded rapid keypresses.
        guard generation == layoutGeneration else { return }
        if let observed {
            lastAppliedFrames[windowID] = observed
            if sizeVerified {
                jobObservedWidths[windowID] = observed.width
            }
        } else {
            // AX frame readback failed completely (window may have been closed/hidden mid-layout).
            scheduleSync(delay: 0.08, reason: .lifecycle)
        }

        if pendingJobsInGeneration > 0 {
            pendingJobsInGeneration -= 1
        }
        if pendingJobsInGeneration == 0,
           !springAnimator.isAnimating,
           let usable = currentGenerationUsableFrame
        {
            if maybeProbeFocusedConstraint(usableFrame: usable) {
                return
            }
            if currentGenerationAllowsVerification, !jobObservedWidths.isEmpty {
                scheduleSettledConstraintCheck(
                    for: generation,
                    usableFrame: usable,
                    delay: currentGenerationVerificationDelay
                )
            }
        }
    }

    private func maybeProbeFocusedConstraint(usableFrame: Rect) -> Bool {
        guard usableFrame.width >= StripLayoutEngine.minimumConstraintLearningDisplayWidth,
              let focusedID = stripState.focusedID,
              let col = stripState.columns.first(where: { $0.id == focusedID })
        else {
            pendingPostSettleProbeID = nil
            return false
        }

        let forceProbe = (pendingPostSettleProbeID == focusedID)
        pendingPostSettleProbeID = nil

        let innerWidth = usableFrame.inset(
            top: config.layout.outerTop,
            bottom: config.layout.outerBottom,
            left: config.layout.outerLeft,
            right: config.layout.outerRight
        ).width

        guard let probe = StripLayoutEngine.planConstraintProbe(
            for: col,
            innerWidth: innerWidth,
            gap: config.layout.gap
        ) else {
            return false
        }

        guard forceProbe || !verifiedConstraintKeys.contains(probe.verificationKey) else {
            return false
        }

        runConstraintProbe(probe, usableFrame: usableFrame, alwaysRelayoutAfter: false)
        return true
    }

    private func runConstraintProbe(
        _ probe: WidthConstraintProbe,
        usableFrame: Rect,
        alwaysRelayoutAfter: Bool
    ) {
        guard let record = liveWindows[probe.windowID] else {
            if alwaysRelayoutAfter {
                relayout(usableFrame: usableFrame)
            }
            return
        }

        layoutGeneration &+= 1
        let probeGen = layoutGeneration
        settleCheckWorkItem?.cancel()

        writer.probeWidth(
            pid: record.metadata.pid,
            element: record.element,
            targetWidth: probe.probeWidth,
            usableFrame: usableFrame
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.layoutGeneration == probeGen else { return }

                var constraintCleared = false
                if let result {
                    self.lastAppliedFrames[probe.windowID] = result.after
                    if probe.didBreakConstraint(observedWidth: result.after.width) {
                        switch probe.kind {
                        case .maxWidth:
                            constraintCleared = self.stripState.clearMaxWidthConstraint(for: probe.windowID)
                        case .minWidth:
                            constraintCleared = self.stripState.clearMinWidthConstraint(for: probe.windowID)
                        }
                        self.verifiedConstraintKeys.remove(probe.verificationKey)
                        Log.info(
                            "Cleared stale \(probe.kind.rawValue) (\(Int(probe.boundWidth))px) for wid=\(probe.windowID); observed \(Int(result.after.width))px"
                        )
                    } else {
                        self.verifiedConstraintKeys.insert(probe.verificationKey)
                    }
                }

                if constraintCleared || alwaysRelayoutAfter {
                    self.relayout(usableFrame: usableFrame)
                }
            }
        }
    }

    private func markConstraintsVerified(for windowID: WindowID) {
        guard let col = stripState.columns.first(where: { $0.id == windowID }) else { return }
        if let maxW = col.knownMaxWidth {
            verifiedConstraintKeys.insert("\(windowID):\(WidthConstraintBoundKind.maxWidth.rawValue):\(Int(maxW.rounded()))")
        }
        if let minW = col.knownMinWidth {
            verifiedConstraintKeys.insert("\(windowID):\(WidthConstraintBoundKind.minWidth.rawValue):\(Int(minW.rounded()))")
        }
    }

    private func pruneVerifiedConstraints(for windowID: WindowID) {
        let prefix = "\(windowID):"
        verifiedConstraintKeys = verifiedConstraintKeys.filter { !$0.hasPrefix(prefix) }
        if pendingPostSettleProbeID == windowID {
            pendingPostSettleProbeID = nil
        }
    }

    /// Runs once after a layout generation has completely finished and settled to detect genuine
    /// fixed-width or min-width constrained windows (e.g. macOS System Settings or Music)
    /// without blocking the main thread or reacting to transient mid-resize/unwritten frames.
    private func scheduleSettledConstraintCheck(
        for generation: UInt64,
        usableFrame: Rect,
        delay: TimeInterval
    ) {
        settleCheckWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.layoutGeneration == generation,
                  self.pendingJobsInGeneration == 0,
                  !self.springAnimator.isAnimating
            else { return }

            // Strictly verify only windows that completed a size-verified final AX write on screen.
            // Partially-offscreen visible neighbors may learn `knownMinWidth` (never `knownMaxWidth`)
            // so apps with hard minimum widths (e.g. Music 980px) never overlap the focused column.
            let candidates: [(WindowID, AXElementBox, ColumnPlacement, Double)] = self.lastPlacements.compactMap { wid, placement in
                guard let record = self.liveWindows[wid],
                      let writeObserved = self.jobObservedWidths[wid]
                else { return nil }
                let allowMax = StripLayoutEngine.canLearnWidthConstraint(
                    kind: .maxWidth,
                    placement: placement,
                    usableFrame: usableFrame
                )
                let allowMin = StripLayoutEngine.canLearnWidthConstraint(
                    kind: .minWidth,
                    placement: placement,
                    usableFrame: usableFrame
                )
                guard allowMax || allowMin else { return nil }
                return (wid, record.element, placement, writeObserved)
            }
            guard !candidates.isEmpty else { return }

            self.syncQueue.async { [weak self] in
                var observations: [(WindowID, Rect, ColumnPlacement, Double)] = []
                observations.reserveCapacity(candidates.count)
                for (wid, box, placement, writeObs) in candidates {
                    if let actual = AXBridge.readFrame(of: box.element) {
                        observations.append((wid, actual, placement, writeObs))
                    }
                }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.layoutGeneration == generation,
                          self.pendingJobsInGeneration == 0,
                          !self.springAnimator.isAnimating
                    else { return }
                    var anyConstraintUpdated = false
                    for (wid, actual, placement, writeObserved) in observations {
                        self.lastAppliedFrames[wid] = actual
                        if abs(actual.width - writeObserved) > 2.5 {
                            continue
                        }
                        let allowMax = StripLayoutEngine.canLearnWidthConstraint(
                            kind: .maxWidth,
                            placement: placement,
                            usableFrame: usableFrame
                        )
                        let allowMin = StripLayoutEngine.canLearnWidthConstraint(
                            kind: .minWidth,
                            placement: placement,
                            usableFrame: usableFrame
                        )
                        if self.stripState.recordSettledWidth(
                            id: wid,
                            observedWidth: actual.width,
                            requestedWidth: placement.targetFrame.width,
                            tolerance: 6.0,
                            allowMaxWidthLearning: allowMax,
                            allowMinWidthLearning: allowMin
                        ) {
                            anyConstraintUpdated = true
                            self.markConstraintsVerified(for: wid)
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

    private func scheduleSync(delay: TimeInterval = 0.06, reason: WindowSyncReason = .event) {
        let mergedReason = scheduledSyncReason.map { $0.merged(with: reason) } ?? reason
        scheduledSyncReason = mergedReason
        syncDebounceWorkItem?.cancel()
        let effectiveDelay = (springAnimator.isAnimating && mergedReason.shouldDeferWhileAnimating)
            ? max(delay, 0.22)
            : delay
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let nextReason = self.scheduledSyncReason ?? mergedReason
            self.scheduledSyncReason = nil
            self.syncDebounceWorkItem = nil
            self.syncAllWindows(reason: nextReason)
        }
        syncDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: item)
    }

    private func schedulePostTransitionSync(delay: TimeInterval) {
        postTransitionSyncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.postTransitionSyncWorkItem = nil
            self.syncAllWindows(reason: .event)
        }
        postTransitionSyncWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func postTransitionSyncDelay() -> TimeInterval {
        WindowSyncReason.postTransitionReconcileDelay(
            animationEnabled: config.animation.enabled,
            durationMs: config.animation.durationMs
        )
    }

    private struct AppSnapshot: Sendable {
        let pid: pid_t
        let bundleID: String
        let appName: String
    }

    /// Enumerates all regular applications' AX windows off the main thread (eliminating ~150ms
    /// main-thread stalls that would otherwise freeze VSync animation frames), then reconciles
    /// strip state on `@MainActor` and only triggers relayout when topology or focus actually changed.
    private func syncAllWindows(reason: WindowSyncReason) {
        guard AXBridge.isAccessibilityTrusted(prompt: false) else { return }

        if springAnimator.isAnimating && reason.shouldDeferWhileAnimating {
            scheduleSync(delay: 0.22, reason: reason)
            return
        }

        if isSyncInFlight {
            pendingSyncReason = pendingSyncReason.map { $0.merged(with: reason) } ?? reason
            return
        }
        isSyncInFlight = true

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications
        pruneTerminatedObservations(livePIDs: Set(runningApps.map(\.processIdentifier)))

        let apps: [AppSnapshot] = runningApps.compactMap { app in
            guard app.activationPolicy == .regular,
                  !app.isHidden,
                  app.processIdentifier != ownPID
            else { return nil }
            // Ensure dynamically-promoted tray apps (`.accessory` -> `.regular`) also receive
            // both an `AXObserver` and an `activationPolicy` KVO observation.
            ensureAppObserved(app)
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
            var fullscreenIDs: Set<WindowID> = []

            func record(_ rec: LiveWindowRecord, disposition: WindowDisposition) {
                lock.lock()
                if rec.metadata.isFullscreen && rec.metadata.axRole == "AXWindow" {
                    fullscreenIDs.insert(rec.metadata.windowID)
                }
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
            let finalFullscreenIDs = collector.fullscreenIDs

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSyncInFlight = false
                self.applySyncSnapshot(
                    reason: reason,
                    discoveredTiled: finalTiled,
                    discoveredFloating: finalFloating,
                    discoveredFullscreenIDs: finalFullscreenIDs,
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
        reason: WindowSyncReason,
        discoveredTiled: [WindowID: LiveWindowRecord],
        discoveredFloating: Set<WindowID>,
        discoveredFullscreenIDs: Set<WindowID>,
        allLive: [WindowID: LiveWindowRecord],
        activeFrontWindowID: WindowID?
    ) {
        if WindowSyncReason.shouldPreserveOffSpaceStrip(
            discoveredTiledCount: discoveredTiled.count,
            fullscreenWindowIDs: discoveredFullscreenIDs
        ) {
            if !stripState.isEmpty {
                let fullscreenInStrip = stripState.columns
                    .map(\.id)
                    .filter { discoveredFullscreenIDs.contains($0) }
                if !fullscreenInStrip.isEmpty {
                    removeColumnsImmediately(fullscreenInStrip)
                }
            }
            return
        }

        let previousLiveWindows = liveWindows
        let previousFocusedID = stripState.focusedID
        liveWindows = allLive
        floatingWindowIDs = discoveredFloating

        let now = Date().timeIntervalSince1970
        var topologyChanged = false
        var focusedWasRemoved = false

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
                focusedWasRemoved = previousFocusedID.map { removedIDs.contains($0) } ?? false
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
                    pruneVerifiedConstraints(for: wid)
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

        // Relax obviously outdated bounds if a live window is already observed beyond them (e.g. user manual resize).
        var constraintsRelaxed = false
        for col in stripState.columns {
            guard let liveWidth = allLive[col.id]?.metadata.frame.width else { continue }
            if let maxW = col.knownMaxWidth, liveWidth > maxW + 6.0 {
                if stripState.clearMaxWidthConstraint(for: col.id) {
                    constraintsRelaxed = true
                }
            }
            if let minW = col.knownMinWidth, liveWidth >= 120, liveWidth < minW - 6.0 {
                if stripState.clearMinWidthConstraint(for: col.id) {
                    constraintsRelaxed = true
                }
            }
        }

        // Synchronize external focus changes (Cmd+Tab, clicking a window, opening a new window).
        var focusChanged = false
        if Date() >= suppressedExternalFocusUntil,
           (!springAnimator.isAnimating || focusedWasRemoved),
           let frontWID = activeFrontWindowID,
           stripState.index(of: frontWID) != nil,
           stripState.focusedID != frontWID
        {
            stripState.focus(id: frontWID)
            focusChanged = true
        }

        scheduleStatePersist()

        let display = AXBridge.primaryDisplaySnapshot(layout: config.layout)
        var displaySizeChanged = false
        if let display {
            let newSize = display.usableFrame.size
            if let prevSize = lastKnownDisplaySize {
                displaySizeChanged = abs(prevSize.width - newSize.width) > 2.0
                    || abs(prevSize.height - newSize.height) > 2.0
            }
            lastKnownDisplaySize = newSize
            if displaySizeChanged {
                if stripState.clearAllWidthConstraints() {
                    Log.info(
                        "Cleared learned width constraints after display size change to \(Int(newSize.width))x\(Int(newSize.height))"
                    )
                }
                verifiedConstraintKeys.removeAll()
                pendingPostSettleProbeID = nil
            }
        }

        let forceRelayout = reason.forcesRelayout
        guard topologyChanged || focusChanged || constraintsRelaxed || displaySizeChanged || forceRelayout else {
            return
        }

        if let display {
            let shouldAnimate = reason.shouldAnimateRelayout && !displaySizeChanged
            let allowVerification = reason.allowsConstraintVerification
                && display.usableFrame.width >= StripLayoutEngine.minimumConstraintLearningDisplayWidth
            let verificationDelay = displaySizeChanged
                ? max(WindowSyncReason.display.constraintVerificationDelay, reason.constraintVerificationDelay)
                : reason.constraintVerificationDelay
            relayout(
                usableFrame: display.usableFrame,
                animated: shouldAnimate,
                allowConstraintVerification: allowVerification,
                verificationDelay: verificationDelay
            )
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

    private func applyConfig(_ newConfig: FilmWMConfig) {
        config = newConfig
        springAnimator.updateDurationMs(newConfig.animation.durationMs)
        if !newConfig.animation.enabled {
            springAnimator.stop()
            writer.restoreAllEnhancedUI()
        }
        hotkeyManager?.update(hotkeys: newConfig.hotkeys)
        syncAllWindows(reason: .configReload)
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
            selector: #selector(handleAppDeactivated(_:)),
            name: NSWorkspace.didDeactivateApplicationNotification,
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
            ensureAppObserved(app)
        }
        scheduleSync(delay: 0.15, reason: .lifecycle)
    }

    @objc private func handleAppTerminated(_ note: Notification) {
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            let pid = app.processIdentifier
            detachAllObservations(for: pid)
            writer.removePID(pid)
        }
        scheduleSync(delay: 0.05, reason: .lifecycle)
    }

    @objc private func handleAppActivated(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let app {
            if app.activationPolicy == .regular {
                ensureAppObserved(app)
            }
            if config.animation.enabled {
                writer.reassertEnhancedUISuppressed(for: app.processIdentifier)
            }
        }
        if Date() < suppressedExternalFocusUntil {
            return
        }
        if let app,
           let wid = AXBridge.focusedWindowID(for: app.processIdentifier),
           stripState.index(of: wid) != nil
        {
            if stripState.focusedID != wid {
                stripState.focus(id: wid)
                if let display = AXBridge.primaryDisplaySnapshot(layout: config.layout) {
                    relayout(usableFrame: display.usableFrame)
                }
                // Always schedule a quiet off-main-thread reconciliation after fast-path focus
                // switching: the previously focused app may have closed/hidden its window via
                // `orderOut` without firing `didTerminate` or `didHide` (e.g. tray apps on Cmd+W).
                schedulePostTransitionSync(delay: postTransitionSyncDelay())
                return
            }
        }
        scheduleSync(delay: 0.05, reason: .event)
    }

    @objc private func handleAppDeactivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        let pid = app.processIdentifier
        guard hasManagedWindows(for: pid) else { return }

        if app.isTerminated {
            detachAllObservations(for: pid)
            writer.removePID(pid)
            syncAllWindows(reason: .lifecycle)
            return
        }
        if app.isHidden || app.activationPolicy != .regular {
            detachAXObserver(for: pid)
            syncAllWindows(reason: .lifecycle)
            return
        }
        if Date() >= suppressedExternalFocusUntil {
            schedulePostTransitionSync(delay: postTransitionSyncDelay())
        }
    }

    @objc private func handleWorkspaceEvent(_ note: Notification) {
        scheduleSync(delay: 0.08, reason: .lifecycle)
    }

    @objc private func handleDisplayChanged(_ note: Notification) {
        syncAllWindows(reason: .display)
    }

    private func attachObserversToRunningApps() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular && app.processIdentifier != ownPID
        {
            ensureAppObserved(app)
        }
    }

    private func ensureAppObserved(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier,
              !app.isTerminated
        else { return }

        if let existing = policyObservationsByPID[pid], existing.target.isTerminated {
            detachAllObservations(for: pid)
        }

        if policyObservationsByPID[pid] == nil {
            let observation = app.observe(\.activationPolicy, options: [.old, .new]) { [weak self] observedApp, change in
                let newPolicy = change.newValue ?? observedApp.activationPolicy
                if let oldPolicy = change.oldValue, oldPolicy == newPolicy {
                    return
                }
                Task { @MainActor [weak self] in
                    self?.handleAppActivationPolicyChanged(pid: pid, newPolicy: newPolicy)
                }
            }
            policyObservationsByPID[pid] = RetainedObservation(target: app) {
                observation.invalidate()
            }
        }

        if app.activationPolicy == .regular {
            attachObserver(for: pid)
        }
    }

    private func pruneTerminatedObservations(livePIDs: Set<pid_t>) {
        let stalePolicyPIDs = policyObservationsByPID.compactMap { pid, entry in
            (entry.target.isTerminated || !livePIDs.contains(pid)) ? pid : nil
        }
        for pid in stalePolicyPIDs {
            detachAllObservations(for: pid)
            writer.removePID(pid)
        }

        let staleAXPIDs = observersByPID.keys.filter { !livePIDs.contains($0) }
        for pid in staleAXPIDs {
            detachAXObserver(for: pid)
            writer.removePID(pid)
        }
    }

    private func handleAppActivationPolicyChanged(
        pid: pid_t,
        newPolicy: NSApplication.ActivationPolicy
    ) {
        guard let entry = policyObservationsByPID[pid], !entry.target.isTerminated else {
            detachAllObservations(for: pid)
            return
        }
        if newPolicy == .regular {
            attachObserver(for: pid)
            scheduleSync(delay: 0.06, reason: .lifecycle)
            return
        }

        detachAXObserver(for: pid)
        if hasManagedWindows(for: pid) {
            syncAllWindows(reason: .lifecycle)
        }
    }

    private func attachObserver(for pid: pid_t) {
        guard observersByPID[pid] == nil else { return }
        guard let observer = AXAppObserver(pid: pid, onNotification: { [weak self] notifName in
            self?.handleAXNotification(notifName)
        }) else {
            return
        }
        observersByPID[pid] = observer
    }

    private func detachAXObserver(for pid: pid_t) {
        observersByPID.removeValue(forKey: pid)?.invalidate()
    }

    private func detachAllObservations(for pid: pid_t) {
        detachAXObserver(for: pid)
        policyObservationsByPID.removeValue(forKey: pid)?.invalidate()
    }

    private func handleAXNotification(_ notification: String) {
        if notification == kAXUIElementDestroyedNotification
            || notification == kAXWindowMiniaturizedNotification
            || notification == kAXWindowDeminiaturizedNotification
        {
            scheduleSync(delay: 0.05, reason: .lifecycle)
            return
        }
        if (notification == kAXFocusedWindowChangedNotification
            || notification == kAXMainWindowChangedNotification)
            && (Date() < suppressedExternalFocusUntil || springAnimator.isAnimating)
        {
            return
        }
        scheduleSync(delay: 0.06, reason: .event)
    }

    // MARK: - IPC

    private func startIPCServer() {
        let socketPath = FilmWMPaths.socketPath()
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
            return IPCResponse(ok: true, message: FilmWMPaths.appVersion)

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
            version: FilmWMPaths.appVersion,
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
