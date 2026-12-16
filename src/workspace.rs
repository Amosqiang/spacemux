use crate::config::Config;
use crate::engine::{
    is_ignored_or_skipped, is_real_live_window, read_live_displays, read_live_windows_ex,
    LiveDisplay,
};
use crate::ffi::*;
use crate::store::{LayoutSnapshot, Rect, WindowEntry};
use std::collections::{HashMap, HashSet};
use std::thread;
use std::time::Duration;

#[derive(Debug, Clone)]
pub struct VirtualWindow {
    pub win_id: u32,
    pub pid: i32,
    pub workspace: usize, // 1..=9
    pub display_index: usize,
    pub z_index: usize,
    pub fullscreen: bool,
    pub frame: Rect,    // relative frame on its display
    pub abs_rect: Rect, // absolute screen rect
    pub app_name: String,
    pub bundle_id: String,
    pub app_path: Option<String>,
    pub title: String,
    pub target: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SwitchOutcome {
    pub workspace: usize,
    pub app_names: Vec<String>,
    pub window_count: usize,
}

#[derive(Debug, Clone)]
struct VisibilityPlan {
    active_back_to_front: Vec<(i32, u32)>,
    unhide_pids: Vec<i32>,
    hide_pids: Vec<i32>,
    unpark_windows: Vec<(i32, u32, Rect)>,
    park_windows: Vec<(i32, u32, usize, Rect)>, // (pid, win_id, display_index, original_abs_rect)
}

#[derive(Debug, Default)]
pub struct VirtualWorkspaceManager {
    pub active_workspace: usize, // 0 = not seeded yet
    pub windows: HashMap<u32, VirtualWindow>,
    pub parked_frames: HashMap<u32, (i32, Rect)>,
    pub hidden_pids: HashSet<i32>,
}

fn park_point_for_display(displays: &[LiveDisplay], display_index: usize) -> (f64, f64) {
    let d = displays
        .iter()
        .find(|d| d.index == display_index)
        .or_else(|| displays.first());
    if let Some(disp) = d {
        (
            disp.full_frame.x + disp.full_frame.w - 2.0,
            disp.full_frame.y + disp.full_frame.h - 2.0,
        )
    } else {
        (1438.0, 898.0)
    }
}

fn is_rect_parked(r: Rect, displays: &[LiveDisplay]) -> bool {
    for d in displays {
        let px = d.full_frame.x + d.full_frame.w - 24.0;
        let py = d.full_frame.y + d.full_frame.h - 24.0;
        if r.x >= px && r.y >= py {
            return true;
        }
    }
    false
}

fn relative_frame_for(abs: Rect, sf: Rect) -> Rect {
    Rect {
        x: (abs.x - sf.x) / sf.w.max(1.0),
        y: (abs.y - sf.y) / sf.h.max(1.0),
        w: abs.w / sf.w.max(1.0),
        h: abs.h / sf.h.max(1.0),
    }
}

fn running_pids_and_hidden_state() -> (HashSet<i32>, HashSet<i32>) {
    let mut running_buf: Vec<CRunningAppInfo> = unsafe { vec![std::mem::zeroed(); 192] };
    let count = unsafe { ss_list_running_apps(running_buf.as_mut_ptr(), running_buf.len() as i32) };
    let mut alive = HashSet::new();
    let mut hidden = HashSet::new();
    for app in running_buf.iter().take(count.max(0) as usize) {
        if app.pid > 0 {
            alive.insert(app.pid);
            if app.is_hidden != 0 {
                hidden.insert(app.pid);
            }
        }
    }
    (alive, hidden)
}

fn plan_visibility(
    windows: &HashMap<u32, VirtualWindow>,
    parked_frames: &HashMap<u32, (i32, Rect)>,
    target_ws: usize,
) -> VisibilityPlan {
    let mut active_list: Vec<&VirtualWindow> = windows
        .values()
        .filter(|w| w.workspace == target_ws)
        .collect();
    // Sort back-to-front so z_index=0 topmost window is focused LAST
    active_list.sort_by(|a, b| {
        b.z_index
            .cmp(&a.z_index)
            .then_with(|| a.win_id.cmp(&b.win_id))
    });

    let mut active_pids: HashSet<i32> = HashSet::new();
    let mut unhide_pids: Vec<i32> = Vec::new();
    let mut unpark_windows: Vec<(i32, u32, Rect)> = Vec::new();
    let mut active_back_to_front: Vec<(i32, u32)> = Vec::with_capacity(active_list.len());

    for w in &active_list {
        if active_pids.insert(w.pid) {
            unhide_pids.push(w.pid);
        }
        if let Some(&(_, orig_rect)) = parked_frames.get(&w.win_id) {
            unpark_windows.push((w.pid, w.win_id, orig_rect));
        }
        active_back_to_front.push((w.pid, w.win_id));
    }

    let mut hide_pid_set: HashSet<i32> = HashSet::new();
    let mut hide_pids: Vec<i32> = Vec::new();
    let mut park_windows: Vec<(i32, u32, usize, Rect)> = Vec::new();

    let mut inactive_list: Vec<&VirtualWindow> = windows
        .values()
        .filter(|w| w.workspace != target_ws)
        .collect();
    inactive_list.sort_by_key(|w| w.win_id);

    for w in inactive_list {
        if active_pids.contains(&w.pid) {
            // Split-PID app: has windows in both active and inactive workspaces -> corner-park only the inactive window
            if !parked_frames.contains_key(&w.win_id) {
                park_windows.push((w.pid, w.win_id, w.display_index, w.abs_rect));
            }
        } else if hide_pid_set.insert(w.pid) {
            // Exclusive inactive app -> clean native macOS hide (0 corner sliver, 1ms instant)
            hide_pids.push(w.pid);
        }
    }

    VisibilityPlan {
        active_back_to_front,
        unhide_pids,
        hide_pids,
        unpark_windows,
        park_windows,
    }
}

impl VirtualWorkspaceManager {
    pub fn is_seeded(&self) -> bool {
        self.active_workspace > 0 && !self.windows.is_empty()
    }

    pub fn current_workspace(&self) -> usize {
        if self.active_workspace == 0 {
            1
        } else {
            self.active_workspace
        }
    }

    fn apply_plan(&mut self, plan: VisibilityPlan, displays: &[LiveDisplay]) {
        // 1. Reveal target workspace FIRST so the desktop never flashes empty
        let mut did_unhide = false;
        for &pid in &plan.unhide_pids {
            if unsafe { ss_set_app_hidden(pid, 0) } != 0 {
                did_unhide = true;
            }
            self.hidden_pids.remove(&pid);
        }
        if did_unhide {
            thread::sleep(Duration::from_millis(25));
        }

        // Unpark any split-PID target windows back to their exact saved rects
        if !plan.unpark_windows.is_empty() {
            let mut by_pid: HashMap<i32, (Vec<u32>, Vec<f64>)> = HashMap::new();
            for (pid, wid, rect) in &plan.unpark_windows {
                self.parked_frames.remove(wid);
                let entry = by_pid.entry(*pid).or_default();
                entry.0.push(*wid);
                entry.1.extend_from_slice(&[rect.x, rect.y, rect.w, rect.h]);
            }
            for (pid, (wids, rects)) in by_pid {
                unsafe {
                    ss_set_window_frames_for_pid(pid, wids.as_ptr(), rects.as_ptr(), wids.len() as i32);
                }
            }
        }

        // If the target workspace's topmost window happens to sit on another native macOS Space
        // (e.g. user still has legacy Spaces open), jump there instantaneously via SLSManagedDisplaySetCurrentSpace
        if let Some(&(_, top_wid)) = plan.active_back_to_front.last() {
            let win_sid = unsafe { ss_window_space_id(top_wid) };
            let cur_sid = unsafe { ss_focused_space_id() };
            if win_sid != 0 && cur_sid != 0 && win_sid != cur_sid {
                unsafe { ss_set_current_space(win_sid) };
            }
        }

        // 2. Raise target workspace windows BEFORE hiding inactive apps so no inactive app is frontmost
        if !plan.active_back_to_front.is_empty() {
            let multi = plan.active_back_to_front.len() > 1;
            for &(pid, wid) in &plan.active_back_to_front {
                unsafe { ss_focus_window(pid, wid) };
                if multi {
                    thread::sleep(Duration::from_millis(14));
                }
            }
        }

        // 3. Hide exclusive inactive apps & corner-park split-PID inactive windows
        for &pid in &plan.hide_pids {
            unsafe { ss_set_app_hidden(pid, 1) };
            self.hidden_pids.insert(pid);
        }

        if !plan.park_windows.is_empty() {
            let mut by_pid: HashMap<i32, (Vec<u32>, Vec<f64>)> = HashMap::new();
            for (pid, wid, disp_idx, orig_rect) in &plan.park_windows {
                self.parked_frames.insert(*wid, (*pid, *orig_rect));
                let (px, py) = park_point_for_display(displays, *disp_idx);
                let entry = by_pid.entry(*pid).or_default();
                entry.0.push(*wid);
                entry
                    .1
                    .extend_from_slice(&[px, py, orig_rect.w, orig_rect.h]);
            }
            for (pid, (wids, rects)) in by_pid {
                unsafe {
                    ss_set_window_frames_for_pid(pid, wids.as_ptr(), rects.as_ptr(), wids.len() as i32);
                }
            }
        }

        // 4. Final re-assertion on z=0 topmost window defeats delayed async Electron activation IPC
        if plan.active_back_to_front.len() > 1 {
            if let Some(&(top_pid, top_wid)) = plan.active_back_to_front.last() {
                thread::sleep(Duration::from_millis(22));
                unsafe { ss_focus_window(top_pid, top_wid) };
            }
        }
    }

    /// Apply a freshly restored session layout directly into Virtual Workspaces (0ms Space switches, 0 mouse drag).
    pub fn apply_restored_layout(
        &mut self,
        restored: Vec<VirtualWindow>,
        active_ws: usize,
        displays: &[LiveDisplay],
    ) {
        // First unpark any previously parked windows that aren't part of the new layout
        self.unpark_all();

        let ws = active_ws.clamp(1, 9);
        self.active_workspace = ws;
        self.windows.clear();
        for w in restored {
            self.windows.insert(w.win_id, w);
        }

        let plan = plan_visibility(&self.windows, &self.parked_frames, ws);
        self.apply_plan(plan, displays);
    }

    /// Refresh live visible windows into the active workspace so newly opened windows or manual resizes are preserved.
    pub fn sync_visible_windows(&mut self, cfg: &Config, displays: &[LiveDisplay]) {
        if self.active_workspace == 0 {
            self.active_workspace = 1;
        }
        let (alive_pids, hidden_now) = running_pids_and_hidden_state();
        self.windows.retain(|_, w| alive_pids.contains(&w.pid));
        self.hidden_pids.retain(|pid| alive_pids.contains(pid));
        self.parked_frames.retain(|_, (pid, _)| alive_pids.contains(pid));

        let current_spaces: HashSet<u64> = displays
            .iter()
            .filter(|d| d.current_space_id != 0)
            .map(|d| d.current_space_id)
            .collect();
        let live_wins = read_live_windows_ex(false);

        let mut z_counter = 0usize;
        for w in live_wins {
            if is_ignored_or_skipped(&w.bundle_id, cfg) {
                continue;
            }
            if !is_real_live_window(&w, &current_spaces) {
                continue;
            }
            if hidden_now.contains(&w.pid) || self.parked_frames.contains_key(&w.win_id) {
                continue;
            }
            if is_rect_parked(w.rect, displays) {
                continue;
            }

            let disp = displays
                .iter()
                .find(|d| {
                    w.rect.x >= d.full_frame.x
                        && w.rect.x < d.full_frame.x + d.full_frame.w
                        && w.rect.y >= d.full_frame.y
                        && w.rect.y < d.full_frame.y + d.full_frame.h
                })
                .or_else(|| displays.first());
            let (di, sf) = disp
                .map(|d| (d.index, d.frame))
                .unwrap_or((1, Rect { x: 0.0, y: 0.0, w: 1440.0, h: 900.0 }));

            if let Some(existing) = self.windows.get_mut(&w.win_id) {
                // Only update geometry/z-order if this window belongs to the active workspace
                if existing.workspace == self.active_workspace {
                    existing.abs_rect = w.rect;
                    existing.frame = relative_frame_for(w.rect, sf);
                    existing.display_index = di;
                    existing.z_index = z_counter;
                    if !w.title.is_empty() {
                        existing.title = w.title;
                    }
                    z_counter += 1;
                }
            } else {
                // Brand-new window opened while user was working in active_workspace -> adopt it here!
                self.windows.insert(
                    w.win_id,
                    VirtualWindow {
                        win_id: w.win_id,
                        pid: w.pid,
                        workspace: self.active_workspace,
                        display_index: di,
                        z_index: z_counter,
                        fullscreen: w.fullscreen,
                        frame: relative_frame_for(w.rect, sf),
                        abs_rect: w.rect,
                        app_name: w.app_name,
                        bundle_id: w.bundle_id,
                        app_path: if w.app_path.is_empty() {
                            None
                        } else {
                            Some(w.app_path)
                        },
                        title: w.title,
                        target: if w.document_path.is_empty() {
                            None
                        } else {
                            Some(w.document_path)
                        },
                    },
                );
                z_counter += 1;
            }
        }
    }

    /// Instantly switch to Virtual Workspace `1..=9` (~15ms, zero animation, zero mouse drag).
    pub fn switch_to(&mut self, target_ws: usize, cfg: &Config) -> SwitchOutcome {
        let ws = target_ws.clamp(1, 9);
        let displays = read_live_displays();
        self.sync_visible_windows(cfg, &displays);

        self.active_workspace = ws;
        let plan = plan_visibility(&self.windows, &self.parked_frames, ws);
        let window_count = plan.active_back_to_front.len();
        self.apply_plan(plan, &displays);

        let mut seen_apps = HashSet::new();
        let mut app_names = Vec::new();
        let mut active_sorted: Vec<&VirtualWindow> = self
            .windows
            .values()
            .filter(|w| w.workspace == ws)
            .collect();
        active_sorted.sort_by_key(|w| w.z_index);
        for w in active_sorted {
            if !w.app_name.is_empty() && seen_apps.insert(w.app_name.clone()) {
                app_names.push(w.app_name.clone());
            }
        }

        SwitchOutcome {
            workspace: ws,
            app_names,
            window_count,
        }
    }

    /// Move the currently focused window to Virtual Workspace `1..=9` instantly.
    pub fn move_focused_window_to(&mut self, target_ws: usize, cfg: &Config) -> Option<(String, usize)> {
        let ws = target_ws.clamp(1, 9);
        let displays = read_live_displays();
        self.sync_visible_windows(cfg, &displays);

        let mut fw: CFocusedWindowInfo = unsafe { std::mem::zeroed() };
        if unsafe { ss_get_focused_window(&mut fw) } == 0 || fw.found == 0 || fw.win_id == 0 {
            return None;
        }

        let wid = fw.win_id;
        let pid = fw.pid;
        let abs_rect = Rect {
            x: fw.x,
            y: fw.y,
            w: fw.w,
            h: fw.h,
        };

        let app_label = if let Some(vw) = self.windows.get_mut(&wid) {
            vw.workspace = ws;
            vw.abs_rect = abs_rect;
            vw.z_index = 0;
            vw.app_name.clone()
        } else {
            let live = read_live_windows_ex(false);
            let matched = live.into_iter().find(|w| w.win_id == wid);
            let (app_name, bundle_id, app_path, title) = matched
                .map(|w| (w.app_name, w.bundle_id, if w.app_path.is_empty() { None } else { Some(w.app_path) }, w.title))
                .unwrap_or_else(|| ("Window".into(), String::new(), None, String::new()));
            let sf = Rect {
                x: fw.screen_x,
                y: fw.screen_y,
                w: fw.screen_w.max(1.0),
                h: fw.screen_h.max(1.0),
            };
            self.windows.insert(
                wid,
                VirtualWindow {
                    win_id: wid,
                    pid,
                    workspace: ws,
                    display_index: 1,
                    z_index: 0,
                    fullscreen: fw.is_fullscreen != 0,
                    frame: relative_frame_for(abs_rect, sf),
                    abs_rect,
                    app_name: app_name.clone(),
                    bundle_id,
                    app_path,
                    title,
                    target: None,
                },
            );
            app_name
        };

        // Re-apply visibility for the current active workspace so the moved window hides/parks immediately
        let cur_ws = self.current_workspace();
        let plan = plan_visibility(&self.windows, &self.parked_frames, cur_ws);
        self.apply_plan(plan, &displays);

        Some((app_label, ws))
    }

    /// Merge live visible windows (active workspace) with still-alive windows tracked in inactive virtual workspaces.
    pub fn augment_capture_snapshot(&mut self, snap: &mut LayoutSnapshot, cfg: &Config) {
        if !self.is_seeded() {
            return;
        }
        let active_ws = self.current_workspace();
        let (alive_pids, _) = running_pids_and_hidden_state();
        self.windows.retain(|_, w| alive_pids.contains(&w.pid));

        // Stamp all currently captured visible windows into active_ws (skipping corner-parked split-PID windows)
        let displays = read_live_displays();
        snap.windows.retain(|e| {
            let sf = snap
                .displays
                .get(e.display_index.saturating_sub(1))
                .map(|d| d.frame)
                .unwrap_or(Rect { x: 0.0, y: 0.0, w: 1440.0, h: 900.0 });
            let abs = Rect {
                x: sf.x + e.frame.x * sf.w,
                y: sf.y + e.frame.y * sf.h,
                w: e.frame.w * sf.w,
                h: e.frame.h * sf.h,
            };
            !is_rect_parked(abs, &displays)
        });
        for e in &mut snap.windows {
            e.space_index = active_ws;
        }

        // Add tracked windows from all inactive virtual workspaces
        let mut inactive: Vec<&VirtualWindow> = self
            .windows
            .values()
            .filter(|w| w.workspace != active_ws && alive_pids.contains(&w.pid) && !is_ignored_or_skipped(&w.bundle_id, cfg))
            .collect();
        inactive.sort_by(|a, b| {
            a.display_index
                .cmp(&b.display_index)
                .then_with(|| a.workspace.cmp(&b.workspace))
                .then_with(|| a.z_index.cmp(&b.z_index))
        });

        for w in inactive {
            let bundle_leaf = w
                .app_path
                .as_deref()
                .unwrap_or("")
                .trim_end_matches('/')
                .rsplit('/')
                .next()
                .and_then(|s| s.strip_suffix(".app"))
                .map(|s| s.to_string())
                .unwrap_or_else(|| w.app_name.clone());
            snap.windows.push(WindowEntry {
                name: bundle_leaf,
                app_name: w.app_name.clone(),
                bundle_id: w.bundle_id.clone(),
                path: w.app_path.clone(),
                title: w.title.clone(),
                target: w.target.clone(),
                display_index: w.display_index,
                space_index: w.workspace,
                z_index: w.z_index,
                fullscreen: w.fullscreen,
                frame: w.frame,
            });
        }

        snap.windows.sort_by(|a, b| {
            a.display_index
                .cmp(&b.display_index)
                .then_with(|| a.space_index.cmp(&b.space_index))
                .then_with(|| a.z_index.cmp(&b.z_index))
        });
        snap.active_space.space_index = active_ws;
    }

    pub fn unpark_all(&mut self) {
        if self.parked_frames.is_empty() {
            return;
        }
        let mut by_pid: HashMap<i32, (Vec<u32>, Vec<f64>)> = HashMap::new();
        for (wid, (pid, rect)) in self.parked_frames.drain() {
            let entry = by_pid.entry(pid).or_default();
            entry.0.push(wid);
            entry.1.extend_from_slice(&[rect.x, rect.y, rect.w, rect.h]);
        }
        for (pid, (wids, rects)) in by_pid {
            unsafe {
                ss_set_window_frames_for_pid(pid, wids.as_ptr(), rects.as_ptr(), wids.len() as i32);
            }
        }
    }

    /// Cleanly unpark and unhide every window/app managed by Virtual Workspaces on app quit.
    pub fn restore_all_on_quit(&mut self) {
        self.unpark_all();
        for pid in self.hidden_pids.drain() {
            unsafe { ss_set_app_hidden(pid, 0) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_vw(wid: u32, pid: i32, ws: usize, z: usize, app: &str) -> VirtualWindow {
        VirtualWindow {
            win_id: wid,
            pid,
            workspace: ws,
            display_index: 1,
            z_index: z,
            fullscreen: false,
            frame: Rect { x: 0.0, y: 0.0, w: 1.0, h: 1.0 },
            abs_rect: Rect { x: 0.0, y: 33.0, w: 1512.0, h: 949.0 },
            app_name: app.into(),
            bundle_id: format!("com.test.{}", app.to_lowercase()),
            app_path: None,
            title: String::new(),
            target: None,
        }
    }

    #[test]
    fn plan_visibility_hides_exclusive_inactive_apps_and_orders_active_back_to_front() {
        let mut wins = HashMap::new();
        wins.insert(1, mk_vw(1, 100, 1, 0, "WeChat"));
        wins.insert(2, mk_vw(2, 200, 1, 1, "Finder"));
        wins.insert(3, mk_vw(3, 300, 2, 0, "Chrome"));
        wins.insert(4, mk_vw(4, 400, 3, 0, "Antigravity"));
        wins.insert(5, mk_vw(5, 500, 3, 1, "Trae"));
        wins.insert(6, mk_vw(6, 600, 3, 2, "Gemini"));

        let parked = HashMap::new();
        let plan = plan_visibility(&wins, &parked, 3);

        // Active workspace 3 must be ordered back-to-front (z=2 Gemini, z=1 Trae, z=0 Antigravity last/topmost)
        assert_eq!(plan.active_back_to_front, vec![(600, 6), (500, 5), (400, 4)]);
        assert_eq!(plan.unhide_pids, vec![600, 500, 400]);
        // Exclusive inactive PIDs (100, 200, 300) should be hidden, ZERO corner parking needed
        let hide_set: HashSet<i32> = plan.hide_pids.into_iter().collect();
        assert_eq!(hide_set, [100, 200, 300].into_iter().collect());
        assert!(plan.park_windows.is_empty());
        assert!(plan.unpark_windows.is_empty());
    }

    #[test]
    fn plan_visibility_parks_split_pid_window_without_hiding_shared_pid() {
        let mut wins = HashMap::new();
        // Finder (pid 200) has window 10 in WS 1 and window 11 in WS 3
        wins.insert(10, mk_vw(10, 200, 1, 0, "Finder"));
        wins.insert(11, mk_vw(11, 200, 3, 0, "Finder"));
        // Chrome (pid 300) is exclusively in WS 2
        wins.insert(20, mk_vw(20, 300, 2, 0, "Chrome"));

        let parked = HashMap::new();
        let plan = plan_visibility(&wins, &parked, 3);

        // PID 200 must be UNHIDDEN (for wid 11), NOT hidden!
        assert_eq!(plan.unhide_pids, vec![200]);
        assert_eq!(plan.hide_pids, vec![300]);
        // Only Finder's inactive window 10 gets corner-parked
        assert_eq!(plan.park_windows.len(), 1);
        assert_eq!(plan.park_windows[0].1, 10);

        // Switching back to WS 1 must unpark window 10 and park window 11!
        let mut parked_after = HashMap::new();
        parked_after.insert(10, (200, Rect { x: 756.0, y: 33.0, w: 756.0, h: 949.0 }));
        let plan_ws1 = plan_visibility(&wins, &parked_after, 1);
        assert_eq!(plan_ws1.unpark_windows.len(), 1);
        assert_eq!(plan_ws1.unpark_windows[0].1, 10);
        assert_eq!(plan_ws1.park_windows.len(), 1);
        assert_eq!(plan_ws1.park_windows[0].1, 11);
    }
}
