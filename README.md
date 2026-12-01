# SpaceSnap

**Ultra-fast, sub-1MB native macOS multi-Space workspace snapshot & window snapping engine written in Rust.**

[![License: MIT](https://img.shields.io/badge/License-MIT-emerald.svg)](./LICENSE)
[![Platform: macOS 13+](https://img.shields.io/badge/macOS-13%2B%20(Universal)-0071E3.svg)](https://github.com/Amosqiang/spacesnap/releases)
[![Built with Rust](https://img.shields.io/badge/Built%20with-Rust-F74C00.svg)](https://www.rust-lang.org/)

[中文文档 (Chinese Guide)](#中文文档)

---

## Why SpaceSnap?

Window tilers (Rectangle, Magnet) only resize **one window at a time** — they cannot save your multi-Space workspace state, close stray Finder clutter, or switch your entire Mac from *"Coding & Design"* to *"Paper Research"* in one keystroke.

**SpaceSnap** is a standalone, zero-WebView native macOS agent (`LSUIElement`) built in Rust with direct in-process `SkyLight` & multi-threaded `AXUIElement` IPC:

- **Tiny & Instant**: `< 1 MB` native binary, `~10 MB` idle RAM, `0.0%` idle CPU, zero Hammerspoon/Lua/Electron bloat.
- **1-Key Multi-Space Snapshots**: Arrange your windows across multiple macOS Spaces once, press `⌃⌥⌘S` (or `⌃⌥⌘W` → `save <name>`), and recall the entire setup in **`~80–200 ms`** with `⌃⌥⌘1..9`.
- **Parallel Window Placement + Auto-Cleanup**: Restores all app windows concurrently across threads, automatically closes stray Finder windows, and quits (or hides) unrelated apps.
- **Native Frosted Glass Command Palette (`⌃⌥⌘W`)**: Built directly on AppKit `NSPanel` + `NSVisualEffectView` (`< 1 ms` wakeup) with fuzzy search, real app icons, `↩` Switch, `⌘↩` Overwrite (with rolling backups), and `⌥↩` Delete.
- **Built-in 0ms Window Tiler + Left-Option Space Switcher**:
  - Replaces standalone window tilers (`⌥⌘←/→/↑/↓/↩`, `⌃⌘T` 1/3 toggle, `⌃⌘Y` 2/3 toggle, multi-monitor wrap).
  - `Left Option + 1..6` switches macOS Desktops instantly while leaving **Right Option completely untouched** (safe for voice-input hotkeys & special characters).
- **100% Invisible by Default**: `0` Dock icons, `0` Cmd+Tab clutter, `0` Menu Bar icons (toggleable anytime by typing `icon` in `⌃⌥⌘W`).

---

## Install

### Option 1: Homebrew (Recommended)

```bash
brew install --cask Amosqiang/tap/spacesnap
```

This installs both **`SpaceSnap.app`** in `/Applications` and the **`spacesnap`** CLI in your `PATH`, and automatically clears Gatekeeper quarantine flags.

### Option 2: Download `.dmg` / `.zip`

Download the latest **`SpaceSnap-v*-universal.dmg`** from [**GitHub Releases**](https://github.com/Amosqiang/spacesnap/releases), drag **`SpaceSnap.app`** to `/Applications`, and launch it.

> If macOS shows an unverified developer prompt on manual `.dmg` download, run once:
> ```bash
> xattr -cr /Applications/SpaceSnap.app
> ```

### First-Launch Permission (One Time Only)

Open **System Settings → Privacy & Security → Accessibility** and enable **SpaceSnap**.

---

## Default Shortcuts

| Shortcut | Action |
| :--- | :--- |
| **`⌃ ⌥ ⌘ W`** | Open native frosted-glass **Workspace Command Palette** |
| **`⌃ ⌥ ⌘ S`** | Preview & save/overwrite current multi-Space workspace |
| **`⌃ ⌥ ⌘ 1..9`** | 1-key switch to workspace slot `1..9` + auto-clean clutter |
| **`⌃ ⌥ ⌘ R`** | Hot-reload `~/.config/spacesnap/config.toml` |
| **`Left Option + 1..6`** | Switch to Desktop `1..6` (Right Option untouched) |
| **`⌥ ⌘ ← / → / ↑ / ↓`** | Snap focused window Left / Right / Top / Bottom `50%` (repeat `←/→` wraps displays) |
| **`⌥ ⌘ ↩`** | Maximize focused window (`100%`) |
| **`⌃ ⌘ T`** / **`⌃ ⌘ Y`** | Toggle Left/Right `1/3` / Toggle Left/Right `2/3` |

---

## CLI & Automation (`spacesnap` + `spacesnap://`)

`SpaceSnap` ships a dual-mode binary that also works from Terminal, Raycast, Alfred, or Apple Shortcuts:

```bash
spacesnap doctor              # Check Accessibility, SkyLight bridge, and active Spaces
spacesnap list                # List saved workspaces & assigned hotkeys
spacesnap capture-preview     # Preview live windows across all Spaces (read-only)
spacesnap save Focus          # Capture & save workspace "Focus"
spacesnap restore Focus       # Restore workspace by name or slot (e.g. `spacesnap restore 1`)
spacesnap delete Focus        # Delete a saved workspace
spacesnap palette             # Summon the ⌃⌥⌘W search palette
spacesnap reload              # Reload config.toml

# URL Scheme triggers:
open -g "spacesnap://palette"
open -g "spacesnap://restore?name=Base"
open -g "spacesnap://save?name=Focus"
```

---

## Configuration

All settings live in a single human-readable file at **`~/.config/spacesnap/config.toml`** (auto-created on first launch; rolling layout backups are stored in `~/.config/spacesnap/backups/`):

```toml
show_menu_icon = false          # true = show status bar icon; false = 100% stealth
auto_launch = true              # start automatically at login
other_apps_action = "quit"      # "quit" | "hide" | "none"
close_finder_on_restore = true  # auto-close stray Finder windows
left_opt_space_count = 6        # Left Option + 1..6 Space switch
enable_window_snap = true       # built-in window tiler
keep_alive_apps = ["io.github.clash-verge-ninja.clash-verge-ninja"]
```

---

<a id="中文文档"></a>

## 中文文档

**SpaceSnap** 是用 **Rust + 原生 AppKit/SkyLight C 桥接** 从零打造的极速 macOS 多桌面工作区快照与分屏应用——彻底告别 50MB+ 的外部脚本平台与子进程开销：

- **极致轻量极速**：核心二进制 **不到 1 MB**，常驻内存约 `10 MB`，空闲 CPU `0.0%`；进程内直调 `SkyLight` 跨桌面接口 + 多线程并发 `AXUIElement` 排窗，已打开软件 **`80～200ms` 瞬间归位**。
- **真正零打扰**：默认 `LSUIElement` 隐形运行（Dock 0 图标、Cmd+Tab 0 图标、顶部菜单栏 0 图标；在 `⌃⌥⌘W` 输入 `icon` 可随时开关菜单栏图标）。
- **内置毛玻璃搜索面板（`⌃⌥⌘W`）**：零 WebView，`< 1ms` 瞬开；支持模糊搜索、`↩` 切换、`⌘↩` 覆盖保存（自动备份最近 10 份）、`⌥↩` 删除，或直接输入 `save 名字` 一步新建快照。
- **内置分屏 + 左 Option 秒切桌面**：自带上下左右半屏、最大化、1/3 与 2/3 分屏（可直接卸载第三方分屏软件）；支持 **左 `Option + 1..6`** 秒切桌面且绝不拦截右 `Option` 语音输入键。

### 一键安装（Homebrew）

```bash
brew install --cask Amosqiang/tap/spacesnap
```

安装后打开 **系统设置 → 隐私与安全性 → 辅助功能**，开启 **SpaceSnap** 即可使用（无需额外授予 Finder AppleScript 自动化权限）。

---

## Build from Source

```bash
git clone https://github.com/Amosqiang/spacesnap.git
cd spacesnap
cargo test
cargo build --release
bash scripts/package.sh 0.1.0 arm64 target/release/spacesnap
```

## License

[MIT](./LICENSE) © Amosqiang
