# Development & Verification Guide

## Prerequisites

- Apple Silicon Mac running macOS 14+
- Swift 6+ toolchain (Apple Command Line Tools alone is sufficient; full Xcode is not required)

## Build, Test, and Sign Locally

```bash
# 1. Run pure-Swift core unit tests (Swift Testing, CLT-compatible)
./scripts/test.sh

# 2. One-time local self-signed dev certificate (keeps TCC Accessibility trust across rebuilds)
./scripts/setup-signing.sh

# 3. Build release binaries and assemble signed build/PaperStrip.app
./scripts/bundle.sh

# Verify stable Designated Requirement (should reference certificate leaf, not ad-hoc cdhash)
codesign -dv -r - build/PaperStrip.app
```

## Safe Local Restart Loop

Never run two tiling window managers simultaneously.

```bash
CTL="./build/PaperStrip.app/Contents/MacOS/paperstripctl"

# Graceful quit (automatically rescues parked windows back on screen)
"$CTL" quit || true

# Launch updated bundle
open ./build/PaperStrip.app

# Verify IPC, Accessibility trust, display geometry, and window alignment
"$CTL" status
```

## Verifying Animation Sync (Ground-Truth 16ms WindowServer Trace)

When modifying `LayoutAnimator.swift`, `DisplayLinkAnimator.swift`, `AXBridge.swift`, or `AXWindowWriter.swift`, do **not** trust internal target coordinates alone — sample the actual macOS WindowServer composited bounds every `16ms` via `CGWindowListCopyWindowInfo`:

```bash
swift -e '
import CoreGraphics
import Foundation

func snap() -> [(String, Int, Int)] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.compactMap { w in
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let owner = w[kCGWindowOwnerName as String] as? String,
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let x = b["X"] as? Double, let width = b["Width"] as? Double,
              width >= 200
        else { return nil }
        return (owner, Int(x.rounded()), Int(width.rounded()))
    }.sorted { $0.1 < $1.1 }
}

let ctl = "./build/PaperStrip.app/Contents/MacOS/paperstripctl"
let t0 = CFAbsoluteTimeGetCurrent()
let p = Process(); p.executableURL = URL(fileURLWithPath: ctl); p.arguments = ["action", "focus_right"]
try p.run()
for _ in 0..<14 {
    usleep(16_000)
    let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    print(String(format: "t=%3dms: %@", ms, snap().map { "\($0.0):\($0.1)..\($0.1+$0.2)" }.joined(separator: " | ")))
}
p.waitUntilExit()
'
```

### What "Good" Looks Like
- Motion starts by the first VSync tick (`t ≈ 20–45ms`), never after a `150ms` dead pause.
- Adjacent visible windows maintain `next.x - prev.maxX == gap` (e.g. `16px`) across every sampled frame.
- Animation settles cleanly near `duration_ms` (`~180–210ms`) with no trailing drift.
- Idle CPU returns to `0.0%` once settled (`ps -axo pid,%cpu,rss,comm | grep PaperStrip`).
