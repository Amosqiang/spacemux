# Spacemux — tmux for macOS Desktops

Native Rust + AppKit / SkyLight / EventKit desktop session engine (`~1 MB` binary, Z-order restore, 0ms snapping, Left-Option Space switching, Quick Launch, Apple Reminders).

Website: https://amosqiang.github.io/spacemux/

## Install
```bash
brew install --cask Amosqiang/tap/spacemux
open -a Spacemux
```

## CLI & AI Customization
```bash
spacemux ls
spacemux new -s Focus
spacemux attach -t Focus
spacemux kill-session -t Focus
spacemux remind "明天下午3点开会 #工作"
spacemux ai          # Print live Bundle IDs, valid keys & config.toml schema
spacemux reload      # Hot-reload ~/.config/spacemux/config.toml
spacemux doctor      # Check Accessibility, SkyLight, EventKit & config validity
```

## Default Shortcuts
- `⌃⌥⌘W`: Session & command palette (`⌘⌫` / `⌥↩` deletes)
- `⌃⌥⌘S` / `⌃⌥⌘D` / `⌃⌥⌘1..9`: Save / Delete palette / Attach slot 1..9
- `⌥⌘R`: EventKit Quick Reminder
- `⌥⌘W` / `⌘L`: Finder (`~/Downloads`) / App Library
- `Left ⌥ + 1..6`: Switch Desktop 1..6 (Right `⌥` untouched)
- `⌥⌘←/→/↑/↓/↩` & `⌃⌘T/Y`: 0ms window snapping

License: MIT © Amosqiang
