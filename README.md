# Spacemux — tmux for macOS Desktops

> **Save, detach, and millisecond-attach your entire multi-Space macOS desktop — with exact window Z-order, native Settings & Shortcut Recorder, 0ms window snapping, Left-Option Space switching, Quick Launch (`⌥⌘W` Finder / `⌘L` App Library), EventKit Reminders (`⌥⌘R`), and AI-native CLI (`spacemux ai`).**
>
> **macOS 桌面版 tmux**：纯 Rust + 原生 AppKit / SkyLight / EventKit 打造的极速桌面会话引擎，单文件 ~1 MB，常驻物理内存仅 ~9 MB，彻底替代 Hammerspoon + Rectangle + Alfred 常用热键。

🌐 **Official Website / 官网主页**: **[https://amosqiang.github.io/spacemux/](https://amosqiang.github.io/spacemux/)**

---

## Install via Homebrew (Recommended)

```bash
brew install --cask Amosqiang/tap/spacemux
```

Or download the Universal (`Apple Silicon + Intel`) `.dmg` directly from [GitHub Releases](https://github.com/Amosqiang/spacemux/releases/latest).

Launch once:
```bash
open -a Spacemux
```

---

## Key Features

- **Exact Multi-Space Session Snapshots & Z-Order Restore**:
  - Captures every window across all displays & Spaces along with its **exact WindowServer front-to-back stacking order (`zIndex`)**.
  - When restoring (even if 3 maximized apps overlap on Space 3), parallel per-PID resizing + deterministic bottom-to-top stacking ensures the exact same top app stays on top on both the current Space and background Spaces.
- **Native Menu Bar + 4-Tab Settings (`中文` / `English` Switch) & Shortcut Recorder**:
  - Pure Chinese or pure English UI switchable in 1 click from the Menu Bar or Settings (zero mixed bilingual clutter).
  - Dedicated **Sessions / 会话管理** tab in Settings to inspect, attach, or delete saved desktop sessions with 1 click.
  - Clean macOS Menu Bar icon (with `Launch at Login`, `Delete Session` submenu, `Hide Menu Bar Icon`, and `Settings & Shortcuts…`).
  - Reopening `Spacemux.app` anytime opens the Settings window even if you hid the menu bar icon.
  - High-contrast dark HUD Session Palette (`⌃⌥⌘W`) with `⌘⌫` / `⌥↩` keyboard delete, inline row `Delete` buttons, and `⌃⌥⌘D` dedicated Delete Session shortcut.
- **Quick Launch (`⌥⌘W` Finder + `⌘L` App Library + Custom Apps/Folders)**:
  - `⌥⌘W`: Opens/focuses Finder (`~/Downloads`) right on your **current Space** without jumping you away to another Space.
  - `⌘L`: Toggles macOS native **App Library** (`/System/Applications/Apps.app`, auto-fallback `Launchpad.app`).
  - Add unlimited custom App / Folder / URL hotkeys visually in Settings.
- **Native EventKit Quick Reminders (`⌥⌘R` or `r <text>`)**:
  - Type `r 明天下午3点开会 #工作`, `r 30分钟后关火`, or `r call Bob tomorrow 9am` right in the frosted-glass palette.
  - Writes directly to Apple Reminders via `EKEventStore` in **< 2ms** (zero `Reminders.app` popup!) with automatic alarm scheduling.
- **Left-Option Instant Space Switching (`Left ⌥ + 1..6`)**:
  - Hardware-level `CGEventTap` intercepts **only Left Option** — Right Option remains 100% untouched for typing symbols.
- **Built-in 0ms Window Tiler**:
  - `⌥⌘←/→/↑/↓` halves, `⌥⌘↩` maximize, `⌃⌘T/Y` 1/3 & 2/3 cycling, and cross-monitor wrap.

---

## tmux-Style CLI & AI-Native Customization (`spacemux ai`)

```bash
# tmux-style desktop session management
spacemux ls                            # List saved sessions
spacemux new -s Focus                  # Save/overwrite current multi-Space session
spacemux attach -t Focus               # Attach/restore session in milliseconds
spacemux kill-session -t Focus         # Delete a saved session

# Quick Apple Reminders & live diagnostics
spacemux remind "明天下午3点开会 #工作"
spacemux capture-preview               # Preview live Spaces & per-Space Z-order
spacemux doctor                        # Check Accessibility, SkyLight & EventKit status
spacemux settings                      # Open native Settings & Shortcut Recorder window
```

### Customize with Any AI in One Sentence (`spacemux ai`)
No heavy MCP setup required. Tell Claude Code, Antigravity, Cursor, or Codex:
> *"Run `spacemux ai`, then add `⌥⌘T` to open Terminal, keep Slack alive on session switch, and reload Spacemux."*

`spacemux ai` outputs the exact config path, full TOML schema, valid key names, and **live Bundle IDs of your currently running apps**, so any AI edits `~/.config/spacemux/config.toml` accurately and applies changes instantly via `spacemux reload`.

---

## Default Shortcuts (All Customizable in Settings)

| Shortcut | Action |
| :--- | :--- |
| `⌃⌥⌘W` | Open high-contrast Session & Command Palette (`⌘⌫` deletes selected session) |
| `⌃⌥⌘S` | Save / preview current multi-Space session |
| `⌃⌥⌘D` | Open Delete Session palette |
| `⌃⌥⌘1..9` | Instant attach saved session slots `1..9` |
| `⌥⌘R` | Quick Add to Apple Reminders (EventKit `<2ms`) |
| `⌥⌘W` | Open / focus Finder (`~/Downloads`) on current Space |
| `⌘L` | Toggle macOS App Library (`Apps.app`) |
| `Left ⌥ + 1..6` | Switch to Desktop `1..6` (Right `⌥` untouched) |
| `⌥⌘← / → / ↑ / ↓ / ↩` | 0ms window tiling (Left/Right/Top/Bottom/Maximize) |
| `⌃⌘T / Y` | Cycle 1/3 & 2/3 window widths |

---

## License

MIT © [Amosqiang](https://github.com/Amosqiang)
