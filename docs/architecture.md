# Architecture

FilmWM is split into three SwiftPM targets with strict one-way dependencies and zero third-party packages.

```
FilmWMCore (pure Swift, Foundation only — 100% unit-testable)
   ├── FilmWM     (headless macOS .app daemon: AppKit / AX / Carbon / CADisplayLink)
   └── FilmWMCLI  (filmwmctl: POSIX Unix domain socket client)
```

## Module Map

### `Sources/FilmWMCore/` (Pure Logic)
| File | Responsibility |
| --- | --- |
| `Geometry.swift` | Platform-independent `Point`, `Size`, `Rect`, and `ScreenCoordinates` (`AppKit` Y-up ↔ `Quartz/AX` Y-down conversion). |
| `MinimalTOML.swift` | Zero-dependency TOML subset parser (tables, `[[rule]]` array-of-tables, multiline arrays, comments, line-numbered errors). |
| `HotkeySpec.swift` | Action enum, modifier bitmasks, ANSI virtual key code map, and hotkey string parser. |
| `Config.swift` | `FilmWMConfig` schema, defaults, validation, XDG config path, and Unix socket path resolution. |
| `RuleEngine.swift` | Evaluates window metadata into `.tile`, `.float`, or `.ignore` (filters non-standard surfaces, minimized, fullscreen, tiny popups). |
| `StripLayoutEngine.swift` | `StripState` (ordered columns, focus, wrap-around, preset cycling, min/max width constraint learning) + `StripLayoutEngine` (centered strip solver, 1px edge parking, offscreen `rescueFrame`). |
| `StripPersistence.swift` | `PersistedStripSnapshot` + `StripSessionMemory` (exact `WindowID` / `(bundleID, title)` / `bundleID` startup restoration and neighbor-anchored departed-slot memory for restarted/unhidden apps). |
| `WindowSyncPolicy.swift` | `WindowSyncReason` priority merging, animation deferral rules, and post-transition reconciliation delay math. |
| `RetainedObservation.swift` | `RetainedObservation<Target>` lifetime guard that strongly retains observed objects and always invalidates tokens before releasing the target. |
| `LayoutAnimator.swift` | `InstantLayoutAnimator` + `StripAnimationEngine` (finite-duration `easeOutCubic` rigid-strip logical interpolator with per-frame parking clamp and wrap-around entry). |
| `IPCProtocol.swift` | `Codable` newline-delimited JSON request/response models shared by daemon and CLI. |

### `Sources/FilmWM/` (macOS Daemon)
| File | Responsibility |
| --- | --- |
| `main.swift` | Launch flags (`--version`, `--check-config`, `--print-default-config`), `.accessory` activation policy, `SIGINT`/`SIGTERM` cleanup. |
| `WindowController.swift` | `@MainActor` state coordinator wiring workspace notifications, `AXObserver`, `ConfigWatcher`, `HotkeyManager`, `IPCServer`, `DisplayLinkAnimator`, and `AXWindowWriter`. |
| `AXBridge.swift` | Low-level `AXUIElement` helpers (`applyFrame`, fast intermediate `applyAnimationStep`, `forceDisableEnhancedUserInterface`, window enumeration, display geometry). |
| `AXWindowWriter.swift` | Per-PID serial queues (`qos: .userInteractive`) with per-window job coalescing (`pendingByWindow`) and `DispatchGroup`-synchronized parallel frame batches (`executeFrameBatch`). |
| `DisplayLinkAnimator.swift` | `CADisplayLink` VSync clock (`NSScreen.displayLink`) with `.latencyCritical` activity while animating and `link.targetTimestamp` pacing. |
| `HotkeyManager.swift` | Registers only configured shortcuts via Carbon `RegisterEventHotKey`. |
| `ConfigWatcher.swift` | Watches `~/.config/filmwm/` directory via `DispatchSource` so atomic editor saves (`rename`) hot-reload reliably; persists `float`/`unfloat` edits safely. |
| `StateStore.swift` | Atomic `0600` JSON persistence (`~/Library/Application Support/filmwm/state.json`) written off `@MainActor` on a utility queue and flushed synchronously on shutdown. |
| `IPCServer.swift` | `0600` POSIX `AF_UNIX` server (`~/Library/Caches/filmwm/ipc.sock`). |

### `Sources/FilmWMCLI/`
- `main.swift`: Thin POSIX `AF_UNIX` client sending single-line JSON requests and formatting human-readable or `--json` output.

## Threading & Concurrency Model (Swift 6 Strict Concurrency)

| Thread / Queue | Owns | Must NEVER Do |
| --- | --- | --- |
| `@MainActor` | `StripState`, `FilmWMConfig`, `DisplayLinkAnimator`, `HotkeyManager`, `AXObserver` run loop sources | Never call `AXBridge.enumerateWindows` or multi-window `AXBridge.readFrame` synchronously (blocks VSync up to ~150ms). |
| `syncQueue` + `DispatchQueue.concurrentPerform` | Off-main-thread parallel AX enumeration (`syncAllWindows`) and settled width verification (`scheduleSettledConstraintCheck`) | Never mutate `WindowController` state directly; hop back to `@MainActor`. |
| Per-PID serial queues (`AXWindowWriter`) | `AXUIElementSetAttributeValue` (`kAXPositionAttribute`, `kAXSizeAttribute`, `AXEnhancedUserInterface`) isolated per target PID | Never let one slow/activating app block another PID's queue. |
| `IPCServer` queue | Accepting Unix socket clients; dispatches commands to `@MainActor` asynchronously | Never leak `SIGPIPE` (`SO_NOSIGPIPE` enabled per client). |

## Coordinate Systems

- **AppKit (`NSScreen.visibleFrame`)**: Origin `(0, 0)` at bottom-left of primary display; Y increases **upward**.
- **Quartz / Accessibility (`AXUIElement`, `CGWindowBounds`)**: Origin `(0, 0)` at top-left of primary display; Y increases **downward**.
- Conversion (`ScreenCoordinates.appKitToQuartz`):
  ```
  quartzY = primaryScreenHeight - (appKitFrame.y + appKitFrame.height)
  ```
  On a `2304×1296` display with a `30px` menu bar and hidden Dock, `usableFrame` in Quartz coordinates is `(x: 0, y: 30, width: 2304, height: 1266)`.

## Animation & Focus Pipeline

1. Hotkey fires on `@MainActor` (`WindowController.perform`).
2. `StripState` updates deterministically; `StripLayoutEngine.layout` solves exact `logicalFrame` and clamped `targetFrame` for every column.
3. `AXWindowWriter.forceDisableEnhancedUI` queues a `~0.05ms` disable on participating PIDs (in case macOS re-enabled it on activation).
4. `DisplayLinkAnimator` retargets `StripAnimationEngine` in **unclamped logical space** and acquires a `.latencyCritical` activity + `CADisplayLink`.
5. On each `link.targetTimestamp` VSync tick:
   - All columns advance by one shared `easeOutCubic` scalar `u = 1 - (1 - elapsed/duration)^3`.
   - Logical frames are clamped to `1px` edge parking (`clampForScreen`); unchanged parked frames emit **0 AX writes**.
   - Changed windows are dispatched in parallel via `AXWindowWriter.executeFrameBatch` (position-only ticks issue a single `kAXPositionAttribute` write).
6. When `progress == 1.0` (`duration_ms`, default `180ms`):
   - `CADisplayLink` invalidates and `.latencyCritical` ends (`0%` idle CPU).
   - Deferred `focusTargetWindow` activates the target app and re-asserts `AXEnhancedUserInterface = false`.
   - `scheduleSettledConstraintCheck` verifies settled widths off the main thread (`+180ms`) to learn `knownMinWidth`/`knownMaxWidth` for constrained windows.
