import Foundation

/// Categorizes window-synchronization triggers so lifecycle transitions (tray apps switching
/// `.regular` <-> `.accessory`, window close/hide, app termination, display reconfiguration)
/// are never downgraded or deferred behind noisy focus events.
public enum WindowSyncReason: String, Codable, Equatable, Sendable {
    case event
    case actionEmpty
    case lifecycle
    case configReload
    case display
    case trustGranted
    case startup

    /// Higher priority wins when coalescing overlapping sync requests.
    public var priority: Int {
        switch self {
        case .event: return 10
        case .actionEmpty: return 20
        case .lifecycle: return 30
        case .configReload: return 40
        case .display: return 50
        case .trustGranted: return 60
        case .startup: return 70
        }
    }

    /// Only noisy general AX/reconciliation events defer while an animation is in flight.
    /// Lifecycle transitions run immediately off `@MainActor` so removed slots collapse
    /// smoothly mid-flight instead of leaving blank placeholders.
    public var shouldDeferWhileAnimating: Bool {
        self == .event
    }

    /// Whether this sync always forces a relayout even if topology and focus appear unchanged.
    public var forcesRelayout: Bool {
        switch self {
        case .startup, .trustGranted, .configReload, .display:
            return true
        case .event, .actionEmpty, .lifecycle:
            return false
        }
    }

    /// Whether relayouts triggered by this sync should animate smoothly (vs snap statically).
    public var shouldAnimateRelayout: Bool {
        switch self {
        case .startup, .trustGranted, .display:
            return false
        case .event, .actionEmpty, .lifecycle, .configReload:
            return true
        }
    }

    /// Whether settled width-constraint learning is allowed after this sync (further gated by
    /// `usableFrame.width >= StripLayoutEngine.minimumConstraintLearningDisplayWidth` and
    /// `canLearnWidthConstraint` so narrow/headless displays never poison bounds).
    public var allowsConstraintVerification: Bool {
        true
    }

    /// Delay after final AX writes complete before reading back settled window widths.
    /// Display reconfiguration uses a longer settle window so apps finish adapting to the new
    /// display geometry before re-learning constraints cleared by the resolution change.
    public var constraintVerificationDelay: TimeInterval {
        switch self {
        case .display:
            return 0.75
        case .startup, .trustGranted:
            return 0.45
        case .event, .actionEmpty, .lifecycle, .configReload:
            return 0.18
        }
    }

    /// Coalesces two overlapping sync requests without ever downgrading urgency.
    public func merged(with other: WindowSyncReason) -> WindowSyncReason {
        other.priority >= self.priority ? other : self
    }

    /// Returns a quiet off-main-thread reconciliation delay that clears both our slide animation
    /// and macOS window close/`orderOut` transitions (~300ms on tray/Tauri apps).
    public static func postTransitionReconcileDelay(
        animationEnabled: Bool,
        durationMs: Int
    ) -> TimeInterval {
        let animationSeconds = animationEnabled ? Double(max(40, durationMs)) / 1000.0 : 0
        return max(0.36, animationSeconds + 0.14)
    }

    /// Returns `true` when a sync observed an active native macOS fullscreen Space (at least one
    /// fullscreen `AXWindow` and zero visible tiled windows on this Space). Because
    /// `kAXWindowsAttribute` only enumerates windows on the active Space, off-Space desktop columns
    /// should be preserved instead of evicted into `departed` while watching fullscreen content.
    public static func shouldPreserveOffSpaceStrip(
        discoveredTiledCount: Int,
        fullscreenWindowIDs: Set<WindowID>
    ) -> Bool {
        discoveredTiledCount == 0 && !fullscreenWindowIDs.isEmpty
    }
}
