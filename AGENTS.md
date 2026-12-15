# PaperStrip — Agent Guide

Minimal, zero-dependency, keyboard-first horizontal scrolling window manager for macOS (Swift 6, MIT).

## Quick Navigation (`docs/`)
Read only the file relevant to your task:
- [docs/README.md](docs/README.md) — Documentation map by task/symptom
- [docs/architecture.md](docs/architecture.md) — Target boundaries, threading model, coordinate systems, animation pipeline
- [docs/macos-ax-pitfalls.md](docs/macos-ax-pitfalls.md) — **Read before touching `AXBridge`, `AXWindowWriter`, `DisplayLinkAnimator`, or `WindowController`** (empirically verified macOS 27 / Chromium / WindowServer traps)
- [docs/development.md](docs/development.md) — Build, test (CLT-only), local dev signing, live WindowServer 16ms frame tracing

## Non-Negotiable Design Invariants
1. **Zero external dependencies**: Pure Swift 6 + macOS system frameworks (`AppKit`, `ApplicationServices`, `Carbon`, `CoreGraphics`, `QuartzCore`, `Foundation`). Keep `PaperStripCore` platform-independent and 100% unit-testable.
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

# Build release binaries and sign build/PaperStrip.app
./scripts/bundle.sh
```

## Verification Checklist Before Committing
- Run `./scripts/test.sh` (all Swift Testing suites must pass with 0 warnings).
- Run `./scripts/bundle.sh` and verify `build/PaperStrip.app` signs cleanly.
- If modifying animation or AX write logic, verify with a live 16ms `CGWindowListCopyWindowInfo` trace (see [docs/development.md](docs/development.md)).
- Keep machine-specific paths, monitor names, and personal data out of tracked files.
