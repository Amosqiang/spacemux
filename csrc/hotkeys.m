#include "bridge_internal.h"

// ============================================================================
// Carbon Global Hotkeys + Surgical Left-Option CGEventTap
// ============================================================================
HotkeyCallback g_on_hotkey = NULL;
LeftOptCallback g_on_left_opt = NULL;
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

static EventHotKeyRef g_hotkey_refs[64];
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
    if (g_hotkey_count >= 64) return 0;
    EventHotKeyID hk_id = {'SSNP', hotkey_id};
    EventHotKeyRef ref = NULL;
    if (RegisterEventHotKey(key_code, carbon_mods, hk_id, GetApplicationEventTarget(), 0, &ref) == noErr && ref) {
        g_hotkey_refs[g_hotkey_count++] = ref;
        return 1;
    }
    return 0;
}

static CFMachPortRef g_event_tap = NULL;
static CFRunLoopSourceRef g_event_tap_src = NULL;
static CFRunLoopRef g_event_tap_rl = NULL;
static _Atomic int32_t g_left_opt_max = 6;
static _Atomic int32_t g_left_opt_enabled = 0;

static int digit_for_keycode(int64_t kc) {
    switch (kc) {
        case 18: return 1;
        case 19: return 2;
        case 20: return 3;
        case 21: return 4;
        case 23: return 5;
        case 22: return 6;
        case 26: return 7;
        case 28: return 8;
        case 25: return 9;
        default: return 0;
    }
}

static CGEventRef left_opt_tap_callback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_event_tap && atomic_load(&g_left_opt_enabled)) {
            CGEventTapEnable(g_event_tap, true);
        }
        return event;
    }
    if (!atomic_load(&g_left_opt_enabled)) return event;
    if (type != kCGEventKeyDown) return event;

    int digit = digit_for_keycode(CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode));
    if (digit <= 0 || digit > atomic_load(&g_left_opt_max)) return event;

    CGEventFlags flags = CGEventGetFlags(event);
    // Must be ONLY Option (no Cmd, Ctrl, Shift)
    CGEventFlags mod_mask = kCGEventFlagMaskCommand | kCGEventFlagMaskControl | kCGEventFlagMaskShift | kCGEventFlagMaskAlternate;
    if ((flags & mod_mask) != kCGEventFlagMaskAlternate) return event;

    // Hardware Left-Alt (0x20) ONLY — NEVER intercept Right-Alt (0x40)!
    const uint64_t DEV_LALT = 0x20;
    const uint64_t DEV_RALT = 0x40;
    if ((flags & DEV_LALT) == 0 || (flags & DEV_RALT) != 0) return event;

    if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0) {
        return NULL;
    }
    if (g_on_left_opt) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            g_on_left_opt(digit);
        });
    }
    return NULL;
}

static void *left_opt_tap_thread_main(void *arg) {
    dispatch_semaphore_t ready_sem = (__bridge_transfer dispatch_semaphore_t)arg;
    pthread_setname_np("spacemux.event_tap");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    @autoreleasepool {
        g_event_tap_rl = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
        g_event_tap = CGEventTapCreate(
            kCGHIDEventTap,
            kCGHeadInsertEventTap,
            kCGEventTapOptionDefault,
            CGEventMaskBit(kCGEventKeyDown),
            left_opt_tap_callback,
            NULL
        );
        if (g_event_tap) {
            g_event_tap_src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_event_tap, 0);
            CFRunLoopAddSource(g_event_tap_rl, g_event_tap_src, kCFRunLoopCommonModes);
            CGEventTapEnable(g_event_tap, atomic_load(&g_left_opt_enabled) != 0);
        }
        dispatch_semaphore_signal(ready_sem);
        CFRunLoopRun();
    }
    return NULL;
}

static void ensure_left_opt_tap_thread(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_semaphore_t ready_sem = dispatch_semaphore_create(0);
        pthread_t tid;
        if (pthread_create(&tid, NULL, left_opt_tap_thread_main, (__bridge_retained void *)ready_sem) == 0) {
            pthread_detach(tid);
            dispatch_semaphore_wait(ready_sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
        }
    });
}

void ss_configure_left_opt_tap(int32_t enabled, int32_t max_spaces) {
    atomic_store(&g_left_opt_max, max_spaces);
    atomic_store(&g_left_opt_enabled, enabled ? 1 : 0);
    if (!enabled) {
        if (g_event_tap && g_event_tap_rl) {
            CFRunLoopPerformBlock(g_event_tap_rl, kCFRunLoopCommonModes, ^{
                if (g_event_tap) CGEventTapEnable(g_event_tap, false);
            });
            CFRunLoopWakeUp(g_event_tap_rl);
        }
        return;
    }
    ensure_left_opt_tap_thread();
    if (g_event_tap && g_event_tap_rl) {
        CFRunLoopPerformBlock(g_event_tap_rl, kCFRunLoopCommonModes, ^{
            if (g_event_tap) CGEventTapEnable(g_event_tap, true);
        });
        CFRunLoopWakeUp(g_event_tap_rl);
    }
}

