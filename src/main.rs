mod autolaunch;
mod config;
mod engine;
mod ffi;
mod fuzzy;
mod keycodes;
mod reminder;
mod snap;
mod store;

use autolaunch::sync_auto_launch;
use config::{
    default_config_dir, default_config_template, Config, ExtraWindowsAction, OtherAppsAction,
    QuickLaunchItem, UiLanguage,
};
use engine::{
    append_log, capture_snapshot, interactive_save_prompt, perform_snap, read_live_displays,
    read_live_windows, read_live_windows_ex, restore_snapshot, show_toast,
};
use ffi::*;
use fuzzy::{build_palette_rows_for_mode, PaletteAction, PaletteMode, PaletteRow};
use keycodes::{
    combo_to_string, mac_keycode, parse_carbon_mods, parse_combo, pretty_combo, pretty_mods,
    string_to_combo, CANONICAL_KEYS, CANONICAL_MODIFIERS,
};
use reminder::parse_reminder_input;
use snap::{SnapAction, SnapState};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_uint};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use store::{summarize_snapshot, summarize_snapshot_i18n, LayoutStore, LayoutStoreData};

const HK_SAVE: u32 = 1;
const HK_PALETTE: u32 = 2;
const HK_RELOAD: u32 = 3;
const HK_REMINDER: u32 = 4;
const HK_DELETE: u32 = 5;
const HK_SLOT_BASE: u32 = 10; // 11..19 -> slots 1..9
const HK_SNAP_LEFT: u32 = 30;
const HK_SNAP_RIGHT: u32 = 31;
const HK_SNAP_TOP: u32 = 32;
const HK_SNAP_BOTTOM: u32 = 33;
const HK_SNAP_MAX: u32 = 34;
const HK_SNAP_THIRD: u32 = 35;
const HK_SNAP_TWO_THIRDS: u32 = 36;
const HK_SPACE_SWITCH_BASE: u32 = 50; // 51..59 -> Workspace/Desktop 1..9 (Carbon RegisterEventHotKey, zero CGEventTap)
const HK_MOVE_TO_WS_BASE: u32 = 60; // 61..69 -> Shift+Option+1..9 move focused window to Virtual Workspace 1..9
const HK_QUICK_LAUNCH_BASE: u32 = 100; // 100..115 -> quick_launch[0..16]

struct AppRuntime {
    config_dir: PathBuf,
    cfg: Config,
    config_parse_error: Option<String>,
    store: LayoutStore,
    snap_state: SnapState,
    palette_rows: Vec<PaletteRow>,
    palette_mode: PaletteMode,
    last_palette_query: String,
    menu_visible: bool,
    last_snapshot: Option<store::LayoutSnapshot>,
}

static RUNTIME: OnceLock<Mutex<AppRuntime>> = OnceLock::new();
static RESTORE_BUSY: AtomicBool = AtomicBool::new(false);

fn with_runtime<F, R>(f: F) -> Option<R>
where
    F: FnOnce(&mut AppRuntime) -> R,
{
    let lock = RUNTIME.get()?;
    let mut guard = lock.lock().ok()?;
    Some(f(&mut guard))
}

fn is_zh_ui() -> bool {
    with_runtime(|rt| rt.cfg.language.is_zh()).unwrap_or(true)
}

fn register_all_hotkeys(rt: &AppRuntime) -> Vec<String> {
    unsafe { ss_clear_hotkeys() };
    let mut conflicts = Vec::new();
    let mut reg = |label: String, id: u32, spec: &[String]| {
        if let Some((kc, mods)) = parse_combo(spec) {
            if unsafe { ss_register_hotkey(id, kc, mods) } == 0 {
                conflicts.push(format!("{} ({})", label, pretty_combo(spec)));
            }
        }
    };

    reg("save".into(), HK_SAVE, &rt.cfg.hotkeys.effective_save());
    reg("palette".into(), HK_PALETTE, &rt.cfg.hotkeys.effective_palette());
    reg("delete".into(), HK_DELETE, &rt.cfg.hotkeys.effective_delete());
    reg("reload".into(), HK_RELOAD, &rt.cfg.hotkeys.effective_reload());
    reg("reminder".into(), HK_REMINDER, &rt.cfg.hotkeys.effective_reminder());

    if rt.cfg.enable_window_snap {
        let bindings = [
            ("snap.left_half", HK_SNAP_LEFT, &rt.cfg.snap_keys.left_half),
            ("snap.right_half", HK_SNAP_RIGHT, &rt.cfg.snap_keys.right_half),
            ("snap.top_half", HK_SNAP_TOP, &rt.cfg.snap_keys.top_half),
            ("snap.bottom_half", HK_SNAP_BOTTOM, &rt.cfg.snap_keys.bottom_half),
            ("snap.maximize", HK_SNAP_MAX, &rt.cfg.snap_keys.maximize),
            ("snap.toggle_third", HK_SNAP_THIRD, &rt.cfg.snap_keys.toggle_third),
            ("snap.toggle_two_thirds", HK_SNAP_TWO_THIRDS, &rt.cfg.snap_keys.toggle_two_thirds),
        ];
        for (name, id, spec) in bindings {
            reg(name.into(), id, spec);
        }
    }

    for (idx, ql) in rt.cfg.quick_launch.iter().take(16).enumerate() {
        if !ql.enabled {
            continue;
        }
        reg(ql.name.clone(), HK_QUICK_LAUNCH_BASE + idx as u32, &ql.keys);
    }

    let lmods = parse_carbon_mods(&rt.cfg.hotkeys.layout_mods);
    for slot in 1..=rt.cfg.hotkeys.max_slots.min(9) {
        if let Some(kc) = mac_keycode(&slot.to_string()) {
            if unsafe { ss_register_hotkey(HK_SLOT_BASE + slot as u32, kc, lmods) } == 0 {
                conflicts.push(format!("slot {} ({}{})", slot, pretty_mods(&rt.cfg.hotkeys.layout_mods), slot));
            }
        }
    }

    if rt.cfg.enable_left_opt_space_switch {
        let opt_mods = parse_carbon_mods(&["alt".to_string()]);
        let move_mods = parse_carbon_mods(&["shift".to_string(), "alt".to_string()]);
        for sp in 1..=rt.cfg.left_opt_space_count.clamp(1, 9) {
            if let Some(kc) = mac_keycode(&sp.to_string()) {
                if unsafe { ss_register_hotkey(HK_SPACE_SWITCH_BASE + sp as u32, kc, opt_mods) } == 0 {
                    conflicts.push(format!("space {} (⌥{})", sp, sp));
                }
                if unsafe { ss_register_hotkey(HK_MOVE_TO_WS_BASE + sp as u32, kc, move_mods) } == 0 {
                    conflicts.push(format!("move to space {} (⇧⌥{})", sp, sp));
                }
            }
        }
    }

    if !conflicts.is_empty() {
        append_log(&rt.config_dir, &format!("Hotkey conflict(s): {}", conflicts.join(", ")));
    }
    conflicts
}

fn refresh_menu_bar(rt: &AppRuntime) {
    let is_zh = if rt.cfg.language.is_zh() { 1 } else { 0 };
    unsafe { ss_set_menu_icon_visible(if rt.menu_visible { 1 } else { 0 }) };
    if !rt.menu_visible {
        return;
    }
    let list = rt.store.sorted_list();
    let c_names: Vec<CString> = list
        .iter()
        .map(|l| CString::new(l.name.as_str()).unwrap_or_default())
        .collect();
    let ptrs: Vec<*const c_char> = c_names.iter().map(|s| s.as_ptr()).collect();
    let slots: Vec<c_int> = list
        .iter()
        .map(|l| l.slot.map(|s| s as c_int).unwrap_or(0))
        .collect();
    unsafe {
        ss_update_menu_state(
            is_zh,
            if rt.cfg.auto_launch { 1 } else { 0 },
            ptrs.as_ptr(),
            slots.as_ptr(),
            list.len() as c_int,
        );
    }
}

fn build_c_settings_model(rt: &AppRuntime) -> Box<CSettingsModel> {
    let mut m = Box::new(CSettingsModel::default());
    let is_zh = rt.cfg.language.is_zh();
    m.language = if is_zh { 0 } else { 1 };
    m.auto_launch = if rt.cfg.auto_launch { 1 } else { 0 };
    m.show_menu_icon = if rt.menu_visible { 1 } else { 0 };
    m.other_apps_mode = match rt.cfg.other_apps_action {
        OtherAppsAction::Quit => 0,
        OtherAppsAction::Hide => 1,
        OtherAppsAction::None => 2,
    };
    m.extra_windows_mode = match rt.cfg.extra_windows_action {
        ExtraWindowsAction::Keep => 0,
        ExtraWindowsAction::Minimize => 1,
        ExtraWindowsAction::Close => 2,
    };
    m.close_finder_on_restore = if rt.cfg.close_finder_on_restore { 1 } else { 0 };
    m.lock_space_order = if rt.cfg.lock_space_order { 1 } else { 0 };
    m.enable_left_opt_space_switch = if rt.cfg.enable_left_opt_space_switch { 1 } else { 0 };
    m.left_opt_space_count = rt.cfg.left_opt_space_count.clamp(1, 9) as c_int;
    m.enable_window_snap = if rt.cfg.enable_window_snap { 1 } else { 0 };

    write_str_to_c_buf(&mut m.layout_mods, &combo_to_string(&rt.cfg.hotkeys.layout_mods));
    write_str_to_c_buf(&mut m.palette_combo, &combo_to_string(&rt.cfg.hotkeys.effective_palette()));
    write_str_to_c_buf(&mut m.save_combo, &combo_to_string(&rt.cfg.hotkeys.effective_save()));
    write_str_to_c_buf(&mut m.delete_combo, &combo_to_string(&rt.cfg.hotkeys.effective_delete()));
    write_str_to_c_buf(&mut m.reload_combo, &combo_to_string(&rt.cfg.hotkeys.effective_reload()));
    write_str_to_c_buf(&mut m.reminder_combo, &combo_to_string(&rt.cfg.hotkeys.effective_reminder()));

    write_str_to_c_buf(&mut m.snap_left, &combo_to_string(&rt.cfg.snap_keys.left_half));
    write_str_to_c_buf(&mut m.snap_right, &combo_to_string(&rt.cfg.snap_keys.right_half));
    write_str_to_c_buf(&mut m.snap_top, &combo_to_string(&rt.cfg.snap_keys.top_half));
    write_str_to_c_buf(&mut m.snap_bottom, &combo_to_string(&rt.cfg.snap_keys.bottom_half));
    write_str_to_c_buf(&mut m.snap_max, &combo_to_string(&rt.cfg.snap_keys.maximize));
    write_str_to_c_buf(&mut m.snap_third, &combo_to_string(&rt.cfg.snap_keys.toggle_third));
    write_str_to_c_buf(&mut m.snap_two_thirds, &combo_to_string(&rt.cfg.snap_keys.toggle_two_thirds));

    write_str_to_c_buf(&mut m.config_dir, &rt.config_dir.to_string_lossy());

    let mut qcount = 0usize;
    for ql in rt.cfg.quick_launch.iter().take(16) {
        let dst = &mut m.quick_launch[qcount];
        write_str_to_c_buf(&mut dst.name, &ql.name);
        write_str_to_c_buf(&mut dst.target, &ql.target);
        write_str_to_c_buf(&mut dst.combo, &combo_to_string(&ql.keys));
        dst.enabled = if ql.enabled { 1 } else { 0 };
        qcount += 1;
    }
    m.quick_launch_count = qcount as c_int;

    let mods_pretty = pretty_mods(&rt.cfg.hotkeys.layout_mods);
    let sessions = rt.store.sorted_list();
    let mut scount = 0usize;
    for s in sessions.iter().take(64) {
        let dst = &mut m.sessions[scount];
        write_str_to_c_buf(&mut dst.name, &s.name);
        let badge = s
            .slot
            .map(|n| format!("{}{}", mods_pretty, n))
            .unwrap_or_default();
        write_str_to_c_buf(&mut dst.slot_badge, &badge);
        let sum = summarize_snapshot_i18n(s, true, is_zh);
        let full_sum = if is_zh {
            format!("{} 个窗口 · {}", s.windows.len(), sum)
        } else {
            format!("{} windows · {}", s.windows.len(), sum)
        };
        write_str_to_c_buf(&mut dst.summary, &full_sum);
        dst.slot = s.slot.map(|n| n as c_int).unwrap_or(0);
        dst.window_count = s.windows.len() as c_int;
        scount += 1;
    }
    m.session_count = scount as c_int;
    m
}

fn refresh_settings_sessions(rt: &AppRuntime) {
    let model = build_c_settings_model(rt);
    unsafe { ss_refresh_settings_sessions(&*model) };
}

fn do_open_settings() {
    if let Some(model) = with_runtime(|rt| build_c_settings_model(rt)) {
        unsafe { ss_open_settings(&*model) };
    }
}

fn push_palette_rows_to_ui(rows: &[PaletteRow], preferred_row: c_int) {
    let c_titles: Vec<CString> = rows
        .iter()
        .map(|r| CString::new(r.title.as_str()).unwrap_or_default())
        .collect();
    let c_subs: Vec<CString> = rows
        .iter()
        .map(|r| CString::new(r.subtitle.as_str()).unwrap_or_default())
        .collect();
    let c_badges: Vec<CString> = rows
        .iter()
        .map(|r| CString::new(r.badge.as_str()).unwrap_or_default())
        .collect();

    let items: Vec<CPaletteItem> = (0..rows.len())
        .map(|i| CPaletteItem {
            title: c_titles[i].as_ptr(),
            subtitle: c_subs[i].as_ptr(),
            badge: c_badges[i].as_ptr(),
            icon_kind: rows[i].icon as c_int,
            slot_num: rows[i].slot_num as c_int,
            can_delete: if rows[i].can_delete { 1 } else { 0 },
            is_destructive: if rows[i].is_destructive { 1 } else { 0 },
        })
        .collect();

    unsafe {
        ss_set_palette_items(items.as_ptr(), items.len() as c_int, preferred_row);
    }
}

fn rebuild_and_push_palette(rt: &mut AppRuntime, mode: PaletteMode, query: &str, preferred_row: c_int) {
    rt.palette_mode = mode;
    rt.last_palette_query = query.to_string();
    let layouts = rt.store.sorted_list();
    let mods_pretty = pretty_mods(&rt.cfg.hotkeys.layout_mods);
    rt.palette_rows = build_palette_rows_for_mode(
        &layouts,
        mode,
        query,
        rt.menu_visible,
        &mods_pretty,
        rt.cfg.language.is_zh(),
    );
    push_palette_rows_to_ui(&rt.palette_rows, preferred_row);
}

fn open_palette_in_mode(mode: PaletteMode, initial: &str) {
    with_runtime(|rt| {
        rebuild_and_push_palette(rt, mode, initial, 0);
    });
    if let Ok(c) = CString::new(initial) {
        unsafe { ss_open_palette_mode(mode as c_int, c.as_ptr()) };
    } else {
        unsafe { ss_open_palette() };
    }
}

fn do_add_reminder_raw(raw_body: &str, is_zh: bool) -> Result<String, String> {
    let parsed = parse_reminder_input(raw_body);
    if parsed.title.trim().is_empty() {
        return Err(if is_zh {
            "提醒内容不能为空".into()
        } else {
            "Reminder title cannot be empty".into()
        });
    }
    let c_title = CString::new(parsed.title.as_str()).map_err(|e| e.to_string())?;
    let c_list = CString::new(parsed.list_name.as_deref().unwrap_or("")).unwrap_or_default();
    let due = parsed.due_epoch_secs.unwrap_or(0);
    let mut err_buf = vec![0i8; 256];
    let ok = unsafe {
        ss_add_reminder(
            c_title.as_ptr(),
            c_list.as_ptr(),
            due,
            err_buf.as_mut_ptr(),
            err_buf.len() as c_int,
        )
    };
    if ok != 0 {
        let mut msg = if is_zh {
            format!("\u{2713} 已添加提醒：「{}」", parsed.title)
        } else {
            format!("\u{2713} Reminder added: \"{}\"", parsed.title)
        };
        if let Some(d) = parsed.human_due {
            msg.push_str(&format!(" ({})", d));
        }
        if let Some(l) = parsed.list_name {
            msg.push_str(&format!(" [#{}]", l));
        }
        Ok(msg)
    } else {
        let err_str = c_buf_to_string(&err_buf);
        Err(if err_str.is_empty() {
            if is_zh {
                "通过 EventKit 保存提醒失败".into()
            } else {
                "Failed to save reminder via EventKit".into()
            }
        } else {
            err_str
        })
    }
}

fn do_save_by_name(name: &str) {
    let res = with_runtime(|rt| {
        let snap = capture_snapshot(&rt.cfg)?;
        let count = snap.windows.len();
        let (slot, over) = rt.store.upsert(name, snap, rt.cfg.hotkeys.max_slots)?;
        refresh_menu_bar(rt);
        refresh_settings_sessions(rt);
        Ok::<_, String>((count, slot, over, rt.cfg.language.is_zh(), pretty_mods(&rt.cfg.hotkeys.layout_mods)))
    });

    match res {
        Some(Ok((count, slot, over, zh, mods))) => {
            let slot_hint = slot
                .map(|s| format!(" [{}{}]", mods, s))
                .unwrap_or_default();
            if zh {
                let verb = if over { "已更新会话" } else { "已保存会话" };
                show_toast(&format!("\u{2713} {}「{}」{} ({} 个窗口)", verb, name, slot_hint, count), 2.4);
            } else {
                let verb = if over { "Updated" } else { "Saved" };
                show_toast(&format!("\u{2713} {} \"{}\"{} ({} windows)", verb, name, slot_hint, count), 2.4);
            }
        }
        Some(Err(e)) => {
            let zh = is_zh_ui();
            show_toast(&if zh { format!("保存失败: {}", e) } else { format!("Save failed: {}", e) }, 2.8);
        }
        None => {}
    }
}

fn do_save_interactive() {
    let zh = is_zh_ui();
    let snap_res = with_runtime(|rt| capture_snapshot(&rt.cfg));
    let Some(Ok(snap)) = snap_res else {
        show_toast(if zh { "捕获当前桌面会话失败" } else { "Failed to capture current session" }, 2.5);
        return;
    };
    if let Some(name) = interactive_save_prompt(&snap, zh) {
        let res = with_runtime(|rt| {
            let count = snap.windows.len();
            let (slot, over) = rt.store.upsert(&name, snap, rt.cfg.hotkeys.max_slots)?;
            refresh_menu_bar(rt);
            refresh_settings_sessions(rt);
            Ok::<_, String>((count, slot, over, rt.cfg.language.is_zh(), pretty_mods(&rt.cfg.hotkeys.layout_mods)))
        });
        if let Some(Ok((count, slot, over, zh_now, mods))) = res {
            let slot_hint = slot
                .map(|s| format!(" [{}{}]", mods, s))
                .unwrap_or_default();
            if zh_now {
                let verb = if over { "已更新会话" } else { "已保存会话" };
                show_toast(&format!("\u{2713} {}「{}」{} ({} 个窗口)", verb, name, slot_hint, count), 2.4);
            } else {
                let verb = if over { "Updated" } else { "Saved" };
                show_toast(&format!("\u{2713} {} \"{}\"{} ({} windows)", verb, name, slot_hint, count), 2.4);
            }
        }
    }
}

fn do_restore_layout(layout: store::LayoutSnapshot) {
    let zh = is_zh_ui();
    if RESTORE_BUSY.swap(true, Ordering::SeqCst) {
        show_toast(if zh { "正在切换桌面会话…" } else { "Session switch already in progress…" }, 1.2);
        return;
    }
    let Some((cfg, dir)) = with_runtime(|rt| (rt.cfg.clone(), rt.config_dir.clone())) else {
        RESTORE_BUSY.store(false, Ordering::SeqCst);
        return;
    };

    show_toast(
        &if zh {
            format!("正在切换到会话「{}」…", layout.name)
        } else {
            format!("Attaching session \"{}\"…", layout.name)
        },
        1.0,
    );

    // Run restore on a background thread so AppKit main RunLoop, Toast rendering,
    // and global input remain 100% responsive with zero re-entrancy.
    std::thread::spawn(move || {
        // Auto-capture pre-attach desktop state for instant `last` / undo toggle
        if let Ok(mut prev) = capture_snapshot(&cfg) {
            with_runtime(|rt| {
                prev.name = if zh { "上一个桌面".into() } else { "Previous Desktop".into() };
                rt.last_snapshot = Some(prev);
            });
        }

        let res = restore_snapshot(&layout, &cfg, &dir);
        RESTORE_BUSY.store(false, Ordering::SeqCst);

        match res {
            Ok(outcome) => {
                show_toast(
                    &if zh {
                        format!("\u{2713} 已切换到「{}」· {} ms", layout.name, outcome.elapsed_ms)
                    } else {
                        format!("\u{2713} \"{}\" · {} ms", layout.name, outcome.elapsed_ms)
                    },
                    1.8,
                );
            }
            Err(e) => show_toast(
                &if zh {
                    format!("恢复失败: {}", e)
                } else {
                    format!("Restore error: {}", e)
                },
                3.0,
            ),
        }
    });
}

fn do_delete_session_by_name(name: &str) -> Option<(String, bool)> {
    let res = with_runtime(|rt| {
        let out = rt.store.delete(name)?;
        refresh_menu_bar(rt);
        refresh_settings_sessions(rt);
        Ok::<_, String>((out, rt.cfg.language.is_zh()))
    });
    if let Some(Ok((Some((deleted_name, _)), zh))) = res {
        show_toast(
            &if zh {
                format!("\u{2713} 已删除会话「{}」", deleted_name)
            } else {
                format!("\u{2713} Deleted session \"{}\"", deleted_name)
            },
            2.0,
        );
        return Some((deleted_name, zh));
    }
    None
}

fn do_set_language(lang: UiLanguage, show_notice: bool) {
    with_runtime(|rt| {
        rt.cfg.language = lang;
        let _ = rt.cfg.save_to_dir(&rt.config_dir);
        let is_zh = if lang.is_zh() { 1 } else { 0 };
        unsafe { ss_set_ui_language(is_zh) };
        refresh_menu_bar(rt);
        refresh_settings_sessions(rt);
        let mode = rt.palette_mode;
        let q = rt.last_palette_query.clone();
        rebuild_and_push_palette(rt, mode, &q, 0);
    });
    if show_notice {
        show_toast(
            if lang.is_zh() {
                "\u{2713} 已切换界面语言为中文"
            } else {
                "\u{2713} Switched UI language to English"
            },
            1.8,
        );
    }
}

fn do_reload() {
    let res = with_runtime(|rt| {
        let (cfg, parse_err) = Config::load_or_create_with_status(&rt.config_dir);
        rt.cfg = cfg;
        rt.config_parse_error = parse_err.clone();
        rt.store = LayoutStore::new(rt.config_dir.clone(), rt.cfg.max_backups);
        rt.menu_visible = rt.cfg.show_menu_icon;
        if rt.cfg.lock_space_order {
            unsafe { ss_lock_mru_spaces_if_needed() };
        }
        sync_auto_launch(rt.cfg.auto_launch);
        unsafe { ss_set_ui_language(if rt.cfg.language.is_zh() { 1 } else { 0 }) };
        let conflicts = register_all_hotkeys(rt);
        refresh_menu_bar(rt);
        refresh_settings_sessions(rt);
        (rt.cfg.language.is_zh(), parse_err, conflicts)
    });
    if let Some((zh, parse_err, conflicts)) = res {
        if parse_err.is_some() {
            show_toast(
                if zh {
                    "\u{26a0} config.toml 语法错误，已备份为 config.toml.broken 并保留原文件"
                } else {
                    "\u{26a0} config.toml syntax error — backed up to config.toml.broken"
                },
                3.6,
            );
        } else if !conflicts.is_empty() {
            show_toast(
                &if zh {
                    format!("\u{26a0} 已重载，{} 个快捷键冲突：{}", conflicts.len(), conflicts[0])
                } else {
                    format!("\u{26a0} Reloaded with {} hotkey conflict(s): {}", conflicts.len(), conflicts[0])
                },
                3.2,
            );
        } else {
            show_toast(
                if zh {
                    "\u{2713} 已重新加载 Spacemux 配置"
                } else {
                    "\u{2713} Spacemux configuration reloaded"
                },
                1.6,
            );
        }
    }
}

extern "C" fn on_hotkey(hotkey_id: c_uint) {
    match hotkey_id {
        HK_SAVE => do_save_interactive(),
        HK_PALETTE => open_palette_in_mode(PaletteMode::Normal, ""),
        HK_DELETE => open_palette_in_mode(PaletteMode::Delete, ""),
        HK_RELOAD => do_reload(),
        HK_REMINDER => open_palette_in_mode(PaletteMode::Reminder, ""),
        id if (HK_SLOT_BASE + 1..=HK_SLOT_BASE + 9).contains(&id) => {
            let slot = (id - HK_SLOT_BASE) as u8;
            let found = with_runtime(|rt| rt.store.find_by_slot(slot)).flatten();
            if let Some(layout) = found {
                do_restore_layout(layout);
            } else {
                let zh = is_zh_ui();
                show_toast(
                    &if zh {
                        format!("槽位 {} 为空 — 按 \u{2303}\u{2325}\u{2318}S 保存当前桌面会话", slot)
                    } else {
                        format!("Slot {} is empty — press \u{2303}\u{2325}\u{2318}S to save a session", slot)
                    },
                    2.2,
                );
            }
        }
        HK_SNAP_LEFT => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::LeftHalf));
        }
        HK_SNAP_RIGHT => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::RightHalf));
        }
        HK_SNAP_TOP => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::TopHalf));
        }
        HK_SNAP_BOTTOM => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::BottomHalf));
        }
        HK_SNAP_MAX => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::Maximize));
        }
        HK_SNAP_THIRD => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::ToggleThird));
        }
        HK_SNAP_TWO_THIRDS => {
            with_runtime(|rt| perform_snap(&mut rt.snap_state, SnapAction::ToggleTwoThirds));
        }
        id if (HK_SPACE_SWITCH_BASE + 1..=HK_SPACE_SWITCH_BASE + 9).contains(&id) => {
            let space_idx = (id - HK_SPACE_SWITCH_BASE) as c_int;
            std::thread::spawn(move || {
                switch_to_space_index(space_idx);
            });
        }
        id if (HK_MOVE_TO_WS_BASE + 1..=HK_MOVE_TO_WS_BASE + 9).contains(&id) => {
            let target_space = (id - HK_MOVE_TO_WS_BASE) as c_int;
            std::thread::spawn(move || {
                move_focused_app_to_space_index(target_space);
            });
        }
        id if (HK_QUICK_LAUNCH_BASE..HK_QUICK_LAUNCH_BASE + 16).contains(&id) => {
            let idx = (id - HK_QUICK_LAUNCH_BASE) as usize;
            let target = with_runtime(|rt| rt.cfg.quick_launch.get(idx).map(|q| q.target.clone())).flatten();
            if let Some(t) = target {
                if let Ok(c) = CString::new(t.as_str()) {
                    unsafe { ss_trigger_quick_launch(c.as_ptr()) };
                }
            }
        }
        _ => {}
    }
}

fn active_display(displays: &[engine::LiveDisplay]) -> Option<&engine::LiveDisplay> {
    let focused_sid = unsafe { ss_focused_space_id() };
    if focused_sid != 0 {
        if let Some(d) = displays.iter().find(|d| d.current_space_id == focused_sid || d.space_ids.contains(&focused_sid)) {
            return Some(d);
        }
    }
    displays.first()
}

fn switch_to_space_index(space_idx: c_int) {
    if !(1..=9).contains(&space_idx) {
        return;
    }
    let displays = read_live_displays();
    let Some(d) = active_display(&displays) else { return };
    let Some(&sid) = d.space_ids.get((space_idx - 1) as usize) else { return };
    if d.current_space_id == sid {
        return;
    }
    let wins = read_live_windows_ex(false);
    let other_pids: std::collections::HashSet<i32> = wins
        .iter()
        .filter(|w| w.space_id != sid)
        .map(|w| w.pid)
        .collect();
    let hint_pid = wins
        .iter()
        .find(|w| w.space_id == sid && !other_pids.contains(&w.pid))
        .map(|w| w.pid)
        .unwrap_or(0);
    let switched = unsafe { ss_focus_space_with_hint_pid(sid, space_idx, hint_pid, 900) };
    if switched != 0 {
        let cur_set: std::collections::HashSet<u64> = [sid].into_iter().collect();
        if let Some(top_win) = wins
            .iter()
            .find(|w| w.space_id == sid && (w.fullscreen || engine::is_real_live_window(w, &cur_set)))
        {
            unsafe { ss_focus_window(top_win.pid, top_win.win_id) };
        }
    }
}

fn move_focused_app_to_space_index(space_idx: c_int) {
    if !(1..=9).contains(&space_idx) {
        return;
    }
    let displays = read_live_displays();
    let Some(d) = active_display(&displays) else { return };
    let Some(&target_sid) = d.space_ids.get((space_idx - 1) as usize) else { return };
    let cur_sid = d.current_space_id;
    if cur_sid == 0 || cur_sid == target_sid {
        return;
    }
    let cfg = with_runtime(|rt| rt.cfg.clone()).unwrap_or_default();
    let cur_set: std::collections::HashSet<u64> = [cur_sid].into_iter().collect();
    let wins = read_live_windows_ex(false);
    let Some(front_win) = wins.iter().find(|w| {
        w.space_id == cur_sid
            && !engine::is_ignored_or_skipped(&w.bundle_id, &cfg)
            && (w.fullscreen || engine::is_real_live_window(w, &cur_set))
    }) else {
        return;
    };
    let move_timeout = if unsafe { ss_is_macos_27_3_or_newer() } != 0 { 600 } else { 300 };
    // Try single-window move first so other windows of the same app on other Spaces stay untouched!
    let mut moved = unsafe { ss_move_window_to_space(front_win.win_id, target_sid, move_timeout) };
    if moved == 0 {
        // Fallback to per-app move only if this app has no windows on other Spaces
        let has_other_space_wins = wins
            .iter()
            .any(|w| w.pid == front_win.pid && w.space_id != cur_sid);
        if !has_other_space_wins {
            let wids: Vec<u32> = wins
                .iter()
                .filter(|w| w.pid == front_win.pid && w.space_id == cur_sid)
                .map(|w| w.win_id)
                .collect();
            moved = unsafe {
                ss_move_pid_windows_to_space(
                    front_win.pid,
                    wids.as_ptr(),
                    wids.len() as c_int,
                    target_sid,
                    0,
                    250,
                )
            };
        }
    }
    if moved != 0 {
        let zh = cfg.language.is_zh();
        let msg = if zh {
            format!("已将「{}」移至桌面 {}", front_win.app_name, space_idx)
        } else {
            format!("Moved \"{}\" to Desktop {}", front_win.app_name, space_idx)
        };
        show_toast(&msg, 1.1);
    }
}

extern "C" fn on_palette_query(mode: c_int, q_ptr: *const c_char) {
    let query = if q_ptr.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(q_ptr) }.to_string_lossy().into_owned()
    };
    let pmode = PaletteMode::from_c(mode);
    with_runtime(|rt| {
        rebuild_and_push_palette(rt, pmode, &query, 0);
    });
}

extern "C" fn on_palette_delete(mode: c_int, row_idx: c_int, q_ptr: *const c_char) {
    let query = if q_ptr.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(q_ptr) }.to_string_lossy().into_owned()
    };
    let pmode = PaletteMode::from_c(mode);
    let target_name = with_runtime(|rt| {
        if row_idx < 0 || (row_idx as usize) >= rt.palette_rows.len() {
            return None;
        }
        match &rt.palette_rows[row_idx as usize].action {
            PaletteAction::RestoreLayout(n) | PaletteAction::DeleteDirect(n) => Some(n.clone()),
            _ => None,
        }
    })
    .flatten();

    if let Some(name) = target_name {
        let _ = do_delete_session_by_name(&name);
        with_runtime(|rt| {
            rebuild_and_push_palette(rt, pmode, &query, row_idx);
        });
    }
}

extern "C" fn on_palette_select(row_idx: c_int, cmd_held: c_int, alt_held: c_int) {
    let picked = with_runtime(|rt| {
        if row_idx < 0 || (row_idx as usize) >= rt.palette_rows.len() {
            None
        } else {
            Some(rt.palette_rows[row_idx as usize].action.clone())
        }
    })
    .flatten();

    let Some(action) = picked else { return };
    unsafe { ss_close_palette() };

    match action {
        PaletteAction::RestoreLayout(name) => {
            if cmd_held != 0 {
                do_save_by_name(&name);
            } else if alt_held != 0 {
                let _ = do_delete_session_by_name(&name);
            } else if let Some(layout) = with_runtime(|rt| rt.store.find_by_name(&name)).flatten() {
                do_restore_layout(layout);
            }
        }
        PaletteAction::SwitchPrevious => {
            let prev = with_runtime(|rt| rt.last_snapshot.clone()).flatten();
            if let Some(layout) = prev {
                do_restore_layout(layout);
            } else {
                let zh = is_zh_ui();
                show_toast(
                    if zh {
                        "暂无可切回的上一个桌面状态"
                    } else {
                        "No previous desktop state to switch back to yet"
                    },
                    2.0,
                );
            }
        }
        PaletteAction::SaveDirect(name) => do_save_by_name(&name),
        PaletteAction::SaveInteractive => do_save_interactive(),
        PaletteAction::DeleteDirect(name) => {
            let _ = do_delete_session_by_name(&name);
        }
        PaletteAction::AddReminder(raw_body) => {
            let zh = is_zh_ui();
            match do_add_reminder_raw(&raw_body, zh) {
                Ok(msg) => show_toast(&msg, 2.4),
                Err(e) => show_toast(
                    &if zh {
                        format!("提醒添加失败: {}", e)
                    } else {
                        format!("Reminder error: {}", e)
                    },
                    3.2,
                ),
            }
        }
        PaletteAction::OpenSettings => do_open_settings(),
        PaletteAction::ToggleLanguage => {
            let next = if is_zh_ui() { UiLanguage::En } else { UiLanguage::Zh };
            do_set_language(next, true);
        }
        PaletteAction::ToggleMenuIcon => {
            let (vis, zh) = with_runtime(|rt| {
                rt.menu_visible = !rt.menu_visible;
                rt.cfg.show_menu_icon = rt.menu_visible;
                let _ = rt.cfg.save_to_dir(&rt.config_dir);
                refresh_menu_bar(rt);
                (rt.menu_visible, rt.cfg.language.is_zh())
            })
            .unwrap_or((false, true));
            show_toast(
                if zh {
                    if vis {
                        "\u{2713} 已显示顶部菜单栏图标"
                    } else {
                        "已隐藏菜单栏图标 — 随时重新打开 Spacemux.app 即可唤出设置"
                    }
                } else if vis {
                    "\u{2713} Menu bar icon enabled"
                } else {
                    "Menu bar icon hidden — reopen Spacemux.app anytime to open Settings"
                },
                2.5,
            );
        }
        PaletteAction::OpenConfig => {
            if let Some(p) = with_runtime(|rt| rt.config_dir.join("config.toml")) {
                if let Ok(c) = CString::new(p.to_string_lossy().as_bytes()) {
                    unsafe { ss_open_file_in_editor(c.as_ptr()) };
                }
            }
        }
        PaletteAction::Reload => do_reload(),
        PaletteAction::QuitApp => {
            unsafe { ss_quit_app() };
        }
        PaletteAction::Noop => {}
    }
}

extern "C" fn on_url(url_ptr: *const c_char) {
    if url_ptr.is_null() {
        return;
    }
    let raw = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
    let without_scheme = raw.strip_prefix("spacemux://").unwrap_or(&raw);
    let (host, query) = without_scheme
        .split_once('?')
        .unwrap_or((without_scheme, ""));
    let action = host.trim_matches('/');

    let mut params: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            params.insert(k.to_string(), url_decode(v));
        }
    }

    match action {
        "palette" => open_palette_in_mode(PaletteMode::Normal, ""),
        "delete" => open_palette_in_mode(PaletteMode::Delete, ""),
        "settings" => do_open_settings(),
        "reload" => do_reload(),
        "remind" => {
            if let Some(q) = params.get("q").filter(|s| !s.trim().is_empty()) {
                let zh = is_zh_ui();
                match do_add_reminder_raw(q, zh) {
                    Ok(msg) => show_toast(&msg, 2.4),
                    Err(e) => show_toast(
                        &if zh {
                            format!("提醒添加失败: {}", e)
                        } else {
                            format!("Reminder error: {}", e)
                        },
                        3.2,
                    ),
                }
            } else {
                open_palette_in_mode(PaletteMode::Reminder, "");
            }
        }
        "save" | "new" => {
            if let Some(name) = params.get("name").filter(|s| !s.is_empty()) {
                do_save_by_name(name);
            } else {
                do_save_interactive();
            }
        }
        "last" | "prev" | "undo" => {
            let prev = with_runtime(|rt| rt.last_snapshot.clone()).flatten();
            if let Some(layout) = prev {
                do_restore_layout(layout);
            }
        }
        "restore" | "attach" => {
            if let Some(name) = params.get("name").filter(|s| !s.is_empty()) {
                if let Some(l) = with_runtime(|rt| rt.store.find_by_name(name)).flatten() {
                    do_restore_layout(l);
                }
            } else if let Some(s) = params.get("slot").and_then(|s| s.parse::<u8>().ok()) {
                if let Some(l) = with_runtime(|rt| rt.store.find_by_slot(s)).flatten() {
                    do_restore_layout(l);
                }
            }
        }
        _ => {}
    }
}

extern "C" fn on_menu(action_id: c_int, idx: c_int) {
    match action_id {
        1 => open_palette_in_mode(PaletteMode::Normal, ""),
        2 => open_palette_in_mode(PaletteMode::Reminder, ""),
        3 => do_save_interactive(),
        4 => do_open_settings(),
        5 => {
            let (enabled, zh) = with_runtime(|rt| {
                rt.cfg.auto_launch = !rt.cfg.auto_launch;
                let _ = rt.cfg.save_to_dir(&rt.config_dir);
                sync_auto_launch(rt.cfg.auto_launch);
                refresh_menu_bar(rt);
                (rt.cfg.auto_launch, rt.cfg.language.is_zh())
            })
            .unwrap_or((false, true));
            show_toast(
                if zh {
                    if enabled {
                        "\u{2713} 已开启开机自动启动"
                    } else {
                        "已关闭开机自动启动"
                    }
                } else if enabled {
                    "\u{2713} Launch at Login enabled"
                } else {
                    "Launch at Login disabled"
                },
                1.8,
            );
        }
        6 => {
            let zh = with_runtime(|rt| {
                rt.menu_visible = false;
                rt.cfg.show_menu_icon = false;
                let _ = rt.cfg.save_to_dir(&rt.config_dir);
                refresh_menu_bar(rt);
                rt.cfg.language.is_zh()
            })
            .unwrap_or(true);
            show_toast(
                if zh {
                    "已隐藏菜单栏图标 — 随时重新打开 Spacemux.app 即可唤出设置"
                } else {
                    "Menu bar icon hidden — reopen Spacemux.app anytime to open Settings"
                },
                2.8,
            );
        }
        7 => {
            unsafe { ss_quit_app() };
        }
        8 => do_set_language(UiLanguage::Zh, true),
        9 => do_set_language(UiLanguage::En, true),
        10 => do_reload(),
        11 => {
            if let Some(p) = with_runtime(|rt| rt.config_dir.join("config.toml")) {
                if let Ok(c) = CString::new(p.to_string_lossy().as_bytes()) {
                    unsafe { ss_open_file_in_editor(c.as_ptr()) };
                }
            }
        }
        12 => open_palette_in_mode(PaletteMode::Delete, ""),
        100 => {
            let picked = with_runtime(|rt| rt.store.sorted_list().get(idx as usize).cloned()).flatten();
            if let Some(l) = picked {
                do_restore_layout(l);
            }
        }
        200 => {
            let picked = with_runtime(|rt| rt.store.sorted_list().get(idx as usize).map(|l| l.name.clone())).flatten();
            if let Some(name) = picked {
                let _ = do_delete_session_by_name(&name);
            }
        }
        _ => {}
    }
}

extern "C" fn on_session_action(action_id: c_int, name_ptr: *const c_char) {
    let name = if name_ptr.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(name_ptr) }.to_string_lossy().into_owned()
    };
    match action_id {
        0 => {
            if let Some(layout) = with_runtime(|rt| rt.store.find_by_name(&name)).flatten() {
                do_restore_layout(layout);
            }
        }
        1 => {
            let _ = do_delete_session_by_name(&name);
        }
        2 => {
            do_save_interactive();
        }
        _ => {}
    }
}

extern "C" fn on_language_change(lang_id: c_int) {
    let lang = if lang_id == 0 { UiLanguage::Zh } else { UiLanguage::En };
    do_set_language(lang, false);
}

extern "C" fn on_settings_recording(is_recording: c_int) {
    if is_recording != 0 {
        unsafe { ss_clear_hotkeys() };
    } else {
        with_runtime(|rt| register_all_hotkeys(rt));
    }
}

extern "C" fn on_settings_save(model_ptr: *const CSettingsModel) {
    if model_ptr.is_null() {
        return;
    }
    let m = unsafe { &*model_ptr };
    let zh = with_runtime(|rt| {
        rt.cfg.language = if m.language == 0 { UiLanguage::Zh } else { UiLanguage::En };
        rt.cfg.auto_launch = m.auto_launch != 0;
        rt.cfg.show_menu_icon = m.show_menu_icon != 0;
        rt.menu_visible = rt.cfg.show_menu_icon;
        rt.cfg.other_apps_action = match m.other_apps_mode {
            1 => OtherAppsAction::Hide,
            2 => OtherAppsAction::None,
            _ => OtherAppsAction::Quit,
        };
        rt.cfg.extra_windows_action = match m.extra_windows_mode {
            1 => ExtraWindowsAction::Minimize,
            2 => ExtraWindowsAction::Close,
            _ => ExtraWindowsAction::Keep,
        };
        rt.cfg.close_finder_on_restore = m.close_finder_on_restore != 0;
        rt.cfg.lock_space_order = m.lock_space_order != 0;
        rt.cfg.enable_left_opt_space_switch = m.enable_left_opt_space_switch != 0;
        rt.cfg.left_opt_space_count = m.left_opt_space_count.clamp(1, 9) as u8;
        rt.cfg.enable_window_snap = m.enable_window_snap != 0;

        let lm = string_to_combo(&c_buf_to_string(&m.layout_mods));
        if !lm.is_empty() {
            rt.cfg.hotkeys.layout_mods = lm;
        }
        let pal = string_to_combo(&c_buf_to_string(&m.palette_combo));
        if !pal.is_empty() {
            rt.cfg.hotkeys.palette = pal;
        }
        let sav = string_to_combo(&c_buf_to_string(&m.save_combo));
        if !sav.is_empty() {
            rt.cfg.hotkeys.save = sav;
        }
        let del = string_to_combo(&c_buf_to_string(&m.delete_combo));
        if !del.is_empty() {
            rt.cfg.hotkeys.delete = del;
        }
        let rel = string_to_combo(&c_buf_to_string(&m.reload_combo));
        if !rel.is_empty() {
            rt.cfg.hotkeys.reload = rel;
        }
        let rem = string_to_combo(&c_buf_to_string(&m.reminder_combo));
        if !rem.is_empty() {
            rt.cfg.hotkeys.reminder = rem;
        }

        let sl = string_to_combo(&c_buf_to_string(&m.snap_left));
        if !sl.is_empty() { rt.cfg.snap_keys.left_half = sl; }
        let sr = string_to_combo(&c_buf_to_string(&m.snap_right));
        if !sr.is_empty() { rt.cfg.snap_keys.right_half = sr; }
        let st = string_to_combo(&c_buf_to_string(&m.snap_top));
        if !st.is_empty() { rt.cfg.snap_keys.top_half = st; }
        let sb = string_to_combo(&c_buf_to_string(&m.snap_bottom));
        if !sb.is_empty() { rt.cfg.snap_keys.bottom_half = sb; }
        let sm = string_to_combo(&c_buf_to_string(&m.snap_max));
        if !sm.is_empty() { rt.cfg.snap_keys.maximize = sm; }
        let s3 = string_to_combo(&c_buf_to_string(&m.snap_third));
        if !s3.is_empty() { rt.cfg.snap_keys.toggle_third = s3; }
        let s23 = string_to_combo(&c_buf_to_string(&m.snap_two_thirds));
        if !s23.is_empty() { rt.cfg.snap_keys.toggle_two_thirds = s23; }

        let qc = m.quick_launch_count.clamp(0, 16) as usize;
        let mut ql_list = Vec::with_capacity(qc);
        for e in m.quick_launch.iter().take(qc) {
            let target = c_buf_to_string(&e.target).trim().to_string();
            if target.is_empty() {
                continue;
            }
            ql_list.push(QuickLaunchItem {
                name: c_buf_to_string(&e.name).trim().to_string(),
                target,
                keys: string_to_combo(&c_buf_to_string(&e.combo)),
                enabled: e.enabled != 0,
            });
        }
        rt.cfg.quick_launch = ql_list;

        let _ = rt.cfg.save_to_dir(&rt.config_dir);
        if rt.cfg.lock_space_order {
            unsafe { ss_lock_mru_spaces_if_needed() };
        }
        sync_auto_launch(rt.cfg.auto_launch);
        unsafe { ss_set_ui_language(if rt.cfg.language.is_zh() { 1 } else { 0 }) };
        register_all_hotkeys(rt);
        refresh_menu_bar(rt);
        rt.cfg.language.is_zh()
    })
    .unwrap_or(true);
    show_toast(
        if zh {
            "\u{2713} Spacemux 设置已保存并生效"
        } else {
            "\u{2713} Spacemux settings saved & applied"
        },
        1.8,
    );
}

fn url_decode(s: &str) -> String {
    let mut out = Vec::with_capacity(s.len());
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
            out.push(bytes[i]);
            i += 1;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_flag_target<'a>(args: &'a [String], flag: &str) -> Option<&'a str> {
    if args.len() >= 3 && args[1] == flag {
        Some(args[2].as_str())
    } else if args.len() >= 2 && !args[1].starts_with('-') {
        Some(args[1].as_str())
    } else {
        None
    }
}

fn print_ai_guide(dir: &Path, store: &LayoutStore) {
    println!("# Spacemux AI Customization Guide (`spacemux ai`)");
    println!();
    println!("## 1. File Paths");
    println!("- Config TOML : `{}`", dir.join("config.toml").display());
    println!("- Sessions JSON: `{}`", store.store_path().display());
    println!("- Apply edits  : `spacemux reload`");
    println!();
    println!("## 2. Valid Key Names (`keycodes.rs`)");
    println!("- Modifiers: {}", CANONICAL_MODIFIERS.iter().map(|m| format!("`{}`", m)).collect::<Vec<_>>().join(", "));
    println!("- Keys     : {}", CANONICAL_KEYS.iter().map(|k| format!("`{}`", k)).collect::<Vec<_>>().join(", "));
    println!();
    println!("## 3. Running Regular Apps (Live Bundle IDs)");
    let mut running: Vec<CRunningAppInfo> = unsafe { vec![std::mem::zeroed(); 160] };
    let count = unsafe { ss_list_running_apps(running.as_mut_ptr(), running.len() as c_int) };
    let mut seen = std::collections::HashSet::new();
    for app in running.iter().take(count.max(0) as usize) {
        if app.is_regular == 0 {
            continue;
        }
        let bid = c_buf_to_string(&app.bundle_id);
        if bid.is_empty() || !seen.insert(bid.clone()) {
            continue;
        }
        let name = c_buf_to_string(&app.app_name);
        let path = c_buf_to_string(&app.app_path);
        println!("- `{}` | {} | `{}`", bid, name, path);
    }
    println!();
    println!("## 4. Saved Sessions");
    let list = store.sorted_list();
    if list.is_empty() {
        println!("- (none yet)");
    } else {
        for s in list {
            let slot = s.slot.map(|n| format!("slot {}", n)).unwrap_or_else(|| "no slot".into());
            println!("- `{}` ({}, {} windows): {}", s.name, slot, s.windows.len(), summarize_snapshot(&s, true));
        }
    }
    println!();
    println!("## 5. `config.toml` Schema");
    println!("```toml");
    println!("{}", default_config_template().trim());
    println!("```");
}

fn print_help() {
    println!(
        "\
Spacemux v{} — tmux for macOS Desktops (multi-Space sessions, Z-order, snapping, quick launch & reminders)

USAGE:
  spacemux                             Start Spacemux background app (with Menu Bar icon)
  spacemux ls | list                   List all saved desktop sessions
  spacemux new [-s] <name> | save      Save or overwrite current desktop session (with Z-order)
  spacemux attach [-t] <name|slot>     Attach/restore a session by name or slot (1..9)
  spacemux kill-session [-t] <name>    Delete a saved session
  spacemux capture-preview             Preview live windows & Z-order across all Spaces
  spacemux remind <text...>            Add reminder to Apple Reminders via EventKit (<2ms)
  spacemux ai                          Print AI-friendly schema, live App Bundle IDs & CLI guide
  spacemux settings                    Open graphical Settings & Shortcut Recorder window
  spacemux palette                     Open frosted-glass session & reminder palette
  spacemux reload                      Hot-reload ~/.config/spacemux/config.toml
  spacemux doctor                      Verify Accessibility, SkyLight, EventKit & Spaces
  spacemux --version                   Print version",
        env!("CARGO_PKG_VERSION")
    );
}

fn notify_daemon_reload() {
    if std::env::var("SPACEMUX_CONFIG_DIR").is_ok() {
        return;
    }
    let _ = Command::new("open").arg("-g").arg("spacemux://reload").status();
}

fn acquire_single_instance_lock(dir: &Path) -> Option<std::fs::File> {
    use std::os::unix::io::AsRawFd;
    let _ = std::fs::create_dir_all(dir);
    let lock_path = dir.join("spacemux.lock");
    let file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .open(lock_path)
        .ok()?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc == 0 {
        Some(file)
    } else {
        None
    }
}

fn run_cli(args: &[String]) -> i32 {
    let dir = default_config_dir();
    let cfg = Config::load_or_create(&dir);
    let store = LayoutStore::new(dir.clone(), cfg.max_backups);

    match args[0].as_str() {
        "-V" | "--version" | "version" => {
            println!("spacemux {}", env!("CARGO_PKG_VERSION"));
            0
        }
        "-h" | "--help" | "help" => {
            print_help();
            0
        }
        "ai" | "ai-guide" => {
            print_ai_guide(&dir, &store);
            0
        }
        "doctor" => {
            let ax = unsafe { ss_has_accessibility_permission(0) } != 0;
            let post_ev = unsafe { ss_has_post_event_access() } != 0;
            let is_27_3 = unsafe { ss_is_macos_27_3_or_newer() } != 0;
            let coredock = unsafe { ss_coredock_drag_available() } != 0;
            let bridged = unsafe { ss_bridged_move_available() } != 0;
            let rem_st = unsafe { ss_reminders_auth_status() };
            let rem_str = match rem_st {
                3 | 4 => "GRANTED (EventKit direct write ready)",
                0 => "NOT YET REQUESTED (will prompt once on first reminder)",
                _ => "DENIED (Enable in System Settings -> Privacy & Security -> Reminders)",
            };
            let displays = read_live_displays();
            let wins = read_live_windows();
            println!("=== Spacemux v{} System Check ===", env!("CARGO_PKG_VERSION"));
            println!("Config directory        : {}", dir.display());
            if is_27_3 {
                println!(
                    "System & App Override   : {}",
                    if ax {
                        "YES"
                    } else {
                        "NO (macOS 27.3+: add manually in System Settings -> Privacy & Security -> System & App Protection Override)"
                    }
                );
                println!(
                    "PostEvent (CGEventPost) : {}",
                    if post_ev {
                        "YES"
                    } else {
                        "NO (required for per-window CoreDock Space moves & native Space shortcuts)"
                    }
                );
                println!(
                    "Multi-Space engine      : {}",
                    if coredock && post_ev {
                        "macOS 27.3+ SIP-safe CoreDock Drag + Symbolic HotKey (per-window) & SLSProcessAssignToSpace (per-app)"
                    } else if coredock {
                        "macOS 27.3+ CoreDock Drag READY (awaiting System & App Protection Override / PostEvent permission); per-app SLSProcessAssignToSpace active"
                    } else {
                        "macOS 27.3+ per-app SLSProcessAssignToSpace only (CoreDock drag symbols unavailable)"
                    }
                );
            } else {
                println!(
                    "Accessibility granted   : {}",
                    if ax {
                        "YES"
                    } else {
                        "NO (Enable in System Settings -> Privacy & Security -> Accessibility)"
                    }
                );
                println!(
                    "Multi-Space engine      : {}",
                    if bridged {
                        "Native SkyLight Multi-Space (Bridged per-window + SLSProcessAssignToSpace)"
                    } else {
                        "Native SkyLight Multi-Space (fallback)"
                    }
                );
            }
            println!("Apple Reminders EventKit: {}", rem_str);
            println!("Active displays         : {}", displays.len());
            for d in &displays {
                println!(
                    "  Display {} ({:.0}x{:.0}) : {} Spaces (current={})",
                    d.index, d.frame.w, d.frame.h, d.space_ids.len(), d.current_space_id
                );
            }
            println!("Visible/off-Space wins  : {}", wins.len());
            println!("Saved sessions          : {}", store.sorted_list().len());
            println!("Quick Launch bindings   : {}", cfg.quick_launch.iter().filter(|q| q.enabled).count());
            for ql in cfg.quick_launch.iter().filter(|q| q.enabled) {
                println!("  {} -> {} ({})", pretty_combo(&ql.keys), ql.name, ql.target);
            }
            match cfg.validate() {
                Ok(()) => println!("Config validation       : OK"),
                Err(errs) => {
                    println!("Config validation       : {} warning(s)", errs.len());
                    for e in errs {
                        println!("  - {}", e);
                    }
                }
            }
            0
        }
        "ls" | "list" | "list-sessions" => {
            let list = store.sorted_list();
            if list.is_empty() {
                println!("No sessions saved yet. Run `spacemux new Base` or press Ctrl+Opt+Cmd+W.");
                return 0;
            }
            for item in list {
                let slot = item
                    .slot
                    .map(|s| format!("[{}{}]", pretty_mods(&cfg.hotkeys.layout_mods), s))
                    .unwrap_or_else(|| "[unassigned]".into());
                println!(
                    "{:<16} {:<12} ({} windows)  {}",
                    item.name,
                    slot,
                    item.windows.len(),
                    summarize_snapshot(&item, true)
                );
            }
            0
        }
        "capture-preview" => match capture_snapshot(&cfg) {
            Ok(snap) => {
                println!(
                    "Captured {} windows across {} display(s) (Z-order 0 = topmost per Space):",
                    snap.windows.len(),
                    snap.monitor_count
                );
                for w in &snap.windows {
                    println!(
                        "  Space {} [z={}]  {:<16} {:.0}x{:.0}",
                        w.space_index,
                        w.z_index,
                        if !w.app_name.is_empty() { &w.app_name } else { &w.name },
                        w.frame.w * snap.displays.get(w.display_index.saturating_sub(1)).map(|d| d.frame.w).unwrap_or(1.0),
                        w.frame.h * snap.displays.get(w.display_index.saturating_sub(1)).map(|d| d.frame.h).unwrap_or(1.0),
                    );
                }
                0
            }
            Err(e) => {
                eprintln!("Error: {}", e);
                1
            }
        },
        "save" | "new" | "new-session" => {
            let Some(name) = parse_flag_target(args, "-s") else {
                eprintln!("Usage: spacemux new [-s] <name>");
                return 2;
            };
            match capture_snapshot(&cfg) {
                Ok(snap) => {
                    let count = snap.windows.len();
                    match store.upsert(name, snap, cfg.hotkeys.max_slots) {
                        Ok((slot, over)) => {
                            notify_daemon_reload();
                            println!(
                                "{} \"{}\" (slot: {}, {} windows)",
                                if over { "Updated" } else { "Saved" },
                                name,
                                slot.map(|s| s.to_string()).unwrap_or_else(|| "none".into()),
                                count
                            );
                            0
                        }
                        Err(e) => {
                            eprintln!("Save error: {}", e);
                            1
                        }
                    }
                }
                Err(e) => {
                    eprintln!("Capture error: {}", e);
                    1
                }
            }
        }
        "restore" | "attach" | "a" | "switch" => {
            let Some(target) = parse_flag_target(args, "-t") else {
                eprintln!("Usage: spacemux attach [-t] <name|slot>");
                return 2;
            };
            let found = target
                .parse::<u8>()
                .ok()
                .and_then(|s| store.find_by_slot(s))
                .or_else(|| store.find_by_name(target));
            let Some(layout) = found else {
                eprintln!("Session \"{}\" not found", target);
                return 1;
            };
            match restore_snapshot(&layout, &cfg, &dir) {
                Ok(outcome) => {
                    println!("Attached \"{}\" in {} ms", layout.name, outcome.elapsed_ms);
                    0
                }
                Err(e) => {
                    eprintln!("Restore error: {}", e);
                    1
                }
            }
        }
        "delete" | "rm" | "kill-session" => {
            let Some(name) = parse_flag_target(args, "-t") else {
                eprintln!("Usage: spacemux kill-session [-t] <name>");
                return 2;
            };
            match store.delete(name) {
                Ok(Some((k, _))) => {
                    notify_daemon_reload();
                    println!("Deleted session \"{}\"", k);
                    0
                }
                Ok(None) => {
                    eprintln!("Session \"{}\" not found", name);
                    1
                }
                Err(e) => {
                    eprintln!("Delete error: {}", e);
                    1
                }
            }
        }
        "remind" | "r" => {
            let body = args[1..].join(" ");
            if body.trim().is_empty() {
                eprintln!("Usage: spacemux remind \"明天下午3点开会 #工作\"");
                return 2;
            }
            match do_add_reminder_raw(&body, cfg.language.is_zh()) {
                Ok(msg) => {
                    println!("{}", msg);
                    0
                }
                Err(e) => {
                    eprintln!("Reminder error: {}", e);
                    1
                }
            }
        }
        "import" => {
            let Some(src) = args.get(1) else {
                eprintln!("Usage: spacemux import <path-to-layouts.json>");
                return 2;
            };
            let Ok(raw) = std::fs::read_to_string(src) else {
                eprintln!("Could not read {}", src);
                return 1;
            };
            let Ok(parsed) = serde_json::from_str::<LayoutStoreData>(&raw) else {
                eprintln!("Invalid JSON format in {}", src);
                return 1;
            };
            let count = parsed.layouts.len();
            if let Err(e) = store.save(parsed) {
                eprintln!("Save error: {}", e);
                return 1;
            }
            notify_daemon_reload();
            println!("Imported {} session(s) into {}", count, store.store_path().display());
            0
        }
        "palette" => {
            let _ = Command::new("open").arg("-g").arg("spacemux://palette").status();
            0
        }
        "settings" => {
            let _ = Command::new("open").arg("-g").arg("spacemux://settings").status();
            0
        }
        "reload" => {
            let _ = Command::new("open").arg("-g").arg("spacemux://reload").status();
            0
        }
        other => {
            eprintln!("Unknown command: {}", other);
            print_help();
            2
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let clean_args: Vec<String> = args
        .into_iter()
        .filter(|a| !a.starts_with("-psn_"))
        .collect();

    if !clean_args.is_empty() {
        std::process::exit(run_cli(&clean_args));
    }

    let config_dir = default_config_dir();
    let Some(_instance_lock) = acquire_single_instance_lock(&config_dir) else {
        // Already running: open Settings in the existing daemon instead of launching a duplicate!
        let _ = Command::new("open").arg("-g").arg("spacemux://settings").status();
        return;
    };
    let (cfg, config_parse_error) = Config::load_or_create_with_status(&config_dir);
    let store = LayoutStore::new(config_dir.clone(), cfg.max_backups);
    let menu_visible = cfg.show_menu_icon;

    if cfg.lock_space_order {
        unsafe { ss_lock_mru_spaces_if_needed() };
    }
    sync_auto_launch(cfg.auto_launch);

    append_log(&config_dir, "Spacemux daemon starting (stealth zero-tap native multi-space)");

    let rt = AppRuntime {
        config_dir,
        cfg,
        config_parse_error,
        store,
        snap_state: SnapState::default(),
        palette_rows: Vec::new(),
        palette_mode: PaletteMode::Normal,
        last_palette_query: String::new(),
        menu_visible,
        last_snapshot: None,
    };

    let _ = RUNTIME.set(Mutex::new(rt));
    with_runtime(|r| {
        unsafe { ss_set_ui_language(if r.cfg.language.is_zh() { 1 } else { 0 }) };
        let conflicts = register_all_hotkeys(r);
        refresh_menu_bar(r);
        if r.config_parse_error.is_some() {
            let msg = if r.cfg.language.is_zh() {
                "\u{26a0} config.toml 语法错误，已备份为 config.toml.broken"
            } else {
                "\u{26a0} config.toml syntax error — backed up to config.toml.broken"
            };
            show_toast(msg, 4.5);
        } else if !conflicts.is_empty() {
            let msg = if r.cfg.language.is_zh() {
                format!("\u{26a0} {} 个快捷键被其他应用占用：{}", conflicts.len(), conflicts[0])
            } else {
                format!("\u{26a0} {} hotkey conflict(s): {}", conflicts.len(), conflicts[0])
            };
            show_toast(&msg, 4.0);
        } else if unsafe { ss_is_macos_27_3_or_newer() } != 0 && unsafe { ss_has_accessibility_permission(0) } == 0 {
            // Registers Spacemux under System Settings -> Recently Requested on macOS 27.3+ (no system dialog is shown).
            let _ = unsafe { ss_has_accessibility_permission(1) };
            let msg = if r.cfg.language.is_zh() {
                "macOS 27.3+ 需手动授权：系统设置 → 隐私与安全性 → System & App Protection Override"
            } else {
                "macOS 27.3+ permission needed: System Settings -> Privacy & Security -> System & App Protection Override"
            };
            show_toast(msg, 5.5);
        }
    });

    unsafe {
        ss_run_app(
            on_hotkey,
            on_palette_query,
            on_palette_select,
            on_palette_delete,
            on_url,
            on_menu,
            on_settings_save,
            on_settings_recording,
            on_session_action,
            on_language_change,
        );
    }
}
