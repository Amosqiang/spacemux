use crate::keycodes::{is_valid_modifier, validate_combo};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UiLanguage {
    #[serde(alias = "cn", alias = "zh-cn", alias = "chinese")]
    #[default]
    Zh,
    #[serde(alias = "english")]
    En,
}

impl UiLanguage {
    pub fn is_zh(self) -> bool {
        self == Self::Zh
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum OtherAppsAction {
    #[default]
    Quit,
    Hide,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ExtraWindowsAction {
    #[default]
    Keep,
    Minimize,
    Close,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuickLaunchItem {
    pub name: String,
    pub target: String,
    pub keys: Vec<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct HotkeyConfig {
    pub layout_mods: Vec<String>,
    pub palette: Vec<String>,
    pub save: Vec<String>,
    pub delete: Vec<String>,
    pub reload: Vec<String>,
    pub reminder: Vec<String>,
    pub max_slots: u8,
    // Optional legacy v0.1.0 fields for seamless backward compatibility
    #[serde(default, skip_serializing)]
    pub save_key: Option<String>,
    #[serde(default, skip_serializing)]
    pub palette_key: Option<String>,
    #[serde(default, skip_serializing)]
    pub reload_key: Option<String>,
}

impl Default for HotkeyConfig {
    fn default() -> Self {
        Self {
            layout_mods: vec!["ctrl".into(), "alt".into(), "cmd".into()],
            palette: vec!["ctrl".into(), "alt".into(), "cmd".into(), "w".into()],
            save: vec!["ctrl".into(), "alt".into(), "cmd".into(), "s".into()],
            delete: vec!["ctrl".into(), "alt".into(), "cmd".into(), "d".into()],
            reload: vec!["ctrl".into(), "alt".into(), "cmd".into(), "r".into()],
            reminder: vec!["alt".into(), "cmd".into(), "r".into()],
            max_slots: 9,
            save_key: None,
            palette_key: None,
            reload_key: None,
        }
    }
}

impl HotkeyConfig {
    pub fn effective_palette(&self) -> Vec<String> {
        if !self.palette.is_empty() {
            return self.palette.clone();
        }
        let mut v = self.layout_mods.clone();
        v.push(self.palette_key.clone().unwrap_or_else(|| "w".into()));
        v
    }

    pub fn effective_save(&self) -> Vec<String> {
        if !self.save.is_empty() {
            return self.save.clone();
        }
        let mut v = self.layout_mods.clone();
        v.push(self.save_key.clone().unwrap_or_else(|| "s".into()));
        v
    }

    pub fn effective_delete(&self) -> Vec<String> {
        if !self.delete.is_empty() {
            return self.delete.clone();
        }
        let mut v = self.layout_mods.clone();
        v.push("d".into());
        v
    }

    pub fn effective_reload(&self) -> Vec<String> {
        if !self.reload.is_empty() {
            return self.reload.clone();
        }
        let mut v = self.layout_mods.clone();
        v.push(self.reload_key.clone().unwrap_or_else(|| "r".into()));
        v
    }

    pub fn effective_reminder(&self) -> Vec<String> {
        if !self.reminder.is_empty() {
            return self.reminder.clone();
        }
        vec!["alt".into(), "cmd".into(), "r".into()]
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
    pub language: UiLanguage,
    pub show_menu_icon: bool,
    pub auto_launch: bool,
    pub lock_space_order: bool,
    pub other_apps_action: OtherAppsAction,
    pub extra_windows_action: ExtraWindowsAction,
    pub close_finder_on_restore: bool,
    pub max_backups: usize,
    pub enable_left_opt_space_switch: bool,
    pub left_opt_space_count: u8,
    pub enable_window_snap: bool,
    pub keep_alive_apps: Vec<String>,
    pub ignore_on_capture: Vec<String>,
    pub hotkeys: HotkeyConfig,
    pub snap_keys: SnapHotkeys,
    pub quick_launch: Vec<QuickLaunchItem>,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            language: UiLanguage::Zh,
            show_menu_icon: true,
            auto_launch: true,
            lock_space_order: true,
            other_apps_action: OtherAppsAction::Quit,
            extra_windows_action: ExtraWindowsAction::Keep,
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
                "com.apple.Console".into(),
                "com.apple.screencaptureui".into(),
                "com.apple.archiveutility".into(),
            ],
            hotkeys: HotkeyConfig::default(),
            snap_keys: SnapHotkeys::default(),
            quick_launch: vec![
                QuickLaunchItem {
                    name: "Finder (Downloads)".into(),
                    target: "~/Downloads".into(),
                    keys: vec!["alt".into(), "cmd".into(), "w".into()],
                    enabled: true,
                },
                QuickLaunchItem {
                    name: "App Library".into(),
                    target: "/System/Applications/Apps.app".into(),
                    keys: vec!["cmd".into(), "l".into()],
                    enabled: true,
                },
            ],
        }
    }
}

pub fn default_config_dir() -> PathBuf {
    if let Ok(custom) = std::env::var("SPACEMUX_CONFIG_DIR") {
        if !custom.trim().is_empty() {
            return PathBuf::from(custom);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join(".config").join("spacemux")
}

pub fn default_config_template() -> &'static str {
    r#"# ============================================================================
# Spacemux Configuration (~/.config/spacemux/config.toml)
# Edit visually via Menu Bar -> Settings & Shortcuts, or ask any AI after
# running `spacemux ai`, then run `spacemux reload` (or Ctrl+Opt+Cmd+R)!
# ============================================================================

# UI language for Menu Bar, Settings & Palette: "zh" (中文) or "en" (English)
language = "zh"

# Show minimal Spacemux status icon in the macOS Menu Bar
show_menu_icon = true

# Launch Spacemux automatically at macOS login
auto_launch = true

# Prevent macOS from randomly shuffling Desktop 1..9 order based on recent use
lock_space_order = true

# How to handle running apps NOT in the target session snapshot:
#   "quit" = quit unused apps cleanly (frees RAM, cleanest desktop)
#   "hide" = hide unused apps in background (keeps unsaved docs open)
#   "none" = leave other apps untouched
other_apps_action = "quit"

# How to handle extra windows of apps INCLUDED in the target session:
#   "keep"     = leave extra windows untouched (safe default, never closes unsaved work)
#   "minimize" = minimize extra windows to the Dock
#   "close"    = close extra windows via their Close button
extra_windows_action = "keep"

# Automatically close stray Finder windows when switching sessions
close_finder_on_restore = true

# Number of rolling session backups to keep in ~/.config/spacemux/backups/
max_backups = 10

# Option + 1..N instant native Desktop switching & Shift+Option+1..N send app to Desktop (Carbon RegisterEventHotKey, zero keystroke monitoring)
enable_left_opt_space_switch = true
left_opt_space_count = 6

# Built-in zero-latency window snapping (replaces Rectangle / Magnet)
enable_window_snap = true

# Apps that should NEVER be quit during session restore (macOS Bundle IDs)
keep_alive_apps = [
  "io.github.clash-verge-ninja.clash-verge-ninja",
]

# Transient utilities ignored when saving a session snapshot
ignore_on_capture = [
  "com.apple.ActivityMonitor",
  "com.apple.systempreferences",
  "com.apple.Console",
  "com.apple.screencaptureui",
  "com.apple.archiveutility",
]

[hotkeys]
layout_mods = ["ctrl", "alt", "cmd"]
palette = ["ctrl", "alt", "cmd", "w"]   # Session search palette
save = ["ctrl", "alt", "cmd", "s"]      # Save / overwrite session
delete = ["ctrl", "alt", "cmd", "d"]    # Open session delete palette
reload = ["ctrl", "alt", "cmd", "r"]    # Hot-reload config.toml
reminder = ["alt", "cmd", "r"]          # Quick Add to Apple Reminders
max_slots = 9                           # layout_mods + 1..9 -> instant attach

[snap_keys]
left_half = ["alt", "cmd", "left"]
right_half = ["alt", "cmd", "right"]
top_half = ["alt", "cmd", "up"]
bottom_half = ["alt", "cmd", "down"]
maximize = ["alt", "cmd", "return"]
toggle_third = ["ctrl", "cmd", "t"]
toggle_two_thirds = ["ctrl", "cmd", "y"]

[[quick_launch]]
name = "Finder (Downloads)"
target = "~/Downloads"
keys = ["alt", "cmd", "w"]
enabled = true

[[quick_launch]]
name = "App Library"
target = "/System/Applications/Apps.app"
keys = ["cmd", "l"]
enabled = true
"#
}

impl Config {
    pub fn load_or_create_with_status(dir: &Path) -> (Self, Option<String>) {
        let _ = fs::create_dir_all(dir);
        let path = dir.join("config.toml");
        if !path.exists() {
            let _ = fs::write(&path, default_config_template());
            return (Self::default(), None);
        }
        match fs::read_to_string(&path) {
            Ok(raw) => match toml::from_str(&raw) {
                Ok(cfg) => (cfg, None),
                Err(e) => {
                    let backup = dir.join("config.toml.broken");
                    let _ = fs::copy(&path, &backup);
                    (Self::default(), Some(e.to_string()))
                }
            },
            Err(e) => (Self::default(), Some(e.to_string())),
        }
    }

    pub fn load_or_create(dir: &Path) -> Self {
        Self::load_or_create_with_status(dir).0
    }

    pub fn save_to_dir(&self, dir: &Path) -> Result<(), String> {
        fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        let header = "# Spacemux Configuration (~/.config/spacemux/config.toml)\n# Run `spacemux ai` to inspect schema & app Bundle IDs, or edit in Settings.\n\n";
        let body = toml::to_string_pretty(self).map_err(|e| e.to_string())?;
        let path = dir.join("config.toml");
        let tmp = dir.join("config.toml.tmp");
        fs::write(&tmp, format!("{}{}", header, body)).map_err(|e| e.to_string())?;
        fs::rename(&tmp, &path).map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn validate(&self) -> Result<(), Vec<String>> {
        let mut errors = Vec::new();
        if !(1..=9).contains(&self.hotkeys.max_slots) {
            errors.push(format!(
                "hotkeys.max_slots must be in 1..=9, got {}",
                self.hotkeys.max_slots
            ));
        }
        if !(1..=9).contains(&self.left_opt_space_count) {
            errors.push(format!(
                "left_opt_space_count must be in 1..=9, got {}",
                self.left_opt_space_count
            ));
        }
        for m in &self.hotkeys.layout_mods {
            if !is_valid_modifier(m) {
                errors.push(format!("hotkeys.layout_mods contains invalid modifier {:?}", m));
            }
        }
        for (name, combo) in [
            ("hotkeys.palette", self.hotkeys.effective_palette()),
            ("hotkeys.save", self.hotkeys.effective_save()),
            ("hotkeys.delete", self.hotkeys.effective_delete()),
            ("hotkeys.reload", self.hotkeys.effective_reload()),
            ("hotkeys.reminder", self.hotkeys.effective_reminder()),
            ("snap_keys.left_half", self.snap_keys.left_half.clone()),
            ("snap_keys.right_half", self.snap_keys.right_half.clone()),
            ("snap_keys.top_half", self.snap_keys.top_half.clone()),
            ("snap_keys.bottom_half", self.snap_keys.bottom_half.clone()),
            ("snap_keys.maximize", self.snap_keys.maximize.clone()),
            ("snap_keys.toggle_third", self.snap_keys.toggle_third.clone()),
            ("snap_keys.toggle_two_thirds", self.snap_keys.toggle_two_thirds.clone()),
        ] {
            if let Err(e) = validate_combo(&combo) {
                errors.push(format!("{}: {}", name, e));
            }
        }
        for (idx, ql) in self.quick_launch.iter().enumerate() {
            if ql.enabled && !ql.keys.is_empty() {
                if let Err(e) = validate_combo(&ql.keys) {
                    errors.push(format!("quick_launch[{}].keys ({}): {}", idx, ql.name, e));
                }
            }
        }
        for (field, list) in [
            ("keep_alive_apps", &self.keep_alive_apps),
            ("ignore_on_capture", &self.ignore_on_capture),
        ] {
            for (idx, bid) in list.iter().enumerate() {
                let valid = !bid.is_empty() && !bid.chars().any(|c| c.is_whitespace()) && bid.contains('.');
                if !valid {
                    errors.push(format!(
                        "{}[{}] = {:?} is not a valid macOS Bundle ID",
                        field, idx, bid
                    ));
                }
            }
        }
        if errors.is_empty() {
            Ok(())
        } else {
            Err(errors)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_template_parses_cleanly() {
        let parsed: Config = toml::from_str(default_config_template()).expect("valid TOML");
        assert_eq!(parsed.language, UiLanguage::Zh);
        assert!(parsed.show_menu_icon);
        assert_eq!(parsed.left_opt_space_count, 6);
        assert_eq!(parsed.other_apps_action, OtherAppsAction::Quit);
        assert_eq!(parsed.hotkeys.effective_palette(), vec!["ctrl", "alt", "cmd", "w"]);
        assert_eq!(parsed.hotkeys.effective_delete(), vec!["ctrl", "alt", "cmd", "d"]);
        assert_eq!(parsed.hotkeys.effective_reminder(), vec!["alt", "cmd", "r"]);
        assert_eq!(parsed.quick_launch.len(), 2);
        assert_eq!(parsed.quick_launch[0].target, "~/Downloads");
        assert_eq!(parsed.quick_launch[1].target, "/System/Applications/Apps.app");
    }

    #[test]
    fn language_aliases_parse() {
        let en: Config = toml::from_str("language = \"en\"\nvirtual_workspaces = true").unwrap();
        assert_eq!(en.language, UiLanguage::En);
        assert!(!en.language.is_zh());
        let zh: Config = toml::from_str("language = \"zh-cn\"").unwrap();
        assert_eq!(zh.language, UiLanguage::Zh);
        assert!(zh.language.is_zh());
    }

    #[test]
    fn default_config_and_template_validate() {
        assert!(Config::default().validate().is_ok());
        let parsed: Config = toml::from_str(default_config_template()).expect("valid TOML");
        assert!(parsed.validate().is_ok());
    }

    #[test]
    fn invalid_config_fields_fail_validation() {
        let mut bad = Config::default();
        bad.hotkeys.max_slots = 12;
        bad.hotkeys.layout_mods = vec!["meta".into()];
        bad.hotkeys.save = vec!["cmd".into(), "bogus_key".into()];
        bad.keep_alive_apps.push("WeChat".into());
        let errs = bad.validate().unwrap_err();
        assert!(errs.iter().any(|e| e.contains("max_slots")));
        assert!(errs.iter().any(|e| e.contains("layout_mods")));
        assert!(errs.iter().any(|e| e.contains("hotkeys.save")));
        assert!(errs.iter().any(|e| e.contains("keep_alive_apps")));
    }
}
