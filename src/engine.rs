use crate::config::{Config, OtherAppsAction};
use crate::ffi::*;
use crate::snap::{SnapAction, SnapState};
use crate::store::{
    now_iso_utc, summarize_snapshot_i18n, ActiveSpaceRef, DisplayRecord, LayoutSnapshot, Rect,
    WindowEntry,
};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::CString;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

const SKIP_BUNDLES: &[&str] = &[
    "io.github.amosqiang.spacemux",
    "io.github.amosqiang.spacesnap",
    "org.hammerspoon.Hammerspoon",
    "com.runningwithcrayons.Alfred",
    "com.runningwithcrayons.Alfred-Preferences",
    "com.louivers.spacepigeon",
];

const FINDER_BUNDLE: &str = "com.apple.finder";

#[derive(Debug, Clone)]
pub struct LiveDisplay {
    pub index: usize,
    pub uuid: String,
    pub frame: Rect,
    pub full_frame: Rect,
    pub current_space_id: u64,
    pub space_ids: Vec<u64>,
}

#[derive(Debug, Clone)]
pub struct LiveWindow {
    pub win_id: u32,
    pub pid: i32,
    pub rect: Rect,
    pub space_id: u64,
    pub fullscreen: bool,
    pub is_ax_standard_on_current: bool,
    pub app_name: String,
    pub bundle_id: String,
    pub app_path: String,
    pub title: String,
}

#[derive(Debug, Clone)]
struct PlacedWin {
    pid: i32,
    win_id: u32,
    target_sid: u64,
    vis_sid: u64,
    z_rank: (usize, usize),
    fullscreen: bool,
}

pub fn append_log(dir: &Path, msg: &str) {
    let _ = fs::create_dir_all(dir);
    let log_path = dir.join("spacemux.log");
    if let Ok(meta) = fs::metadata(&log_path) {
        if meta.len() > 350_000 {
            let _ = fs::remove_file(&log_path);
        }
    }
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(log_path) {
        let _ = writeln!(f, "{}  {}", now_iso_utc(), msg);
    }
}

pub fn show_toast(msg: &str, secs: f64) {
    if let Ok(c) = CString::new(msg) {
        unsafe { ss_show_toast(c.as_ptr(), secs) };
    }
}

pub fn read_live_displays() -> Vec<LiveDisplay> {
    let mut raw = vec![CDisplaySpaceInfo::default(); 16];
    let n = unsafe { ss_list_displays_and_spaces(raw.as_mut_ptr(), raw.len() as i32) };
    if n <= 0 {
        return Vec::new();
    }
    let mut list: Vec<LiveDisplay> = raw[..n as usize]
        .iter()
        .enumerate()
        .map(|(idx, d)| {
            let sc = (d.space_count.max(0) as usize).min(24);
            LiveDisplay {
                index: idx + 1,
                uuid: c_buf_to_string(&d.display_uuid),
                frame: Rect {
                    x: d.frame_x,
                    y: d.frame_y,
                    w: d.frame_w,
                    h: d.frame_h,
                },
                full_frame: Rect {
                    x: d.full_x,
                    y: d.full_y,
                    w: d.full_w,
                    h: d.full_h,
                },
                current_space_id: d.current_space_id,
                space_ids: d.space_ids[..sc].to_vec(),
            }
        })
        .collect();

    list.sort_by(|a, b| {
        a.frame
            .x
            .partial_cmp(&b.frame.x)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| {
                a.frame
                    .y
                    .partial_cmp(&b.frame.y)
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
    });
    for (i, d) in list.iter_mut().enumerate() {
        d.index = i + 1;
    }
    list
}

pub fn read_live_windows() -> Vec<LiveWindow> {
    let mut raw: Vec<CWindowInfo> = unsafe { vec![std::mem::zeroed(); 256] };
    let n = unsafe { ss_list_all_windows(raw.as_mut_ptr(), raw.len() as i32) };
    if n <= 0 {
        return Vec::new();
    }
    raw[..n as usize]
        .iter()
        .filter(|w| w.win_id > 0 && w.w > 50.0 && w.h > 50.0)
        .map(|w| LiveWindow {
            win_id: w.win_id,
            pid: w.pid,
            rect: Rect {
                x: w.x,
                y: w.y,
                w: w.w,
                h: w.h,
            },
            space_id: w.space_id,
            fullscreen: w.is_fullscreen != 0,
            is_ax_standard_on_current: w.is_ax_standard_on_current != 0,
            app_name: c_buf_to_string(&w.app_name),
            bundle_id: c_buf_to_string(&w.bundle_id),
            app_path: c_buf_to_string(&w.app_path),
            title: c_buf_to_string(&w.title),
        })
        .collect()
}

fn relative_frame(abs: Rect, sf: Rect) -> Rect {
    Rect {
        x: (abs.x - sf.x) / sf.w.max(1.0),
        y: (abs.y - sf.y) / sf.h.max(1.0),
        w: abs.w / sf.w.max(1.0),
        h: abs.h / sf.h.max(1.0),
    }
}

fn absolute_frame(rel: Rect, sf: Rect) -> Rect {
    Rect {
        x: sf.x + rel.x * sf.w,
        y: sf.y + rel.y * sf.h,
        w: rel.w * sf.w,
        h: rel.h * sf.h,
    }
}

fn display_index_for_point(x: f64, y: f64, displays: &[LiveDisplay]) -> usize {
    for d in displays {
        let f = d.full_frame;
        if x >= f.x && x < f.x + f.w && y >= f.y && y < f.y + f.h {
            return d.index;
        }
    }
    1
}

fn is_valid_app_window_rect(r: Rect) -> bool {
    r.w >= 220.0 && r.h >= 150.0 && !(r.w < 320.0 && r.h < 420.0)
}

pub fn capture_snapshot(cfg: &Config) -> Result<LayoutSnapshot, String> {
    let displays = read_live_displays();
    if displays.is_empty() {
        return Err("Could not query macOS Displays & Spaces via SkyLight".into());
    }

    let ignore_set: HashSet<&str> = cfg.ignore_on_capture.iter().map(|s| s.as_str()).collect();
    let skip_set: HashSet<&str> = SKIP_BUNDLES.iter().copied().collect();

    let mut space_place: HashMap<u64, (usize, usize, Rect)> = HashMap::new();
    let mut current_spaces: HashSet<u64> = HashSet::new();
    let mut display_records = Vec::new();

    for d in &displays {
        if d.current_space_id != 0 {
            current_spaces.insert(d.current_space_id);
        }
        for (si, &sid) in d.space_ids.iter().enumerate() {
            space_place.insert(sid, (d.index, si + 1, d.frame));
        }
        display_records.push(DisplayRecord {
            index: d.index,
            uuid: d.uuid.clone(),
            frame: d.frame,
            space_ids: d.space_ids.clone(),
            space_count: d.space_ids.len(),
        });
    }

    // CGWindowListCopyWindowInfo returns windows in strict front-to-back WindowServer Z-order.
    // Assign per-Space z_index (0 = topmost, 1 = second from top, ...) so overlapping maximized
    // windows restore in exact saved stacking order!
    let mut per_space_z: HashMap<(usize, usize), usize> = HashMap::new();
    let mut entries: Vec<WindowEntry> = Vec::new();

    for w in read_live_windows() {
        let bid = w.bundle_id.as_str();
        if bid.is_empty() || bid == FINDER_BUNDLE || skip_set.contains(bid) || ignore_set.contains(bid) {
            continue;
        }
        let is_tiny_ghost = !is_valid_app_window_rect(w.rect);
        let is_current_ghost = w.space_id != 0
            && current_spaces.contains(&w.space_id)
            && !w.is_ax_standard_on_current;
        if is_tiny_ghost || is_current_ghost {
            continue;
        }

        let (di, si, sf) = if let Some(&(d_idx, s_idx, frame)) = space_place.get(&w.space_id) {
            (d_idx, s_idx, frame)
        } else {
            let d_idx = display_index_for_point(w.rect.x, w.rect.y, &displays);
            let frame = displays
                .get(d_idx.saturating_sub(1))
                .map(|d| d.frame)
                .unwrap_or(displays[0].frame);
            (d_idx, 1, frame)
        };

        let z_counter = per_space_z.entry((di, si)).or_insert(0);
        let z_index = *z_counter;
        *z_counter += 1;

        let bundle_leaf = w
            .app_path
            .trim_end_matches('/')
            .rsplit('/')
            .next()
            .and_then(|s| s.strip_suffix(".app"))
            .map(|s| s.to_string())
            .unwrap_or_else(|| w.app_name.clone());

        entries.push(WindowEntry {
            name: bundle_leaf,
            app_name: w.app_name,
            bundle_id: w.bundle_id,
            path: if w.app_path.is_empty() { None } else { Some(w.app_path) },
            title: w.title,
            display_index: di,
            space_index: si,
            z_index,
            fullscreen: w.fullscreen,
            frame: relative_frame(w.rect, sf),
        });
    }

    entries.sort_by(|a, b| {
        a.display_index
            .cmp(&b.display_index)
            .then_with(|| a.space_index.cmp(&b.space_index))
            .then_with(|| a.z_index.cmp(&b.z_index))
    });

    let focused_sid = unsafe { ss_focused_space_id() };
    let active_space = space_place
        .get(&focused_sid)
        .map(|&(di, si, _)| ActiveSpaceRef {
            display_index: di,
            space_index: si,
        })
        .unwrap_or_default();

    Ok(LayoutSnapshot {
        name: String::new(),
        slot: None,
        monitor_count: displays.len(),
        displays: display_records,
        windows: entries,
        active_space,
        saved_at: now_iso_utc(),
    })
}

pub fn perform_snap(state: &mut SnapState, action: SnapAction) {
    let mut fw: CFocusedWindowInfo = unsafe { std::mem::zeroed() };
    if unsafe { ss_get_focused_window(&mut fw) } == 0 || fw.found == 0 || fw.is_fullscreen != 0 {
        return;
    }

    let displays = read_live_displays();
    let cur_screen = Rect {
        x: fw.screen_x,
        y: fw.screen_y,
        w: fw.screen_w,
        h: fw.screen_h,
    };
    let cur_idx = displays
        .iter()
        .position(|d| (d.frame.x - cur_screen.x).abs() < 4.0 && (d.frame.y - cur_screen.y).abs() < 4.0);

    let west = cur_idx.and_then(|i| if i > 0 { displays.get(i - 1).map(|d| d.frame) } else { None });
    let east = cur_idx.and_then(|i| displays.get(i + 1).map(|d| d.frame));

    let cur_rect = Rect {
        x: fw.x,
        y: fw.y,
        w: fw.w,
        h: fw.h,
    };
    let target = state.compute_target(fw.win_id, cur_rect, cur_screen, west, east, action);
    unsafe {
        ss_set_window_frame_instant(fw.pid, fw.win_id, target.x, target.y, target.w, target.h);
    }
}

pub fn restore_snapshot(layout: &LayoutSnapshot, cfg: &Config, config_dir: &Path) -> Result<u128, String> {
    let t0 = Instant::now();
    append_log(config_dir, &format!("=== attach/restore {:?}", layout.name));

    let displays = read_live_displays();
    if displays.is_empty() {
        return Err("No active displays found".into());
    }

    // Map saved display index -> live display
    let mut target_displays: HashMap<usize, LiveDisplay> = HashMap::new();
    for (idx, saved_d) in layout.displays.iter().enumerate() {
        let found = displays
            .iter()
            .find(|d| !saved_d.uuid.is_empty() && d.uuid == saved_d.uuid)
            .or_else(|| displays.get(idx))
            .unwrap_or(&displays[0]);
        target_displays.insert(idx + 1, found.clone());
    }
    for d in &displays {
        target_displays.entry(d.index).or_insert_with(|| d.clone());
    }

type RankedWindow = (WindowEntry, (usize, usize));
type AppWindowGroup = (String, Option<String>, String, Vec<RankedWindow>);
type PidWindowGroup = (i32, Vec<RankedWindow>);

    // Group target entries by bundle_id while keeping each entry's (z_index, slice_idx) rank
    let mut app_groups: Vec<AppWindowGroup> = Vec::new();
    let mut group_idx: HashMap<String, usize> = HashMap::new();
    let mut keep_bundles: HashSet<String> = HashSet::new();

    for (slice_idx, e) in layout.windows.iter().enumerate() {
        let key = if !e.bundle_id.is_empty() {
            e.bundle_id.clone()
        } else {
            e.name.clone()
        };
        if !e.bundle_id.is_empty() {
            keep_bundles.insert(e.bundle_id.clone());
        }
        let z_rank = (e.z_index, slice_idx);
        if let Some(&gi) = group_idx.get(&key) {
            app_groups[gi].3.push((e.clone(), z_rank));
        } else {
            let gi = app_groups.len();
            group_idx.insert(key.clone(), gi);
            app_groups.push((
                e.bundle_id.clone(),
                e.path.clone(),
                if !e.app_name.is_empty() { e.app_name.clone() } else { e.name.clone() },
                vec![(e.clone(), z_rank)],
            ));
        }
    }

    // Phase 1: Ensure all required apps are running & have enough windows
    let mut pids_by_group: Vec<PidWindowGroup> = Vec::new();
    for (bid, path, label, rows) in app_groups {
        let c_bid = CString::new(bid.as_str()).unwrap_or_default();
        let c_path = CString::new(path.as_deref().unwrap_or("")).unwrap_or_default();
        let pid = unsafe { ss_launch_or_unhide_app(c_bid.as_ptr(), c_path.as_ptr()) };
        if pid <= 0 {
            append_log(config_dir, &format!("  could not launch {}", label));
            continue;
        }
        let mut cur_wins: Vec<LiveWindow> = read_live_windows()
            .into_iter()
            .filter(|w| w.pid == pid && is_valid_app_window_rect(w.rect))
            .collect();

        // Step 1a: Unminimize any Dock-minimized windows BEFORE considering Cmd+N
        if cur_wins.len() < rows.len() {
            let need = (rows.len() - cur_wins.len()) as i32;
            let unmin = unsafe { ss_unminimize_windows_for_pid(pid, need) };
            if unmin > 0 {
                cur_wins = read_live_windows()
                    .into_iter()
                    .filter(|w| w.pid == pid && is_valid_app_window_rect(w.rect))
                    .collect();
            }
        }

        // Step 1b: If app is running with 0 visible windows (e.g. closed via Cmd+W or custom-minimized),
        // trigger native Dock reopen (kAEReopenApplication) and wait for its window to appear
        if cur_wins.is_empty() && !rows.is_empty() {
            unsafe { ss_reopen_running_app(c_bid.as_ptr(), c_path.as_ptr()) };
            let deadline = Instant::now() + Duration::from_millis(1200);
            while Instant::now() < deadline {
                thread::sleep(Duration::from_millis(60));
                cur_wins = read_live_windows()
                    .into_iter()
                    .filter(|w| w.pid == pid && is_valid_app_window_rect(w.rect))
                    .collect();
                if !cur_wins.is_empty() {
                    thread::sleep(Duration::from_millis(45));
                    break;
                }
            }
        }

        // Step 1c: Only send Cmd+N if we still need additional windows (e.g. multi-window browser)
        let missing = rows.len().saturating_sub(cur_wins.len());
        for _ in 0..missing {
            unsafe { ss_send_cmd_n_to_pid(pid) };
            thread::sleep(Duration::from_millis(240));
        }
        pids_by_group.push((pid, rows));
    }

    // Re-read fresh display/Space state right before pulling & placing
    let fresh_displays = read_live_displays();
    let mut space_to_visible: HashMap<u64, u64> = HashMap::new();
    for d in &fresh_displays {
        for &sid in &d.space_ids {
            space_to_visible.insert(sid, d.current_space_id);
        }
    }
    for d in &fresh_displays {
        if let Some(td) = target_displays.values_mut().find(|x| x.uuid == d.uuid) {
            td.current_space_id = d.current_space_id;
            td.space_ids = d.space_ids.clone();
            td.frame = d.frame;
        }
    }

    let all_wins = read_live_windows();

    // Phase 2: Pull off-Space target windows onto their display's visible Space
    let target_pids: HashSet<i32> = pids_by_group.iter().map(|(pid, _)| *pid).collect();
    for w in &all_wins {
        if target_pids.contains(&w.pid) && is_valid_app_window_rect(w.rect) {
            if let Some(&vis_sid) = space_to_visible.get(&w.space_id) {
                if vis_sid != 0 && w.space_id != vis_sid {
                    unsafe { ss_move_window_to_space(w.win_id, vis_sid, 450) };
                }
            }
        }
    }

    let pulled_wins = read_live_windows();

    // Phase 3: PARALLEL multi-threaded AX resize on visible Space (WITHOUT moving to target_sid yet,
    // so Phase 3.5 can dispatch in exact bottom-to-top Z-order!)
    let placed_windows: std::sync::Mutex<Vec<PlacedWin>> = std::sync::Mutex::new(Vec::new());

    thread::scope(|scope| {
        for (pid, rows) in &pids_by_group {
            let pid = *pid;
            let app_wins: Vec<LiveWindow> = pulled_wins
                .iter()
                .filter(|w| w.pid == pid && is_valid_app_window_rect(w.rect))
                .cloned()
                .collect();
            let td_ref = &target_displays;
            let placed_ref = &placed_windows;

            scope.spawn(move || {
                let mut used_ids: HashSet<u32> = HashSet::new();
                let mut assigned: Vec<Option<LiveWindow>> = vec![None; rows.len()];

                // Pass 1: exact title match
                for (i, (row, _)) in rows.iter().enumerate() {
                    if !row.title.is_empty() {
                        if let Some(w) = app_wins.iter().find(|w| !used_ids.contains(&w.win_id) && w.title == row.title) {
                            used_ids.insert(w.win_id);
                            assigned[i] = Some(w.clone());
                        }
                    }
                }
                // Pass 2: closest size match
                for (i, (row, _)) in rows.iter().enumerate() {
                    if assigned[i].is_none() {
                        let disp = td_ref
                            .get(&row.display_index.max(1))
                            .or_else(|| td_ref.get(&1))
                            .unwrap();
                        let target_abs = absolute_frame(row.frame, disp.frame);
                        if let Some(best) = app_wins
                            .iter()
                            .filter(|w| !used_ids.contains(&w.win_id))
                            .min_by(|a, b| {
                                let sa = (a.rect.w - target_abs.w).abs() + (a.rect.h - target_abs.h).abs();
                                let sb = (b.rect.w - target_abs.w).abs() + (b.rect.h - target_abs.h).abs();
                                sa.partial_cmp(&sb).unwrap_or(std::cmp::Ordering::Equal)
                            })
                        {
                            used_ids.insert(best.win_id);
                            assigned[i] = Some(best.clone());
                        }
                    }
                }

                // Resize windows in place on visible Space; defer Space moves to Phase 3.5
                for (i, (row, z_rank)) in rows.iter().enumerate() {
                    let Some(win) = &assigned[i] else { continue };
                    let disp = td_ref
                        .get(&row.display_index.max(1))
                        .or_else(|| td_ref.get(&1))
                        .unwrap();
                    let target_sid = disp
                        .space_ids
                        .get(row.space_index.saturating_sub(1))
                        .copied()
                        .or_else(|| disp.space_ids.first().copied())
                        .unwrap_or(disp.current_space_id);

                    if !row.fullscreen {
                        if win.fullscreen {
                            unsafe { ss_set_window_fullscreen(pid, win.win_id, 0) };
                            thread::sleep(Duration::from_millis(380));
                        }
                        let abs = absolute_frame(row.frame, disp.frame);
                        unsafe {
                            ss_set_window_frame_instant(pid, win.win_id, abs.x, abs.y, abs.w, abs.h);
                        }
                    }

                    if let Ok(mut guard) = placed_ref.lock() {
                        guard.push(PlacedWin {
                            pid,
                            win_id: win.win_id,
                            target_sid,
                            vis_sid: disp.current_space_id,
                            z_rank: *z_rank,
                            fullscreen: row.fullscreen,
                        });
                    }
                }

                // Close extra windows of this app
                for w in &app_wins {
                    if !used_ids.contains(&w.win_id) {
                        unsafe { ss_close_window(pid, w.win_id) };
                    }
                }
            });
        }
    });

    // Compute landing Space ID upfront so Phase 3.5 processes non-landing Spaces first
    let disp = target_displays
        .get(&layout.active_space.display_index.max(1))
        .or_else(|| target_displays.get(&1))
        .unwrap();
    let landing_idx = layout.active_space.space_index.max(1);
    let landing_sid = disp
        .space_ids
        .get(landing_idx - 1)
        .copied()
        .or_else(|| disp.space_ids.first().copied())
        .unwrap_or(disp.current_space_id);

    // Phase 3.5: Deterministic Back-to-Front Z-Order Stack & Space Dispatch
    let placed_list = placed_windows.into_inner().unwrap_or_default();
    let mut by_space: BTreeMap<u64, Vec<PlacedWin>> = BTreeMap::new();
    for pw in &placed_list {
        if pw.fullscreen {
            if pw.target_sid != 0 {
                unsafe { ss_move_window_to_space(pw.win_id, pw.target_sid, 600) };
            }
            unsafe { ss_set_window_fullscreen(pw.pid, pw.win_id, 1) };
        } else {
            by_space.entry(pw.target_sid).or_default().push(pw.clone());
        }
    }

    let mut space_order: Vec<u64> = by_space
        .keys()
        .copied()
        .filter(|&sid| sid != landing_sid)
        .collect();
    if by_space.contains_key(&landing_sid) {
        space_order.push(landing_sid);
    }

    for sid in space_order {
        if let Some(wins) = by_space.get_mut(&sid) {
            // Sort back-to-front (highest z_rank bottom window first, z_index=0 topmost window LAST)
            wins.sort_by_key(|a| std::cmp::Reverse(a.z_rank));
            if sid == landing_sid {
                // Only dispatch off-Space windows onto landing_sid here; Phase 5 performs final Z-order stack after landing
                for w in wins.iter() {
                    if w.target_sid != 0 && w.target_sid != w.vis_sid {
                        unsafe { ss_move_window_to_space(w.win_id, w.target_sid, 600) };
                    }
                }
            } else {
                for w in wins.iter() {
                    unsafe { ss_focus_window(w.pid, w.win_id) };
                    if wins.len() > 1 {
                        thread::sleep(Duration::from_millis(28));
                    }
                    if w.target_sid != 0 && w.target_sid != w.vis_sid {
                        unsafe { ss_move_window_to_space(w.win_id, w.target_sid, 600) };
                    }
                }
            }
        }
    }

    // Phase 4: Clean stray Finder windows & handle unused apps
    if cfg.close_finder_on_restore && !keep_bundles.contains(FINDER_BUNDLE) {
        unsafe { ss_close_all_finder_windows() };
    }

    if cfg.other_apps_action != OtherAppsAction::None {
        let keep_alive: HashSet<&str> = cfg.keep_alive_apps.iter().map(|s| s.as_str()).collect();
        let skip_set: HashSet<&str> = SKIP_BUNDLES.iter().copied().collect();
        let pids_with_wins: HashSet<i32> = read_live_windows().into_iter().map(|w| w.pid).collect();

        let mut running: Vec<CRunningAppInfo> = unsafe { vec![std::mem::zeroed(); 160] };
        let count = unsafe { ss_list_running_apps(running.as_mut_ptr(), running.len() as i32) };
        for app in running.iter().take(count.max(0) as usize) {
            if app.is_regular == 0 || !pids_with_wins.contains(&app.pid) {
                continue;
            }
            let bid = c_buf_to_string(&app.bundle_id);
            if bid.is_empty()
                || bid == FINDER_BUNDLE
                || keep_bundles.contains(&bid)
                || keep_alive.contains(bid.as_str())
                || skip_set.contains(bid.as_str())
            {
                continue;
            }
            let quit_flag = if cfg.other_apps_action == OtherAppsAction::Quit { 1 } else { 0 };
            unsafe { ss_hide_or_quit_app(app.pid, quit_flag) };
        }
    }

    // Phase 5: Land on saved active Space (prefer direct Dock auto-swoosh via an exclusive app on landing_sid)
    // & replay deterministic back-to-front Z-order stack
    let off_landing_pids: HashSet<i32> = placed_list
        .iter()
        .filter(|pw| pw.target_sid != landing_sid)
        .map(|pw| pw.pid)
        .collect();
    let hint_pid = by_space
        .get(&landing_sid)
        .and_then(|wins| {
            wins.iter()
                .rev()
                .find(|w| !off_landing_pids.contains(&w.pid))
                .map(|w| w.pid)
        })
        .unwrap_or(0);

    if landing_sid != 0 {
        unsafe { ss_focus_space_with_hint_pid(landing_sid, landing_idx as i32, hint_pid, 1200) };
    }
    if let Some(landing_wins) = by_space.get(&landing_sid) {
        for w in landing_wins.iter() {
            unsafe { ss_focus_window(w.pid, w.win_id) };
            if landing_wins.len() > 1 {
                thread::sleep(Duration::from_millis(32));
            }
        }
        // Final re-assertion on z=0 topmost window defeats delayed async Electron activation IPC
        if landing_wins.len() > 1 {
            if let Some(top) = landing_wins.last() {
                thread::sleep(Duration::from_millis(45));
                unsafe { ss_focus_window(top.pid, top.win_id) };
            }
        }
    }

    let elapsed_ms = t0.elapsed().as_millis();
    append_log(
        config_dir,
        &format!("=== attach {:?} complete in {} ms", layout.name, elapsed_ms),
    );
    Ok(elapsed_ms)
}

pub fn interactive_save_prompt(snap: &LayoutSnapshot, is_zh: bool) -> Option<String> {
    let summary = summarize_snapshot_i18n(snap, false, is_zh);
    let body = if is_zh {
        format!(
            "已捕获 {} 台显示器上的 {} 个窗口：\n\n{}\n\n请输入会话名称（重名将自动备份并覆盖，新名称将自动分配下一个快捷键槽位）：",
            snap.monitor_count,
            snap.windows.len(),
            summary
        )
    } else {
        format!(
            "Captured {} windows across {} display(s):\n\n{}\n\nEnter session name (existing name overwrites & auto-backs up; new name gets next shortcut slot):",
            snap.windows.len(),
            snap.monitor_count,
            summary
        )
    };
    let c_body = CString::new(body).ok()?;
    let mut buf = vec![0i8; 256];
    let ok = unsafe {
        ss_prompt_save_dialog(
            c_body.as_ptr(),
            if is_zh { 1 } else { 0 },
            buf.as_mut_ptr(),
            buf.len() as i32,
        )
    };
    if ok == 0 {
        return None;
    }
    let name = c_buf_to_string(&buf).trim().to_string();
    if name.is_empty() { None } else { Some(name) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn live_display_frames_stay_within_full_bounds() {
        for d in read_live_displays() {
            assert!(d.frame.w > 0.0 && d.frame.h > 0.0);
            assert!(d.frame.x >= d.full_frame.x);
            assert!(d.frame.x + d.frame.w <= d.full_frame.x + d.full_frame.w + 1.0);
        }
    }
}
