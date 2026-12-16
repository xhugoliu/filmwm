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

# 3. Build release binaries and assemble signed build/FilmWM.app
./scripts/bundle.sh

# Verify stable Designated Requirement (should reference certificate leaf, not ad-hoc cdhash)
codesign -dv -r - build/FilmWM.app
```

## Safe Local Restart Loop

Never run two tiling window managers simultaneously.

```bash
CTL="./build/FilmWM.app/Contents/MacOS/filmwmctl"

# Graceful quit (automatically rescues parked windows back on screen)
"$CTL" quit || true

# Launch updated bundle
open ./build/FilmWM.app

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

let ctl = "./build/FilmWM.app/Contents/MacOS/filmwmctl"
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
- Idle CPU returns to `0.0%` once settled (`ps -axo pid,%cpu,rss,comm | grep FilmWM`).

## CI/CD & Releases (GitHub Actions)

### Continuous Integration (`.github/workflows/ci.yml`)
Runs automatically on pushes to `main` and all pull requests on `macos-26` (Apple Silicon `arm64`):
- Verifies repository invariants (zero external SwiftPM dependencies, no hardcoded `/Users/` paths outside `Tests/`).
- Runs `./scripts/test.sh -Xswiftc -warnings-as-errors` (Swift Testing suite, 0 warnings).
- Builds and signs `build/FilmWM.app` via `./scripts/bundle.sh` (ad-hoc, inside-out signing).
- Runs bundle integrity and headless CLI smoke tests (`plutil -lint`, `codesign --verify --deep --strict`, `FilmWM --version`, `filmwmctl version`, `--check-config config.example.toml`, `--print-default-config`).
- Verifies release `.zip` / `.dmg` / `SHA256SUMS.txt` packaging (`./scripts/package-release.sh`) and Homebrew Cask Ruby syntax (`./scripts/render-homebrew-cask.sh`).

### Cutting a Release (`.github/workflows/release.yml`)
1. Update `FilmWMPaths.appVersion` in `Sources/FilmWMCore/Config.swift` (single source of truth; `scripts/bundle.sh` reads this automatically) and commit to `main`.
2. Push a matching semantic version tag:
   ```bash
   git tag v1.0.0
   git push origin v1.0.0
   ```
   (Tags containing `-alpha`, `-beta`, or `-rc` are automatically marked as GitHub Pre-releases and skip Homebrew Cask updates. You can also trigger `Release` manually via `workflow_dispatch` for a dry-run without publishing.)
3. The workflow uploads `FilmWM-vX.Y.Z-arm64.dmg`, `FilmWM-vX.Y.Z-arm64.zip`, and `SHA256SUMS.txt` to GitHub Releases.

To test release packaging locally:
```bash
./scripts/bundle.sh
./scripts/package-release.sh
```

### Optional: Apple Developer ID Signing & Notarization
Without extra configuration, releases ship **ad-hoc signed** (`codesign --sign -`). To automatically upgrade releases to Developer ID signing + Apple notarization (eliminating Gatekeeper prompts and preserving TCC Accessibility permission across upgrades), add these Repository Secrets:

| Secret | Required For | Description |
| --- | --- | --- |
| `APPLE_CERTIFICATE_P12_BASE64` | Signing | Base64-encoded Developer ID Application `.p12` certificate |
| `APPLE_CERTIFICATE_PASSWORD` | Signing | Export password for the `.p12` file |
| `APPLE_SIGNING_IDENTITY` | Optional | Explicit `Developer ID Application: ...` name (auto-detected from `.p12` if omitted) |
| `APPLE_NOTARY_KEY_BASE64` | Notarization | Base64-encoded App Store Connect API key (`AuthKey_XXXXXXXXXX.p8`) |
| `APPLE_NOTARY_KEY_ID` | Notarization | App Store Connect API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | Notarization | App Store Connect Issuer UUID |

### Optional: Automatic Homebrew Cask Publishing
On every stable (non-prerelease) GitHub Release, the `homebrew-cask` job renders `Casks/filmwm.rb` via `scripts/render-homebrew-cask.sh` and pushes it to your tap repository when both settings below are present (otherwise the job skips cleanly):

| Type | Name | Example / Description |
| --- | --- | --- |
| Repository Variable | `HOMEBREW_TAP_REPO` | `owner/homebrew-tap` |
| Repository Secret | `HOMEBREW_TAP_TOKEN` | Fine-grained PAT with `Contents: Read and write` on the tap repository |
