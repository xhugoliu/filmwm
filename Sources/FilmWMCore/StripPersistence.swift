import Foundation

/// Lightweight, platform-independent snapshot of a discovered tiled window for ordering & restoration.
public struct WindowIdentity: Codable, Equatable, Sendable {
    public let windowID: WindowID
    public let bundleID: String
    public let title: String
    public let initialWidth: Double
    public let frameX: Double

    public init(
        windowID: WindowID,
        bundleID: String,
        title: String,
        initialWidth: Double,
        frameX: Double
    ) {
        self.windowID = windowID
        self.bundleID = bundleID
        self.title = title
        self.initialWidth = initialWidth
        self.frameX = frameX
    }
}

/// Persisted representation of an active column in the horizontal strip.
public struct PersistedColumn: Codable, Equatable, Sendable {
    public var column: StripColumn
    public var bundleID: String
    public var title: String

    public init(column: StripColumn, bundleID: String, title: String) {
        self.column = column
        self.bundleID = bundleID
        self.title = title
    }
}

/// Positional memory for a window that recently left the strip (e.g. app quit/restart,
/// Cmd+H hide, minimize, fullscreen, or pending launch after reboot).
public struct DepartedColumn: Codable, Equatable, Sendable {
    public var column: StripColumn
    public var bundleID: String
    public var title: String
    /// WindowIDs that sat to the left of this column, ordered nearest-to-farthest.
    public var leftNeighbors: [WindowID]
    /// WindowIDs that sat to the right of this column, ordered nearest-to-farthest.
    public var rightNeighbors: [WindowID]
    public var originalIndex: Int
    public var departedAt: TimeInterval

    public init(
        column: StripColumn,
        bundleID: String,
        title: String,
        leftNeighbors: [WindowID],
        rightNeighbors: [WindowID],
        originalIndex: Int,
        departedAt: TimeInterval
    ) {
        self.column = column
        self.bundleID = bundleID
        self.title = title
        self.leftNeighbors = leftNeighbors
        self.rightNeighbors = rightNeighbors
        self.originalIndex = originalIndex
        self.departedAt = departedAt
    }
}

/// Serializable snapshot of strip ordering, width specs, learned constraints, focus, and departed slots.
public struct PersistedStripSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var savedAt: TimeInterval
    public var columns: [PersistedColumn]
    public var focusedIndex: Int?
    public var departed: [DepartedColumn]

    public init(
        schemaVersion: Int = PersistedStripSnapshot.currentSchemaVersion,
        savedAt: TimeInterval,
        columns: [PersistedColumn],
        focusedIndex: Int?,
        departed: [DepartedColumn] = []
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.columns = columns
        self.focusedIndex = focusedIndex
        self.departed = departed
    }

    /// Compares logical strip state while ignoring the `savedAt` timestamp to avoid redundant disk writes.
    public func isContentEqual(to other: PersistedStripSnapshot) -> Bool {
        schemaVersion == other.schemaVersion
            && columns == other.columns
            && focusedIndex == other.focusedIndex
            && departed == other.departed
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decodeJSON(_ data: Data) throws -> PersistedStripSnapshot {
        try JSONDecoder().decode(PersistedStripSnapshot.self, from: data)
    }
}

/// Pure, deterministic restoration & departed-slot memory for `StripState`.
///
/// Restores exact column order, width specifications, learned min/max bounds, and focus across:
/// - FilmWM daemon restarts (graceful quit with offscreen rescue, crash, or rebuild)
/// - Managed third-party app restarts (single or multi-window quit & reopen)
/// - Temporary departures (Cmd+H hide/unhide, minimize/deminiaturize, fullscreen enter/exit)
/// - Staggered app launches after a reboot
public struct StripSessionMemory: Equatable, Sendable {
    public private(set) var departed: [DepartedColumn]
    public var maxDepartedCount: Int
    public var maxDepartedAge: TimeInterval
    public var recentReopenWindow: TimeInterval
    public var multiWindowRelaunchBurst: TimeInterval

    private var lastRestoredAtByBundle: [String: TimeInterval] = [:]

    public init(
        departed: [DepartedColumn] = [],
        maxDepartedCount: Int = 64,
        maxDepartedAge: TimeInterval = 24 * 60 * 60,
        recentReopenWindow: TimeInterval = 60,
        multiWindowRelaunchBurst: TimeInterval = 10
    ) {
        self.departed = departed
        self.maxDepartedCount = maxDepartedCount
        self.maxDepartedAge = maxDepartedAge
        self.recentReopenWindow = recentReopenWindow
        self.multiWindowRelaunchBurst = multiWindowRelaunchBurst
    }

    /// Captures a serializable snapshot of the active strip and departed memory.
    public func makeSnapshot(
        state: StripState,
        metadataByID: [WindowID: (bundleID: String, title: String)],
        now: TimeInterval
    ) -> PersistedStripSnapshot {
        let persistedColumns: [PersistedColumn] = state.columns.map { col in
            let meta = metadataByID[col.id]
            return PersistedColumn(
                column: col,
                bundleID: meta?.bundleID ?? "",
                title: meta?.title ?? ""
            )
        }
        let focusedIndex = state.focusedID.flatMap { state.index(of: $0) }
        let activeDeparted = departed.filter { now - $0.departedAt <= maxDepartedAge }
        return PersistedStripSnapshot(
            savedAt: now,
            columns: persistedColumns,
            focusedIndex: focusedIndex,
            departed: Array(activeDeparted.suffix(maxDepartedCount))
        )
    }

    /// Reconstructs `StripState` on daemon startup from a previously persisted snapshot.
    ///
    /// Matching priority:
    /// 1. Exact `WindowID` (`CGWindowID` stays stable across FilmWM restarts)
    /// 2. Exact `(bundleID, title)` (handles reopened windows with new `WindowID`s)
    /// 3. `bundleID` fallback (handles restarted apps whose title changed)
    ///
    /// Unmatched persisted columns are preserved as pending departed slots so apps still
    /// launching after login/reboot slot directly into their original positions.
    public mutating func restoreOnStartup(
        snapshot: PersistedStripSnapshot,
        discovered: [WindowIdentity],
        defaultWidthMode: DefaultWidthMode,
        presets: [Double],
        now: TimeInterval
    ) -> StripState {
        let sortedDiscovered = Self.sortByScreenOrder(discovered)
        guard snapshot.schemaVersion == PersistedStripSnapshot.currentSchemaVersion else {
            return Self.freshState(
                from: sortedDiscovered,
                defaultWidthMode: defaultWidthMode,
                presets: presets
            )
        }

        var claimedIndices: Set<Int> = []
        var matchedSlots: [Int: (window: WindowIdentity, column: StripColumn)] = [:]

        // Pass 1: exact WindowID match.
        for (slotIdx, entry) in snapshot.columns.enumerated() {
            if let dIdx = sortedDiscovered.indices.first(where: {
                !claimedIndices.contains($0) && sortedDiscovered[$0].windowID == entry.column.id
            }) {
                claimedIndices.insert(dIdx)
                matchedSlots[slotIdx] = (sortedDiscovered[dIdx], entry.column)
            }
        }

        // Pass 2: exact case-insensitive bundleID + non-empty title match.
        for (slotIdx, entry) in snapshot.columns.enumerated() where matchedSlots[slotIdx] == nil {
            let entryBundle = Self.normalizeBundle(entry.bundleID)
            guard !entryBundle.isEmpty, !entry.title.isEmpty else { continue }
            if let dIdx = sortedDiscovered.indices.first(where: {
                !claimedIndices.contains($0)
                    && Self.normalizeBundle(sortedDiscovered[$0].bundleID) == entryBundle
                    && sortedDiscovered[$0].title == entry.title
            }) {
                let win = sortedDiscovered[dIdx]
                claimedIndices.insert(dIdx)
                matchedSlots[slotIdx] = (win, entry.column.rebound(to: win.windowID))
            }
        }

        // Pass 3: case-insensitive bundleID fallback.
        for (slotIdx, entry) in snapshot.columns.enumerated() where matchedSlots[slotIdx] == nil {
            let entryBundle = Self.normalizeBundle(entry.bundleID)
            guard !entryBundle.isEmpty else { continue }
            if let dIdx = sortedDiscovered.indices.first(where: {
                !claimedIndices.contains($0)
                    && Self.normalizeBundle(sortedDiscovered[$0].bundleID) == entryBundle
            }) {
                let win = sortedDiscovered[dIdx]
                claimedIndices.insert(dIdx)
                matchedSlots[slotIdx] = (win, entry.column.rebound(to: win.windowID))
            }
        }

        var remappedIDs: [WindowID: WindowID] = [:]
        var restoredColumns: [StripColumn] = []
        restoredColumns.reserveCapacity(matchedSlots.count)
        for slotIdx in snapshot.columns.indices {
            if let match = matchedSlots[slotIdx] {
                restoredColumns.append(match.column)
                let oldID = snapshot.columns[slotIdx].column.id
                if oldID != match.window.windowID {
                    remappedIDs[oldID] = match.window.windowID
                }
            }
        }

        let restoredFocusedID = Self.resolveRestoredFocus(
            focusedIndex: snapshot.focusedIndex,
            slotCount: snapshot.columns.count,
            matchedSlots: matchedSlots,
            fallbackID: restoredColumns.first?.id
        )
        var state = StripState(columns: restoredColumns, focusedID: restoredFocusedID)

        // Seed departed memory from unmatched active columns + previously departed entries.
        departed.removeAll()
        lastRestoredAtByBundle.removeAll()

        let effectiveSlotIDs: [WindowID] = snapshot.columns.enumerated().map { idx, entry in
            matchedSlots[idx]?.column.id ?? entry.column.id
        }
        let activeIDs = Set(restoredColumns.map(\.id))

        if now - snapshot.savedAt <= maxDepartedAge {
            for (slotIdx, entry) in snapshot.columns.enumerated() where matchedSlots[slotIdx] == nil {
                let left = Array(effectiveSlotIDs[0..<slotIdx].reversed())
                let right = Array(effectiveSlotIDs[(slotIdx + 1)...])
                departed.append(
                    DepartedColumn(
                        column: entry.column,
                        bundleID: entry.bundleID,
                        title: entry.title,
                        leftNeighbors: left,
                        rightNeighbors: right,
                        originalIndex: slotIdx,
                        departedAt: now
                    )
                )
            }
        }

        let pendingIDs = Set(departed.map(\.column.id))
        for oldDeparted in snapshot.departed {
            guard !activeIDs.contains(oldDeparted.column.id),
                  !pendingIDs.contains(oldDeparted.column.id),
                  now - oldDeparted.departedAt <= maxDepartedAge
            else { continue }
            var migrated = oldDeparted
            migrated.leftNeighbors = migrated.leftNeighbors.map { remappedIDs[$0] ?? $0 }
            migrated.rightNeighbors = migrated.rightNeighbors.map { remappedIDs[$0] ?? $0 }
            departed.append(migrated)
        }
        pruneDeparted(now: now)

        // Reconcile any newly opened (or previously hidden-then-unhidden) windows not claimed above.
        let unclaimed = sortedDiscovered.enumerated()
            .filter { !claimedIndices.contains($0.offset) }
            .map(\.element)
        if !unclaimed.isEmpty {
            var existingMeta: [WindowID: (bundleID: String, title: String)] = [:]
            for (_, match) in matchedSlots {
                existingMeta[match.window.windowID] = (match.window.bundleID, match.window.title)
            }
            reconcileNewWindows(
                unclaimed,
                into: &state,
                existingMetadataByID: existingMeta,
                defaultWidthMode: defaultWidthMode,
                presets: presets,
                activeFrontWindowID: nil,
                wasEmpty: true,
                now: now
            )
        }

        return state
    }

    /// Records columns that are about to be removed from the strip, capturing neighbor anchors
    /// from the pre-removal column array so simultaneous multi-window closures preserve relative order.
    public mutating func recordRemovals(
        removedIDs: [WindowID],
        from columnsBeforeRemoval: [StripColumn],
        metadataByID: [WindowID: (bundleID: String, title: String)],
        now: TimeInterval
    ) {
        guard !removedIDs.isEmpty else { return }

        let removedSet = Set(removedIDs)
        for (idx, col) in columnsBeforeRemoval.enumerated() where removedSet.contains(col.id) {
            let left = Array(columnsBeforeRemoval[0..<idx].reversed().map(\.id))
            let right = Array(columnsBeforeRemoval[(idx + 1)...].map(\.id))
            let meta = metadataByID[col.id]

            departed.removeAll { $0.column.id == col.id }
            departed.append(
                DepartedColumn(
                    column: col,
                    bundleID: meta?.bundleID ?? "",
                    title: meta?.title ?? "",
                    leftNeighbors: left,
                    rightNeighbors: right,
                    originalIndex: idx,
                    departedAt: now
                )
            )
        }
        pruneDeparted(now: now)
    }

    /// Inserts newly discovered windows into `state`, restoring any matching departed slots
    /// before falling back to standard new-window insertion.
    public mutating func reconcileNewWindows(
        _ newWindows: [WindowIdentity],
        into state: inout StripState,
        existingMetadataByID: [WindowID: (bundleID: String, title: String)],
        defaultWidthMode: DefaultWidthMode,
        presets: [Double],
        activeFrontWindowID: WindowID?,
        wasEmpty: Bool,
        now: TimeInterval
    ) {
        guard !newWindows.isEmpty else { return }

        let sortedNew = Self.sortByScreenOrder(newWindows)
        var liveBundleIDs = Set<String>()
        var liveTitlesByBundle: [String: Set<String>] = [:]
        for col in state.columns {
            if let meta = existingMetadataByID[col.id] {
                let norm = Self.normalizeBundle(meta.bundleID)
                if !norm.isEmpty {
                    liveBundleIDs.insert(norm)
                    if !meta.title.isEmpty {
                        liveTitlesByBundle[norm, default: []].insert(meta.title)
                    }
                }
            }
        }

        var handledIndices: Set<Int> = []

        // Pass 1: exact WindowID match across the batch (unhide / deminiaturize / exit fullscreen).
        for (idx, win) in sortedNew.enumerated() {
            if let depIdx = departed.lastIndex(where: { $0.column.id == win.windowID }) {
                applyRestoredEntry(
                    at: depIdx,
                    for: win,
                    into: &state,
                    focus: !wasEmpty && win.windowID == activeFrontWindowID,
                    liveBundleIDs: &liveBundleIDs,
                    liveTitlesByBundle: &liveTitlesByBundle,
                    now: now
                )
                handledIndices.insert(idx)
            }
        }

        pruneDeparted(now: now)

        // Pass 2: exact case-insensitive bundleID + non-empty title match across the batch.
        for (idx, win) in sortedNew.enumerated() where !handledIndices.contains(idx) {
            let normBundle = Self.normalizeBundle(win.bundleID)
            guard !normBundle.isEmpty, !win.title.isEmpty else { continue }
            let hasLiveSameTitle = liveTitlesByBundle[normBundle]?.contains(win.title) == true

            if let depIdx = bestDepartedIndex(
                matching: { entry in
                    guard Self.normalizeBundle(entry.bundleID) == normBundle,
                          entry.title == win.title,
                          now - entry.departedAt <= maxDepartedAge
                    else { return false }
                    return !hasLiveSameTitle
                        || isBundleReopenEligible(normBundle: normBundle, departedAt: entry.departedAt, liveBundleIDs: liveBundleIDs, now: now)
                }
            ) {
                applyRestoredEntry(
                    at: depIdx,
                    for: win,
                    into: &state,
                    focus: !wasEmpty && win.windowID == activeFrontWindowID,
                    liveBundleIDs: &liveBundleIDs,
                    liveTitlesByBundle: &liveTitlesByBundle,
                    now: now
                )
                handledIndices.insert(idx)
            }
        }

        // Pass 3: eligible bundleID fallback (single/multi-window app restart or quick reopen).
        for (idx, win) in sortedNew.enumerated() where !handledIndices.contains(idx) {
            let normBundle = Self.normalizeBundle(win.bundleID)
            guard !normBundle.isEmpty else { continue }

            if let depIdx = bestDepartedIndex(
                matching: { entry in
                    guard Self.normalizeBundle(entry.bundleID) == normBundle,
                          now - entry.departedAt <= maxDepartedAge
                    else { return false }
                    return isBundleReopenEligible(
                        normBundle: normBundle,
                        departedAt: entry.departedAt,
                        liveBundleIDs: liveBundleIDs,
                        now: now
                    )
                }
            ) {
                applyRestoredEntry(
                    at: depIdx,
                    for: win,
                    into: &state,
                    focus: !wasEmpty && win.windowID == activeFrontWindowID,
                    liveBundleIDs: &liveBundleIDs,
                    liveTitlesByBundle: &liveTitlesByBundle,
                    now: now
                )
                handledIndices.insert(idx)
            }
        }

        // Remaining brand-new windows use standard strip insertion rules.
        for (idx, win) in sortedNew.enumerated() where !handledIndices.contains(idx) {
            state.insertWindow(
                id: win.windowID,
                initialWidth: win.initialWidth,
                defaultWidthMode: defaultWidthMode,
                presets: presets,
                insertAfterFocused: !wasEmpty,
                focusNewWindow: !wasEmpty && win.windowID == activeFrontWindowID
            )
            let normBundle = Self.normalizeBundle(win.bundleID)
            if !normBundle.isEmpty {
                liveBundleIDs.insert(normBundle)
                if !win.title.isEmpty {
                    liveTitlesByBundle[normBundle, default: []].insert(win.title)
                }
            }
        }
    }

    // MARK: - Private Helpers

    private func isBundleReopenEligible(
        normBundle: String,
        departedAt: TimeInterval,
        liveBundleIDs: Set<String>,
        now: TimeInterval
    ) -> Bool {
        if !liveBundleIDs.contains(normBundle) {
            return true
        }
        if now - departedAt <= recentReopenWindow {
            return true
        }
        if let lastRestored = lastRestoredAtByBundle[normBundle],
           now - lastRestored <= multiWindowRelaunchBurst
        {
            return true
        }
        return false
    }

    /// Selects the best matching departed entry: prefers the most recent departure batch,
    /// and within the same batch (`<= 2s` apart) preserves left-to-right `originalIndex` order.
    private func bestDepartedIndex(matching predicate: (DepartedColumn) -> Bool) -> Int? {
        var bestIdx: Int?
        for (idx, entry) in departed.enumerated() where predicate(entry) {
            guard let currentBest = bestIdx else {
                bestIdx = idx
                continue
            }
            let current = departed[currentBest]
            if abs(entry.departedAt - current.departedAt) <= 2.0 {
                if entry.originalIndex < current.originalIndex {
                    bestIdx = idx
                }
            } else if entry.departedAt > current.departedAt {
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private mutating func applyRestoredEntry(
        at depIdx: Int,
        for window: WindowIdentity,
        into state: inout StripState,
        focus: Bool,
        liveBundleIDs: inout Set<String>,
        liveTitlesByBundle: inout [String: Set<String>],
        now: TimeInterval
    ) {
        let entry = departed.remove(at: depIdx)
        let targetIdx = Self.insertionIndex(for: entry, in: state.columns)
        let restoredColumn = entry.column.rebound(to: window.windowID)
        state.insertColumn(restoredColumn, at: targetIdx, focus: focus)

        let oldID = entry.column.id
        let newID = window.windowID
        let entryLeftSet = Set(entry.leftNeighbors)
        let entryRightSet = Set(entry.rightNeighbors)
        var leftIndexByID: [WindowID: Int] = [:]
        leftIndexByID.reserveCapacity(entry.leftNeighbors.count)
        for (idx, id) in entry.leftNeighbors.enumerated() {
            leftIndexByID[id] = idx
        }
        var rightIndexByID: [WindowID: Int] = [:]
        rightIndexByID.reserveCapacity(entry.rightNeighbors.count)
        for (idx, id) in entry.rightNeighbors.enumerated() {
            rightIndexByID[id] = idx
        }

        for i in departed.indices {
            if oldID != newID {
                departed[i].leftNeighbors = departed[i].leftNeighbors.map { $0 == oldID ? newID : $0 }
                departed[i].rightNeighbors = departed[i].rightNeighbors.map { $0 == oldID ? newID : $0 }
            }
            // Maintain relative ordering even when windows departed sequentially across batches.
            // Preserve nearest-to-farthest priority so a restored window never jumps ahead of
            // closer intermediate neighbors between itself and a non-adjacent departed sibling.
            let siblingOldID = departed[i].column.id
            if let rightPos = rightIndexByID[siblingOldID], !departed[i].leftNeighbors.contains(newID) {
                let between = Set(entry.rightNeighbors[0..<rightPos])
                let insertAt = Self.neighborInsertionIndex(
                    in: departed[i].leftNeighbors,
                    between: between,
                    beyond: entryLeftSet
                )
                departed[i].leftNeighbors.insert(newID, at: insertAt)
            } else if let leftPos = leftIndexByID[siblingOldID], !departed[i].rightNeighbors.contains(newID) {
                let between = Set(entry.leftNeighbors[0..<leftPos])
                let insertAt = Self.neighborInsertionIndex(
                    in: departed[i].rightNeighbors,
                    between: between,
                    beyond: entryRightSet
                )
                departed[i].rightNeighbors.insert(newID, at: insertAt)
            }
        }

        let normBundle = Self.normalizeBundle(window.bundleID)
        if !normBundle.isEmpty {
            liveBundleIDs.insert(normBundle)
            if !window.title.isEmpty {
                liveTitlesByBundle[normBundle, default: []].insert(window.title)
            }
            lastRestoredAtByBundle[normBundle] = now
        }
    }

    private mutating func pruneDeparted(now: TimeInterval) {
        departed.removeAll { now - $0.departedAt > maxDepartedAge }
        if departed.count > maxDepartedCount {
            departed = Array(departed.suffix(maxDepartedCount))
        }
    }

    /// Computes the nearest-to-farthest insertion index for a restored window ID inside a
    /// remaining departed sibling's neighbor list: strictly after any windows known to lie
    /// `between` them, and before any windows known to lie `beyond` the restored window.
    private static func neighborInsertionIndex(
        in neighbors: [WindowID],
        between: Set<WindowID>,
        beyond: Set<WindowID>
    ) -> Int {
        let minIndex = neighbors.lastIndex(where: { between.contains($0) }).map { $0 + 1 } ?? 0
        if minIndex < neighbors.count,
           let firstBeyond = neighbors[minIndex...].firstIndex(where: { beyond.contains($0) })
        {
            return firstBeyond
        }
        return neighbors.count
    }

    private static func insertionIndex(
        for entry: DepartedColumn,
        in columns: [StripColumn]
    ) -> Int {
        guard !columns.isEmpty else { return 0 }

        var idToIndex: [WindowID: Int] = [:]
        idToIndex.reserveCapacity(columns.count)
        for (idx, col) in columns.enumerated() {
            idToIndex[col.id] = idx
        }

        var leftMatch: (colIdx: Int, distance: Int)?
        for (dist, neighborID) in entry.leftNeighbors.enumerated() {
            if let idx = idToIndex[neighborID] {
                leftMatch = (idx, dist)
                break
            }
        }

        var rightMatch: (colIdx: Int, distance: Int)?
        for (dist, neighborID) in entry.rightNeighbors.enumerated() {
            if let idx = idToIndex[neighborID] {
                rightMatch = (idx, dist)
                break
            }
        }

        switch (leftMatch, rightMatch) {
        case let (l?, r?):
            return r.distance < l.distance ? r.colIdx : (l.colIdx + 1)
        case let (l?, nil):
            return l.colIdx + 1
        case let (nil, r?):
            return r.colIdx
        case (nil, nil):
            return min(columns.count, max(0, entry.originalIndex))
        }
    }

    private static func resolveRestoredFocus(
        focusedIndex: Int?,
        slotCount: Int,
        matchedSlots: [Int: (window: WindowIdentity, column: StripColumn)],
        fallbackID: WindowID?
    ) -> WindowID? {
        guard let fIdx = focusedIndex, fIdx >= 0, fIdx < slotCount else {
            return fallbackID
        }
        if let exact = matchedSlots[fIdx] {
            return exact.column.id
        }
        var bestSlot: Int?
        var bestDist = Int.max
        for slotIdx in matchedSlots.keys.sorted() {
            let dist = abs(slotIdx - fIdx)
            if dist < bestDist || (dist == bestDist && slotIdx > fIdx) {
                bestDist = dist
                bestSlot = slotIdx
            }
        }
        return bestSlot.flatMap { matchedSlots[$0]?.column.id } ?? fallbackID
    }

    private static func freshState(
        from sortedDiscovered: [WindowIdentity],
        defaultWidthMode: DefaultWidthMode,
        presets: [Double]
    ) -> StripState {
        var state = StripState()
        for win in sortedDiscovered {
            state.insertWindow(
                id: win.windowID,
                initialWidth: win.initialWidth,
                defaultWidthMode: defaultWidthMode,
                presets: presets,
                insertAfterFocused: false,
                focusNewWindow: false
            )
        }
        return state
    }

    private static func sortByScreenOrder(_ windows: [WindowIdentity]) -> [WindowIdentity] {
        windows.sorted { lhs, rhs in
            lhs.frameX != rhs.frameX ? lhs.frameX < rhs.frameX : lhs.windowID < rhs.windowID
        }
    }

    private static func normalizeBundle(_ bundleID: String) -> String {
        bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
