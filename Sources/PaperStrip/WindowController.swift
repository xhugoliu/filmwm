import AppKit
import ApplicationServices
import Foundation
import PaperStripCore

@MainActor
final class WindowController {
    private var config: PaperStripConfig
    private let configWatcher: ConfigWatcher
    private let writer = AXWindowWriter()
    private let animator: any LayoutAnimator = InstantLayoutAnimator()
    private var hotkeyManager: HotkeyManager?
    private var ipcServer: IPCServer?

    private var stripState = StripState()
    private var liveWindows: [WindowID: LiveWindowRecord] = [:]
    private var lastPlacements: [WindowID: ColumnPlacement] = [:]
    private var floatingWindowIDs: Set<WindowID> = []
    private var observersByPID: [pid_t: AXObserver] = [:]

    private var syncDebounceWorkItem: DispatchWorkItem?
    private var settleCheckWorkItem: DispatchWorkItem?
    private var trustPollTimer: Timer?
    private var suppressedExternalFocusUntil: Date = .distantPast
    private var lastAppliedFrames: [WindowID: Rect] = [:]
    private var layoutGeneration: UInt64 = 0
    private var pendingJobsInGeneration: Int = 0
    private var jobObservedWidths: [WindowID: Double] = [:]
    private var currentGenerationAllowsVerification: Bool = false
    private var currentGenerationUsableFrame: Rect?

    init(configPath: String) {
        self.config = PaperStripConfig()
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
    }

    func start() {
        config = configWatcher.loadInitialOrDefault()
        configWatcher.startWatching()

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
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        hotkeyManager?.stop()
        hotkeyManager = nil
        configWatcher.stopWatching()
        ipcServer?.stop()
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
        suppressedExternalFocusUntil = Date().addingTimeInterval(0.25)
        relayout(usableFrame: usableFrame)

        if let record = liveWindows[targetID] {
            let warpCenter: Point?
            if config.focus.moveMouseToFocused, let placement = lastPlacements[targetID] {
                warpCenter = Point(x: placement.targetFrame.midX, y: placement.targetFrame.midY)
            } else {
                warpCenter = nil
            }
            AXBridge.focusWindow(element: record.element, pid: record.metadata.pid, warpMouseTo: warpCenter)
        }
    }

    private func relayout(usableFrame: Rect, allowConstraintVerification: Bool = true) {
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

        let liveMap = liveWindows
        let writer = self.writer
        let prevFrames = lastAppliedFrames
        pendingJobsInGeneration = placements.reduce(0) { $0 + (liveMap[$1.id] != nil ? 1 : 0) }

        animator.deliver(from: prevFrames, to: placements) { targets in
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
            // Fallback timer in case a slow app delays completion; reset to 160ms once all jobs finish.
            scheduleSettledConstraintCheck(for: gen, usableFrame: usableFrame, delay: 0.45)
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
           currentGenerationAllowsVerification,
           let usable = currentGenerationUsableFrame
        {
            scheduleSettledConstraintCheck(for: generation, usableFrame: usable, delay: 0.16)
        }
    }

    /// Runs once after a layout generation has completely finished and settled to detect genuine
    /// fixed-width or min-width constrained windows (e.g. macOS System Settings or Music)
    /// without reacting to transient mid-resize frames.
    private func scheduleSettledConstraintCheck(
        for generation: UInt64,
        usableFrame: Rect,
        delay: TimeInterval
    ) {
        settleCheckWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.layoutGeneration == generation else { return }
            var anyConstraintUpdated = false
            for (wid, placement) in self.lastPlacements {
                guard let record = self.liveWindows[wid],
                      let actual = AXBridge.readFrame(of: record.element.element)
                else { continue }
                self.lastAppliedFrames[wid] = actual

                // Only treat a width mismatch as a genuine OS/app constraint if the window width
                // has stopped moving since the AX write finished (avoids false locks during slow resizes).
                if let writeObserved = self.jobObservedWidths[wid],
                   abs(actual.width - writeObserved) > 2.5
                {
                    continue
                }

                if self.stripState.recordSettledWidth(
                    id: wid,
                    observedWidth: actual.width,
                    requestedWidth: placement.targetFrame.width,
                    tolerance: 6.0
                ) {
                    anyConstraintUpdated = true
                }
            }
            if anyConstraintUpdated {
                // Re-align neighbors once without scheduling another verification loop.
                self.relayout(usableFrame: usableFrame, allowConstraintVerification: false)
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

    private func scheduleSync(delay: TimeInterval = 0.05) {
        syncDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.syncAllWindows(reason: "event")
        }
        syncDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func syncAllWindows(reason: String) {
        guard AXBridge.isAccessibilityTrusted(prompt: false) else { return }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isHidden && $0.processIdentifier != ownPID
        }

        var discoveredTiled: [WindowID: LiveWindowRecord] = [:]
        var discoveredFloating: Set<WindowID> = []
        var allLive: [WindowID: LiveWindowRecord] = [:]

        for app in runningApps {
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier ?? ""
            let appName = app.localizedName ?? bundleID
            let records = AXBridge.enumerateWindows(pid: pid, bundleID: bundleID, appName: appName)

            for record in records {
                let disposition = RuleEngine.evaluate(record.metadata, rules: config.rules)
                switch disposition {
                case .tile:
                    discoveredTiled[record.metadata.windowID] = record
                    allLive[record.metadata.windowID] = record
                case .float:
                    discoveredFloating.insert(record.metadata.windowID)
                    allLive[record.metadata.windowID] = record
                case .ignore:
                    break
                }
            }
        }

        liveWindows = allLive
        floatingWindowIDs = discoveredFloating

        // Remove stale columns no longer present or now floating.
        let existingIDs = stripState.columns.map(\.id)
        for wid in existingIDs where discoveredTiled[wid] == nil {
            stripState.removeWindow(id: wid)
            lastAppliedFrames.removeValue(forKey: wid)
        }

        // Insert newly discovered windows cleanly.
        let wasEmpty = stripState.isEmpty
        let frontApp = NSWorkspace.shared.frontmostApplication
        let activeFrontWindowID = frontApp.flatMap { AXBridge.focusedWindowID(for: $0.processIdentifier) }

        let newIDs = discoveredTiled.keys
            .filter { stripState.index(of: $0) == nil }
            .sorted { lhs, rhs in
                let lx = discoveredTiled[lhs]?.metadata.frame.x ?? 0
                let rx = discoveredTiled[rhs]?.metadata.frame.x ?? 0
                return lx != rx ? lx < rx : lhs < rhs
            }

        for wid in newIDs {
            guard let record = discoveredTiled[wid] else { continue }
            stripState.insertWindow(
                id: wid,
                initialWidth: record.metadata.frame.width,
                defaultWidthMode: config.layout.defaultWidth,
                presets: config.layout.widthPresets,
                insertAfterFocused: !wasEmpty,
                focusNewWindow: (!wasEmpty && wid == activeFrontWindowID)
            )
        }

        // Synchronize external focus changes (Cmd+Tab, clicking a window, opening a new window).
        if Date() >= suppressedExternalFocusUntil,
           let frontWID = activeFrontWindowID,
           stripState.index(of: frontWID) != nil
        {
            stripState.focus(id: frontWID)
        }

        if let display = AXBridge.primaryDisplaySnapshot(layout: config.layout) {
            relayout(usableFrame: display.usableFrame)
        }
    }

    private func applyConfig(_ newConfig: PaperStripConfig) {
        config = newConfig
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
        scheduleSync(delay: 0.2)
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
        if notification == kAXFocusedWindowChangedNotification && Date() < suppressedExternalFocusUntil {
            return
        }
        scheduleSync(delay: 0.05)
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
