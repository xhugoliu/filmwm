# FilmWM — Agent Guide

Minimal, zero-dependency, keyboard-first horizontal filmstrip scrolling window manager for macOS (Swift 6, MIT).

## Quick Navigation (`docs/`)
Read only the file relevant to your task:
- [docs/README.md](docs/README.md) — Documentation map by task/symptom
- [docs/architecture.md](docs/architecture.md) — Target boundaries, threading model, coordinate systems, animation pipeline
- [docs/macos-ax-pitfalls.md](docs/macos-ax-pitfalls.md) — **Read before touching `AXBridge`, `AXWindowWriter`, `DisplayLinkAnimator`, or `WindowController`** (empirically verified macOS 27 / Chromium / WindowServer traps)
- [docs/development.md](docs/development.md) — Build, test (CLT-only), local dev signing, live WindowServer 16ms frame tracing

## Non-Negotiable Design Invariants
1. **Zero external dependencies**: Pure Swift 6 + macOS system frameworks (`AppKit`, `ApplicationServices`, `Carbon`, `CoreGraphics`, `QuartzCore`, `Foundation`). Keep `FilmWMCore` platform-independent and 100% unit-testable.
2. **Clean-room MIT**: Never copy GPL/copyleft window manager source code.
3. **Zero UI chrome**: `LSUIElement = true` / `.accessory` only — no Dock icon, no menu bar icon, no custom top bar, no borders.
4. **Always center focused column**: Never switch to whole-strip centering when 1–2 windows fit on screen.
5. **Never block `@MainActor` with AX IPC**: All multi-app window enumeration and settled-frame readbacks must run off the main thread (`syncQueue` / per-PID queues).
6. **Rescue on quit**: `WindowController.shutdown()` must synchronously return parked offscreen windows inside `usableFrame` before exiting.
7. **Minimal hotkeys only**: Register only hotkeys explicitly configured in `config.toml` via Carbon `RegisterEventHotKey` (no `CGEventTap`).

## Standard Commands
```bash
# Run unit tests (works with Command Line Tools alone, no Xcode needed)
./scripts/test.sh

# First-time local dev signing cert (preserves macOS Accessibility trust across rebuilds)
./scripts/setup-signing.sh

# Build release binaries and sign build/FilmWM.app
./scripts/bundle.sh
```

## Automatic Versioning (SemVer)
After substantive code changes, automatically bump `FilmWMPaths.appVersion` in `Sources/FilmWMCore/Config.swift` (single source of truth; `scripts/bundle.sh` and `.github/workflows/release.yml` read it automatically) without waiting for the user to ask:
- **PATCH (`x.y.Z` +1)**: Bug fixes, AX/animation stability fixes, performance tweaks, or internal refactors with no new user-facing features.
- **MINOR (`x.Y.0` +1, `Z` → `0`)**: Backward-compatible features, new `config.toml` keys, new CLI subcommands, or new hotkey actions.
- **MAJOR (`X.0.0` +1, `Y`/`Z` → `0`)**: Breaking config, CLI, IPC, or behavioral changes — **ask the user to confirm before bumping `MAJOR`**.
- **No bump**: Docs-only (`README.md`, `AGENTS.md`, `docs/`), comments, formatting, or test-only changes.
- **Deduplicate against latest Git tag**: Compare against `git describe --tags --abbrev=0` (`vX.Y.Z`). If `appVersion` is already ahead of the latest tag (unreleased commits in progress), do **not** increment again for the same or lower change level; if a later change raises the severity (e.g., `PATCH` → `MINOR`), recompute from the latest tag instead of stacking.
- **Tagging, releasing & reporting**: Whenever `appVersion` is bumped and pushed to `main`, also create and push the matching `v<appVersion>` Git tag (`git tag vX.Y.Z && git push origin vX.Y.Z`) to trigger the `Release` CD workflow (unless the user explicitly asks to skip releasing/tagging, or commits stay local/unpushed). Whenever `appVersion` changes, report `Version: v<old> -> v<new> (<level>: <reason>)` in your final response.

## Verification Checklist Before Committing
- Run `./scripts/test.sh` (all Swift Testing suites must pass with 0 warnings).
- Run `./scripts/bundle.sh` and verify `build/FilmWM.app` signs cleanly.
- Verify `FilmWMPaths.appVersion` follows the Automatic Versioning rules above (and tag & push `v<appVersion>` whenever pushing a version bump to `main`).
- If modifying animation or AX write logic, verify with a live 16ms `CGWindowListCopyWindowInfo` trace (see [docs/development.md](docs/development.md)).
- Keep machine-specific paths, monitor names, and personal data out of tracked files.
