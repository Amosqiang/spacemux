use std::os::raw::{c_char, c_double, c_int, c_longlong, c_uint, c_ulonglong};

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CDisplaySpaceInfo {
    pub display_uuid: [c_char; 96],
    pub frame_x: c_double,
    pub frame_y: c_double,
    pub frame_w: c_double,
    pub frame_h: c_double,
    pub full_x: c_double,
    pub full_y: c_double,
    pub full_w: c_double,
    pub full_h: c_double,
    pub current_space_id: c_ulonglong,
    pub space_count: c_int,
    pub space_ids: [c_ulonglong; 24],
}

impl Default for CDisplaySpaceInfo {
    fn default() -> Self {
        unsafe { std::mem::zeroed() }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CWindowInfo {
    pub win_id: c_uint,
    pub pid: c_int,
    pub x: c_double,
    pub y: c_double,
    pub w: c_double,
    pub h: c_double,
    pub space_id: c_ulonglong,
    pub is_fullscreen: c_int,
    pub is_ax_standard_on_current: c_int,
    pub is_sls_titled: c_int,
    pub app_name: [c_char; 128],
    pub bundle_id: [c_char; 160],
    pub app_path: [c_char; 384],
    pub title: [c_char; 256],
    pub document_path: [c_char; 384],
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CFocusedWindowInfo {
    pub found: c_int,
    pub win_id: c_uint,
    pub pid: c_int,
    pub is_fullscreen: c_int,
    pub x: c_double,
    pub y: c_double,
    pub w: c_double,
    pub h: c_double,
    pub screen_x: c_double,
    pub screen_y: c_double,
    pub screen_w: c_double,
    pub screen_h: c_double,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct CRunningAppInfo {
    pub pid: c_int,
    pub is_hidden: c_int,
    pub is_regular: c_int,
    pub app_name: [c_char; 128],
    pub bundle_id: [c_char; 160],
    pub app_path: [c_char; 384],
}

#[repr(C)]
pub struct CPaletteItem {
    pub title: *const c_char,
    pub subtitle: *const c_char,
    pub badge: *const c_char,
    pub icon_kind: c_int,
    pub slot_num: c_int,
    pub can_delete: c_int,
    pub is_destructive: c_int,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CSessionEntry {
    pub name: [c_char; 96],
    pub slot_badge: [c_char; 32],
    pub summary: [c_char; 256],
    pub slot: c_int,
    pub window_count: c_int,
}

impl Default for CSessionEntry {
    fn default() -> Self {
        unsafe { std::mem::zeroed() }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CQuickLaunchEntry {
    pub name: [c_char; 64],
    pub target: [c_char; 384],
    pub combo: [c_char; 64],
    pub enabled: c_int,
}

impl Default for CQuickLaunchEntry {
    fn default() -> Self {
        unsafe { std::mem::zeroed() }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CSettingsModel {
    pub language: c_int,
    pub auto_launch: c_int,
    pub show_menu_icon: c_int,
    pub other_apps_mode: c_int,
    pub extra_windows_mode: c_int,
    pub close_finder_on_restore: c_int,
    pub lock_space_order: c_int,
    pub enable_left_opt_space_switch: c_int,
    pub left_opt_space_count: c_int,
    pub enable_window_snap: c_int,

    pub layout_mods: [c_char; 64],
    pub palette_combo: [c_char; 64],
    pub save_combo: [c_char; 64],
    pub delete_combo: [c_char; 64],
    pub reload_combo: [c_char; 64],
    pub reminder_combo: [c_char; 64],

    pub snap_left: [c_char; 64],
    pub snap_right: [c_char; 64],
    pub snap_top: [c_char; 64],
    pub snap_bottom: [c_char; 64],
    pub snap_max: [c_char; 64],
    pub snap_third: [c_char; 64],
    pub snap_two_thirds: [c_char; 64],

    pub config_dir: [c_char; 384],
    pub quick_launch_count: c_int,
    pub quick_launch: [CQuickLaunchEntry; 16],
    pub session_count: c_int,
    pub sessions: [CSessionEntry; 64],
}

impl Default for CSettingsModel {
    fn default() -> Self {
        unsafe { std::mem::zeroed() }
    }
}

pub type HotkeyCallback = extern "C" fn(hotkey_id: c_uint);
pub type PaletteQueryCallback = extern "C" fn(mode: c_int, query: *const c_char);
pub type PaletteSelectCallback = extern "C" fn(row_index: c_int, cmd_held: c_int, alt_held: c_int);
pub type PaletteDeleteCallback = extern "C" fn(mode: c_int, row_index: c_int, current_query: *const c_char);
pub type UrlActionCallback = extern "C" fn(url_str: *const c_char);
pub type MenuActionCallback = extern "C" fn(action_id: c_int, slot_or_idx: c_int);
pub type SettingsSaveCallback = extern "C" fn(model: *const CSettingsModel);
pub type SettingsRecordingCallback = extern "C" fn(is_recording: c_int);
pub type SessionActionCallback = extern "C" fn(action_id: c_int, session_name: *const c_char);
pub type LanguageChangeCallback = extern "C" fn(language: c_int);

extern "C" {
    pub fn ss_has_accessibility_permission(prompt: c_int) -> c_int;
    pub fn ss_has_post_event_access() -> c_int;
    pub fn ss_is_macos_27_3_or_newer() -> c_int;
    pub fn ss_coredock_drag_available() -> c_int;
    pub fn ss_bridged_move_available() -> c_int;
    pub fn ss_lock_mru_spaces_if_needed();

    pub fn ss_list_displays_and_spaces(out_buf: *mut CDisplaySpaceInfo, max_count: c_int) -> c_int;
    #[allow(dead_code)]
    pub fn ss_list_all_windows(out_buf: *mut CWindowInfo, max_count: c_int) -> c_int;
    pub fn ss_list_all_windows_ex(out_buf: *mut CWindowInfo, max_count: c_int, include_ax_docs: c_int) -> c_int;
    pub fn ss_count_windows_for_pid(pid: c_int) -> c_int;
    pub fn ss_list_running_apps(out_buf: *mut CRunningAppInfo, max_count: c_int) -> c_int;
    pub fn ss_focused_space_id() -> c_ulonglong;

    pub fn ss_move_window_to_space(win_id: c_uint, space_id: c_ulonglong, timeout_ms: c_int) -> c_int;
    pub fn ss_move_windows_to_space(win_ids: *const c_uint, count: c_int, space_id: c_ulonglong, timeout_ms: c_int) -> c_int;
    pub fn ss_assign_process_to_space(pid: c_int, space_id: c_ulonglong) -> c_int;
    pub fn ss_move_pid_windows_to_space(
        pid: c_int,
        win_ids: *const c_uint,
        count: c_int,
        space_id: c_ulonglong,
        keep_bound: c_int,
        timeout_ms: c_int,
    ) -> c_int;
    pub fn ss_set_current_space(space_id: c_ulonglong) -> c_int;
    #[allow(dead_code)]
    pub fn ss_window_space_id(win_id: c_uint) -> c_ulonglong;
    #[allow(dead_code)]
    pub fn ss_focus_space(space_id: c_ulonglong, space_index_1based: c_int, timeout_ms: c_int) -> c_int;
    pub fn ss_focus_space_with_hint_pid(space_id: c_ulonglong, space_index_1based: c_int, hint_pid: c_int, timeout_ms: c_int) -> c_int;
    #[allow(dead_code)]
    pub fn ss_trigger_native_space_shortcut(space_index_1based: c_int) -> c_int;

    pub fn ss_get_focused_window(out: *mut CFocusedWindowInfo) -> c_int;
    pub fn ss_set_window_frame_instant(pid: c_int, win_id: c_uint, x: c_double, y: c_double, w: c_double, h: c_double) -> c_int;
    pub fn ss_set_window_frames_for_pid(pid: c_int, win_ids: *const c_uint, rects4: *const c_double, count: c_int) -> c_int;
    pub fn ss_set_window_fullscreen(pid: c_int, win_id: c_uint, fullscreen: c_int) -> c_int;
    pub fn ss_focus_window(pid: c_int, win_id: c_uint) -> c_int;
    pub fn ss_close_window(pid: c_int, win_id: c_uint) -> c_int;
    pub fn ss_minimize_window(pid: c_int, win_id: c_uint) -> c_int;
    #[allow(dead_code)]
    pub fn ss_close_all_finder_windows() -> c_int;
    pub fn ss_query_finder_window_targets(
        out_wids: *mut c_uint,
        out_rects4: *mut c_double,
        out_paths: *mut c_char,
        path_stride: c_int,
        out_titles: *mut c_char,
        title_stride: c_int,
        max_count: c_int,
    ) -> c_int;
    pub fn ss_open_finder_window(folder_path: *const c_char) -> c_int;
    pub fn ss_set_finder_window_target(win_id: c_uint, folder_path: *const c_char) -> c_int;
    pub fn ss_set_finder_window_bounds(win_id: c_uint, x: c_int, y: c_int, w: c_int, h: c_int) -> c_int;
    pub fn ss_close_finder_windows_except(keep_wids: *const c_uint, keep_count: c_int) -> c_int;
    pub fn ss_create_new_window_for_pid(pid: c_int) -> c_int;
    #[allow(dead_code)]
    pub fn ss_pid_has_any_ax_window(pid: c_int) -> c_int;

    pub fn ss_launch_or_unhide_app(bundle_id: *const c_char, app_path: *const c_char) -> c_int;
    pub fn ss_reopen_running_app(bundle_id: *const c_char, app_path: *const c_char) -> c_int;
    pub fn ss_unminimize_windows_for_pid(pid: c_int, max_count: c_int) -> c_int;
    #[allow(dead_code)]
    pub fn ss_send_cmd_n_to_pid(pid: c_int);
    pub fn ss_hide_or_quit_app(pid: c_int, quit: c_int);
    #[allow(dead_code)]
    pub fn ss_set_app_hidden(pid: c_int, hidden: c_int) -> c_int;
    pub fn ss_trigger_quick_launch(target: *const c_char) -> c_int;

    pub fn ss_reminders_auth_status() -> c_int;
    pub fn ss_add_reminder(
        title: *const c_char,
        list_name: *const c_char,
        due_epoch_secs: c_longlong,
        out_err: *mut c_char,
        err_cap: c_int,
    ) -> c_int;

    pub fn ss_clear_hotkeys();
    pub fn ss_register_hotkey(hotkey_id: c_uint, key_code: c_uint, carbon_mods: c_uint) -> c_int;

    pub fn ss_show_toast(message: *const c_char, duration_sec: c_double);
    pub fn ss_prompt_save_dialog(summary_body: *const c_char, is_zh: c_int, out_name: *mut c_char, max_len: c_int) -> c_int;
    pub fn ss_set_ui_language(is_zh: c_int);
    pub fn ss_open_palette();
    pub fn ss_open_palette_mode(mode: c_int, initial_query: *const c_char);
    pub fn ss_close_palette();
    pub fn ss_set_palette_items(items: *const CPaletteItem, count: c_int, preferred_row: c_int);

    pub fn ss_set_menu_icon_visible(visible: c_int);
    pub fn ss_update_menu_state(
        is_zh: c_int,
        auto_launch: c_int,
        names: *const *const c_char,
        slots: *const c_int,
        count: c_int,
    );
    pub fn ss_open_settings(model: *const CSettingsModel);
    pub fn ss_refresh_settings_sessions(model: *const CSettingsModel);
    pub fn ss_open_file_in_editor(path: *const c_char);

    pub fn ss_run_app(
        on_hotkey: HotkeyCallback,
        on_palette_query: PaletteQueryCallback,
        on_palette_select: PaletteSelectCallback,
        on_palette_delete: PaletteDeleteCallback,
        on_url: UrlActionCallback,
        on_menu: MenuActionCallback,
        on_settings_save: SettingsSaveCallback,
        on_settings_recording: SettingsRecordingCallback,
        on_session_action: SessionActionCallback,
        on_language_change: LanguageChangeCallback,
    );
    pub fn ss_quit_app();
}

pub fn c_buf_to_string(buf: &[c_char]) -> String {
    let bytes: Vec<u8> = buf
        .iter()
        .take_while(|&&c| c != 0)
        .map(|&c| c as u8)
        .collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

pub fn write_str_to_c_buf(dst: &mut [c_char], src: &str) {
    for b in dst.iter_mut() {
        *b = 0;
    }
    if dst.is_empty() {
        return;
    }
    let bytes = src.as_bytes();
    let len = bytes.len().min(dst.len() - 1);
    for i in 0..len {
        dst[i] = bytes[i] as c_char;
    }
}
