mod autolaunch;
mod config;
mod engine;
mod ffi;
mod fuzzy;
mod keycodes;
mod snap;
mod store;

use autolaunch::sync_auto_launch;
use config::{default_config_dir, Config};
use engine::{
    append_log, capture_snapshot, interactive_save_prompt, perform_snap, read_live_displays,
    read_live_windows, restore_snapshot, show_toast,
};
use ffi::*;
use fuzzy::{build_palette_rows, PaletteAction, PaletteRow};
use keycodes::{mac_keycode, parse_carbon_mods, parse_combo};
use snap::{SnapAction, SnapState};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_uint};
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use store::{summarize_snapshot, LayoutStore, LayoutStoreData};

const HK_SAVE: u32 = 1;
const HK_PALETTE: u32 = 2;
const HK_RELOAD: u32 = 3;
const HK_SLOT_BASE: u32 = 10; // 11..19 -> slots 1..9
const HK_SNAP_LEFT: u32 = 30;
const HK_SNAP_RIGHT: u32 = 31;
const HK_SNAP_TOP: u32 = 32;
const HK_SNAP_BOTTOM: u32 = 33;
const HK_SNAP_MAX: u32 = 34;
const HK_SNAP_THIRD: u32 = 35;
const HK_SNAP_TWO_THIRDS: u32 = 36;

struct AppRuntime {
    config_dir: PathBuf,
    cfg: Config,
    store: LayoutStore,
    snap_state: SnapState,
    palette_rows: Vec<PaletteRow>,
    menu_visible: bool,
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

fn register_all_hotkeys(rt: &AppRuntime) {
    unsafe { ss_clear_hotkeys() };
    let lmods = parse_carbon_mods(&rt.cfg.hotkeys.layout_mods);
    if let Some(kc) = mac_keycode(&rt.cfg.hotkeys.save_key) {
        unsafe { ss_register_hotkey(HK_SAVE, kc, lmods) };
    }
    if let Some(kc) = mac_keycode(&rt.cfg.hotkeys.palette_key) {
        unsafe { ss_register_hotkey(HK_PALETTE, kc, lmods) };
    }
    if let Some(kc) = mac_keycode(&rt.cfg.hotkeys.reload_key) {
        unsafe { ss_register_hotkey(HK_RELOAD, kc, lmods) };
    }
    for slot in 1..=rt.cfg.hotkeys.max_slots.min(9) {
        if let Some(kc) = mac_keycode(&slot.to_string()) {
            unsafe { ss_register_hotkey(HK_SLOT_BASE + slot as u32, kc, lmods) };
        }
    }

    if rt.cfg.enable_window_snap {
        let bindings = [
            (HK_SNAP_LEFT, &rt.cfg.snap_keys.left_half),
            (HK_SNAP_RIGHT, &rt.cfg.snap_keys.right_half),
            (HK_SNAP_TOP, &rt.cfg.snap_keys.top_half),
            (HK_SNAP_BOTTOM, &rt.cfg.snap_keys.bottom_half),
            (HK_SNAP_MAX, &rt.cfg.snap_keys.maximize),
            (HK_SNAP_THIRD, &rt.cfg.snap_keys.toggle_third),
            (HK_SNAP_TWO_THIRDS, &rt.cfg.snap_keys.toggle_two_thirds),
        ];
        for (id, spec) in bindings {
            if let Some((kc, mods)) = parse_combo(spec) {
                unsafe { ss_register_hotkey(id, kc, mods) };
            }
        }
    }

    unsafe {
        ss_configure_left_opt_tap(
            if rt.cfg.enable_left_opt_space_switch { 1 } else { 0 },
            rt.cfg.left_opt_space_count.clamp(1, 9) as i32,
        );
    }
}

fn refresh_menu_bar(rt: &AppRuntime) {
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
        ss_update_menu_layouts(ptrs.as_ptr(), slots.as_ptr(), list.len() as c_int);
    }
}

fn push_palette_rows_to_ui(rows: &[PaletteRow]) {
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
    let c_paths: Vec<CString> = rows
        .iter()
        .map(|r| CString::new(r.app_path.as_deref().unwrap_or("")).unwrap_or_default())
        .collect();

    let items: Vec<CPaletteItem> = (0..rows.len())
        .map(|i| CPaletteItem {
            title: c_titles[i].as_ptr(),
            subtitle: c_subs[i].as_ptr(),
            badge: c_badges[i].as_ptr(),
            app_path: c_paths[i].as_ptr(),
        })
        .collect();

    unsafe {
        ss_set_palette_items(items.as_ptr(), items.len() as c_int);
    }
}

fn do_save_by_name(name: &str) {
    let res = with_runtime(|rt| {
        let snap = capture_snapshot(&rt.cfg)?;
        let count = snap.windows.len();
        let (slot, over) = rt.store.upsert(name, snap, rt.cfg.hotkeys.max_slots)?;
        refresh_menu_bar(rt);
        Ok::<_, String>((count, slot, over))
    });

    match res {
        Some(Ok((count, slot, over))) => {
            let slot_hint = slot
                .map(|s| format!(" [\u{2303}\u{2325}\u{2318}{}]", s))
                .unwrap_or_default();
            let verb = if over { "Updated" } else { "Saved" };
            show_toast(&format!("\u{2713} {} \"{}\"{} ({} windows)", verb, name, slot_hint, count), 2.4);
        }
        Some(Err(e)) => show_toast(&format!("Save failed: {}", e), 2.8),
        None => {}
    }
}

fn do_save_interactive() {
    let snap_res = with_runtime(|rt| capture_snapshot(&rt.cfg));
    let Some(Ok(snap)) = snap_res else {
        show_toast("Failed to capture current workspace", 2.5);
        return;
    };
    if let Some(name) = interactive_save_prompt(&snap) {
        let res = with_runtime(|rt| {
            let count = snap.windows.len();
            let (slot, over) = rt.store.upsert(&name, snap, rt.cfg.hotkeys.max_slots)?;
            refresh_menu_bar(rt);
            Ok::<_, String>((count, slot, over))
        });
        if let Some(Ok((count, slot, over))) = res {
            let slot_hint = slot
                .map(|s| format!(" [\u{2303}\u{2325}\u{2318}{}]", s))
                .unwrap_or_default();
            let verb = if over { "Updated" } else { "Saved" };
            show_toast(&format!("\u{2713} {} \"{}\"{} ({} windows)", verb, name, slot_hint, count), 2.4);
        }
    }
}

fn do_restore_layout(layout: store::LayoutSnapshot) {
    if RESTORE_BUSY.swap(true, Ordering::SeqCst) {
        show_toast("Workspace switch already in progress…", 1.2);
        return;
    }
    let Some((cfg, dir)) = with_runtime(|rt| (rt.cfg.clone(), rt.config_dir.clone())) else {
        RESTORE_BUSY.store(false, Ordering::SeqCst);
        return;
    };

    show_toast(&format!("Switching to \"{}\"…", layout.name), 1.0);
    let res = restore_snapshot(&layout, &cfg, &dir);
    RESTORE_BUSY.store(false, Ordering::SeqCst);

    match res {
        Ok(ms) => show_toast(&format!("\u{2713} \"{}\" · {} ms", layout.name, ms), 1.8),
        Err(e) => show_toast(&format!("Restore error: {}", e), 3.0),
    }
}

fn do_reload() {
    with_runtime(|rt| {
        rt.cfg = Config::load_or_create(&rt.config_dir);
        rt.store = LayoutStore::new(rt.config_dir.clone(), rt.cfg.max_backups);
        rt.menu_visible = rt.cfg.show_menu_icon;
        if rt.cfg.lock_space_order {
            unsafe { ss_lock_mru_spaces_if_needed() };
        }
        sync_auto_launch(rt.cfg.auto_launch);
        register_all_hotkeys(rt);
        refresh_menu_bar(rt);
    });
    show_toast("\u{2713} SpaceSnap configuration reloaded", 1.6);
}

extern "C" fn on_hotkey(hotkey_id: c_uint) {
    match hotkey_id {
        HK_SAVE => do_save_interactive(),
        HK_PALETTE => {
            with_runtime(|rt| {
                let layouts = rt.store.sorted_list();
                rt.palette_rows = build_palette_rows(&layouts, "", rt.menu_visible);
                push_palette_rows_to_ui(&rt.palette_rows);
            });
            unsafe { ss_open_palette() };
        }
        HK_RELOAD => do_reload(),
        id if (HK_SLOT_BASE + 1..=HK_SLOT_BASE + 9).contains(&id) => {
            let slot = (id - HK_SLOT_BASE) as u8;
            let found = with_runtime(|rt| rt.store.find_by_slot(slot)).flatten();
            if let Some(layout) = found {
                do_restore_layout(layout);
            } else {
                show_toast(
                    &format!("Slot {} is empty — press \u{2303}\u{2325}\u{2318}W to save a workspace", slot),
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
        _ => {}
    }
}

extern "C" fn on_left_opt(space_idx: c_int) {
    if space_idx < 1 || space_idx > 9 {
        return;
    }
    // First try user's configured Mission Control shortcut (works for Ctrl+N OR Cmd+N!);
    // if disabled/unconfigured, fall back directly to SkyLight Space switch!
    let ok = unsafe { ss_trigger_native_space_shortcut(space_idx) };
    if ok == 0 {
        let displays = read_live_displays();
        if let Some(d) = displays.first() {
            if let Some(&sid) = d.space_ids.get((space_idx - 1) as usize) {
                unsafe { ss_focus_space(sid, space_idx, 500) };
            }
        }
    }
}

extern "C" fn on_palette_query(q_ptr: *const c_char) {
    let query = if q_ptr.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(q_ptr) }.to_string_lossy().into_owned()
    };
    with_runtime(|rt| {
        let layouts = rt.store.sorted_list();
        rt.palette_rows = build_palette_rows(&layouts, &query, rt.menu_visible);
        push_palette_rows_to_ui(&rt.palette_rows);
    });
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
                let res = with_runtime(|rt| {
                    let out = rt.store.delete(&name)?;
                    refresh_menu_bar(rt);
                    Ok::<_, String>(out)
                });
                if let Some(Ok(Some((k, _)))) = res {
                    show_toast(&format!("Deleted workspace \"{}\"", k), 2.0);
                }
            } else if let Some(layout) = with_runtime(|rt| rt.store.find_by_name(&name)).flatten() {
                do_restore_layout(layout);
            }
        }
        PaletteAction::SaveDirect(name) => do_save_by_name(&name),
        PaletteAction::SaveInteractive => do_save_interactive(),
        PaletteAction::DeleteDirect(name) => {
            let res = with_runtime(|rt| {
                let out = rt.store.delete(&name)?;
                refresh_menu_bar(rt);
                Ok::<_, String>(out)
            });
            if let Some(Ok(Some((k, _)))) = res {
                show_toast(&format!("Deleted workspace \"{}\"", k), 2.0);
            }
        }
        PaletteAction::ToggleMenuIcon => {
            let vis = with_runtime(|rt| {
                rt.menu_visible = !rt.menu_visible;
                refresh_menu_bar(rt);
                rt.menu_visible
            })
            .unwrap_or(false);
            show_toast(
                if vis { "Menu bar icon enabled" } else { "Stealth mode: menu bar icon hidden" },
                1.8,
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
        PaletteAction::QuitApp => unsafe { ss_quit_app() },
        PaletteAction::Noop => {}
    }
}

extern "C" fn on_url(url_ptr: *const c_char) {
    if url_ptr.is_null() {
        return;
    }
    let raw = unsafe { CStr::from_ptr(url_ptr) }.to_string_lossy();
    // Format: spacesnap://palette | spacesnap://reload | spacesnap://restore?name=Base | spacesnap://save?name=Base
    let without_scheme = raw.strip_prefix("spacesnap://").unwrap_or(&raw);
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
        "palette" => on_hotkey(HK_PALETTE),
        "reload" => do_reload(),
        "save" => {
            if let Some(name) = params.get("name").filter(|s| !s.is_empty()) {
                do_save_by_name(name);
            } else {
                do_save_interactive();
            }
        }
        "restore" => {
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
        1 => on_hotkey(HK_PALETTE),
        2 => do_save_interactive(),
        3 => {
            if let Some(p) = with_runtime(|rt| rt.config_dir.join("config.toml")) {
                if let Ok(c) = CString::new(p.to_string_lossy().as_bytes()) {
                    unsafe { ss_open_file_in_editor(c.as_ptr()) };
                }
            }
        }
        4 => do_reload(),
        5 => unsafe { ss_quit_app() },
        100 => {
            // Switch layout by sorted index
            let picked = with_runtime(|rt| rt.store.sorted_list().get(idx as usize).cloned()).flatten();
            if let Some(l) = picked {
                do_restore_layout(l);
            }
        }
        _ => {}
    }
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

fn print_help() {
    println!(
        "\
SpaceSnap v{} — Ultra-fast native macOS multi-Space workspace snapshot engine

USAGE:
  spacesnap                     Start SpaceSnap invisible background agent
  spacesnap list                List all saved workspace snapshots
  spacesnap capture-preview     Preview live windows across all macOS Spaces (read-only)
  spacesnap save <name>         Save or overwrite current multi-Space snapshot
  spacesnap restore <name|slot> Restore a workspace by name or slot (1..9)
  spacesnap delete <name>       Delete a saved workspace snapshot
  spacesnap import <json-file>  Import snapshots from an existing JSON file
  spacesnap palette             Open the frosted glass workspace search palette
  spacesnap reload              Reload ~/.config/spacesnap/config.toml
  spacesnap doctor              Verify Accessibility, SkyLight engine, and Spaces status
  spacesnap --version           Print version",
        env!("CARGO_PKG_VERSION")
    );
}

fn run_cli(args: &[String]) -> i32 {
    let dir = default_config_dir();
    let cfg = Config::load_or_create(&dir);
    let store = LayoutStore::new(dir.clone(), cfg.max_backups);

    match args[0].as_str() {
        "-V" | "--version" | "version" => {
            println!("spacesnap {}", env!("CARGO_PKG_VERSION"));
            0
        }
        "-h" | "--help" | "help" => {
            print_help();
            0
        }
        "doctor" => {
            let ax = unsafe { ss_has_accessibility_permission(0) } != 0;
            let bridged = unsafe { ss_bridged_move_available() } != 0;
            let displays = read_live_displays();
            let wins = read_live_windows();
            println!("=== SpaceSnap v{} System Check ===", env!("CARGO_PKG_VERSION"));
            println!("Config directory        : {}", dir.display());
            println!("Accessibility granted   : {}", if ax { "YES" } else { "NO (Enable in System Settings -> Privacy & Security -> Accessibility)" });
            println!("SkyLight cross-Space op : {}", if bridged { "READY (in-process C/ObjC bridge)" } else { "FALLBACK" });
            println!("Active displays         : {}", displays.len());
            for d in &displays {
                println!(
                    "  Display {} ({:.0}x{:.0}) : {} Spaces (current={})",
                    d.index,
                    d.frame.w,
                    d.frame.h,
                    d.space_ids.len(),
                    d.current_space_id
                );
            }
            println!("Visible/off-Space wins  : {}", wins.len());
            println!("Saved workspaces        : {}", store.sorted_list().len());
            0
        }
        "list" => {
            let list = store.sorted_list();
            if list.is_empty() {
                println!("No workspaces saved yet. Run `spacesnap save Base` or press Ctrl+Opt+Cmd+W.");
                return 0;
            }
            for item in list {
                let slot = item
                    .slot
                    .map(|s| format!("[Ctrl+Opt+Cmd+{}]", s))
                    .unwrap_or_else(|| "[unassigned]".into());
                println!(
                    "{:<16} {:<18} ({} windows)  {}",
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
                    "Captured {} windows across {} display(s):",
                    snap.windows.len(),
                    snap.monitor_count
                );
                println!("{}", summarize_snapshot(&snap, false));
                0
            }
            Err(e) => {
                eprintln!("Error: {}", e);
                1
            }
        },
        "save" => {
            let Some(name) = args.get(1) else {
                eprintln!("Usage: spacesnap save <name>");
                return 2;
            };
            match capture_snapshot(&cfg) {
                Ok(snap) => {
                    let count = snap.windows.len();
                    match store.upsert(name, snap, cfg.hotkeys.max_slots) {
                        Ok((slot, over)) => {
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
        "restore" => {
            let Some(target) = args.get(1) else {
                eprintln!("Usage: spacesnap restore <name|slot>");
                return 2;
            };
            let found = target
                .parse::<u8>()
                .ok()
                .and_then(|s| store.find_by_slot(s))
                .or_else(|| store.find_by_name(target));
            let Some(layout) = found else {
                eprintln!("Workspace \"{}\" not found", target);
                return 1;
            };
            match restore_snapshot(&layout, &cfg, &dir) {
                Ok(ms) => {
                    println!("Restored \"{}\" in {} ms", layout.name, ms);
                    0
                }
                Err(e) => {
                    eprintln!("Restore error: {}", e);
                    1
                }
            }
        }
        "delete" => {
            let Some(name) = args.get(1) else {
                eprintln!("Usage: spacesnap delete <name>");
                return 2;
            };
            match store.delete(name) {
                Ok(Some((k, _))) => {
                    println!("Deleted workspace \"{}\"", k);
                    0
                }
                Ok(None) => {
                    eprintln!("Workspace \"{}\" not found", name);
                    1
                }
                Err(e) => {
                    eprintln!("Delete error: {}", e);
                    1
                }
            }
        }
        "import" => {
            let Some(src) = args.get(1) else {
                eprintln!("Usage: spacesnap import <path-to-layouts.json>");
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
            println!("Imported {} workspace(s) into {}", count, store.store_path().display());
            0
        }
        "palette" => {
            let _ = Command::new("open").arg("-g").arg("spacesnap://palette").status();
            0
        }
        "reload" => {
            let _ = Command::new("open").arg("-g").arg("spacesnap://reload").status();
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
    // macOS Finder passes `-psn_0_...` sometimes on older launches; ignore `-psn_*`
    let clean_args: Vec<String> = args
        .into_iter()
        .filter(|a| !a.starts_with("-psn_"))
        .collect();

    if !clean_args.is_empty() {
        std::process::exit(run_cli(&clean_args));
    }

    let config_dir = default_config_dir();
    let cfg = Config::load_or_create(&config_dir);
    let store = LayoutStore::new(config_dir.clone(), cfg.max_backups);
    let menu_visible = cfg.show_menu_icon;

    // Prompt once on first launch if Accessibility isn't granted yet
    let should_prompt = std::env::var("SPACESNAP_NO_PROMPT").is_err();
    let _ = unsafe { ss_has_accessibility_permission(if should_prompt { 1 } else { 0 }) };
    if cfg.lock_space_order {
        unsafe { ss_lock_mru_spaces_if_needed() };
    }
    sync_auto_launch(cfg.auto_launch);

    append_log(&config_dir, "SpaceSnap daemon starting");

    let rt = AppRuntime {
        config_dir,
        cfg,
        store,
        snap_state: SnapState::default(),
        palette_rows: Vec::new(),
        menu_visible,
    };

    let _ = RUNTIME.set(Mutex::new(rt));
    with_runtime(|r| {
        register_all_hotkeys(r);
        refresh_menu_bar(r);
    });

    unsafe {
        ss_run_app(
            on_hotkey,
            on_left_opt,
            on_palette_query,
            on_palette_select,
            on_url,
            on_menu,
        );
    }
}
