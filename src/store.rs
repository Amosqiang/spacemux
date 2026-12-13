use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, Default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayRecord {
    pub index: usize,
    pub uuid: String,
    pub frame: Rect,
    #[serde(default)]
    pub space_ids: Vec<u64>,
    pub space_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_space_index: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowEntry {
    pub name: String,
    #[serde(default)]
    pub app_name: String,
    #[serde(rename = "bundleID", default)]
    pub bundle_id: String,
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    #[serde(default = "default_one")]
    pub display_index: usize,
    #[serde(default = "default_one")]
    pub space_index: usize,
    /// Per-Space WindowServer Z-order (0 = topmost window on that Space, higher = further back)
    #[serde(default)]
    pub z_index: usize,
    #[serde(default)]
    pub fullscreen: bool,
    pub frame: Rect,
}

fn default_one() -> usize {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveSpaceRef {
    #[serde(default = "default_one")]
    pub display_index: usize,
    #[serde(default = "default_one")]
    pub space_index: usize,
}

impl Default for ActiveSpaceRef {
    fn default() -> Self {
        Self {
            display_index: 1,
            space_index: 1,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LayoutSnapshot {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub slot: Option<u8>,
    #[serde(default = "default_one")]
    pub monitor_count: usize,
    #[serde(default)]
    pub displays: Vec<DisplayRecord>,
    #[serde(default)]
    pub windows: Vec<WindowEntry>,
    #[serde(default)]
    pub active_space: ActiveSpaceRef,
    #[serde(default)]
    pub saved_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LayoutStoreData {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default)]
    pub updated_at: String,
    #[serde(default)]
    pub layouts: BTreeMap<String, LayoutSnapshot>,
}

fn default_version() -> u32 {
    1
}

impl Default for LayoutStoreData {
    fn default() -> Self {
        Self {
            version: 1,
            updated_at: String::new(),
            layouts: BTreeMap::new(),
        }
    }
}

pub struct LayoutStore {
    dir: PathBuf,
    max_backups: usize,
    cache: Mutex<Option<(Option<SystemTime>, LayoutStoreData)>>,
}

impl LayoutStore {
    pub fn new(dir: PathBuf, max_backups: usize) -> Self {
        Self {
            dir,
            max_backups,
            cache: Mutex::new(None),
        }
    }

    pub fn store_path(&self) -> PathBuf {
        self.dir.join("layouts.json")
    }

    pub fn backup_dir(&self) -> PathBuf {
        self.dir.join("backups")
    }

    pub fn load(&self) -> LayoutStoreData {
        let path = self.store_path();
        let disk_mtime = fs::metadata(&path).and_then(|m| m.modified()).ok();
        if let Ok(guard) = self.cache.lock() {
            if let Some((cached_mtime, ref cached_data)) = *guard {
                if cached_mtime == disk_mtime && disk_mtime.is_some() {
                    return cached_data.clone();
                }
            }
        }

        let loaded = if !path.exists() {
            // Seamless non-destructive migration from SpaceSnap or legacy Hammerspoon layouts
            let mut migrated = None;
            if self.dir == crate::config::default_config_dir()
                && std::env::var("SPACEMUX_CONFIG_DIR").is_err()
            {
                if let Ok(home) = std::env::var("HOME") {
                    let candidates = [
                        PathBuf::from(&home).join(".config").join("spacesnap").join("layouts.json"),
                        PathBuf::from(&home).join(".hammerspoon").join("desk_layouts.json"),
                    ];
                    for legacy in candidates {
                        if legacy.exists() {
                            if let Ok(raw) = fs::read_to_string(&legacy) {
                                if let Ok(parsed) = serde_json::from_str::<LayoutStoreData>(&raw) {
                                    let _ = fs::create_dir_all(&self.dir);
                                    let _ = fs::write(&path, &raw);
                                    migrated = Some(parsed);
                                    break;
                                }
                            }
                        }
                    }
                }
            }
            migrated.unwrap_or_default()
        } else {
            fs::read_to_string(&path)
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_default()
        };

        let new_mtime = fs::metadata(&path).and_then(|m| m.modified()).ok();
        if let Ok(mut guard) = self.cache.lock() {
            *guard = Some((new_mtime, loaded.clone()));
        }
        loaded
    }

    fn backup_existing(&self) {
        let src = self.store_path();
        if !src.exists() || self.max_backups == 0 {
            return;
        }
        let Ok(raw) = fs::read(&src) else { return };
        if raw.is_empty() {
            return;
        }
        let bdir = self.backup_dir();
        let _ = fs::create_dir_all(&bdir);
        let ts = now_compact_stamp();
        let dst = bdir.join(format!("layouts_{}.json", ts));
        let _ = fs::write(dst, raw);

        if let Ok(entries) = fs::read_dir(&bdir) {
            let mut files: Vec<PathBuf> = entries
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.file_name()
                        .and_then(|n| n.to_str())
                        .map(|s| s.starts_with("layouts_") && s.ends_with(".json"))
                        .unwrap_or(false)
                })
                .collect();
            files.sort();
            while files.len() > self.max_backups {
                let oldest = files.remove(0);
                let _ = fs::remove_file(oldest);
            }
        }
    }

    pub fn save(&self, mut data: LayoutStoreData) -> Result<(), String> {
        fs::create_dir_all(&self.dir).map_err(|e| e.to_string())?;
        self.backup_existing();
        data.version = 1;
        data.updated_at = now_iso_utc();
        let json = serde_json::to_string_pretty(&data).map_err(|e| e.to_string())?;
        let tmp = self.store_path().with_extension("json.tmp");
        fs::write(&tmp, json).map_err(|e| e.to_string())?;
        fs::rename(&tmp, self.store_path()).map_err(|e| e.to_string())?;
        let new_mtime = fs::metadata(self.store_path()).and_then(|m| m.modified()).ok();
        if let Ok(mut guard) = self.cache.lock() {
            *guard = Some((new_mtime, data));
        }
        Ok(())
    }

    pub fn upsert(
        &self,
        name: &str,
        mut snap: LayoutSnapshot,
        max_slots: u8,
    ) -> Result<(Option<u8>, bool), String> {
        let clean = name.trim();
        if clean.is_empty() {
            return Err("Session name cannot be empty".into());
        }
        let mut data = self.load();
        let existing_key = find_key_case_insensitive(&data, clean);
        let (slot, is_overwrite) = if let Some(k) = existing_key {
            let prev_slot = data.layouts.get(&k).and_then(|l| l.slot);
            if k != clean {
                data.layouts.remove(&k);
            }
            (prev_slot, true)
        } else {
            (next_free_slot(&data, max_slots), false)
        };

        snap.name = clean.to_string();
        snap.slot = slot;
        snap.saved_at = now_iso_utc();
        data.layouts.insert(clean.to_string(), snap);
        self.save(data)?;
        Ok((slot, is_overwrite))
    }

    pub fn delete(&self, query_name: &str) -> Result<Option<(String, Option<u8>)>, String> {
        let mut data = self.load();
        let Some(key) = find_key_case_insensitive(&data, query_name.trim()) else {
            return Ok(None);
        };
        let removed = data.layouts.remove(&key);
        let slot = removed.and_then(|l| l.slot);
        self.save(data)?;
        Ok(Some((key, slot)))
    }

    pub fn sorted_list(&self) -> Vec<LayoutSnapshot> {
        let data = self.load();
        let mut list: Vec<LayoutSnapshot> = data
            .layouts
            .into_iter()
            .map(|(k, mut v)| {
                if v.name.is_empty() {
                    v.name = k;
                }
                v
            })
            .collect();
        list.sort_by(|a, b| {
            let sa = a.slot.unwrap_or(u8::MAX);
            let sb = b.slot.unwrap_or(u8::MAX);
            sa.cmp(&sb)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        list
    }

    pub fn find_by_slot(&self, slot: u8) -> Option<LayoutSnapshot> {
        self.sorted_list().into_iter().find(|l| l.slot == Some(slot))
    }

    pub fn find_by_name(&self, name: &str) -> Option<LayoutSnapshot> {
        let target = name.trim().to_lowercase();
        self.sorted_list()
            .into_iter()
            .find(|l| l.name.to_lowercase() == target)
    }
}

fn find_key_case_insensitive(data: &LayoutStoreData, name: &str) -> Option<String> {
    if data.layouts.contains_key(name) {
        return Some(name.to_string());
    }
    let lower = name.to_lowercase();
    data.layouts
        .keys()
        .find(|k| k.to_lowercase() == lower)
        .cloned()
}

fn next_free_slot(data: &LayoutStoreData, max_slots: u8) -> Option<u8> {
    let used: HashSet<u8> = data.layouts.values().filter_map(|l| l.slot).collect();
    (1..=max_slots.min(9)).find(|s| !used.contains(s))
}

pub fn summarize_snapshot(snap: &LayoutSnapshot, one_line: bool) -> String {
    summarize_snapshot_i18n(snap, one_line, false)
}

pub fn summarize_snapshot_i18n(snap: &LayoutSnapshot, one_line: bool, is_zh: bool) -> String {
    let mut sorted: Vec<&WindowEntry> = snap.windows.iter().collect();
    sorted.sort_by(|a, b| {
        a.display_index
            .cmp(&b.display_index)
            .then_with(|| a.space_index.cmp(&b.space_index))
            .then_with(|| a.z_index.cmp(&b.z_index))
    });

    type SpaceAppGroup = (Vec<String>, HashMap<String, usize>);
    let mut distinct_displays: HashSet<usize> = HashSet::new();
    let mut groups: BTreeMap<(usize, usize), SpaceAppGroup> = BTreeMap::new();

    for w in sorted {
        let di = w.display_index.max(1);
        let si = w.space_index.max(1);
        distinct_displays.insert(di);
        let entry = groups.entry((di, si)).or_insert_with(|| (Vec::new(), HashMap::new()));
        let label = if !w.app_name.is_empty() {
            w.app_name.clone()
        } else {
            w.name.clone()
        };
        if !entry.1.contains_key(&label) {
            entry.0.push(label.clone());
        }
        *entry.1.entry(label).or_insert(0) += 1;
    }

    if groups.is_empty() {
        return if is_zh { "空会话".into() } else { "Empty session".into() };
    }

    let multi_mon = distinct_displays.len() > 1;
    let multi_space = groups.len() > 1;
    let active_key = (
        snap.active_space.display_index.max(1),
        snap.active_space.space_index.max(1),
    );
    let mut parts_per_space = Vec::new();
    for ((di, si), (order, counts)) in groups {
        let is_active = multi_space && (di, si) == active_key;
        let has_stack = order.len() > 1;
        let apps: Vec<String> = order
            .into_iter()
            .enumerate()
            .map(|(idx, lbl)| {
                let c = counts.get(&lbl).copied().unwrap_or(1);
                let base = if c > 1 {
                    format!("{} ×{}", lbl, c)
                } else {
                    lbl
                };
                if !one_line && has_stack && idx == 0 {
                    if is_zh {
                        format!("[顶] {}", base)
                    } else {
                        format!("[Top] {}", base)
                    }
                } else {
                    base
                }
            })
            .collect();
        let star = if is_active { "\u{2605} " } else { "" };
        let stack_hint = if !one_line {
            match (is_active, has_stack, is_zh) {
                (true, true, true) => "（恢复后停留 · 顶→底）",
                (true, false, true) => "（恢复后停留）",
                (false, true, true) => "（顶→底）",
                (true, true, false) => " (Landing · Top→Bottom)",
                (true, false, false) => " (Landing)",
                (false, true, false) => " (Top→Bottom)",
                _ => "",
            }
        } else {
            ""
        };
        let prefix = if multi_mon {
            if is_zh {
                format!("{}显示器 {} · 桌面 {}{}: ", star, di, si, stack_hint)
            } else {
                format!("{}Display {} · Space {}{}: ", star, di, si, stack_hint)
            }
        } else if is_zh {
            format!("{}桌面 {}{}: ", star, si, stack_hint)
        } else {
            format!("{}Space {}{}: ", star, si, stack_hint)
        };
        parts_per_space.push(format!("{}{}", prefix, apps.join(" \u{203a} ")));
    }

    if one_line {
        parts_per_space.join("  ·  ")
    } else {
        parts_per_space.join("\n")
    }
}

pub fn now_compact_stamp() -> String {
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let n = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("{}_{:04}", ms, n)
}

pub fn now_iso_utc() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as libc::time_t)
        .unwrap_or(0);
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let ok = unsafe { !libc::gmtime_r(&secs, &mut tm).is_null() };
    if ok {
        format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        )
    } else {
        format!("{}Z", secs)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upsert_allocates_slots_and_rolls_backups() {
        let tmp = std::env::temp_dir().join(format!("spacemux_test_{}", now_compact_stamp()));
        let store = LayoutStore::new(tmp.clone(), 2);

        let snap = LayoutSnapshot {
            name: String::new(),
            slot: None,
            monitor_count: 1,
            displays: vec![],
            windows: vec![],
            active_space: ActiveSpaceRef::default(),
            saved_at: String::new(),
        };

        let (s1, over1) = store.upsert("Base", snap.clone(), 9).unwrap();
        assert_eq!(s1, Some(1));
        assert!(!over1);

        let (s2, over2) = store.upsert("Focus", snap.clone(), 9).unwrap();
        assert_eq!(s2, Some(2));
        assert!(!over2);

        let (s1_again, over3) = store.upsert("base", snap.clone(), 9).unwrap();
        assert_eq!(s1_again, Some(1));
        assert!(over3);
        assert_eq!(store.find_by_name("BASE").unwrap().name, "base");

        let _ = store.upsert("Research", snap, 9).unwrap();
        let backups: Vec<_> = fs::read_dir(store.backup_dir()).unwrap().collect();
        assert!(backups.len() <= 2);

        let _ = fs::remove_dir_all(tmp);
    }

    #[test]
    fn summarize_snapshot_shows_top_to_bottom_z_order() {
        let mk = |app: &str, z: usize| WindowEntry {
            name: app.into(),
            app_name: app.into(),
            bundle_id: format!("test.{}", app),
            path: None,
            title: String::new(),
            target: None,
            display_index: 1,
            space_index: 3,
            z_index: z,
            fullscreen: false,
            frame: Rect::default(),
        };
        // Intentionally push out of z_index order to verify sorting
        let snap = LayoutSnapshot {
            name: "Base".into(),
            slot: Some(1),
            monitor_count: 1,
            displays: vec![],
            windows: vec![mk("Gemini", 2), mk("Antigravity", 0), mk("TRAE CN", 1)],
            active_space: ActiveSpaceRef::default(),
            saved_at: String::new(),
        };
        let one_line = summarize_snapshot_i18n(&snap, true, true);
        assert_eq!(one_line, "桌面 3: Antigravity \u{203a} TRAE CN \u{203a} Gemini");

        let multi = summarize_snapshot_i18n(&snap, false, true);
        assert_eq!(
            multi,
            "桌面 3（顶→底）: [顶] Antigravity \u{203a} TRAE CN \u{203a} Gemini"
        );
    }

    #[test]
    fn summarize_snapshot_marks_active_landing_space_with_star() {
        let mk = |app: &str, sp: usize, z: usize| WindowEntry {
            name: app.into(),
            app_name: app.into(),
            bundle_id: format!("test.{}", app),
            path: None,
            title: String::new(),
            target: None,
            display_index: 1,
            space_index: sp,
            z_index: z,
            fullscreen: false,
            frame: Rect::default(),
        };
        let snap = LayoutSnapshot {
            name: "Base".into(),
            slot: Some(1),
            monitor_count: 1,
            displays: vec![],
            windows: vec![mk("WeChat", 1, 0), mk("Antigravity", 3, 0), mk("TRAE CN", 3, 1)],
            active_space: ActiveSpaceRef {
                display_index: 1,
                space_index: 3,
            },
            saved_at: String::new(),
        };
        let one = summarize_snapshot_i18n(&snap, true, true);
        assert!(one.contains("\u{2605} 桌面 3: Antigravity \u{203a} TRAE CN"));
        let multi = summarize_snapshot_i18n(&snap, false, true);
        assert!(multi.contains("\u{2605} 桌面 3（恢复后停留 · 顶→底）: [顶] Antigravity \u{203a} TRAE CN"));
    }

    #[test]
    fn now_iso_utc_is_valid_iso8601() {
        let s = now_iso_utc();
        assert_eq!(s.len(), 20);
        assert_eq!(&s[4..5], "-");
        assert_eq!(&s[7..8], "-");
        assert_eq!(&s[10..11], "T");
        assert_eq!(&s[13..14], ":");
        assert_eq!(&s[16..17], ":");
        assert!(s.ends_with('Z'));
    }
}
