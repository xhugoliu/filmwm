<p align="center">
  <img src="./Assets/AppIcon.png" alt="FilmWM Icon" width="112" height="112" />
</p>

# FilmWM

A clean-room, zero-dependency, keyboard-first horizontal filmstrip scrolling window manager for macOS — inspired by GNOME PaperWM and Niri, built in pure Swift.

- **License**: [MIT](./LICENSE)
- **Zero external dependencies**: Pure Swift 6 + macOS system frameworks (`AppKit`, `ApplicationServices`, `Carbon`, `CoreGraphics`)
- **Zero UI chrome**: No Dock icon, no menu bar icon, no custom top bar, no borders, no overview, no embedded terminal

<p align="center">
  <img src="./Assets/demo.gif" alt="FilmWM demo showing focus switching, infinite loop wrap-around, column reordering, golden-ratio width cycling, and full-width toggle" width="840" />
</p>

## Features

- **Single horizontal scrolling strip**:
  - Focused window is **always strictly centered** (even with 1 or 2 windows on screen).
  - Configurable inner gap (default `16px`) and outer margins (default `0px`).
  - Native infinite loop wrap-around when cycling focus or moving columns.
  - Preserves each app's initial window width (`default_width = "app"`) and learns settled min/max width bounds for fixed-width macOS windows (e.g., System Settings, Music) so adjacent gaps stay symmetrical.
  - Cycles through golden-ratio width presets (`0.38195`, `0.5`, `0.61804`) and full-width toggle (restoring previous width).
  - Offscreen windows park cleanly with a `1px` sliver inside screen borders and are automatically rescued back on screen upon daemon quit.
  - Persists strip ordering, column widths, learned constraints, and focus across FilmWM restarts (and remembers departed slots so restarted or unhidden apps return to their original strip positions).
- **VSync-locked rigid-strip transitions**: Smooth finite-duration `easeOutCubic` transitions (`180ms` default) driven by AppKit `CADisplayLink` with zero idle CPU, keeping all visible windows pixel-locked at exact `gap` spacing on every frame (can be toggled off via `animation.enabled = false`).
- **Minimal global hotkeys**: Uses `Carbon RegisterEventHotKey` for only the 6 keys you configure (no `CGEventTap`, no Input Monitoring permission needed, zero interception of other shortcuts).
- **Hot-reloading TOML config**: Edit `~/.config/filmwm/config.toml` and save to apply immediately (built-in lightweight TOML parser, no external libraries).
- **Per-App isolated async Accessibility writes & off-main-thread sync**: Parallel window enumeration keeps `@MainActor` free of AX stalls, and coalesced per-PID queues prevent slow apps from blocking other windows.
- **Tiny CLI (`filmwmctl`)**: Inspect state, focused window bundle ID, manage floating exceptions, rescue offscreen windows, reload config, or trigger actions over a local Unix domain socket.

## Default Hotkeys

| Action | Default Hotkey |
| --- | --- |
| Focus left | `Control+Option+B` |
| Focus right | `Control+Option+N` |
| Move column left | `Control+Option+V` |
| Move column right | `Control+Option+M` |
| Cycle width (`0.382` / `0.5` / `0.618`) | `Control+Option+R` |
| Toggle full width | `Control+Option+F` |

## Install

> **Note**: Do not run two tiling window managers at the same time (quit any existing window manager before launching FilmWM).

### Homebrew (Recommended, Apple Silicon)

```bash
brew tap xhugoliu/tap
brew trust xhugoliu/tap
brew install --cask --no-quarantine xhugoliu/tap/filmwm
```

This installs `/Applications/FilmWM.app` and automatically links `filmwmctl` into `/opt/homebrew/bin/filmwmctl`. To upgrade later: `brew upgrade --cask filmwm`.

### GitHub Releases (DMG / ZIP)

Download `FilmWM-v*-arm64.dmg` (or `.zip`) from [GitHub Releases](https://github.com/xhugoliu/filmwm/releases/latest), drag `FilmWM.app` into `/Applications`, and run:

```bash
# Optional CLI symlink
ln -sf /Applications/FilmWM.app/Contents/MacOS/filmwmctl /opt/homebrew/bin/filmwmctl

# Remove Gatekeeper quarantine for ad-hoc signed releases
xattr -dr com.apple.quarantine /Applications/FilmWM.app
```

### Build from Source (Swift Command Line Tools only — no Xcode required)

```bash
# Run unit tests (works with Command Line Tools alone, no Xcode needed)
./scripts/test.sh

# Optional (recommended for local dev): create a self-signed code-signing cert once
# so macOS Accessibility permission persists across rebuilds
./scripts/setup-signing.sh

# Build release binaries and assemble build/FilmWM.app
./scripts/bundle.sh

# Install locally
cp -R build/FilmWM.app /Applications/FilmWM.app
ln -sf /Applications/FilmWM.app/Contents/MacOS/filmwmctl /opt/homebrew/bin/filmwmctl
```

### First Launch

```bash
# Optional: copy starter config (otherwise generated automatically on first run)
mkdir -p ~/.config/filmwm
cp config.example.toml ~/.config/filmwm/config.toml

# Launch FilmWM and grant Accessibility permission when prompted
open /Applications/FilmWM.app
```

Grant Accessibility permission in **System Settings → Privacy & Security → Accessibility** for `FilmWM.app`.

## CLI Usage (`filmwmctl`)

```bash
filmwmctl ping
filmwmctl status
filmwmctl status --json
filmwmctl focused
filmwmctl rules
filmwmctl float com.apple.calculator
filmwmctl unfloat com.apple.calculator
filmwmctl reload
filmwmctl action focus_right
filmwmctl rescue
filmwmctl quit
```

## Architecture & Docs

- [AGENTS.md](./AGENTS.md) — Concise AI coding agent entry point & repository invariants
- [docs/architecture.md](./docs/architecture.md) — Module map, threading model, coordinate systems, and animation pipeline
- [docs/macos-ax-pitfalls.md](./docs/macos-ax-pitfalls.md) — Empirically verified macOS 27 Accessibility, Electron, and WindowServer pitfalls
- [docs/development.md](./docs/development.md) — Local build, testing without Xcode, dev code signing, and 16ms WindowServer frame tracing

Source layout:
- `Sources/FilmWMCore/` — Platform-independent pure Swift core (`MinimalTOMLParser`, `FilmWMConfig`, `HotkeySpec`, `RuleEngine`, `StripState`, `StripLayoutEngine`, `StripSessionMemory`, `StripAnimationEngine`, `IPCProtocol`), covered by unit tests in `Tests/FilmWMCoreTests/`.
- `Sources/FilmWM/` — Headless macOS daemon (`AXBridge`, `AXWindowWriter`, `DisplayLinkAnimator`, `HotkeyManager`, `ConfigWatcher`, `StateStore`, `IPCServer`, `WindowController`).
- `Sources/FilmWMCLI/` — Lightweight Unix socket client (`filmwmctl`).
- `Assets/`, `scripts/generate-icon.swift`, & `scripts/generate-demo.sh` — Pure CoreGraphics macOS `AppIcon.icns` generator, README demo GIF generator (`scripts/generate-demo.swift`), and visual assets.
