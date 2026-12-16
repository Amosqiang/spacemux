#include "bridge_internal.h"

// ============================================================================
// Carbon Global Hotkeys (Zero Keystroke Monitoring — No CGEventTap!)
// ============================================================================
HotkeyCallback g_on_hotkey = NULL;
PaletteQueryCallback g_on_palette_query = NULL;
PaletteSelectCallback g_on_palette_select = NULL;
PaletteDeleteCallback g_on_palette_delete = NULL;
UrlActionCallback g_on_url = NULL;
MenuActionCallback g_on_menu = NULL;
SettingsSaveCallback g_on_settings_save = NULL;
SettingsRecordingCallback g_on_settings_recording = NULL;
SessionActionCallback g_on_session_action = NULL;
LanguageChangeCallback g_on_language_change = NULL;
int32_t g_ui_is_zh = 1;

static EventHotKeyRef g_hotkey_refs[128];
static int g_hotkey_count = 0;
static EventHandlerRef g_carbon_handler = NULL;

static OSStatus carbon_hotkey_handler(EventHandlerCallRef next, EventRef event, void *user_data) {
    (void)next;
    (void)user_data;
    EventHotKeyID hk_id;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hk_id), NULL, &hk_id) == noErr) {
        if (g_on_hotkey) {
            g_on_hotkey(hk_id.id);
        }
    }
    return noErr;
}

void ss_clear_hotkeys(void) {
    for (int i = 0; i < g_hotkey_count; i++) {
        if (g_hotkey_refs[i]) {
            UnregisterEventHotKey(g_hotkey_refs[i]);
            g_hotkey_refs[i] = NULL;
        }
    }
    g_hotkey_count = 0;
}

int32_t ss_register_hotkey(uint32_t hotkey_id, uint32_t key_code, uint32_t carbon_mods) {
    if (!g_carbon_handler) {
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        InstallApplicationEventHandler(&carbon_hotkey_handler, 1, &spec, NULL, &g_carbon_handler);
    }
    if (g_hotkey_count >= 128) return 0;
    EventHotKeyID hk_id = {'SSNP', hotkey_id};
    EventHotKeyRef ref = NULL;
    if (RegisterEventHotKey(key_code, carbon_mods, hk_id, GetApplicationEventTarget(), 0, &ref) == noErr && ref) {
        g_hotkey_refs[g_hotkey_count++] = ref;
        return 1;
    }
    return 0;
}

