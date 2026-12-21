use crate::config::{Config, ExtraWindowsAction, OtherAppsAction};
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
    pub is_sls_titled: bool,
    pub app_name: String,
    pub bundle_id: String,
    pub app_path: String,
    pub title: String,
    pub document_path: String,
}

#[derive(Debug, Clone)]
struct FinderTargetInfo {
    win_id: u32,
    rect: Rect,
    path: String,
    title: String,
}

pub struct RestoreOutcome {
    pub elapsed_ms: u128,
}

#[derive(Debug, Clone)]
struct PlacedWin {
    pid: i32,
    win_id: u32,
    target_sid: u64,
    z_rank: (usize, usize),
    fullscreen: bool,
    was_in_place: bool,
}

pub fn append_log(dir: &Path, msg: &str) {
    let _ = fs::create_dir_all(dir);
    let log_path = dir.join("spacemux.log");
    if let Ok(meta) = fs::metadata(&log_path) {
        if meta.len() > 350_000 {
            let rotated = dir.join("spacemux.log.1");
            let _ = fs::rename(&log_path, &rotated);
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
    read_live_windows_ex(true)
}

pub fn read_live_windows_ex(include_ax_docs: bool) -> Vec<LiveWindow> {
    let mut raw: Vec<CWindowInfo> = unsafe { vec![std::mem::zeroed(); 256] };
    let n = unsafe {
        ss_list_all_windows_ex(
            raw.as_mut_ptr(),
            raw.len() as i32,
            if include_ax_docs { 1 } else { 0 },
        )
    };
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
            is_sls_titled: w.is_sls_titled != 0,
            app_name: c_buf_to_string(&w.app_name),
            bundle_id: c_buf_to_string(&w.bundle_id),
            app_path: c_buf_to_string(&w.app_path),
            title: c_buf_to_string(&w.title),
            document_path: c_buf_to_string(&w.document_path),
        })
        .collect()
}

fn rects_close(a: Rect, b: Rect, tol: f64) -> bool {
    (a.x - b.x).abs() <= tol
        && (a.y - b.y).abs() <= tol
        && (a.w - b.w).abs() <= tol
        && (a.h - b.h).abs() <= tol
}

fn space_z_order_already_matches(
    wins_back_to_front: &[PlacedWin],
    initial_front_to_back: &HashMap<u64, Vec<u32>>,
    sid: u64,
) -> bool {
    if !wins_back_to_front.iter().all(|w| w.was_in_place) {
        return false;
    }
    let Some(actual) = initial_front_to_back.get(&sid) else {
        return false;
    };
    // Desired front-to-back order is reverse of wins_back_to_front
    let desired_set: HashSet<u32> = wins_back_to_front.iter().map(|w| w.win_id).collect();
    let actual_filtered: Vec<u32> = actual
        .iter()
        .copied()
        .filter(|wid| desired_set.contains(wid))
        .collect();
    let desired_f2b: Vec<u32> = wins_back_to_front.iter().rev().map(|w| w.win_id).collect();
    actual_filtered == desired_f2b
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

fn normalize_folder_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed == "/" {
        return Some("/".to_string());
    }
    let clean = trimmed.trim_end_matches('/');
    if clean.is_empty() {
        Some("/".to_string())
    } else {
        Some(clean.to_string())
    }
}

fn query_finder_targets() -> Result<Vec<FinderTargetInfo>, ()> {
    const MAX_FINDER: usize = 64;
    const PATH_STRIDE: usize = 384;
    const TITLE_STRIDE: usize = 256;

    let mut wids = vec![0u32; MAX_FINDER];
    let mut rects = vec![0.0f64; MAX_FINDER * 4];
    let mut paths = vec![0 as std::os::raw::c_char; MAX_FINDER * PATH_STRIDE];
    let mut titles = vec![0 as std::os::raw::c_char; MAX_FINDER * TITLE_STRIDE];

    let rc = unsafe {
        ss_query_finder_window_targets(
            wids.as_mut_ptr(),
            rects.as_mut_ptr(),
            paths.as_mut_ptr(),
            PATH_STRIDE as i32,
            titles.as_mut_ptr(),
            TITLE_STRIDE as i32,
            MAX_FINDER as i32,
        )
    };
    if rc < 0 {
        return Err(());
    }
    let count = (rc as usize).min(MAX_FINDER);
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let p_slice = &paths[i * PATH_STRIDE..(i + 1) * PATH_STRIDE];
        let t_slice = &titles[i * TITLE_STRIDE..(i + 1) * TITLE_STRIDE];
        out.push(FinderTargetInfo {
            win_id: wids[i],
            rect: Rect {
                x: rects[i * 4],
                y: rects[i * 4 + 1],
                w: rects[i * 4 + 2],
                h: rects[i * 4 + 3],
            },
            path: normalize_folder_path(&c_buf_to_string(p_slice)).unwrap_or_default(),
            title: c_buf_to_string(t_slice),
        });
    }
    Ok(out)
}

pub(crate) fn is_ignored_or_skipped(bundle_id: &str, cfg: &Config) -> bool {
    bundle_id.is_empty()
        || SKIP_BUNDLES.contains(&bundle_id)
        || cfg.ignore_on_capture.iter().any(|s| s == bundle_id)
}

pub(crate) fn is_real_live_window(w: &LiveWindow, current_spaces: &HashSet<u64>) -> bool {
    if w.rect.w < 200.0 || w.rect.h < 140.0 {
        return false;
    }
    if w.fullscreen {
        return true;
    }
    if !w.is_sls_titled {
        return false;
    }
    if w.space_id != 0 && current_spaces.contains(&w.space_id) && !w.is_ax_standard_on_current {
        return false;
    }
    true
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
        let active_space_index = d
            .space_ids
            .iter()
            .position(|&sid| sid == d.current_space_id)
            .map(|i| i + 1);
        display_records.push(DisplayRecord {
            index: d.index,
            uuid: d.uuid.clone(),
            frame: d.frame,
            space_ids: d.space_ids.clone(),
            space_count: d.space_ids.len(),
            active_space_index,
        });
    }

    let raw_windows = read_live_windows();
    let has_finder_candidate = raw_windows.iter().any(|w| w.bundle_id == FINDER_BUNDLE);
    let finder_targets_res = if has_finder_candidate {
        Some(query_finder_targets())
    } else {
        None
    };

    let mut finder_by_wid: HashMap<u32, FinderTargetInfo> = HashMap::new();
    let mut finder_targets_list: Vec<FinderTargetInfo> = Vec::new();
    let mut finder_targets_known = false;
    let mut finder_any_wid_match = false;
    if let Some(Ok(targets)) = finder_targets_res {
        finder_targets_known = true;
        finder_any_wid_match = raw_windows
            .iter()
            .filter(|w| w.bundle_id == FINDER_BUNDLE)
            .any(|w| targets.iter().any(|t| t.win_id == w.win_id));
        for t in targets {
            finder_by_wid.insert(t.win_id, t.clone());
            finder_targets_list.push(t);
        }
    }

    // CGWindowListCopyWindowInfo returns windows in strict front-to-back WindowServer Z-order.
    // Assign per-Space z_index (0 = topmost, 1 = second from top, ...) so overlapping maximized
    // windows restore in exact saved stacking order!
    let mut per_space_z: HashMap<(usize, usize), usize> = HashMap::new();
    let mut entries: Vec<WindowEntry> = Vec::new();

    for w in raw_windows {
        let bid = w.bundle_id.as_str();
        if bid.is_empty() || skip_set.contains(bid) || ignore_set.contains(bid) {
            continue;
        }
        if !is_real_live_window(&w, &current_spaces) {
            continue;
        }

        let mut win_title = w.title.clone();
        let mut win_target: Option<String> = None;

        if bid == FINDER_BUNDLE {
            if finder_targets_known {
                if finder_targets_list.is_empty() {
                    continue;
                }
                if finder_any_wid_match {
                    let Some(ft) = finder_by_wid.get(&w.win_id) else {
                        continue;
                    };
                    if win_title.is_empty() && !ft.title.is_empty() {
                        win_title = ft.title.clone();
                    }
                    win_target = normalize_folder_path(&ft.path);
                } else if let Some(ft) = finder_targets_list.iter().min_by(|a, b| {
                    let da = (a.rect.x - w.rect.x).abs()
                        + (a.rect.y - w.rect.y).abs()
                        + (a.rect.w - w.rect.w).abs()
                        + (a.rect.h - w.rect.h).abs();
                    let db = (b.rect.x - w.rect.x).abs()
                        + (b.rect.y - w.rect.y).abs()
                        + (b.rect.w - w.rect.w).abs()
                        + (b.rect.h - w.rect.h).abs();
                    da.partial_cmp(&db).unwrap_or(std::cmp::Ordering::Equal)
                }) {
                    let diff = (ft.rect.x - w.rect.x).abs()
                        + (ft.rect.y - w.rect.y).abs()
                        + (ft.rect.w - w.rect.w).abs()
                        + (ft.rect.h - w.rect.h).abs();
                    if diff > 32.0 {
                        continue;
                    }
                    if win_title.is_empty() && !ft.title.is_empty() {
                        win_title = ft.title.clone();
                    }
                    win_target = normalize_folder_path(&ft.path);
                }
            } else {
                win_target = normalize_folder_path(&w.document_path);
            }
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
            title: win_title,
            target: win_target,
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
    if unsafe { ss_has_accessibility_permission(0) } == 0 {
        let _ = unsafe { ss_has_accessibility_permission(1) };
        if unsafe { ss_is_macos_27_3_or_newer() } != 0 {
            show_toast(
                "请在「系统设置 → 隐私与安全性 → System & App Protection Override」中手动添加 Spacemux",
                4.5,
            );
        }
        return;
    }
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

type RankedWindow = (WindowEntry, (usize, usize));
type AppWindowGroup = (String, Option<String>, String, Vec<RankedWindow>);
type PidWindowGroup = (String, i32, Vec<RankedWindow>);

fn resolve_target_space_id(disp: &LiveDisplay, space_index: usize) -> u64 {
    disp.space_ids
        .get(space_index.saturating_sub(1))
        .copied()
        .or_else(|| disp.space_ids.last().copied())
        .unwrap_or(disp.current_space_id)
}

fn window_match_score(
    win: &LiveWindow,
    row: &WindowEntry,
    disp: &LiveDisplay,
    target_sid: u64,
    orig_state: &HashMap<u32, (u64, Rect)>,
) -> f64 {
    let target_abs = absolute_frame(row.frame, disp.frame);
    let (orig_sid, orig_rect) = orig_state
        .get(&win.win_id)
        .copied()
        .unwrap_or((win.space_id, win.rect));
    let space_penalty = if target_sid != 0 && orig_sid != 0 && orig_sid != target_sid {
        2000.0
    } else {
        0.0
    };
    (orig_rect.x - target_abs.x).abs()
        + (orig_rect.y - target_abs.y).abs()
        + (orig_rect.w - target_abs.w).abs()
        + (orig_rect.h - target_abs.h).abs()
        + space_penalty
}

/// Exact O(N^3) Hungarian (Kuhn-Munkres) minimum-cost bipartite matching for rectangular matrices.
/// Returns for each row `r` the matched column `Option<usize>` (if `r < cols` or optimal assignment exists).
fn solve_min_cost_matching(cost: &[Vec<f64>]) -> Vec<Option<usize>> {
    let n_rows = cost.len();
    if n_rows == 0 {
        return Vec::new();
    }
    let n_cols = cost[0].len();
    if n_cols == 0 {
        return vec![None; n_rows];
    }

    // Pad to square dimension m = max(n_rows, n_cols) with 0-cost dummy entries
    // so both n_rows <= n_cols and n_rows > n_cols are handled cleanly.
    let m = n_rows.max(n_cols);
    let max_real = cost
        .iter()
        .flat_map(|r| r.iter().copied())
        .fold(0.0f64, f64::max);
    let dummy_cost = max_real + 1e6;

    // 1-indexed classic Jonker-Volgenant / Hungarian implementation
    let mut u = vec![0.0f64; m + 1];
    let mut v = vec![0.0f64; m + 1];
    let mut p = vec![0usize; m + 1];
    let mut way = vec![0usize; m + 1];

    for i in 1..=m {
        p[0] = i;
        let mut j0 = 0usize;
        let mut minv = vec![f64::INFINITY; m + 1];
        let mut used = vec![false; m + 1];

        loop {
            used[j0] = true;
            let i0 = p[j0];
            let mut delta = f64::INFINITY;
            let mut j1 = 0usize;
            for j in 1..=m {
                if !used[j] {
                    let cij = if i0 <= n_rows && j <= n_cols {
                        cost[i0 - 1][j - 1]
                    } else {
                        dummy_cost
                    };
                    let cur = cij - u[i0] - v[j];
                    if cur < minv[j] {
                        minv[j] = cur;
                        way[j] = j0;
                    }
                    if minv[j] < delta {
                        delta = minv[j];
                        j1 = j;
                    }
                }
            }
            for j in 0..=m {
                if used[j] {
                    u[p[j]] += delta;
                    v[j] -= delta;
                } else {
                    minv[j] -= delta;
                }
            }
            j0 = j1;
            if p[j0] == 0 {
                break;
            }
        }
        loop {
            let j1 = way[j0];
            p[j0] = p[j1];
            j0 = j1;
            if j0 == 0 {
                break;
            }
        }
    }

    let mut row_to_col = vec![None; n_rows];
    for j in 1..=n_cols {
        if p[j] >= 1 && p[j] <= n_rows {
            row_to_col[p[j] - 1] = Some(j - 1);
        }
    }
    row_to_col
}

fn assign_windows_to_rows(
    rows: &[RankedWindow],
    app_wins: &[LiveWindow],
    target_displays: &HashMap<usize, LiveDisplay>,
    orig_state: &HashMap<u32, (u64, Rect)>,
) -> (Vec<Option<LiveWindow>>, HashSet<u32>) {
    let mut used_ids: HashSet<u32> = HashSet::new();
    let mut assigned: Vec<Option<LiveWindow>> = vec![None; rows.len()];

    let row_target = |row: &WindowEntry| -> (&LiveDisplay, u64) {
        let disp = target_displays
            .get(&row.display_index.max(1))
            .or_else(|| target_displays.get(&1))
            .unwrap();
        let target_sid = resolve_target_space_id(disp, row.space_index);
        (disp, target_sid)
    };

    // Pass 0: Finder / document folder target match
    for (i, (row, _)) in rows.iter().enumerate() {
        let Some(ref target_raw) = row.target else { continue };
        let Some(target_norm) = normalize_folder_path(target_raw) else { continue };
        let (disp, target_sid) = row_target(row);
        if let Some(best) = app_wins
            .iter()
            .filter(|w| {
                !used_ids.contains(&w.win_id)
                    && normalize_folder_path(&w.document_path).as_deref() == Some(target_norm.as_str())
            })
            .min_by(|a, b| {
                let sa = window_match_score(a, row, disp, target_sid, orig_state);
                let sb = window_match_score(b, row, disp, target_sid, orig_state);
                sa.partial_cmp(&sb).unwrap_or(std::cmp::Ordering::Equal)
            })
        {
            used_ids.insert(best.win_id);
            assigned[i] = Some(best.clone());
        }
    }

    // Pass 1: exact title match (broken by geometry + Space affinity)
    for (i, (row, _)) in rows.iter().enumerate() {
        if assigned[i].is_some() || row.title.is_empty() {
            continue;
        }
        let (disp, target_sid) = row_target(row);
        if let Some(best) = app_wins
            .iter()
            .filter(|w| !used_ids.contains(&w.win_id) && w.title == row.title)
            .min_by(|a, b| {
                let sa = window_match_score(a, row, disp, target_sid, orig_state);
                let sb = window_match_score(b, row, disp, target_sid, orig_state);
                sa.partial_cmp(&sb).unwrap_or(std::cmp::Ordering::Equal)
            })
        {
            used_ids.insert(best.win_id);
            assigned[i] = Some(best.clone());
        }
    }

    // Pass 2: Globally optimal minimum-cost bipartite matching (Hungarian algorithm)
    // across all remaining unmatched rows and remaining unmatched live windows!
    let rem_rows: Vec<usize> = (0..rows.len()).filter(|&i| assigned[i].is_none()).collect();
    let rem_wins: Vec<&LiveWindow> = app_wins
        .iter()
        .filter(|w| !used_ids.contains(&w.win_id))
        .collect();

    if !rem_rows.is_empty() && !rem_wins.is_empty() {
        let mut cost = vec![vec![0.0f64; rem_wins.len()]; rem_rows.len()];
        for (ri, &row_idx) in rem_rows.iter().enumerate() {
            let (row, _) = &rows[row_idx];
            let (disp, target_sid) = row_target(row);
            for (ci, win) in rem_wins.iter().enumerate() {
                cost[ri][ci] = window_match_score(win, row, disp, target_sid, orig_state);
            }
        }
        let matching = solve_min_cost_matching(&cost);
        for (ri, col_opt) in matching.into_iter().enumerate() {
            if let Some(ci) = col_opt {
                let row_idx = rem_rows[ri];
                let win = rem_wins[ci];
                used_ids.insert(win.win_id);
                assigned[row_idx] = Some(win.clone());
            }
        }
    }

    (assigned, used_ids)
}

fn current_spaces_set(displays: &[LiveDisplay]) -> HashSet<u64> {
    displays
        .iter()
        .filter(|d| d.current_space_id != 0)
        .map(|d| d.current_space_id)
        .collect()
}

fn single_space_sid_for_rows(
    rows: &[RankedWindow],
    target_displays: &HashMap<usize, LiveDisplay>,
) -> Option<u64> {
    let mut sids: HashSet<u64> = HashSet::new();
    for (row, _) in rows {
        let disp = target_displays
            .get(&row.display_index.max(1))
            .or_else(|| target_displays.get(&1))
            .unwrap();
        let sid = resolve_target_space_id(disp, row.space_index);
        if sid != 0 {
            sids.insert(sid);
        }
    }
    if sids.len() == 1 {
        sids.into_iter().next()
    } else {
        None
    }
}

fn first_space_sid_for_rows(
    rows: &[RankedWindow],
    target_displays: &HashMap<usize, LiveDisplay>,
) -> Option<u64> {
    rows.first().and_then(|(row, _)| {
        let disp = target_displays
            .get(&row.display_index.max(1))
            .or_else(|| target_displays.get(&1))?;
        let sid = resolve_target_space_id(disp, row.space_index);
        if sid != 0 { Some(sid) } else { None }
    })
}

pub fn restore_snapshot(
    layout: &LayoutSnapshot,
    cfg: &Config,
    config_dir: &Path,
) -> Result<RestoreOutcome, String> {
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

    let mut warned_missing_space = false;
    for e in &layout.windows {
        if let Some(d) = target_displays.get(&e.display_index.max(1)).or_else(|| target_displays.get(&1)) {
            if e.space_index > d.space_ids.len() && !warned_missing_space {
                warned_missing_space = true;
                append_log(
                    config_dir,
                    &format!(
                        "WARNING: display {} has {} Space(s), layout requested Space {}; clamping to last Space",
                        d.index,
                        d.space_ids.len(),
                        e.space_index
                    ),
                );
            }
        }
    }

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

    let group_single_sids: Vec<Option<u64>> = app_groups
        .iter()
        .map(|(_, _, _, rows)| single_space_sid_for_rows(rows, &target_displays))
        .collect();
    let group_first_sids: Vec<Option<u64>> = app_groups
        .iter()
        .map(|(_, _, _, rows)| first_space_sid_for_rows(rows, &target_displays))
        .collect();

    // Snapshot already-running Bundle IDs BEFORE launching so we can detect cold-booted apps (e.g. after Mac reboot)
    let pre_running_bids: HashSet<String> = {
        let mut running_buf: Vec<CRunningAppInfo> = unsafe { vec![std::mem::zeroed(); 160] };
        let count = unsafe { ss_list_running_apps(running_buf.as_mut_ptr(), running_buf.len() as i32) };
        running_buf
            .iter()
            .take(count.max(0) as usize)
            .map(|a| c_buf_to_string(&a.bundle_id))
            .filter(|s| !s.is_empty())
            .collect()
    };

    // Phase 1: Parallel stealth launch/unhide of all required apps.
    // Cold-launched single-Space apps are pre-bound via SLSProcessAssignToSpace immediately upon spawn
    // so their windows open directly onto their target native Desktop without piling onto Desktop 1!
    let mut launched_pids: Vec<i32> = vec![-1; app_groups.len()];
    let mut was_cold_launched: Vec<bool> = vec![false; app_groups.len()];
    for (i, (bid, _, _, _)) in app_groups.iter().enumerate() {
        if !bid.is_empty() && !pre_running_bids.contains(bid) {
            was_cold_launched[i] = true;
        }
    }

    thread::scope(|scope| {
        let mut handles = Vec::with_capacity(app_groups.len());
        for (i, (bid, path, _, _)) in app_groups.iter().enumerate() {
            let bid_s = bid.as_str();
            let path_s = path.as_deref().unwrap_or("");
            let is_cold = was_cold_launched[i];
            let pre_sid = group_single_sids[i].or(group_first_sids[i]);
            handles.push(scope.spawn(move || {
                let c_bid = CString::new(bid_s).unwrap_or_default();
                let c_path = CString::new(path_s).unwrap_or_default();
                let pid = unsafe { ss_launch_or_unhide_app(c_bid.as_ptr(), c_path.as_ptr()) };
                if pid > 0 && is_cold && bid_s != FINDER_BUNDLE {
                    if let Some(sid) = pre_sid {
                        unsafe { ss_assign_process_to_space(pid, sid) };
                    }
                }
                pid
            }));
        }
        for (i, h) in handles.into_iter().enumerate() {
            launched_pids[i] = h.join().unwrap_or(-1);
        }
    });

    // Unified parallel cold-boot readiness wait: heavy apps (Chrome, Electron, Zotero, WeChat)
    // spawned right after a cold Mac reboot can take 4..12s before registering their first titled window.
    let cold_pids: Vec<i32> = launched_pids
        .iter()
        .enumerate()
        .filter(|&(i, &pid)| pid > 0 && was_cold_launched[i] && app_groups[i].0 != FINDER_BUNDLE)
        .map(|(_, &pid)| pid)
        .collect();
    if !cold_pids.is_empty() {
        let cold_t0 = Instant::now();
        let cold_deadline = cold_t0 + Duration::from_millis(14_000);
        let mut ready_pids: HashSet<i32> = HashSet::new();
        while Instant::now() < cold_deadline && ready_pids.len() < cold_pids.len() {
            for &pid in &cold_pids {
                if !ready_pids.contains(&pid) && unsafe { ss_count_windows_for_pid(pid) } > 0 {
                    ready_pids.insert(pid);
                }
            }
            if ready_pids.len() >= cold_pids.len() {
                break;
            }
            thread::sleep(Duration::from_millis(120));
        }
        thread::sleep(Duration::from_millis(250));
        append_log(
            config_dir,
            &format!(
                "  cold-boot wait: {}/{} app(s) ready in {} ms",
                ready_pids.len(),
                cold_pids.len(),
                cold_t0.elapsed().as_millis()
            ),
        );
    }

    // Single initial window snapshot (zero AX!) to count existing windows per PID
    let initial_spaces = current_spaces_set(&displays);
    let initial_wins = read_live_windows_ex(false);
    let mut initial_counts: HashMap<i32, usize> = HashMap::new();
    for w in &initial_wins {
        if is_real_live_window(w, &initial_spaces) {
            *initial_counts.entry(w.pid).or_insert(0) += 1;
        }
    }

    let mut pids_by_group: Vec<PidWindowGroup> = Vec::new();
    for (idx, (bid, path, label, rows)) in app_groups.into_iter().enumerate() {
        let pid = launched_pids[idx];
        if pid <= 0 {
            append_log(config_dir, &format!("  could not launch {}", label));
            continue;
        }
        let single_sid = group_single_sids[idx];
        let mut cur_count = initial_counts.get(&pid).copied().unwrap_or(0);
        if cur_count == 0 {
            cur_count = unsafe { ss_count_windows_for_pid(pid) }.max(0) as usize;
        }

        // Step 1a: Unminimize Dock-minimized windows on already-running apps BEFORE opening new ones
        if !was_cold_launched[idx] && bid != FINDER_BUNDLE && cur_count < rows.len() {
            let need = (rows.len() - cur_count) as i32;
            let unmin = unsafe { ss_unminimize_windows_for_pid(pid, need) };
            if unmin > 0 {
                cur_count = unsafe { ss_count_windows_for_pid(pid) }.max(0) as usize;
            }
        }

        if bid == FINDER_BUNDLE {
            let mut matched_paths: HashSet<String> = HashSet::new();
            if let Ok(ftargets) = query_finder_targets() {
                cur_count = ftargets.len();
                for t in &ftargets {
                    if !t.path.is_empty() {
                        matched_paths.insert(t.path.clone());
                    }
                }
            }
            let missing = rows.len().saturating_sub(cur_count);
            if missing > 0 {
                let mut unmatched_rows: Vec<(String, u64)> = Vec::new();
                for (r, _) in &rows {
                    let disp = target_displays
                        .get(&r.display_index.max(1))
                        .or_else(|| target_displays.get(&1))
                        .unwrap();
                    let r_sid = resolve_target_space_id(disp, r.space_index);
                    let norm = r.target.as_deref().and_then(normalize_folder_path).unwrap_or_default();
                    if norm.is_empty() || !matched_paths.contains(&norm) {
                        unmatched_rows.push((norm, r_sid));
                    }
                }

                if let Some(sid) = single_sid {
                    unsafe { ss_assign_process_to_space(pid, sid) };
                }
                for i in 0..missing {
                    let prev_len = cur_count;
                    let (folder, r_sid) = unmatched_rows
                        .get(i)
                        .map(|(f, s)| (f.as_str(), *s))
                        .unwrap_or(("", 0));
                    if single_sid.is_none() && r_sid != 0 {
                        unsafe { ss_set_current_space(r_sid) };
                    }
                    let c_folder = CString::new(folder).unwrap_or_default();
                    unsafe { ss_open_finder_window(c_folder.as_ptr()) };
                    let deadline = Instant::now() + Duration::from_millis(900);
                    while Instant::now() < deadline {
                        thread::sleep(Duration::from_millis(35));
                        cur_count = unsafe { ss_count_windows_for_pid(pid) }.max(0) as usize;
                        if cur_count > prev_len {
                            break;
                        }
                    }
                }
                if single_sid.is_some() {
                    unsafe { ss_assign_process_to_space(pid, 0) };
                }
            }
        } else {
            let c_bid = CString::new(bid.as_str()).unwrap_or_default();
            let c_path = CString::new(path.as_deref().unwrap_or("")).unwrap_or_default();
            // Step 1b: If app is running with 0 visible windows, trigger native Dock reopen on its target Space
            if cur_count == 0 && !rows.is_empty() {
                if let Some(sid) = single_sid {
                    unsafe { ss_assign_process_to_space(pid, sid) };
                }
                unsafe { ss_reopen_running_app(c_bid.as_ptr(), c_path.as_ptr()) };
                let deadline = Instant::now() + Duration::from_millis(1500);
                while Instant::now() < deadline {
                    thread::sleep(Duration::from_millis(45));
                    cur_count = unsafe { ss_count_windows_for_pid(pid) }.max(0) as usize;
                    if cur_count > 0 {
                        thread::sleep(Duration::from_millis(45));
                        break;
                    }
                }
            }

            // Step 1c: Create additional windows if the layout needs multiple windows of this app
            let should_spawn_extra = cur_count > 0 || !was_cold_launched[idx];
            if should_spawn_extra {
                let missing = rows.len().saturating_sub(cur_count);
                for _ in 0..missing {
                    let prev_len = cur_count;
                    unsafe { ss_create_new_window_for_pid(pid) };
                    let deadline = Instant::now() + Duration::from_millis(900);
                    while Instant::now() < deadline {
                        thread::sleep(Duration::from_millis(35));
                        cur_count = unsafe { ss_count_windows_for_pid(pid) }.max(0) as usize;
                        if cur_count > prev_len {
                            break;
                        }
                    }
                }
            }
        }
        pids_by_group.push((bid, pid, rows));
    }

    // Phase 2: Re-read fresh display/Space & window state (zero AX!) right before matching & placing
    let fresh_displays = read_live_displays();
    let visible_spaces = current_spaces_set(&fresh_displays);
    let primary_vis_sid = fresh_displays.first().map(|d| d.current_space_id).unwrap_or(0);
    for d in &fresh_displays {
        if let Some(td) = target_displays.values_mut().find(|x| x.uuid == d.uuid) {
            td.current_space_id = d.current_space_id;
            td.space_ids = d.space_ids.clone();
            td.frame = d.frame;
        }
    }

    let has_finder = keep_bundles.contains(FINDER_BUNDLE);
    let all_wins = read_live_windows_ex(false);
    let orig_state: HashMap<u32, (u64, Rect)> = all_wins
        .iter()
        .map(|w| (w.win_id, (w.space_id, w.rect)))
        .collect();

    let mut initial_z_by_space: HashMap<u64, Vec<u32>> = HashMap::new();
    for w in &all_wins {
        if w.space_id != 0 {
            initial_z_by_space.entry(w.space_id).or_default().push(w.win_id);
        }
    }

    let mut finder_targets_map: HashMap<u32, (String, String)> = HashMap::new();
    if has_finder {
        if let Ok(ftargets) = query_finder_targets() {
            for t in ftargets {
                finder_targets_map.insert(t.win_id, (t.path, t.title));
            }
        }
    }

    struct GroupPlan {
        bid: String,
        pid: i32,
        single_space_sid: Option<u64>,
        primary_space_sid: Option<u64>,
        any_wechat_login_dialog: bool,
        rows: Vec<RankedWindow>,
        assigned: Vec<Option<LiveWindow>>,
        frame_ok_flags: Vec<bool>,
        in_place_flags: Vec<bool>,
        extra_wids: Vec<u32>,
    }

    let mut plans: Vec<GroupPlan> = Vec::with_capacity(pids_by_group.len());

    for (bid, pid, rows) in pids_by_group {
        let primary_space_sid = first_space_sid_for_rows(&rows, &target_displays);
        let mut app_wins: Vec<LiveWindow> = all_wins
            .iter()
            .filter(|w| w.pid == pid && (w.fullscreen || is_real_live_window(w, &visible_spaces)))
            .cloned()
            .collect();
        if bid == FINDER_BUNDLE && !finder_targets_map.is_empty() {
            app_wins.retain(|w| finder_targets_map.contains_key(&w.win_id));
            for w in &mut app_wins {
                if let Some((fpath, ftitle)) = finder_targets_map.get(&w.win_id) {
                    if w.document_path.is_empty() && !fpath.is_empty() {
                        w.document_path = fpath.clone();
                    }
                    if w.title.is_empty() && !ftitle.is_empty() {
                        w.title = ftitle.clone();
                    }
                }
            }
        }

        let (assigned, used_ids) = assign_windows_to_rows(&rows, &app_wins, &target_displays, &orig_state);
        let mut frame_ok_flags = vec![false; rows.len()];
        let mut in_place_flags = vec![false; rows.len()];
        let mut any_wechat_login_dialog = false;
        let mut assigned_sids: HashSet<u64> = HashSet::new();

        for (i, (row, _)) in rows.iter().enumerate() {
            let Some(win) = &assigned[i] else { continue };
            let disp = target_displays
                .get(&row.display_index.max(1))
                .or_else(|| target_displays.get(&1))
                .unwrap();
            let target_sid = resolve_target_space_id(disp, row.space_index);
            if !row.fullscreen && target_sid != 0 {
                assigned_sids.insert(target_sid);
            }
            let target_abs = absolute_frame(row.frame, disp.frame);

            let is_wechat_login = bid == "com.tencent.xinWeChat"
                && win.rect.w < 360.0
                && win.rect.h < 450.0;
            if is_wechat_login {
                any_wechat_login_dialog = true;
            }

            let frame_ok = is_wechat_login
                || (win.fullscreen == row.fullscreen
                    && (row.fullscreen || rects_close(win.rect, target_abs, 4.0)));
            let in_place = win.space_id == target_sid && frame_ok;

            frame_ok_flags[i] = frame_ok;
            in_place_flags[i] = in_place;
        }

        let single_space_sid = if assigned_sids.len() == 1 {
            assigned_sids.into_iter().next()
        } else {
            single_space_sid_for_rows(&rows, &target_displays)
        };

        let extra_wids: Vec<u32> = app_wins
            .iter()
            .filter(|w| !used_ids.contains(&w.win_id))
            .map(|w| w.win_id)
            .collect();

        plans.push(GroupPlan {
            bid,
            pid,
            single_space_sid,
            primary_space_sid,
            any_wechat_login_dialog,
            rows,
            assigned,
            frame_ok_flags,
            in_place_flags,
            extra_wids,
        });
    }

    // Phase 3: Zero-AX Finder retarget/resize + on-demand AX resize ONLY for non-Finder windows whose bounds differ
    type FinderOp = (u32, Option<String>, Option<Rect>);
    let placed_windows: std::sync::Mutex<Vec<PlacedWin>> = std::sync::Mutex::new(Vec::new());
    let finder_ops: std::sync::Mutex<Vec<FinderOp>> = std::sync::Mutex::new(Vec::new());

    thread::scope(|scope| {
        for plan in &plans {
            let td_ref = &target_displays;
            let vis_ref = &visible_spaces;
            let placed_ref = &placed_windows;
            let finder_ref = &finder_ops;

            scope.spawn(move || {
                let mut batch_wids: Vec<u32> = Vec::new();
                let mut batch_rects: Vec<f64> = Vec::new();
                let mut any_off_space_ax = false;
                let mut local_placed: Vec<PlacedWin> = Vec::new();

                for (i, (row, z_rank)) in plan.rows.iter().enumerate() {
                    let Some(win) = &plan.assigned[i] else { continue };
                    let disp = td_ref
                        .get(&row.display_index.max(1))
                        .or_else(|| td_ref.get(&1))
                        .unwrap();
                    let target_sid = resolve_target_space_id(disp, row.space_index);
                    let target_abs = absolute_frame(row.frame, disp.frame);
                    let frame_ok = plan.frame_ok_flags[i];
                    let was_in_place = plan.in_place_flags[i];

                    if plan.bid == FINDER_BUNDLE {
                        let mut new_folder: Option<String> = None;
                        if let Some(ref want_raw) = row.target {
                            if let Some(want_norm) = normalize_folder_path(want_raw) {
                                let cur_norm = normalize_folder_path(&win.document_path);
                                if cur_norm.as_deref() != Some(want_norm.as_str()) {
                                    new_folder = Some(want_norm);
                                }
                            }
                        }
                        let new_rect = if !frame_ok && !row.fullscreen {
                            Some(target_abs)
                        } else {
                            None
                        };
                        if new_folder.is_some() || new_rect.is_some() {
                            if let Ok(mut guard) = finder_ref.lock() {
                                guard.push((win.win_id, new_folder, new_rect));
                            }
                        }
                    } else if !frame_ok && !row.fullscreen {
                        if !vis_ref.contains(&win.space_id) {
                            any_off_space_ax = true;
                        }
                        if win.fullscreen {
                            unsafe { ss_set_window_fullscreen(plan.pid, win.win_id, 0) };
                            thread::sleep(Duration::from_millis(380));
                        }
                        batch_wids.push(win.win_id);
                        batch_rects.push(target_abs.x);
                        batch_rects.push(target_abs.y);
                        batch_rects.push(target_abs.w);
                        batch_rects.push(target_abs.h);
                    }

                    local_placed.push(PlacedWin {
                        pid: plan.pid,
                        win_id: win.win_id,
                        target_sid,
                        z_rank: *z_rank,
                        fullscreen: row.fullscreen,
                        was_in_place,
                    });
                }

                if !batch_wids.is_empty() {
                    // kAXWindowsAttribute only exposes windows on the currently visible Space;
                    // temporarily pull an off-Space single-Space PID onto primary_vis_sid (0.1ms),
                    // resize via AX, and Phase 4 immediately teleports it back to target_sid!
                    if any_off_space_ax && plan.single_space_sid.is_some() && primary_vis_sid != 0 {
                        unsafe { ss_assign_process_to_space(plan.pid, primary_vis_sid) };
                        thread::sleep(Duration::from_millis(20));
                    }
                    unsafe {
                        ss_set_window_frames_for_pid(
                            plan.pid,
                            batch_wids.as_ptr(),
                            batch_rects.as_ptr(),
                            batch_wids.len() as i32,
                        );
                    }
                }

                if let Ok(mut guard) = placed_ref.lock() {
                    guard.extend(local_placed);
                }

                match cfg.extra_windows_action {
                    ExtraWindowsAction::Close => {
                        for &extra_wid in &plan.extra_wids {
                            unsafe { ss_close_window(plan.pid, extra_wid) };
                        }
                    }
                    ExtraWindowsAction::Minimize => {
                        for &extra_wid in &plan.extra_wids {
                            unsafe { ss_minimize_window(plan.pid, extra_wid) };
                        }
                    }
                    ExtraWindowsAction::Keep => {}
                }
            });
        }
    });

    // Apply Finder folder retargeting & AppleEvent bounds (zero AX!)
    for (wid, folder_opt, rect_opt) in finder_ops.into_inner().unwrap_or_default() {
        if let Some(folder) = folder_opt {
            if let Ok(c_folder) = CString::new(folder.as_str()) {
                unsafe { ss_set_finder_window_target(wid, c_folder.as_ptr()) };
            }
        }
        if let Some(r) = rect_opt {
            unsafe {
                ss_set_finder_window_bounds(
                    wid,
                    r.x.round() as i32,
                    r.y.round() as i32,
                    r.w.round() as i32,
                    r.h.round() as i32,
                );
            }
        }
    }

    let placed_list = placed_windows.into_inner().unwrap_or_default();

    // Phase 4: Teleport windows to their target native macOS Desktops via SLSProcessAssignToSpace (<1ms, SIP-safe!)
    for plan in &plans {
        if let Some(target_sid) = plan.single_space_sid {
            let wids: Vec<u32> = plan
                .rows
                .iter()
                .enumerate()
                .filter_map(|(i, (r, _))| {
                    if r.fullscreen {
                        None
                    } else {
                        plan.assigned[i].as_ref().map(|w| w.win_id)
                    }
                })
                .collect();
            let keep_bound = if plan.any_wechat_login_dialog { 1 } else { 0 };
            if !wids.is_empty() || keep_bound != 0 {
                unsafe {
                    ss_move_pid_windows_to_space(
                        plan.pid,
                        if wids.is_empty() { std::ptr::null() } else { wids.as_ptr() },
                        wids.len() as i32,
                        target_sid,
                        keep_bound,
                        260,
                    );
                }
            } else {
                // Ensure a cold-launched fullscreen-only app does not stay permanently pinned to pre_sid
                unsafe { ss_assign_process_to_space(plan.pid, 0) };
            }
        } else {
            unsafe { ss_assign_process_to_space(plan.pid, 0) };
            let mut per_target: BTreeMap<u64, Vec<u32>> = BTreeMap::new();
            let mut all_assigned_wids: Vec<u32> = Vec::new();
            let mut total_counts_by_target: HashMap<u64, usize> = HashMap::new();
            for (i, (row, _)) in plan.rows.iter().enumerate() {
                if row.fullscreen {
                    continue;
                }
                let Some(win) = &plan.assigned[i] else { continue };
                all_assigned_wids.push(win.win_id);
                let disp = target_displays
                    .get(&row.display_index.max(1))
                    .or_else(|| target_displays.get(&1))
                    .unwrap();
                let tsid = resolve_target_space_id(disp, row.space_index);
                if tsid != 0 {
                    *total_counts_by_target.entry(tsid).or_insert(0) += 1;
                    if win.space_id != tsid {
                        per_target.entry(tsid).or_default().push(win.win_id);
                    }
                }
            }
            // On macOS 27.3+, teleport the majority-target group in one instant SLSProcessAssignToSpace call
            // so CoreDock drag only needs to move the minority outlier windows.
            if unsafe { ss_is_macos_27_3_or_newer() } != 0 && per_target.len() >= 2 {
                if let Some((&majority_sid, &maj_cnt)) = total_counts_by_target
                    .iter()
                    .max_by_key(|&(_, c)| c)
                {
                    if maj_cnt >= 2 {
                        let maj_wids: Vec<u32> = plan
                            .rows
                            .iter()
                            .enumerate()
                            .filter_map(|(i, (r, _))| {
                                if r.fullscreen {
                                    return None;
                                }
                                let disp = target_displays
                                    .get(&r.display_index.max(1))
                                    .or_else(|| target_displays.get(&1))?;
                                if resolve_target_space_id(disp, r.space_index) == majority_sid {
                                    plan.assigned[i].as_ref().map(|w| w.win_id)
                                } else {
                                    None
                                }
                            })
                            .collect();
                        if !maj_wids.is_empty()
                            && unsafe {
                                ss_move_pid_windows_to_space(
                                    plan.pid,
                                    maj_wids.as_ptr(),
                                    maj_wids.len() as i32,
                                    majority_sid,
                                    0,
                                    240,
                                )
                            } != 0
                        {
                            per_target.clear();
                            // SLSProcessAssignToSpace moves ALL windows of this PID to majority_sid;
                            // re-queue every non-majority window so CoreDock drag places it on its target Space.
                            for (i, (r, _)) in plan.rows.iter().enumerate() {
                                if r.fullscreen {
                                    continue;
                                }
                                let Some(w) = &plan.assigned[i] else { continue };
                                let disp = target_displays
                                    .get(&r.display_index.max(1))
                                    .or_else(|| target_displays.get(&1))
                                    .unwrap();
                                let tsid = resolve_target_space_id(disp, r.space_index);
                                if tsid != 0 && tsid != majority_sid {
                                    per_target.entry(tsid).or_default().push(w.win_id);
                                }
                            }
                        }
                    }
                }
            }
            let mut any_per_win_failed = false;
            let move_timeout = if unsafe { ss_is_macos_27_3_or_newer() } != 0 { 600 } else { 220 };
            for (tsid, wids) in per_target {
                let ok = unsafe { ss_move_windows_to_space(wids.as_ptr(), wids.len() as i32, tsid, move_timeout) };
                if ok == 0 {
                    any_per_win_failed = true;
                }
            }
            // Fallback if per-window move (CoreDock drag on 27.3+, or bridged move on <27.3) failed
            // (e.g. PostEvent permission not yet granted in System & App Protection Override).
            if any_per_win_failed && !all_assigned_wids.is_empty() {
                if let Some(psid) = plan.primary_space_sid {
                    let keep_bound = if plan.any_wechat_login_dialog { 1 } else { 0 };
                    unsafe {
                        ss_move_pid_windows_to_space(
                            plan.pid,
                            all_assigned_wids.as_ptr(),
                            all_assigned_wids.len() as i32,
                            psid,
                            keep_bound,
                            260,
                        );
                    }
                }
            }
        }
    }

    // Group placed windows by target Space & handle native fullscreen transitions
    let mut by_space: BTreeMap<u64, Vec<PlacedWin>> = BTreeMap::new();
    for pw in &placed_list {
        if pw.fullscreen {
            if !pw.was_in_place {
                if pw.target_sid != 0 {
                    unsafe { ss_move_window_to_space(pw.win_id, pw.target_sid, 260) };
                }
                unsafe { ss_set_window_fullscreen(pw.pid, pw.win_id, 1) };
            }
        } else {
            by_space.entry(pw.target_sid).or_default().push(pw.clone());
        }
    }
    for wins in by_space.values_mut() {
        wins.sort_by_key(|a| std::cmp::Reverse(a.z_rank));
    }

    // Phase 4b: Close stray Finder windows & quit/hide unused apps (zero AX!)
    if cfg.close_finder_on_restore {
        let finder_pid = plans
            .iter()
            .find(|p| p.bid == FINDER_BUNDLE)
            .map(|p| p.pid);
        let kept_finder_wids: Vec<u32> = if let Some(fpid) = finder_pid {
            placed_list
                .iter()
                .filter(|pw| pw.pid == fpid)
                .map(|pw| pw.win_id)
                .collect()
        } else {
            Vec::new()
        };
        unsafe {
            ss_close_finder_windows_except(
                if kept_finder_wids.is_empty() {
                    std::ptr::null()
                } else {
                    kept_finder_wids.as_ptr()
                },
                kept_finder_wids.len() as i32,
            );
        }
    }

    if cfg.other_apps_action != OtherAppsAction::None {
        let keep_alive: HashSet<&str> = cfg.keep_alive_apps.iter().map(|s| s.as_str()).collect();
        let skip_set: HashSet<&str> = SKIP_BUNDLES.iter().copied().collect();
        let post_displays = read_live_displays();
        let post_spaces = current_spaces_set(&post_displays);
        let pids_with_wins: HashSet<i32> = read_live_windows_ex(false)
            .into_iter()
            .filter(|w| w.fullscreen || is_real_live_window(w, &post_spaces))
            .map(|w| w.pid)
            .collect();

        let mut running: Vec<CRunningAppInfo> = unsafe { vec![std::mem::zeroed(); 160] };
        let count = unsafe { ss_list_running_apps(running.as_mut_ptr(), running.len() as i32) };
        for app in running.iter().take(count.max(0) as usize) {
            if app.is_regular == 0 {
                continue;
            }
            let has_any_win = pids_with_wins.contains(&app.pid)
                || (app.is_hidden != 0 && cfg.other_apps_action == OtherAppsAction::Quit);
            if !has_any_win {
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

    // Phase 5a: Restore secondary displays' saved active Space (for multi-monitor setups)
    let landing_idx = layout.active_space.space_index.max(1);
    let landing_display_idx = layout.active_space.display_index.max(1);
    for (idx, saved_d) in layout.displays.iter().enumerate() {
        let di = idx + 1;
        if di == landing_display_idx {
            continue;
        }
        let Some(saved_sp_idx) = saved_d.active_space_index else { continue };
        let Some(live_d) = target_displays.get(&di) else { continue };
        let sec_sid = resolve_target_space_id(live_d, saved_sp_idx);
        if sec_sid != 0 && sec_sid != live_d.current_space_id {
            let sec_hint_pid = by_space
                .get(&sec_sid)
                .and_then(|wins| wins.last().map(|w| w.pid))
                .unwrap_or(0);
            unsafe { ss_focus_space_with_hint_pid(sec_sid, 0, sec_hint_pid, 800) };
        }
    }

    // Phase 5b: Land on saved active Desktop & replay deterministic back-to-front Z-order stack (zero AX!)
    let disp = target_displays
        .get(&landing_display_idx)
        .or_else(|| target_displays.get(&1))
        .unwrap();
    let landing_sid = resolve_target_space_id(disp, landing_idx);
    let initial_focused_sid = primary_vis_sid;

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

    let cur_focused_sid = unsafe { ss_focused_space_id() };
    if landing_sid != 0 && cur_focused_sid != landing_sid {
        unsafe { ss_focus_space_with_hint_pid(landing_sid, landing_idx as i32, hint_pid, 1000) };
    }
    // Phase 5b-resize: Any non-Finder window on landing_sid whose frame still differs (e.g. multi-Space
    // app windows that were off-Space during Phase 3) is now visible on-Space and reachable via AX!
    for plan in &plans {
        if plan.bid == FINDER_BUNDLE || plan.single_space_sid.is_some() {
            continue;
        }
        let mut retry_wids: Vec<u32> = Vec::new();
        let mut retry_rects: Vec<f64> = Vec::new();
        for (i, (row, _)) in plan.rows.iter().enumerate() {
            if row.fullscreen || plan.frame_ok_flags[i] {
                continue;
            }
            let Some(win) = &plan.assigned[i] else { continue };
            let disp = target_displays
                .get(&row.display_index.max(1))
                .or_else(|| target_displays.get(&1))
                .unwrap();
            let tsid = resolve_target_space_id(disp, row.space_index);
            if tsid == landing_sid {
                let target_abs = absolute_frame(row.frame, disp.frame);
                retry_wids.push(win.win_id);
                retry_rects.push(target_abs.x);
                retry_rects.push(target_abs.y);
                retry_rects.push(target_abs.w);
                retry_rects.push(target_abs.h);
            }
        }
        if !retry_wids.is_empty() {
            unsafe {
                ss_set_window_frames_for_pid(
                    plan.pid,
                    retry_wids.as_ptr(),
                    retry_rects.as_ptr(),
                    retry_wids.len() as i32,
                );
            }
        }
    }
    if let Some(landing_wins) = by_space.get(&landing_sid) {
        let landing_already_exact = initial_focused_sid == landing_sid
            && space_z_order_already_matches(landing_wins, &initial_z_by_space, landing_sid);
        if !landing_already_exact {
            for w in landing_wins.iter() {
                unsafe { ss_focus_window(w.pid, w.win_id) };
                if landing_wins.len() > 1 {
                    thread::sleep(Duration::from_millis(24));
                }
            }
            if landing_wins.len() > 1 {
                if let Some(top) = landing_wins.last() {
                    thread::sleep(Duration::from_millis(30));
                    unsafe { ss_focus_window(top.pid, top.win_id) };
                }
            }
        }
    }

    let elapsed_ms = t0.elapsed().as_millis();
    append_log(
        config_dir,
        &format!("=== attach {:?} complete in {} ms", layout.name, elapsed_ms),
    );
    Ok(RestoreOutcome { elapsed_ms })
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

    fn mk_live(
        win_id: u32,
        space_id: u64,
        rect: Rect,
        is_ax_standard_on_current: bool,
        is_sls_titled: bool,
        title: &str,
        doc: &str,
    ) -> LiveWindow {
        LiveWindow {
            win_id,
            pid: 100,
            rect,
            space_id,
            fullscreen: false,
            is_ax_standard_on_current,
            is_sls_titled,
            app_name: "TestApp".into(),
            bundle_id: "com.test.app".into(),
            app_path: "/Applications/TestApp.app".into(),
            title: title.into(),
            document_path: doc.into(),
        }
    }

    fn mk_entry(space_index: usize, frame: Rect, title: &str, target: Option<&str>) -> WindowEntry {
        WindowEntry {
            name: "TestApp".into(),
            app_name: "TestApp".into(),
            bundle_id: "com.test.app".into(),
            path: None,
            title: title.into(),
            target: target.map(|s| s.into()),
            display_index: 1,
            space_index,
            z_index: 0,
            fullscreen: false,
            frame,
        }
    }

    #[test]
    fn live_display_frames_stay_within_full_bounds() {
        if std::env::var("CI").is_ok() {
            return;
        }
        for d in read_live_displays() {
            if d.full_frame.w <= 0.0 || d.frame.w <= 0.0 {
                continue;
            }
            assert!(d.frame.w > 0.0 && d.frame.h > 0.0);
            assert!(d.frame.x >= d.full_frame.x);
            assert!(d.frame.x + d.frame.w <= d.full_frame.x + d.full_frame.w + 1.0);
        }
    }

    #[test]
    fn is_real_live_window_filters_ghosts_while_keeping_compact_titled_apps() {
        let cur: HashSet<u64> = [4].into_iter().collect();
        // WeChat untitled 280x380 off-Space ghost -> filtered
        let wechat_ghost = mk_live(
            1,
            5,
            Rect { x: 600.0, y: 200.0, w: 280.0, h: 380.0 },
            true,
            false,
            "",
            "",
        );
        assert!(!is_real_live_window(&wechat_ghost, &cur));

        // Calculator 240x340 titled window off-Space -> kept
        let calc = mk_live(
            2,
            5,
            Rect { x: 100.0, y: 100.0, w: 240.0, h: 340.0 },
            true,
            true,
            "Calculator",
            "",
        );
        assert!(is_real_live_window(&calc, &cur));

        // Non-AX-standard ghost on currently visible Space (even if large) -> filtered
        let cur_ghost = mk_live(
            3,
            4,
            Rect { x: 400.0, y: 180.0, w: 700.0, h: 640.0 },
            false,
            true,
            "",
            "",
        );
        assert!(!is_real_live_window(&cur_ghost, &cur));

        // Zotero 500x500 untitled offscreen ghost (is_sls_titled = false) -> filtered on any Space
        let zotero_ghost = mk_live(
            4,
            7,
            Rect { x: 0.0, y: 25.0, w: 500.0, h: 500.0 },
            true,
            false,
            "",
            "",
        );
        assert!(!is_real_live_window(&zotero_ghost, &cur));
    }

    #[test]
    fn assign_windows_preserves_left_right_halves_cross_space_and_finder_targets() {
        let disp = LiveDisplay {
            index: 1,
            uuid: "disp-1".into(),
            frame: Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 },
            full_frame: Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 },
            current_space_id: 4,
            space_ids: vec![4, 5],
        };
        let mut td = HashMap::new();
        td.insert(1, disp.clone());

        // Left-half vs right-half with identical width/height and empty titles
        let rows = vec![
            (mk_entry(1, Rect { x: 0.0, y: 0.0, w: 0.5, h: 1.0 }, "", None), (0, 0)),
            (mk_entry(1, Rect { x: 0.5, y: 0.0, w: 0.5, h: 1.0 }, "", None), (1, 1)),
        ];
        // Reverse order in app_wins to ensure position disambiguates, not iteration order
        let wins = vec![
            mk_live(10, 4, Rect { x: 500.0, y: 0.0, w: 500.0, h: 800.0 }, true, true, "", ""),
            mk_live(11, 4, Rect { x: 0.0, y: 0.0, w: 500.0, h: 800.0 }, true, true, "", ""),
        ];
        let orig = HashMap::new();
        let (assigned, _) = assign_windows_to_rows(&rows, &wins, &td, &orig);
        assert_eq!(assigned[0].as_ref().unwrap().win_id, 11);
        assert_eq!(assigned[1].as_ref().unwrap().win_id, 10);

        // Cross-Space maximized windows with empty titles disambiguated by orig_space_id
        let cross_rows = vec![
            (mk_entry(1, Rect { x: 0.0, y: 0.0, w: 1.0, h: 1.0 }, "", None), (0, 0)),
            (mk_entry(2, Rect { x: 0.0, y: 0.0, w: 1.0, h: 1.0 }, "", None), (0, 1)),
        ];
        let cross_wins = vec![
            mk_live(20, 4, Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 }, true, true, "", ""),
            mk_live(21, 4, Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 }, true, true, "", ""),
        ];
        let mut cross_orig = HashMap::new();
        cross_orig.insert(20, (5u64, Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 }));
        cross_orig.insert(21, (4u64, Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 }));
        let (cross_assigned, _) = assign_windows_to_rows(&cross_rows, &cross_wins, &td, &cross_orig);
        assert_eq!(cross_assigned[0].as_ref().unwrap().win_id, 21);
        assert_eq!(cross_assigned[1].as_ref().unwrap().win_id, 20);

        // Finder target path matching (with trailing slash normalization)
        let finder_rows = vec![
            (mk_entry(1, Rect { x: 0.0, y: 0.0, w: 0.5, h: 1.0 }, "Downloads", Some("/Users/test/Downloads/")), (0, 0)),
            (mk_entry(2, Rect { x: 0.0, y: 0.0, w: 0.5, h: 1.0 }, "Desktop", Some("/Users/test/Desktop")), (0, 1)),
        ];
        let finder_wins = vec![
            mk_live(30, 4, Rect { x: 0.0, y: 0.0, w: 500.0, h: 800.0 }, true, true, "", "/Users/test/Desktop/"),
            mk_live(31, 4, Rect { x: 0.0, y: 0.0, w: 500.0, h: 800.0 }, true, true, "", "/Users/test/Downloads"),
        ];
        let (f_assigned, _) = assign_windows_to_rows(&finder_rows, &finder_wins, &td, &orig);
        assert_eq!(f_assigned[0].as_ref().unwrap().win_id, 31);
        assert_eq!(f_assigned[1].as_ref().unwrap().win_id, 30);

        // Out-of-range space_index clamps to last Space (5), not Space 1 (4)
        assert_eq!(resolve_target_space_id(&disp, 5), 5);
    }

    #[test]
    fn assign_windows_uses_optimal_bipartite_matching_over_greedy() {
        let disp = LiveDisplay {
            index: 1,
            uuid: "disp-1".into(),
            frame: Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 },
            full_frame: Rect { x: 0.0, y: 0.0, w: 1000.0, h: 800.0 },
            current_space_id: 4,
            space_ids: vec![4],
        };
        let mut td = HashMap::new();
        td.insert(1, disp);

        // Adversarial case where greedy fails:
        // Row 0 wants x=100, Row 1 wants x=200.
        // Win A is at x=190 (dist 90 to Row 0, dist 10 to Row 1).
        // Win B is at x=0   (dist 100 to Row 0, dist 200 to Row 1).
        // Greedy assigns Row 0 -> Win A (90), forcing Row 1 -> Win B (200), total = 290.
        // Hungarian assigns Row 0 -> Win B (100), Row 1 -> Win A (10), total = 110!
        let rows = vec![
            (mk_entry(1, Rect { x: 0.1, y: 0.0, w: 0.2, h: 0.5 }, "", None), (0, 0)),
            (mk_entry(1, Rect { x: 0.2, y: 0.0, w: 0.2, h: 0.5 }, "", None), (1, 1)),
        ];
        let wins = vec![
            mk_live(101, 4, Rect { x: 190.0, y: 0.0, w: 200.0, h: 400.0 }, true, true, "", ""),
            mk_live(102, 4, Rect { x: 0.0, y: 0.0, w: 200.0, h: 400.0 }, true, true, "", ""),
        ];
        let orig = HashMap::new();
        let (assigned, _) = assign_windows_to_rows(&rows, &wins, &td, &orig);
        assert_eq!(assigned[0].as_ref().unwrap().win_id, 102);
        assert_eq!(assigned[1].as_ref().unwrap().win_id, 101);
    }

    #[test]
    fn window_entry_target_serialization_is_backward_compatible() {
        let legacy_json = r#"{
            "name": "WeChat",
            "bundleID": "com.tencent.xinWeChat",
            "frame": { "x": 0.0, "y": 0.0, "w": 0.5, "h": 1.0 }
        }"#;
        let legacy: WindowEntry = serde_json::from_str(legacy_json).expect("deserialize legacy");
        assert_eq!(legacy.target, None);
        let serialized_legacy = serde_json::to_string(&legacy).unwrap();
        assert!(!serialized_legacy.contains("\"target\""));

        let finder = mk_entry(1, Rect { x: 0.0, y: 0.0, w: 0.5, h: 1.0 }, "Downloads", Some("/Users/test/Downloads"));
        let serialized_finder = serde_json::to_string(&finder).unwrap();
        assert!(serialized_finder.contains("\"target\":\"/Users/test/Downloads\""));
        let roundtrip: WindowEntry = serde_json::from_str(&serialized_finder).unwrap();
        assert_eq!(roundtrip.target.as_deref(), Some("/Users/test/Downloads"));
    }
}
