#ifndef MAC_BRIDGE_H
#define MAC_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char display_uuid[96];
    double frame_x;
    double frame_y;
    double frame_w;
    double frame_h;
    double full_x;
    double full_y;
    double full_w;
    double full_h;
    uint64_t current_space_id;
    int32_t space_count;
    uint64_t space_ids[24];
} CDisplaySpaceInfo;

typedef struct {
    uint32_t win_id;
    int32_t pid;
    double x;
    double y;
    double w;
    double h;
    uint64_t space_id;
    int32_t is_fullscreen;
    int32_t is_ax_standard_on_current;
    int32_t is_sls_titled;
    char app_name[128];
    char bundle_id[160];
    char app_path[384];
    char title[256];
    char document_path[384];
} CWindowInfo;

typedef struct {
    int32_t found;
    uint32_t win_id;
    int32_t pid;
    int32_t is_fullscreen;
    double x;
    double y;
    double w;
    double h;
    double screen_x;
    double screen_y;
    double screen_w;
    double screen_h;
} CFocusedWindowInfo;

typedef struct {
    int32_t pid;
    int32_t is_hidden;
    int32_t is_regular;
    char app_name[128];
    char bundle_id[160];
    char app_path[384];
} CRunningAppInfo;

typedef struct {
    const char *title;
    const char *subtitle;
    const char *badge;
    int32_t icon_kind;
    int32_t slot_num;
    int32_t can_delete;
    int32_t is_destructive;
} CPaletteItem;

typedef struct {
    char name[96];
    char slot_badge[32];
    char summary[256];
    int32_t slot;
    int32_t window_count;
} CSessionEntry;

typedef struct {
    char name[64];
    char target[384];
    char combo[64];
    int32_t enabled;
} CQuickLaunchEntry;

typedef struct {
    int32_t language; // 0 = zh, 1 = en
    int32_t auto_launch;
    int32_t show_menu_icon;
    int32_t other_apps_mode; // 0 = Quit, 1 = Hide, 2 = None
    int32_t extra_windows_mode; // 0 = Keep, 1 = Minimize, 2 = Close
    int32_t close_finder_on_restore;
    int32_t lock_space_order;
    int32_t enable_left_opt_space_switch;
    int32_t left_opt_space_count;
    int32_t enable_window_snap;

    char layout_mods[64];
    char palette_combo[64];
    char save_combo[64];
    char delete_combo[64];
    char reload_combo[64];
    char reminder_combo[64];

    char snap_left[64];
    char snap_right[64];
    char snap_top[64];
    char snap_bottom[64];
    char snap_max[64];
    char snap_third[64];
    char snap_two_thirds[64];

    char config_dir[384];
    int32_t quick_launch_count;
    CQuickLaunchEntry quick_launch[16];
    int32_t session_count;
    CSessionEntry sessions[64];
} CSettingsModel;

typedef void (*HotkeyCallback)(uint32_t hotkey_id);
typedef void (*PaletteQueryCallback)(int32_t mode, const char *query);
typedef void (*PaletteSelectCallback)(int32_t row_index, int32_t cmd_held, int32_t alt_held);
typedef void (*PaletteDeleteCallback)(int32_t mode, int32_t row_index, const char *current_query);
typedef void (*UrlActionCallback)(const char *url_str);
typedef void (*MenuActionCallback)(int32_t action_id, int32_t slot_or_idx);
typedef void (*SettingsSaveCallback)(const CSettingsModel *model);
typedef void (*SettingsRecordingCallback)(int32_t is_recording);
typedef void (*SessionActionCallback)(int32_t action_id, const char *session_name);
typedef void (*LanguageChangeCallback)(int32_t language);

int32_t ss_has_accessibility_permission(int32_t prompt);
int32_t ss_has_post_event_access(void);
int32_t ss_is_macos_27_3_or_newer(void);
int32_t ss_coredock_drag_available(void);
int32_t ss_bridged_move_available(void);
void ss_lock_mru_spaces_if_needed(void);

int32_t ss_list_displays_and_spaces(CDisplaySpaceInfo *out_buf, int32_t max_count);
int32_t ss_list_all_windows(CWindowInfo *out_buf, int32_t max_count);
int32_t ss_list_all_windows_ex(CWindowInfo *out_buf, int32_t max_count, int32_t include_ax_docs);
int32_t ss_count_windows_for_pid(int32_t pid);
int32_t ss_list_running_apps(CRunningAppInfo *out_buf, int32_t max_count);
uint64_t ss_focused_space_id(void);

int32_t ss_move_window_to_space(uint32_t win_id, uint64_t space_id, int32_t timeout_ms);
int32_t ss_move_windows_to_space(const uint32_t *win_ids, int32_t count, uint64_t space_id, int32_t timeout_ms);
int32_t ss_assign_process_to_space(int32_t pid, uint64_t space_id);
int32_t ss_move_pid_windows_to_space(
    int32_t pid,
    const uint32_t *win_ids,
    int32_t count,
    uint64_t space_id,
    int32_t keep_bound,
    int32_t timeout_ms
);
int32_t ss_set_current_space(uint64_t space_id);
uint64_t ss_window_space_id(uint32_t win_id);
int32_t ss_focus_space(uint64_t space_id, int32_t space_index_1based, int32_t timeout_ms);
int32_t ss_focus_space_with_hint_pid(uint64_t space_id, int32_t space_index_1based, int32_t hint_pid, int32_t timeout_ms);
int32_t ss_trigger_native_space_shortcut(int32_t space_index_1based);

int32_t ss_get_focused_window(CFocusedWindowInfo *out);
int32_t ss_set_window_frame_instant(int32_t pid, uint32_t win_id, double x, double y, double w, double h);
int32_t ss_set_window_frames_for_pid(int32_t pid, const uint32_t *win_ids, const double *rects4, int32_t count);
int32_t ss_set_window_fullscreen(int32_t pid, uint32_t win_id, int32_t fullscreen);
int32_t ss_focus_window(int32_t pid, uint32_t win_id);
int32_t ss_close_window(int32_t pid, uint32_t win_id);
int32_t ss_minimize_window(int32_t pid, uint32_t win_id);
int32_t ss_close_all_finder_windows(void);
int32_t ss_query_finder_window_targets(
    uint32_t *out_wids,
    double *out_rects4,
    char *out_paths,
    int32_t path_stride,
    char *out_titles,
    int32_t title_stride,
    int32_t max_count
);
int32_t ss_open_finder_window(const char *folder_path);
int32_t ss_set_finder_window_target(uint32_t win_id, const char *folder_path);
int32_t ss_set_finder_window_bounds(uint32_t win_id, int32_t x, int32_t y, int32_t w, int32_t h);
int32_t ss_close_finder_windows_except(const uint32_t *keep_wids, int32_t keep_count);
int32_t ss_create_new_window_for_pid(int32_t pid);
int32_t ss_pid_has_any_ax_window(int32_t pid);

int32_t ss_launch_or_unhide_app(const char *bundle_id, const char *app_path);
int32_t ss_reopen_running_app(const char *bundle_id, const char *app_path);
int32_t ss_unminimize_windows_for_pid(int32_t pid, int32_t max_count);
void ss_send_cmd_n_to_pid(int32_t pid);
void ss_hide_or_quit_app(int32_t pid, int32_t quit);
int32_t ss_set_app_hidden(int32_t pid, int32_t hidden);
int32_t ss_trigger_quick_launch(const char *target);

int32_t ss_reminders_auth_status(void);
int32_t ss_add_reminder(
    const char *title,
    const char *list_name,
    int64_t due_epoch_secs,
    char *out_err,
    int32_t err_cap
);

void ss_clear_hotkeys(void);
int32_t ss_register_hotkey(uint32_t hotkey_id, uint32_t key_code, uint32_t carbon_mods);

void ss_show_toast(const char *message, double duration_sec);
int32_t ss_prompt_save_dialog(const char *summary_body, int32_t is_zh, char *out_name, int32_t max_len);
void ss_set_ui_language(int32_t is_zh);
void ss_open_palette(void);
void ss_open_palette_mode(int32_t mode, const char *initial_query);
void ss_close_palette(void);
void ss_set_palette_items(const CPaletteItem *items, int32_t count, int32_t preferred_row);

void ss_set_menu_icon_visible(int32_t visible);
void ss_update_menu_state(
    int32_t is_zh,
    int32_t auto_launch,
    const char *const *names,
    const int32_t *slots,
    int32_t count
);
void ss_open_settings(const CSettingsModel *model);
void ss_refresh_settings_sessions(const CSettingsModel *model);
void ss_open_file_in_editor(const char *path);

void ss_run_app(
    HotkeyCallback on_hotkey,
    PaletteQueryCallback on_palette_query,
    PaletteSelectCallback on_palette_select,
    PaletteDeleteCallback on_palette_delete,
    UrlActionCallback on_url,
    MenuActionCallback on_menu,
    SettingsSaveCallback on_settings_save,
    SettingsRecordingCallback on_settings_recording,
    SessionActionCallback on_session_action,
    LanguageChangeCallback on_language_change
);
void ss_quit_app(void);

#ifdef __cplusplus
}
#endif

#endif
