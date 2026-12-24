# macOS Accessibility & WindowServer Pitfalls

This document records every non-obvious macOS Accessibility (`AXUIElement`), Electron/Chromium, and WindowServer pitfall discovered and empirically measured while building FilmWM on Apple Silicon (macOS 27.2).

**Read this before modifying `AXBridge.swift`, `AXWindowWriter.swift`, `DisplayLinkAnimator.swift`, `WindowController.swift`, or `LayoutAnimator.swift`.**

---

## 1. `AXEnhancedUserInterface = true` Intercepts BOTH `AXSize` AND `AXPosition`

- **Symptom**:
  - Rapid `Ctrl+Opt+R` / `Ctrl+Opt+F` resizes read back mid-transition widths (e.g. `1313px` halfway between `2304` and `874`), poisoning fixed-width constraints.
  - Multi-window slides move asynchronously/rubbery even when VSync ticks are exact; windows overlap or drift apart.
- **Measured Root Cause**:
  - On macOS 27 (and Chromium/Electron/AppKit apps), when `AXEnhancedUserInterface` is `true` on an app's `AXUIElement`, **even a single `kAXPositionAttribute` write** is intercepted and slowly interpolated over ~150–250ms inside the app/OS:
    - With `AXEnhancedUserInterface = true`: `setPosition(+200)` → `@0ms: +0px`, `@20ms: +25px`, `@60ms: +52px`.
    - With `AXEnhancedUserInterface = false`: `setPosition(+200)` → `@0ms: +200px` (instant).
  - **Secondary trap**: Calling `NSRunningApplication.activate()` (or switching apps via `Cmd+Tab`) causes macOS 27 / Electron to **silently flip `AXEnhancedUserInterface` back to `true`** asynchronously (~50–150ms after activation). Caching `suppressedPIDs` and skipping future disables causes the currently active app to lag behind all other windows on the next switch.
- **Required Invariant**:
  - Unconditionally call `AXBridge.forceDisableEnhancedUserInterface(for: pid)` (~`0.05ms`, single AX write with no read round-trip) across participating PIDs before animations, AND re-assert immediately + `+150ms` after app activation (`reassertEnhancedUISuppressed`).
  - Restore originally-enabled PIDs cleanly in `WindowController.shutdown()` / `restoreAllEnhancedUI()`.

---

## 2. Main-Thread AX Enumeration Freezes VSync for ~150ms

- **Symptom**: Pressing a hotkey shows a 120–185ms dead pause before windows begin moving, or random stutters whenever any app spawns/destroys a popup or gains focus.
- **Measured Root Cause**:
  - Calling `AXBridge.enumerateWindows` sequentially across 6 visible regular apps on `@MainActor` measured **150.25ms** (8–34ms per app × 6 apps), completely stalling `CADisplayLink` on the main run loop.
  - Additionally, calling `relayout()` unconditionally at the end of `syncAllWindows` restarted active animations even when window topology and focus had not changed.
- **Required Invariant**:
  - Run `AXBridge.enumerateWindows` off `@MainActor` on `syncQueue` using `DispatchQueue.concurrentPerform` (parallel per app).
  - Defer event-triggered syncs while `springAnimator.isAnimating == true`.
  - Only call `relayout()` from `applySyncSnapshot` when `topologyChanged || focusChanged || forceRelayout`.
  - Also run post-animation settled width readbacks (`scheduleSettledConstraintCheck`) on `syncQueue`, never on `@MainActor`.

---

## 3. Calling `app.activate()` at Animation `t = 0` Stalls the Target Window

- **Symptom**: During a 4-window horizontal slide, 3 windows move in exact `16px` lockstep while the newly focused target window freezes for 60–250ms and catches up afterward.
- **Measured Root Cause**:
  - Calling `NSRunningApplication.activate()` synchronously at `t = 0` measured **64.3ms** in the `activate()` call plus a **27.4ms** AX stall on the activating app (and up to 200–300ms on heavy apps like Music/WeCom while `applicationDidBecomeActive` runs).
- **Required Invariant**:
  - When `animation.enabled == true`, store `pendingFocusTargetID` and call `focusTargetWindow()` in `handleAnimationSettled()` right as the `180ms` ease-out finishes.
  - Bonus: rapid multi-tap (`Ctrl+Opt+N` × 3) never wastes activation time on intermediate skipped windows.

---

## 4. Interpolating Clamped Parked Coordinates Breaks Multi-Window Sync

- **Symptom**: Visible center windows (`Δx = -1294px`) and a newly-entering parked neighbor (`2303 → 1740`, `Δx = -563px`) move at completely different velocities, causing huge shrinking/growing gaps and window collisions during slides.
- **Required Invariant**:
  - Always animate every column in **unclamped logical strip coordinates** (`StripAnimationEngine`) under **one shared progress scalar `u`**.
  - Apply `1px` edge-parking clamping (`clampForScreen`) strictly on output, and skip emitting AX jobs when a parked window's clamped screen frame did not change (`lastEmittedScreen`).
  - With identical `u` across all columns, `col[i+1].minX - col[i].maxX == gap` holds mathematically on every single frame (verified to 0px error in `StripLayoutEngineTests` and live 16ms WindowServer traces).

---

## 5. Asymptotic Exponential Decay Creates a ~140ms Invisible Tail

- **Symptom**: Even with `duration_ms = 200`, animations took `~320–345ms` to finish, delaying deferred target-app activation noticeably.
- **Root Cause**: `1294 * exp(-4.5 * t / 0.20) <= 1.5` takes `300ms+`, spending the final `120–140ms` creeping `8px → 1px`.
- **Required Invariant**:
  - Use a finite-duration `easeOutCubic` timeline (`elapsed / duration`, default `180ms` ≈ 11 frames at 60Hz) that reaches `progress = 1.0` cleanly on schedule while still supporting seamless mid-flight retargeting (`startLogical = currentLogical`, `elapsed = 0`).

---

## 6. `.accessory` (`LSUIElement = true`) Apps Suffer App Nap `CADisplayLink` Jitter

- **Symptom**: Choppy frame drops on 60Hz displays despite sub-millisecond AX writes.
- **Measured Root Cause**:
  - Without a latency-critical activity token, macOS App Nap throttled `NSScreen.displayLink` in our windowless `.accessory` process to **9.9ms–30.6ms** random intervals (skipping VSync frames).
  - With `ProcessInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical])` + `link.targetTimestamp`, intervals locked flat at **16.7ms** every single frame.
- **Required Invariant**:
  - Acquire `.latencyCritical` activity strictly when `DisplayLinkAnimator` starts animating and call `endActivity` immediately when settled (keeps idle CPU at `0.0%`).
  - Step animations using `link.targetTimestamp - lastTargetTimestamp`, never noisy wall-clock `CACurrentMediaTime()`.

---

## 7. Uncoalesced Per-PID Queues Replay Stale Frames in Slow Motion

- **Symptom**: If one app briefly pauses for 50ms, it replays 3–15 obsolete positions one after another after other windows have already finished.
- **Required Invariant**:
  - `AXWindowWriter.executeFrameBatch` must overwrite `pendingByWindow[wid] = job` before waking the PID's serial queue so any briefly busy app drops obsolete intermediate frames and jumps directly to the freshest synchronized frame.

---

## 8. AX `size` vs `position` Write Ordering (WindowServer Clamping)

- **Symptom**: Expanding a centered narrow window (`x=715, w=874`) to full width (`x=0, w=2304`) gets clamped to `2304 - 715 = 1589px` if `setSize` runs before `setPosition`.
- **Required Invariant**:
  - **Expanding** (`target.width > current.width` or `target.height > current.height`): call `setPosition` **before** `setSize`.
  - **Shrinking**: call `setSize` **before** `setPosition`.

---

## 9. Fixed-Width & Minimum-Width macOS Windows (System Settings, Music)

- **Symptom**: Fixed-width windows (`System Settings` locked at `740px`) leave massive empty gaps when allocated a `50%` (`1144px`) or `100%` (`2304px`) slot; min-width windows (`Music` ≥ `980px`) overlap neighbors when given `38.2%` (`874px`). Conversely, if a transient frame (display sleep/wake, narrow virtual display, unissued write on parked/manually-resized window, or unfinished animation batch) gets mislearned as `knownMaxWidth`, `Ctrl+Opt+F` and wider `Ctrl+Opt+R` presets become permanently deadlocked because `resolveWidth` clamps every future request to `<= knownMaxWidth`.
- **Measured Root Cause**:
  - macOS reports `AXSize` as `settable = true` on `System Settings` (because height is resizable) and returns `kAXErrorAttributeUnsupported` (`-25205`) for `AXMinSize` / `AXMaxSize`.
  - During display sleep/reconfiguration (e.g. headless Mac mini fallback `1×1` or portrait remote virtual displays like `540×956`), or when `scheduleSettledConstraintCheck` runs before a slow PID's final `applyFrame` completes (or on a window skipped by `StripAnimationEngine.lastEmittedScreen`), `jobObservedWidths[wid]` is `nil` or transient, falsely poisoning `knownMaxWidth`/`knownMinWidth`.
- **Required Invariant**:
  - Preserve initial app widths by default (`default_width = "app"`).
  - Learn `knownMaxWidth` (refused to grow) and `knownMinWidth` (refused to shrink) **only** when: (a) all final-frame AX writes in the generation completed (`pendingJobsInGeneration == 0`), (b) the window completed a size-verified `applyFrameDetailed` write (`writeObserved != nil` and `sizeVerified == true`), (c) live width stopped moving (`abs(actual.width - writeObserved) <= 2.5`), and (d) eligibility holds via `StripLayoutEngine.canLearnWidthConstraint(kind:placement:usableFrame:)` (never parked windows or narrow displays `< 800px`; `knownMaxWidth` strictly requires focused or fully on-screen placement to avoid edge clamping, while `knownMinWidth` also allows partially-offscreen `.visible` neighbors so apps like Music cannot overlap the focused column).
  - `StripAnimationEngine.step` must track `needsFinalCommit` and always emit a final `isFinal = true` commit for every window that emitted intermediate frames, even when `easeOutCubic` already rounded to exact integer target coordinates on the penultimate tick (otherwise `applyFrameDetailed` and `scheduleSettledConstraintCheck` never run on normal slides or width cycles).
  - Keep learned bounds across `Ctrl+Opt+R/F` presses so fixed-width windows never reopen huge gaps; step `cycleFocusedWidth` by preset index so min-width clamps never break cycling order.
  - Break any stale/poisoned bound automatically via a lightweight off-main-thread `AXWindowWriter.probeWidth` nudge (`12–24px`) whenever an explicit `Ctrl+Opt+R`/`F` request is clamped or an unverified persisted constraint clamps the focused window (zero flicker on genuinely fixed windows like System Settings). Clear learned constraints on display size changes and re-verify after a longer quiet settle window (`0.75s`) once on a normal display (`>= 800px`).

---

## 10. Offscreen `1px` Parking Leaves Windows Stranded on Quit

- **Symptom**: Stopping the daemon while windows are parked at `x = -w + 1` or `x = screenMaxX - 1` leaves apps unreachable outside the display.
- **Required Invariant**:
  - `WindowController.shutdown()` must call `writer.cancelAllAndDrain()` followed by synchronous `rescueAllWindows(synchronous: true)` before exiting.
  - Provide `filmwmctl rescue` for on-demand recovery.

---

## 11. Command Line Tools (No Xcode) & Swift Testing Macros

- **Symptom**: On macOS machines with only Command Line Tools (no full Xcode), `XCTest` fails (`unable to resolve module dependency: 'XCTest'`), and default `swift test` with `import Testing` fails to locate `TestingMacros`.
- **Fix**:
  - Use Swift Testing (`import Testing`) and run via `./scripts/test.sh`, which detects `/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing` and passes `-Xswiftc -plugin-path -Xswiftc ...` automatically.

---

## 12. Ad-Hoc Code Signing Invalidates macOS TCC Accessibility Permission

- **Symptom**: Every rebuild signed with `codesign --sign -` changes the binary's `cdhash`, forcing the user to manually re-toggle Accessibility permission in System Settings.
- **Fix**:
  - Run `./scripts/setup-signing.sh` once to create a local self-signed code-signing identity (`FilmWM Local Dev`) in `login.keychain-db`.
  - `./scripts/bundle.sh` automatically detects and signs with it, pinning the Designated Requirement to the stable certificate leaf hash (`identifier "io.github.filmwm.app" and certificate leaf = H"..."`) so Accessibility permission persists across all future rebuilds.

---

## 13. Tray Apps Returning to `.accessory` / `orderOut` Leave Ghost Columns on `Cmd+W`

- **Symptom**:
  - Summoning a menu-bar / tray app (such as Tauri/Electron apps that switch `.accessory` → `.regular` when showing a window) and pressing `Cmd+W` closes the window visually back to the tray, but FilmWM leaves a full-width blank placeholder column in the strip until an unrelated app happens to emit an AX event seconds later.
- **Measured Root Cause**:
  - Tray apps running as `.accessory` at FilmWM startup or launch were skipped by `attachObserversToRunningApps` / `handleAppLaunched`, so they never received an `AXObserver` even after promoting to `.regular`.
  - On `Cmd+W`, the app does **not** terminate or call `NSApp.hide` (`isHidden` stays `false`), and often calls `NSWindow.orderOut:` (~290–310ms after focus shifts) rather than destroying the `NSWindow` (`CGWindowID` stays alive offscreen while `AXWindows` becomes empty) while switching `activationPolicy` from `.regular` back to `.accessory` (~15ms after focus shifts).
  - Meanwhile, macOS immediately activates the previously focused tiled app, hitting the early-return fast path in `WindowController.handleAppActivated`, which relayouts with the stale column still present and skips `scheduleSync`.
- **Required Invariant**:
  - Whenever a `.regular` app is discovered (`attachObserversToRunningApps`, `handleAppLaunched`, `handleAppActivated`, `syncAllWindows`), call `ensureAppObserved(app)` to attach both an `AXObserver` (including `kAXMainWindowChangedNotification`) and KVO on `NSRunningApplication.activationPolicy`.
  - Trigger an immediate non-deferred `.lifecycle` sync when a managed app's `activationPolicy` leaves `.regular` (and never let overlapping `.event` syncs downgrade `.lifecycle` priority).
  - Always schedule a quiet off-main-thread post-transition reconciliation sync (~360ms+) after `handleAppActivated` fast-path switches and `didDeactivateApplicationNotification` so `.regular`-staying apps that hide via delayed `orderOut` also collapse automatically.
  - Prune inactive/non-`.regular` managed columns via zero-IPC `NSRunningApplication` checks before hotkey focus actions (`perform`) and guard `focusTargetWindow` so FilmWM never activates a hidden tray process.

---

## 14. Unretained `NSRunningApplication` KVO Crashes AppKit (`_hasASN:` `SIGSEGV`)

- **Symptom**:
  - `FilmWM` intermittently crashes with `EXC_BAD_ACCESS` (`SIGSEGV`) on the main thread inside AppKit's `runningApplicationNotificationCallback` → `-[NSConcreteHashTable countByEnumeratingWithState:objects:count:]` → `objc_msgSend(..., "_hasASN:")`, either right after login/startup or seconds after a tray app (e.g. Clash Verge) opens/closes a window.
  - Unified log prints `(AppKit) The object <private> is being deallocated while observers are still registered with it. A crash in the future is likely.` immediately prior to the crash.
- **Measured Root Cause**:
  - Swift's `NSKeyValueObservation` holds only a **weak** reference to the observed object.
  - `NSRunningApplication` instances delivered in `NSWorkspace` notification `userInfo` (e.g. `didActivateApplicationNotification`) or superseded `NSWorkspace.shared.runningApplications` snapshots are transient (`NSRunningApplication(processIdentifier:)` returns distinct objects).
  - Storing only `NSKeyValueObservation` in `policyObservationsByPID` allows the temporary `NSRunningApplication` to deallocate while KVO on `\.activationPolicy` is still registered, leaving a dangling pointer in AppKit's internal LaunchServices notification hash table.
- **Required Invariant**:
  - Always wrap `NSRunningApplication` KVO in `RetainedObservation<NSRunningApplication>`, which strongly retains `target: NSRunningApplication` and guarantees `observation.invalidate()` executes **before** releasing `target` (both on explicit `invalidate()` and in `deinit`).
  - Prune terminated / no-longer-running PIDs from `policyObservationsByPID` and `observersByPID` during `handleAppTerminated`, `handleAppDeactivated`, `ensureAppObserved`, and `syncAllWindows`, and guard `handleAppActivationPolicyChanged` against stale callbacks for already-detached PIDs.
