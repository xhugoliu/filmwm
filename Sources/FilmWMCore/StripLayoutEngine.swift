import Foundation

public typealias WindowID = UInt32

public enum Direction: String, Codable, Equatable, Sendable {
    case left
    case right
}

public enum ColumnWidthSpec: Codable, Equatable, Sendable {
    case appInitial(Double)
    case proportion(Double)
    case fullWidth
}

public struct StripColumn: Codable, Equatable, Sendable {
    public let id: WindowID
    public var widthSpec: ColumnWidthSpec
    public var previousWidthSpec: ColumnWidthSpec?
    /// Learned lower width bound when an app refuses to shrink below its minimum width (e.g. Music 980px).
    public var knownMinWidth: Double?
    /// Learned upper width bound when an app refuses to grow beyond its maximum/fixed width (e.g. System Settings 740px).
    public var knownMaxWidth: Double?

    public init(
        id: WindowID,
        widthSpec: ColumnWidthSpec,
        previousWidthSpec: ColumnWidthSpec? = nil,
        knownMinWidth: Double? = nil,
        knownMaxWidth: Double? = nil
    ) {
        self.id = id
        self.widthSpec = widthSpec
        self.previousWidthSpec = previousWidthSpec
        self.knownMinWidth = knownMinWidth
        self.knownMaxWidth = knownMaxWidth
    }

    public func rebound(to newID: WindowID) -> StripColumn {
        StripColumn(
            id: newID,
            widthSpec: widthSpec,
            previousWidthSpec: previousWidthSpec,
            knownMinWidth: knownMinWidth,
            knownMaxWidth: knownMaxWidth
        )
    }
}

public enum ColumnVisibility: String, Codable, Equatable, Sendable {
    case focused
    case visible
    case parkedLeft
    case parkedRight
}

public enum WidthConstraintBoundKind: String, Codable, Equatable, Sendable {
    case maxWidth
    case minWidth
}

public struct WidthConstraintProbe: Equatable, Sendable {
    public let windowID: WindowID
    public let kind: WidthConstraintBoundKind
    public let boundWidth: Double
    public let unconstrainedWidth: Double
    public let probeWidth: Double

    public init(
        windowID: WindowID,
        kind: WidthConstraintBoundKind,
        boundWidth: Double,
        unconstrainedWidth: Double,
        probeWidth: Double
    ) {
        self.windowID = windowID
        self.kind = kind
        self.boundWidth = boundWidth
        self.unconstrainedWidth = unconstrainedWidth
        self.probeWidth = probeWidth
    }

    public var verificationKey: String {
        "\(windowID):\(kind.rawValue):\(Int(boundWidth.rounded()))"
    }

    /// Returns `true` when `observedWidth` proves the window resized beyond the learned bound.
    public func didBreakConstraint(observedWidth: Double, tolerance: Double = 6.0) -> Bool {
        switch kind {
        case .maxWidth:
            return observedWidth > boundWidth + tolerance
        case .minWidth:
            return observedWidth < boundWidth - tolerance
        }
    }
}

public struct ColumnPlacement: Codable, Equatable, Sendable {
    public let id: WindowID
    public let columnIndex: Int
    public let logicalFrame: Rect
    public let targetFrame: Rect
    public let visibility: ColumnVisibility

    public init(
        id: WindowID,
        columnIndex: Int,
        logicalFrame: Rect,
        targetFrame: Rect,
        visibility: ColumnVisibility
    ) {
        self.id = id
        self.columnIndex = columnIndex
        self.logicalFrame = logicalFrame
        self.targetFrame = targetFrame
        self.visibility = visibility
    }
}

/// Pure, deterministic state machine for a single horizontal scrolling window strip.
public struct StripState: Codable, Equatable, Sendable {
    public private(set) var columns: [StripColumn]
    public private(set) var focusedID: WindowID?

    public init(columns: [StripColumn] = [], focusedID: WindowID? = nil) {
        self.columns = columns
        self.focusedID = focusedID ?? columns.first?.id
    }

    public var isEmpty: Bool { columns.isEmpty }
    public var count: Int { columns.count }

    public func index(of id: WindowID) -> Int? {
        columns.firstIndex(where: { $0.id == id })
    }

    public mutating func insertWindow(
        id: WindowID,
        initialWidth: Double,
        defaultWidthMode: DefaultWidthMode = .app,
        presets: [Double] = [0.38195, 0.5, 0.61804],
        insertAfterFocused: Bool = true,
        focusNewWindow: Bool = false
    ) {
        if index(of: id) != nil {
            if focusNewWindow {
                focusedID = id
            }
            return
        }

        let spec: ColumnWidthSpec
        switch defaultWidthMode {
        case .app:
            spec = .appInitial(max(120, initialWidth))
        case .preset:
            spec = .proportion(presets.first ?? 0.5)
        }

        let column = StripColumn(id: id, widthSpec: spec)
        if insertAfterFocused, let focused = focusedID, let idx = index(of: focused) {
            columns.insert(column, at: idx + 1)
        } else {
            columns.append(column)
        }

        if focusNewWindow || focusedID == nil {
            focusedID = id
        }
    }

    /// Inserts a pre-configured column (e.g. restored from persistence or departed memory)
    /// at the specified index, clamped to `0...columns.count`.
    @discardableResult
    public mutating func insertColumn(
        _ column: StripColumn,
        at index: Int,
        focus: Bool = false
    ) -> Bool {
        if self.index(of: column.id) != nil {
            if focus {
                focusedID = column.id
            }
            return false
        }
        let clamped = min(columns.count, max(0, index))
        columns.insert(column, at: clamped)
        if focus || focusedID == nil {
            focusedID = column.id
        }
        return true
    }

    @discardableResult
    public mutating func removeWindow(id: WindowID) -> Bool {
        guard let idx = index(of: id) else { return false }
        columns.remove(at: idx)
        if focusedID == id {
            if columns.isEmpty {
                focusedID = nil
            } else if idx < columns.count {
                focusedID = columns[idx].id
            } else {
                focusedID = columns[columns.count - 1].id
            }
        }
        return true
    }

    @discardableResult
    public mutating func focus(id: WindowID) -> Bool {
        guard index(of: id) != nil else { return false }
        focusedID = id
        return true
    }

    /// Moves focus one column left or right. Returns the newly focused WindowID if changed.
    @discardableResult
    public mutating func focusAdjacent(_ direction: Direction, infiniteLoop: Bool) -> WindowID? {
        guard !columns.isEmpty else { return nil }
        guard let current = focusedID, let idx = index(of: current) else {
            focusedID = columns[0].id
            return focusedID
        }
        guard columns.count > 1 else { return current }

        let targetIdx: Int
        switch direction {
        case .left:
            if idx > 0 {
                targetIdx = idx - 1
            } else if infiniteLoop {
                targetIdx = columns.count - 1
            } else {
                return current
            }
        case .right:
            if idx + 1 < columns.count {
                targetIdx = idx + 1
            } else if infiniteLoop {
                targetIdx = 0
            } else {
                return current
            }
        }

        focusedID = columns[targetIdx].id
        return focusedID
    }

    /// Resolves the next live column in `direction` from the currently focused column while
    /// skipping any stale IDs (e.g. tray apps that just switched back to `.accessory`).
    public func nextLiveWindowID(
        fromFocused direction: Direction,
        infiniteLoop: Bool,
        excluding staleIDs: Set<WindowID>
    ) -> WindowID? {
        guard !columns.isEmpty else { return nil }
        let liveColumns = columns.filter { !staleIDs.contains($0.id) }
        guard !liveColumns.isEmpty else { return nil }

        guard let current = focusedID, let startIdx = index(of: current) else {
            return liveColumns.first?.id
        }

        let count = columns.count
        switch direction {
        case .right:
            for step in 1..<count {
                let candidateIdx = startIdx + step
                if candidateIdx < count {
                    let id = columns[candidateIdx].id
                    if !staleIDs.contains(id) { return id }
                } else if infiniteLoop {
                    let id = columns[candidateIdx - count].id
                    if !staleIDs.contains(id) { return id }
                } else {
                    break
                }
            }
            if !staleIDs.contains(current) {
                return current
            }
            for idx in stride(from: startIdx - 1, through: 0, by: -1) {
                let id = columns[idx].id
                if !staleIDs.contains(id) { return id }
            }
            return liveColumns.last?.id

        case .left:
            for step in 1..<count {
                let candidateIdx = startIdx - step
                if candidateIdx >= 0 {
                    let id = columns[candidateIdx].id
                    if !staleIDs.contains(id) { return id }
                } else if infiniteLoop {
                    let id = columns[candidateIdx + count].id
                    if !staleIDs.contains(id) { return id }
                } else {
                    break
                }
            }
            if !staleIDs.contains(current) {
                return current
            }
            for idx in (startIdx + 1)..<count {
                let id = columns[idx].id
                if !staleIDs.contains(id) { return id }
            }
            return liveColumns.first?.id
        }
    }

    /// Reorders the currently focused column left or right. Returns true if order changed.
    @discardableResult
    public mutating func moveFocused(_ direction: Direction, infiniteLoop: Bool) -> Bool {
        guard columns.count > 1, let current = focusedID, let idx = index(of: current) else {
            return false
        }

        switch direction {
        case .left:
            if idx > 0 {
                columns.swapAt(idx, idx - 1)
                return true
            } else if infiniteLoop {
                let col = columns.removeFirst()
                columns.append(col)
                return true
            }
            return false
        case .right:
            if idx + 1 < columns.count {
                columns.swapAt(idx, idx + 1)
                return true
            } else if infiniteLoop {
                let col = columns.removeLast()
                columns.insert(col, at: 0)
                return true
            }
            return false
        }
    }

    /// Cycles the focused column deterministically to the next preset width ratio.
    @discardableResult
    public mutating func cycleFocusedWidth(
        presets: [Double],
        innerWidth: Double,
        gap: Double
    ) -> ColumnWidthSpec? {
        guard !presets.isEmpty,
              let current = focusedID,
              let idx = index(of: current)
        else { return nil }

        let sorted = presets.sorted()
        let col = columns[idx]

        let nextRatio: Double
        switch col.widthSpec {
        case .fullWidth:
            nextRatio = sorted[0]

        case .proportion(let currentPreset):
            // Step deterministically by preset index so min-width clamps never break cycling order.
            if let matchedIdx = sorted.firstIndex(where: { abs($0 - currentPreset) < 0.005 }) {
                nextRatio = sorted[(matchedIdx + 1) % sorted.count]
            } else if let larger = sorted.first(where: { $0 > currentPreset + 0.015 }) {
                nextRatio = larger
            } else {
                nextRatio = sorted[0]
            }

        case .appInitial(let initialWidth):
            let effective = min(max(120, innerWidth), max(120, initialWidth))
            let denominator = max(1.0, innerWidth - gap)
            let currentRatio = effective / denominator
            if let larger = sorted.first(where: { $0 > currentRatio + 0.015 }) {
                nextRatio = larger
            } else {
                nextRatio = sorted[0]
            }
        }

        columns[idx].widthSpec = .proportion(nextRatio)
        columns[idx].previousWidthSpec = nil
        return columns[idx].widthSpec
    }

    /// Toggles focused column between full available width and its previous width.
    @discardableResult
    public mutating func toggleFocusedFullWidth(defaultFallbackRatio: Double = 0.5) -> ColumnWidthSpec? {
        guard let current = focusedID, let idx = index(of: current) else { return nil }

        if case .fullWidth = columns[idx].widthSpec {
            columns[idx].widthSpec = columns[idx].previousWidthSpec ?? .proportion(defaultFallbackRatio)
            columns[idx].previousWidthSpec = nil
        } else {
            columns[idx].previousWidthSpec = columns[idx].widthSpec
            columns[idx].widthSpec = .fullWidth
        }
        return columns[idx].widthSpec
    }

    /// Clears any learned upper width bound for the given column.
    @discardableResult
    public mutating func clearMaxWidthConstraint(for id: WindowID) -> Bool {
        guard let idx = index(of: id), columns[idx].knownMaxWidth != nil else { return false }
        columns[idx].knownMaxWidth = nil
        return true
    }

    /// Clears any learned lower width bound for the given column.
    @discardableResult
    public mutating func clearMinWidthConstraint(for id: WindowID) -> Bool {
        guard let idx = index(of: id), columns[idx].knownMinWidth != nil else { return false }
        columns[idx].knownMinWidth = nil
        return true
    }

    /// Clears all learned min/max width bounds across the strip (e.g. after a display geometry change).
    @discardableResult
    public mutating func clearAllWidthConstraints() -> Bool {
        var changed = false
        for idx in columns.indices {
            if columns[idx].knownMinWidth != nil || columns[idx].knownMaxWidth != nil {
                columns[idx].knownMinWidth = nil
                columns[idx].knownMaxWidth = nil
                changed = true
            }
        }
        return changed
    }

    /// Learns settled min/max width bounds when macOS clamps a window (such as System Settings
    /// fixed at 740px or Music minimum 980px), keeping adjacent gaps exact without empty voids or overlaps.
    @discardableResult
    public mutating func recordSettledWidth(
        id: WindowID,
        observedWidth: Double,
        requestedWidth: Double,
        tolerance: Double = 6.0,
        allowMaxWidthLearning: Bool = true,
        allowMinWidthLearning: Bool = true
    ) -> Bool {
        guard let idx = index(of: id), observedWidth >= 120 else { return false }
        let roundedObserved = observedWidth.rounded()

        if roundedObserved < requestedWidth - tolerance {
            // Window refused to grow as wide as requested -> upper/fixed width limit.
            var changed = false
            if allowMaxWidthLearning,
               columns[idx].knownMaxWidth.map({ abs($0 - roundedObserved) > 1.0 }) ?? true
            {
                columns[idx].knownMaxWidth = roundedObserved
                changed = true
            }
            // If it shrank below an outdated lower bound, clear the stale min bound rather than locking min == max.
            if let existingMin = columns[idx].knownMinWidth, existingMin > roundedObserved + tolerance {
                columns[idx].knownMinWidth = nil
                changed = true
            }
            return changed
        } else if roundedObserved > requestedWidth + tolerance {
            // Window refused to shrink as narrow as requested -> lower/minimum width limit.
            var changed = false
            if allowMinWidthLearning,
               columns[idx].knownMinWidth.map({ abs($0 - roundedObserved) > 1.0 }) ?? true
            {
                columns[idx].knownMinWidth = roundedObserved
                changed = true
            }
            // If it grew past an outdated upper bound, clear the stale max bound rather than re-locking it.
            if let existingMax = columns[idx].knownMaxWidth, existingMax < roundedObserved - tolerance {
                columns[idx].knownMaxWidth = nil
                changed = true
            }
            return changed
        } else {
            // Window honored requestedWidth; relax outdated constraints if it moved beyond them.
            var changed = false
            if let existingMax = columns[idx].knownMaxWidth, roundedObserved > existingMax + tolerance {
                columns[idx].knownMaxWidth = nil
                changed = true
            }
            if let existingMin = columns[idx].knownMinWidth, roundedObserved < existingMin - tolerance {
                columns[idx].knownMinWidth = nil
                changed = true
            }
            return changed
        }
    }
}

/// Pure geometric layout solver for FilmWM.
public enum StripLayoutEngine {
    /// Minimum usable display width required before learning persistent window min/max width bounds.
    /// Prevents tiny headless fallback or narrow remote/mirroring displays from poisoning constraints.
    public static let minimumConstraintLearningDisplayWidth: Double = 800

    /// Returns `true` when `placement` is eligible to learn a `knownMaxWidth` or `knownMinWidth`
    /// constraint on `usableFrame`.
    /// - Both bounds require a normal display (`width >= minimumConstraintLearningDisplayWidth`)
    ///   and reject parked offscreen columns.
    /// - `knownMaxWidth` (window refused to grow) requires the column to be focused or fully inside
    ///   `usableFrame`, avoiding offscreen/edge WindowServer clamping from poisoning upper bounds.
    /// - `knownMinWidth` (window refused to shrink) is allowed for any `.focused` or `.visible`
    ///   column (including partially-offscreen neighbors such as Music beside the focused window),
    ///   because screen-edge clamping never forces a window wider than requested and learning the
    ///   minimum width immediately eliminates neighbor overlap.
    public static func canLearnWidthConstraint(
        kind: WidthConstraintBoundKind,
        placement: ColumnPlacement,
        usableFrame: Rect
    ) -> Bool {
        guard usableFrame.width >= minimumConstraintLearningDisplayWidth else { return false }
        switch placement.visibility {
        case .parkedLeft, .parkedRight:
            return false
        case .focused:
            return true
        case .visible:
            switch kind {
            case .minWidth:
                return true
            case .maxWidth:
                return placement.targetFrame.minX >= usableFrame.minX - 1.0
                    && placement.targetFrame.maxX <= usableFrame.maxX + 1.0
            }
        }
    }

    /// Returns `true` when a placement is safely on-screen inside a normal display for learning
    /// upper width bounds (`knownMaxWidth`).
    public static func canLearnWidthConstraint(
        placement: ColumnPlacement,
        usableFrame: Rect
    ) -> Bool {
        canLearnWidthConstraint(kind: .maxWidth, placement: placement, usableFrame: usableFrame)
    }

    /// Plans a small non-disruptive width probe when a learned `knownMaxWidth` or `knownMinWidth`
    /// is actively clamping a column's desired `widthSpec`.
    public static func planConstraintProbe(
        for column: StripColumn,
        innerWidth: Double,
        gap: Double,
        tolerance: Double = 6.0
    ) -> WidthConstraintProbe? {
        let unconstrained = resolveUnconstrainedWidth(for: column, innerWidth: innerWidth, gap: gap)
        let resolved = resolveWidth(for: column, innerWidth: innerWidth, gap: gap)

        if let maxW = column.knownMaxWidth,
           unconstrained > maxW + tolerance,
           resolved < unconstrained - tolerance
        {
            let effectiveBound = max(maxW, resolved)
            let delta = max(0, unconstrained - effectiveBound)
            let step = max(12.0, min(24.0, delta * 0.20))
            let probeWidth = min(unconstrained, effectiveBound + step).rounded()
            return WidthConstraintProbe(
                windowID: column.id,
                kind: .maxWidth,
                boundWidth: effectiveBound,
                unconstrainedWidth: unconstrained,
                probeWidth: probeWidth
            )
        }

        if let minW = column.knownMinWidth,
           unconstrained < minW - tolerance,
           resolved > unconstrained + tolerance
        {
            let effectiveBound = min(minW, resolved)
            let delta = max(0, effectiveBound - unconstrained)
            let step = max(12.0, min(24.0, delta * 0.20))
            let probeWidth = max(unconstrained, max(120.0, effectiveBound - step)).rounded()
            return WidthConstraintProbe(
                windowID: column.id,
                kind: .minWidth,
                boundWidth: effectiveBound,
                unconstrainedWidth: unconstrained,
                probeWidth: probeWidth
            )
        }

        return nil
    }
    /// Computes the column's desired width from its `widthSpec` before applying learned min/max bounds.
    /// Proportions scale against `(innerWidth - gap)` so complementary ratios like
    /// `0.5 + 0.5` or `0.38195 + 0.61804` plus one `gap` fill `innerWidth` seamlessly.
    public static func resolveUnconstrainedWidth(
        for column: StripColumn,
        innerWidth: Double,
        gap: Double
    ) -> Double {
        let clampedInner = max(120, innerWidth)

        let desired: Double
        switch column.widthSpec {
        case .fullWidth:
            desired = clampedInner.rounded()
        case .appInitial(let initial):
            desired = min(clampedInner, max(120, initial)).rounded()
        case .proportion(let ratio):
            let clampedRatio = min(1.0, max(0.05, ratio))
            if clampedRatio >= 0.999 {
                desired = clampedInner.rounded()
            } else {
                let base = max(120, clampedInner - gap)
                desired = min(clampedInner, max(120, (base * clampedRatio).rounded()))
            }
        }

        return min(clampedInner, max(120, desired)).rounded()
    }

    /// Computes concrete pixel width for a column, respecting learned min/max width bounds.
    public static func resolveWidth(
        for column: StripColumn,
        innerWidth: Double,
        gap: Double
    ) -> Double {
        let clampedInner = max(120, innerWidth)
        var desired = resolveUnconstrainedWidth(for: column, innerWidth: innerWidth, gap: gap)

        if let maxW = column.knownMaxWidth {
            desired = min(desired, maxW.rounded())
        }
        if let minW = column.knownMinWidth {
            desired = max(desired, minW.rounded())
        }
        return min(clampedInner, max(120, desired)).rounded()
    }

    /// Computes a safe on-screen frame for rescuing parked or offscreen windows (e.g. on daemon quit).
    public static func rescueFrame(
        for currentFrame: Rect,
        usableFrame: Rect,
        minVisibleWidth: Double = 160
    ) -> Rect? {
        let overlapLeft = max(currentFrame.minX, usableFrame.minX)
        let overlapRight = min(currentFrame.maxX, usableFrame.maxX)
        let visibleWidth = max(0, overlapRight - overlapLeft)

        let overlapTop = max(currentFrame.minY, usableFrame.minY)
        let overlapBottom = min(currentFrame.maxY, usableFrame.maxY)
        let visibleHeight = max(0, overlapBottom - overlapTop)

        let requiredW = min(minVisibleWidth, max(80, currentFrame.width * 0.5))
        let requiredH = min(120, max(60, currentFrame.height * 0.5))
        if visibleWidth >= requiredW && visibleHeight >= requiredH {
            return nil
        }

        let safeWidth = min(usableFrame.width, max(120, currentFrame.width)).rounded()
        let safeHeight = min(usableFrame.height, max(120, currentFrame.height)).rounded()
        let centeredX = (usableFrame.midX - safeWidth / 2.0).rounded()
        let clampedX = min(usableFrame.maxX - safeWidth, max(usableFrame.minX, centeredX)).rounded()
        let clampedY = usableFrame.minY.rounded()
        return Rect(x: clampedX, y: clampedY, width: safeWidth, height: safeHeight)
    }

    /// Solves exact frames for every column in the strip.
    /// The focused column is always strictly centered on `innerFrame.midX`.
    public static func layout(
        state: StripState,
        usableFrame: Rect,
        config: LayoutConfig
    ) -> [ColumnPlacement] {
        guard !state.columns.isEmpty else { return [] }

        let innerFrame = usableFrame.inset(
            top: config.outerTop,
            bottom: config.outerBottom,
            left: config.outerLeft,
            right: config.outerRight
        )
        let gap = max(0, config.gap)
        let parkingPx = min(32, max(1, config.parkingVisiblePx))

        let focusedIdx: Int
        if let fid = state.focusedID, let idx = state.index(of: fid) {
            focusedIdx = idx
        } else {
            focusedIdx = 0
        }

        let widths = state.columns.map {
            resolveWidth(for: $0, innerWidth: innerFrame.width, gap: gap)
        }

        var xs = Array(repeating: 0.0, count: state.columns.count)
        let focusedWidth = widths[focusedIdx]
        xs[focusedIdx] = (innerFrame.midX - focusedWidth / 2.0).rounded()

        // Lay out columns to the left of focused column.
        if focusedIdx > 0 {
            for i in stride(from: focusedIdx - 1, through: 0, by: -1) {
                xs[i] = (xs[i + 1] - gap - widths[i]).rounded()
            }
        }

        // Lay out columns to the right of focused column.
        if focusedIdx + 1 < state.columns.count {
            for i in (focusedIdx + 1)..<state.columns.count {
                xs[i] = (xs[i - 1] + widths[i - 1] + gap).rounded()
            }
        }

        return state.columns.enumerated().map { index, column in
            let w = widths[index]
            let logical = Rect(
                x: xs[index],
                y: innerFrame.y.rounded(),
                width: w,
                height: innerFrame.height.rounded()
            )

            let target: Rect
            let visibility: ColumnVisibility
            if index == focusedIdx {
                target = logical
                visibility = .focused
            } else if logical.maxX <= innerFrame.minX + parkingPx {
                // Entirely off left edge -> park with `parkingPx` sliver inside left display edge.
                let parkedX = (usableFrame.minX - w + parkingPx).rounded()
                target = Rect(x: parkedX, y: logical.y, width: w, height: logical.height)
                visibility = .parkedLeft
            } else if logical.minX >= innerFrame.maxX - parkingPx {
                // Entirely off right edge -> park with `parkingPx` sliver inside right display edge.
                let parkedX = (usableFrame.maxX - parkingPx).rounded()
                target = Rect(x: parkedX, y: logical.y, width: w, height: logical.height)
                visibility = .parkedRight
            } else {
                target = logical
                visibility = .visible
            }

            return ColumnPlacement(
                id: column.id,
                columnIndex: index + 1,
                logicalFrame: logical,
                targetFrame: target,
                visibility: visibility
            )
        }
    }
}
