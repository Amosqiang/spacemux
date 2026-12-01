use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OtherAppsAction {
    Quit,
    Hide,
    None,
}

impl Default for OtherAppsAction {
    fn default() -> Self {
        Self::Quit
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct HotkeyConfig {
    pub layout_mods: Vec<String>,
    pub save_key: String,
    pub palette_key: String,
    pub reload_key: String,
    pub max_slots: u8,
}

impl Default for HotkeyConfig {
    fn default() -> Self {
        Self {
            layout_mods: vec!["ctrl".into(), "alt".into(), "cmd".into()],
            save_key: "s".into(),
            palette_key: "w".into(),
            reload_key: "r".into(),
            max_slots: 9,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct SnapHotkeys {
    pub left_half: Vec<String>,
    pub right_half: Vec<String>,
    pub top_half: Vec<String>,
    pub bottom_half: Vec<String>,
    pub maximize: Vec<String>,
    pub toggle_third: Vec<String>,
    pub toggle_two_thirds: Vec<String>,
}

impl Default for SnapHotkeys {
    fn default() -> Self {
        Self {
            left_half: vec!["alt".into(), "cmd".into(), "left".into()],
            right_half: vec!["alt".into(), "cmd".into(), "right".into()],
            top_half: vec!["alt".into(), "cmd".into(), "up".into()],
            bottom_half: vec!["alt".into(), "cmd".into(), "down".into()],
            maximize: vec!["alt".into(), "cmd".into(), "return".into()],
            toggle_third: vec!["ctrl".into(), "cmd".into(), "t".into()],
            toggle_two_thirds: vec!["ctrl".into(), "cmd".into(), "y".into()],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Config {
    pub show_menu_icon: bool,
    pub auto_launch: bool,
    pub lock_space_order: bool,
    pub other_apps_action: OtherAppsAction,
    pub close_finder_on_restore: bool,
    pub max_backups: usize,
    pub enable_left_opt_space_switch: bool,
    pub left_opt_space_count: u8,
    pub enable_window_snap: bool,
    pub keep_alive_apps: Vec<String>,
    pub ignore_on_capture: Vec<String>,
    pub hotkeys: HotkeyConfig,
    pub snap_keys: SnapHotkeys,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            show_menu_icon: false,
            auto_launch: true,
            lock_space_order: true,
            other_apps_action: OtherAppsAction::Quit,
            close_finder_on_restore: true,
            max_backups: 10,
            enable_left_opt_space_switch: true,
            left_opt_space_count: 6,
            enable_window_snap: true,
            keep_alive_apps: vec![
                "io.github.clash-verge-ninja.clash-verge-ninja".into(),
            ],
            ignore_on_capture: vec![
                "com.apple.ActivityMonitor".into(),
                "com.apple.systempreferences".into(),
                "com.apple.Preview".into(),
                "com.apple.Console".into(),
                "com.apple.QuickTimePlayerX".into(),
                "com.apple.screencaptureui".into(),
                "com.apple.archiveutility".into(),
            ],
            hotkeys: HotkeyConfig::default(),
            snap_keys: SnapHotkeys::default(),
        }
    }
}

pub fn default_config_dir() -> PathBuf {
    if let Ok(custom) = std::env::var("SPACESNAP_CONFIG_DIR") {
        if !custom.trim().is_empty() {
            return PathBuf::from(custom);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join(".config").join("spacesnap")
}

pub fn default_config_template() -> &'static str {
    r#"# ============================================================================
# SpaceSnap Configuration (~/.config/spacesnap/config.toml)
# Press Ctrl + Opt + Cmd + R (or run `spacesnap reload`) to apply changes!
# ============================================================================

# false = 100% invisible (0 menu bar icons, 0 Dock icons)
# true  = show minimal status icon in macOS menu bar
show_menu_icon = false

# Launch SpaceSnap automatically at macOS login
auto_launch = true

# Prevent macOS from randomly shuffling Desktop 1..9 order based on recent use
lock_space_order = true

# How to handle running apps NOT in the target workspace snapshot:
#   "quit" = quit unused apps cleanly (frees RAM, cleanest desktop)
#   "hide" = hide unused apps in background (keeps unsaved docs open)
#   "none" = leave other apps untouched
other_apps_action = "quit"

# Automatically close stray Finder windows when switching workspaces
close_finder_on_restore = true

# Number of rolling layout backups to keep in ~/.config/spacesnap/backups/
max_backups = 10

# Left Option + 1..N instant Desktop switching (Right Option is NEVER touched!)
enable_left_opt_space_switch = true
left_opt_space_count = 6

# Built-in zero-latency window snapping (replaces Rectangle / Magnet)
enable_window_snap = true

# Apps that should NEVER be quit during workspace restore (macOS Bundle IDs)
keep_alive_apps = [
  "io.github.clash-verge-ninja.clash-verge-ninja",
]

# Transient utilities ignored when saving a snapshot
ignore_on_capture = [
  "com.apple.ActivityMonitor",
  "com.apple.systempreferences",
  "com.apple.Preview",
  "com.apple.Console",
  "com.apple.QuickTimePlayerX",
  "com.apple.screencaptureui",
  "com.apple.archiveutility",
]

[hotkeys]
layout_mods = ["ctrl", "alt", "cmd"]
save_key = "s"       # Ctrl+Opt+Cmd+S -> Save / overwrite snapshot
palette_key = "w"    # Ctrl+Opt+Cmd+W -> Instant frosted glass search palette
reload_key = "r"     # Ctrl+Opt+Cmd+R -> Hot-reload config.toml
max_slots = 9        # Ctrl+Opt+Cmd+1..9 -> Instant workspace restore

[snap_keys]
left_half = ["alt", "cmd", "left"]
right_half = ["alt", "cmd", "right"]
top_half = ["alt", "cmd", "up"]
bottom_half = ["alt", "cmd", "down"]
maximize = ["alt", "cmd", "return"]
toggle_third = ["ctrl", "cmd", "t"]
toggle_two_thirds = ["ctrl", "cmd", "y"]
"#
}

impl Config {
    pub fn load_or_create(dir: &Path) -> Self {
        let _ = fs::create_dir_all(dir);
        let path = dir.join("config.toml");
        if !path.exists() {
            let _ = fs::write(&path, default_config_template());
            return Self::default();
        }
        match fs::read_to_string(&path) {
            Ok(raw) => toml::from_str(&raw).unwrap_or_default(),
            Err(_) => Self::default(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_template_parses_cleanly() {
        let parsed: Config = toml::from_str(default_config_template()).expect("valid TOML");
        assert!(!parsed.show_menu_icon);
        assert_eq!(parsed.left_opt_space_count, 6);
        assert_eq!(parsed.other_apps_action, OtherAppsAction::Quit);
        assert_eq!(parsed.hotkeys.palette_key, "w");
    }
}
