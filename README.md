<a id="zh"></a>

<p align="center">
  <img src="./Assets/AppIcon.png" width="88" height="88" alt="FilmWM" />
</p>

<h1 align="center">FilmWM</h1>

<p align="center">
  纯 Swift 从零编写的 macOS <strong>水平胶片滚动窗口管理器</strong><br />
  <sub>当前窗口严格居中 · 无限循环卷绕 · 黄金比例列宽 · VSync 刚体动画 · 零外部依赖与零界面冗余</sub>
</p>

<p align="center">
  <strong>简体中文</strong> · <a href="#en">English</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  <code>macOS 14+</code> · <code>Swift 6</code> · <code>Zero-Dep</code> · <code>MIT</code>
</p>

---

一款纯 Swift 从零编写、零外部依赖、键盘优先的 macOS 水平胶片滚动窗口管理器——灵感源自 GNOME PaperWM 与 Niri。

- **开源协议**：[MIT](./LICENSE)
- **零外部依赖**：纯 Swift 6 + macOS 系统框架（`AppKit`、`ApplicationServices`、`Carbon`、`CoreGraphics`）
- **零界面冗余**：无 Dock 图标、无菜单栏图标、无自定义顶栏、无边框、无概览视图、无内置终端

<p align="center">
  <img src="./Assets/demo.gif" alt="FilmWM 演示：焦点切换、无限循环卷绕、列重排、黄金比例宽度循环与全宽切换" width="840" />
</p>

## 核心特性

- **单条水平滚动胶片带**：
  - 当前聚焦窗口**始终严格居中**（即使屏幕上只有 1 或 2 个窗口）。
  - 支持自定义窗口间距（默认 `16px`）与外边距（默认 `0px`）。
  - 切换焦点或移动列时支持原生无限循环卷绕（wrap-around）。
  - 保留每个应用的初始窗口宽度（`default_width = "app"`），并自动学习固定宽度 macOS 窗口（如系统设置、音乐）的最小/最大宽度边界，使相邻间距保持对称。
  - 支持在黄金比例宽度预设（`0.38195`、`0.5`、`0.61804`）之间循环切换，以及全宽开关（并记忆恢复先前的宽度）。
  - 移出屏幕的窗口会干净地停靠在屏幕边缘并保留 `1px` 细缝；守护进程退出时自动将所有屏外窗口归位回屏内。
  - 跨 FilmWM 重启持久化胶片带排序、列宽、已学习的宽度约束和焦点状态（并记住离开应用的槽位，应用重启或取消隐藏后回到原位置）。
- **VSync 锁定的刚体胶片过渡动画**：基于 AppKit `CADisplayLink` 驱动的有限时长 `easeOutCubic` 过渡（默认 `180ms`），空闲时零 CPU 占用，每一帧都将可见窗口严格按像素锁定在精确 `gap` 间距（可通过 `animation.enabled = false` 关闭）。
- **极简全局热键**：仅通过 `Carbon RegisterEventHotKey` 注册配置中的 6 个热键（无需 `CGEventTap`、无需「输入监控」权限，绝不拦截其他快捷键）。
- **热重载 TOML 配置**：编辑并保存 `~/.config/filmwm/config.toml` 即时生效（内置轻量级 TOML 解析器，无第三方库）。
- **按应用隔离的异步辅助功能写入与主线程外同步**：并行枚举窗口避免 `@MainActor` 被 AX 卡死，按 PID 合并队列防止慢响应应用阻塞其他窗口。
- **轻量级 CLI（`filmwmctl`）**：通过本地 Unix domain socket 查询状态、获取当前聚焦窗口 Bundle ID、管理浮动例外、解救屏外窗口、重载配置或触发动作。

## 默认快捷键

| 动作 | 默认快捷键 |
| --- | --- |
| 焦点左移 | `Control+Option+B` |
| 焦点右移 | `Control+Option+N` |
| 当前列左移 | `Control+Option+V` |
| 当前列右移 | `Control+Option+M` |
| 循环切换宽度（`0.382` / `0.5` / `0.618`） | `Control+Option+R` |
| 切换全宽 | `Control+Option+F` |

## 安装

> **注意**：请勿同时运行两个平铺式窗口管理器（启动 FilmWM 前请先退出已有的窗口管理器）。

### Homebrew（推荐，Apple Silicon）

```bash
brew tap xhugoliu/tap
brew trust xhugoliu/tap
brew install --cask --no-quarantine xhugoliu/tap/filmwm
```

该命令会安装 `/Applications/FilmWM.app` 并自动将 `filmwmctl` 软链接到 `/opt/homebrew/bin/filmwmctl`。后续升级可执行 `brew upgrade --cask filmwm`。

### GitHub Releases（DMG / ZIP）

从 [GitHub Releases](https://github.com/xhugoliu/filmwm/releases/latest) 下载 `FilmWM-v*-arm64.dmg`（或 `.zip`），将 `FilmWM.app` 拖入 `/Applications`，并执行：

```bash
# 可选：创建 CLI 软链接
ln -sf /Applications/FilmWM.app/Contents/MacOS/filmwmctl /opt/homebrew/bin/filmwmctl

# 清除 ad-hoc 签名版本的 Gatekeeper 隔离属性
xattr -dr com.apple.quarantine /Applications/FilmWM.app
```

### 从源码构建（仅需 Swift Command Line Tools，无需 Xcode）

```bash
# 运行单元测试（仅 Command Line Tools 即可，无需 Xcode）
./scripts/test.sh

# 可选（推荐本地开发使用）：创建一次自签名代码证书
# 使 macOS 辅助功能权限在重新构建后继续保留
./scripts/setup-signing.sh

# 构建 release 二进制并组装 build/FilmWM.app
./scripts/bundle.sh

# 安装到本机
cp -R build/FilmWM.app /Applications/FilmWM.app
ln -sf /Applications/FilmWM.app/Contents/MacOS/filmwmctl /opt/homebrew/bin/filmwmctl
```

### 首次启动

```bash
# 可选：复制初始配置（否则首次运行时会自动生成）
mkdir -p ~/.config/filmwm
cp config.example.toml ~/.config/filmwm/config.toml

# 启动 FilmWM，并在弹窗提示时授予「辅助功能」权限
open /Applications/FilmWM.app
```

请在 **系统设置 → 隐私与安全性 → 辅助功能** 中为 `FilmWM.app` 授予权限。

## CLI 用法（`filmwmctl`）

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

## 架构与文档

- [AGENTS.md](./AGENTS.md) — AI 编程智能体精简入口与仓库级不变量
- [docs/architecture.md](./docs/architecture.md) — 模块地图、线程模型、坐标系与动画管线
- [docs/macos-ax-pitfalls.md](./docs/macos-ax-pitfalls.md) — 实机验证的 macOS 27 Accessibility、Electron 与 WindowServer 踩坑记录
- [docs/development.md](./docs/development.md) — 本地构建、无 Xcode 测试、开发签名与 16ms WindowServer 帧追踪

源码布局：
- `Sources/FilmWMCore/` — 平台无关的纯 Swift 核心（`MinimalTOMLParser`、`FilmWMConfig`、`HotkeySpec`、`RuleEngine`、`StripState`、`StripLayoutEngine`、`StripSessionMemory`、`StripAnimationEngine`、`IPCProtocol`），由 `Tests/FilmWMCoreTests/` 中的单元测试覆盖。
- `Sources/FilmWM/` — 无界面 macOS 守护进程（`AXBridge`、`AXWindowWriter`、`DisplayLinkAnimator`、`HotkeyManager`、`ConfigWatcher`、`StateStore`、`IPCServer`、`WindowController`）。
- `Sources/FilmWMCLI/` — 轻量级 Unix socket 客户端（`filmwmctl`）。
- `Assets/`、`scripts/generate-icon.swift` 与 `scripts/generate-demo.sh` — 纯 CoreGraphics macOS `AppIcon.icns` 生成器、README 演示 GIF 生成器（`scripts/generate-demo.swift`）与视觉素材。

## 许可证

[MIT](./LICENSE)

---

<a id="en"></a>

<p align="center">
  <img src="./Assets/AppIcon.png" width="88" height="88" alt="FilmWM" />
</p>

<h1 align="center">FilmWM</h1>

<p align="center">
  Clean-room, keyboard-first <strong>horizontal filmstrip window manager</strong> for macOS<br />
  <sub>Always-Centered Focus · Infinite Wrap-Around · Golden-Ratio Widths · VSync Rigid Motion · Zero Dependencies</sub>
</p>

<p align="center">
  <a href="#zh">简体中文</a> · <strong>English</strong>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  <code>macOS 14+</code> · <code>Swift 6</code> · <code>Zero-Dep</code> · <code>MIT</code>
</p>

---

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

## License

[MIT](./LICENSE)
