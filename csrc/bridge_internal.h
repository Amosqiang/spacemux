#ifndef BRIDGE_INTERNAL_H
#define BRIDGE_INTERNAL_H

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <EventKit/EventKit.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "mac_bridge.h"

// Private SkyLight & Accessibility externs
extern int SLSMainConnectionID(void);
extern CFArrayRef SLSCopyManagedDisplaySpaces(int cid);
extern CFArrayRef SLSCopySpacesForWindows(int cid, int selector, CFArrayRef window_list);
extern CFStringRef SLSCopyManagedDisplayForSpace(int cid, uint64_t sid);
extern uint64_t SLSManagedDisplayGetCurrentSpace(int cid, CFStringRef display_uuid);
extern int SLSSpaceGetType(int cid, uint64_t sid);
extern CGError SLSGetWindowOwner(int cid, uint32_t wid, int *out_owner_cid);
extern CGError SLSGetConnectionPSN(int cid, ProcessSerialNumber *psn);
extern CGError SLSSpaceSetFrontPSN(int cid, uint64_t sid, ProcessSerialNumber *psn);
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *out_wid);
extern void CoreDockSendNotification(CFStringRef notification, void *unknown);

typedef void (*BridgedPerformFn)(id operation);
typedef void (*LegacyMoveFn)(int cid, CFArrayRef window_list, uint64_t sid);
typedef CFArrayRef (*SLSCopyWindowsWithOptionsAndTagsFn)(
    int cid,
    int owner,
    CFArrayRef spaces,
    uint32_t options,
    uint64_t *set_tags,
    uint64_t *clear_tags
);
typedef CGError (*SLPSSetFrontProcessFn)(const ProcessSerialNumber *psn, uint32_t wid, uint32_t mode);
typedef CGError (*SLSGetWindowTagsFn)(int cid, uint32_t wid, uint64_t *tags, int tag_size);

// Shared helpers defined in sls_spaces.m
void ensure_global_ax_timeout(void);
dispatch_queue_t shared_applescript_queue(void);
void ss_sleep_ms(double ms);
BOOL ss_wait_until(double timeout_ms, double step_ms, BOOL (^predicate)(void));
void pump_runloop_ms(double ms);
int get_cid(void);
void copy_nsstring(NSString *src, char *dst, size_t cap);
uint64_t primary_space_for_window(uint32_t wid);
NSArray<NSDictionary *> *copy_cg_descriptions_for_wids(NSArray<NSNumber *> *wid_nums);
NSRect usable_cocoa_rect_for_screen(NSScreen *scr);
CGRect cocoa_to_cg_rect(NSRect r, CGFloat primary_h);
SLSGetWindowTagsFn resolve_sls_get_window_tags(void);
int32_t sls_window_is_titled(int cid, uint32_t wid);
SLSCopyWindowsWithOptionsAndTagsFn resolve_sls_copy_windows(void);
SLPSSetFrontProcessFn resolve_slps_set_front(void);

// Shared helpers defined in app_launcher.m
void send_escape_key(void);

// Shared callbacks & UI state defined in hotkeys.m
extern HotkeyCallback g_on_hotkey;
extern PaletteQueryCallback g_on_palette_query;
extern PaletteSelectCallback g_on_palette_select;
extern PaletteDeleteCallback g_on_palette_delete;
extern UrlActionCallback g_on_url;
extern MenuActionCallback g_on_menu;
extern SettingsSaveCallback g_on_settings_save;
extern SettingsRecordingCallback g_on_settings_recording;
extern SessionActionCallback g_on_session_action;
extern LanguageChangeCallback g_on_language_change;
extern int32_t g_ui_is_zh;

// Cross-UI helpers (palette / settings / menubar)
void ss_palette_apply_language(BOOL is_zh);
void ss_settings_apply_language(BOOL is_zh);
void ss_settings_show_existing_if_any(void);

#endif
