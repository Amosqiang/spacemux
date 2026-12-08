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
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "mac_bridge.h"

// ============================================================================
// Private SkyLight & Accessibility Declarations
// ============================================================================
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

typedef Boolean (*CoreDockGetAutoHideEnabledFn)(void);
static BOOL is_dock_autohide_enabled(void) {
    static int looked = 0;
    static CoreDockGetAutoHideEnabledFn fn = NULL;
    if (!looked) {
        looked = 1;
        fn = (CoreDockGetAutoHideEnabledFn)dlsym(RTLD_DEFAULT, "CoreDockGetAutoHideEnabled");
    }
    if (fn) return fn() ? YES : NO;
    return CFPreferencesGetAppBooleanValue(CFSTR("autohide"), CFSTR("com.apple.dock"), NULL) ? YES : NO;
}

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

static SLSGetWindowTagsFn resolve_sls_get_window_tags(void) {
    static int looked = 0;
    static SLSGetWindowTagsFn fn = NULL;
    if (!looked) {
        looked = 1;
        fn = (SLSGetWindowTagsFn)dlsym(RTLD_DEFAULT, "SLSGetWindowTags");
    }
    return fn;
}

static SLSCopyWindowsWithOptionsAndTagsFn resolve_sls_copy_windows(void) {
    static int looked = 0;
    static SLSCopyWindowsWithOptionsAndTagsFn fn = NULL;
    if (!looked) {
        looked = 1;
        fn = (SLSCopyWindowsWithOptionsAndTagsFn)dlsym(RTLD_DEFAULT, "SLSCopyWindowsWithOptionsAndTags");
    }
    return fn;
}

static SLPSSetFrontProcessFn resolve_slps_set_front(void) {
    static int looked = 0;
    static SLPSSetFrontProcessFn fn = NULL;
    if (!looked) {
        looked = 1;
        fn = (SLPSSetFrontProcessFn)dlsym(RTLD_DEFAULT, "_SLPSSetFrontProcessWithOptions");
    }
    return fn;
}

static int g_cid = 0;
static int get_cid(void) {
    if (g_cid == 0) {
        g_cid = SLSMainConnectionID();
    }
    return g_cid;
}

static void copy_nsstring(NSString *src, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (!src) return;
    const char *utf8 = [src UTF8String];
    if (!utf8) return;
    strncpy(dst, utf8, cap - 1);
    dst[cap - 1] = '\0';
}

// ============================================================================
// Mach-O __LINKEDIT Resolver for SkyLight Bridged Window Move (macOS 14.5..27+)
// ============================================================================
static BridgedPerformFn resolve_bridged_perform(void) {
    static int looked = 0;
    static BridgedPerformFn cached = NULL;
    if (looked) return cached;
    looked = 1;

    if (!objc_getClass("SLSBridgedMoveWindowsToManagedSpaceOperation")) {
        return NULL;
    }

    const char *target_img = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight";
    const char *target_sym = "__ZL54SLSPerformAsynchronousBridgedWindowManagementOperationP47SLSAsynchronousBridgedWindowManagementOperation";

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || strcmp(name, target_img) != 0) continue;

        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) break;

        const struct symtab_command *symtab = NULL;
        const struct segment_command_64 *linkedit = NULL;
        const uint8_t *cmd_ptr = (const uint8_t *)(mh + 1);

        for (uint32_t c = 0; c < mh->ncmds; c++) {
            const struct load_command *lc = (const struct load_command *)cmd_ptr;
            if (lc->cmd == LC_SYMTAB) {
                symtab = (const struct symtab_command *)lc;
            } else if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (strncmp(seg->segname, "__LINKEDIT", 16) == 0) {
                    linkedit = seg;
                }
            }
            cmd_ptr += lc->cmdsize;
        }

        if (!symtab || !linkedit || symtab->nsyms == 0) break;

        uintptr_t linkedit_base = (uintptr_t)(linkedit->vmaddr + slide - linkedit->fileoff);
        const struct nlist_64 *syms = (const struct nlist_64 *)(linkedit_base + symtab->symoff);
        const char *strtab = (const char *)(linkedit_base + symtab->stroff);

        for (uint32_t s = 0; s < symtab->nsyms; s++) {
            uint32_t strx = syms[s].n_un.n_strx;
            if (strx == 0) continue;
            if (strcmp(strtab + strx, target_sym) == 0 && syms[s].n_value != 0) {
                cached = (BridgedPerformFn)(uintptr_t)(syms[s].n_value + slide);
                return cached;
            }
        }
        break;
    }
    return NULL;
}

int32_t ss_has_accessibility_permission(int32_t prompt) {
    if (prompt) {
        NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
    }
    return AXIsProcessTrusted() ? 1 : 0;
}

int32_t ss_bridged_move_available(void) {
    if (resolve_bridged_perform() != NULL) return 1;
    void *legacy = dlsym(RTLD_DEFAULT, "SLSMoveWindowsToManagedSpace");
    return legacy != NULL ? 1 : 0;
}

void ss_lock_mru_spaces_if_needed(void) {
    CFBooleanRef val = (CFBooleanRef)CFPreferencesCopyAppValue(CFSTR("mru-spaces"), CFSTR("com.apple.dock"));
    BOOL need_write = YES;
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID() && !CFBooleanGetValue(val)) {
            need_write = NO;
        }
        CFRelease(val);
    }
    if (need_write) {
        CFPreferencesSetAppValue(CFSTR("mru-spaces"), kCFBooleanFalse, CFSTR("com.apple.dock"));
        CFPreferencesAppSynchronize(CFSTR("com.apple.dock"));
    }
}

static uint64_t primary_space_for_window(uint32_t wid) {
    int cid = get_cid();
    CFNumberRef num = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
    const void *vals[1] = {num};
    CFArrayRef arr = CFArrayCreate(NULL, vals, 1, &kCFTypeArrayCallBacks);
    CFRelease(num);

    CFArrayRef spaces = SLSCopySpacesForWindows(cid, 0x7, arr);
    CFRelease(arr);
    uint64_t sid = 0;
    if (spaces) {
        if (CFArrayGetCount(spaces) > 0) {
            CFNumberRef s0 = (CFNumberRef)CFArrayGetValueAtIndex(spaces, 0);
            if (s0 && CFGetTypeID(s0) == CFNumberGetTypeID()) {
                CFNumberGetValue(s0, kCFNumberSInt64Type, &sid);
            }
        }
        CFRelease(spaces);
    }
    return sid;
}

// ============================================================================
// Displays, Spaces & Windows Enumeration
// ============================================================================
static BOOL is_stage_manager_strip_pinned(void) {
    Boolean ok = false;
    Boolean enabled = CFPreferencesGetAppBooleanValue(CFSTR("GloballyEnabled"), CFSTR("com.apple.WindowManager"), &ok);
    if (!ok || !enabled) return NO;
    Boolean autoHideOk = false;
    Boolean autoHide = CFPreferencesGetAppBooleanValue(CFSTR("AutoHide"), CFSTR("com.apple.WindowManager"), &autoHideOk);
    return !(autoHideOk && autoHide);
}

static NSRect usable_cocoa_rect_for_screen(NSScreen *scr) {
    if (!scr) return NSMakeRect(0, 0, 1440, 900);
    NSRect full = scr.frame;
    NSRect vis = scr.visibleFrame;
    if (vis.size.width <= 0.0 || vis.size.height <= 0.0) {
        return full;
    }
    if (is_dock_autohide_enabled() && !is_stage_manager_strip_pinned()) {
        CGFloat top_inset = MAX(0.0, NSMaxY(full) - NSMaxY(vis));
        return NSMakeRect(full.origin.x, full.origin.y, full.size.width, MAX(1.0, full.size.height - top_inset));
    }
    return vis;
}

static CGRect cocoa_to_cg_rect(NSRect r, CGFloat primary_h) {
    return CGRectMake(r.origin.x, primary_h - (r.origin.y + r.size.height), r.size.width, r.size.height);
}

int32_t ss_list_displays_and_spaces(CDisplaySpaceInfo *out_buf, int32_t max_count) {
    if (!out_buf || max_count <= 0) return 0;
    @autoreleasepool {
        NSArray<NSScreen *> *screens = [NSScreen screens];
        if (screens.count == 0) return 0;
        CGFloat primary_h = screens[0].frame.size.height;

        int cid = get_cid();
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));

        int32_t written = 0;
        for (NSScreen *scr in screens) {
            if (written >= max_count) break;
            CDisplaySpaceInfo *info = &out_buf[written];
            memset(info, 0, sizeof(CDisplaySpaceInfo));

            NSNumber *screenNum = scr.deviceDescription[@"NSScreenNumber"];
            CGDirectDisplayID did = (CGDirectDisplayID)[screenNum unsignedIntValue];
            CFUUIDRef uuid_ref = CGDisplayCreateUUIDFromDisplayID(did);
            NSString *uuid_str = @"Main";
            if (uuid_ref) {
                uuid_str = CFBridgingRelease(CFUUIDCreateString(NULL, uuid_ref));
                CFRelease(uuid_ref);
            }
            copy_nsstring(uuid_str, info->display_uuid, sizeof(info->display_uuid));

            CGRect vis = cocoa_to_cg_rect(usable_cocoa_rect_for_screen(scr), primary_h);
            CGRect full = cocoa_to_cg_rect(scr.frame, primary_h);
            info->frame_x = vis.origin.x;
            info->frame_y = vis.origin.y;
            info->frame_w = vis.size.width;
            info->frame_h = vis.size.height;
            info->full_x = full.origin.x;
            info->full_y = full.origin.y;
            info->full_w = full.size.width;
            info->full_h = full.size.height;

            NSDictionary *matched_dict = nil;
            for (NSDictionary *d in managed) {
                NSString *du = d[@"Display Identifier"];
                if ([du isEqualToString:uuid_str] || (screens.count == 1 && [du isEqualToString:@"Main"])) {
                    matched_dict = d;
                    break;
                }
            }
            if (!matched_dict && screens.count == 1 && managed.count > 0) {
                matched_dict = managed[0];
            }

            if (matched_dict) {
                NSDictionary *cur = matched_dict[@"Current Space"];
                if (cur[@"id64"]) {
                    info->current_space_id = [cur[@"id64"] unsignedLongLongValue];
                }
                NSArray *sp_list = matched_dict[@"Spaces"];
                int32_t sc = 0;
                for (NSDictionary *sp in sp_list) {
                    if (sc >= 24) break;
                    uint64_t sid = [sp[@"id64"] unsignedLongLongValue];
                    int stype = [sp[@"type"] intValue];
                    // Keep user Desktop spaces (type 0) and tiled/fullscreen spaces (type 4)
                    if (sid != 0 && (stype == 0 || stype == 4)) {
                        info->space_ids[sc++] = sid;
                    }
                }
                info->space_count = sc;
            }
            written++;
        }
        return written;
    }
}

uint64_t ss_focused_space_id(void) {
    @autoreleasepool {
        int cid = get_cid();
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
        if (managed.count > 0) {
            NSDictionary *cur = managed[0][@"Current Space"];
            if (cur[@"id64"]) return [cur[@"id64"] unsignedLongLongValue];
        }
        return 0;
    }
}

static NSDictionary<NSNumber *, NSString *> *ax_standard_windows_for_pid(
    pid_t pid,
    NSMutableSet<NSNumber *> *std_set,
    NSMutableDictionary<NSNumber *, NSString *> *docs_out
) {
    NSMutableDictionary<NSNumber *, NSString *> *titles = [NSMutableDictionary dictionary];
    if (!AXIsProcessTrusted()) return titles;
    AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
    if (!ax_app) return titles;
    AXUIElementSetMessagingTimeout(ax_app, 0.06f);

    CFTypeRef wins_ref = NULL;
    if (AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
        NSArray *wins = CFBridgingRelease(wins_ref);
        for (id item in wins) {
            AXUIElementRef w = (__bridge AXUIElementRef)item;
            CGWindowID wid = 0;
            if (_AXUIElementGetWindow(w, &wid) == kAXErrorSuccess && wid != 0) {
                CFTypeRef subrole_ref = NULL;
                BOOL is_std = YES;
                if (AXUIElementCopyAttributeValue(w, kAXSubroleAttribute, &subrole_ref) == kAXErrorSuccess && subrole_ref) {
                    NSString *sub = CFBridgingRelease(subrole_ref);
                    is_std = [sub isEqualToString:(__bridge NSString *)kAXStandardWindowSubrole];
                }
                if (is_std) {
                    [std_set addObject:@(wid)];
                }
                CFTypeRef title_ref = NULL;
                if (AXUIElementCopyAttributeValue(w, kAXTitleAttribute, &title_ref) == kAXErrorSuccess && title_ref) {
                    NSString *t = CFBridgingRelease(title_ref);
                    if (t) titles[@(wid)] = t;
                }
                if (docs_out) {
                    NSString *resolved_doc = nil;
                    CFTypeRef doc_ref = NULL;
                    if (AXUIElementCopyAttributeValue(w, kAXDocumentAttribute, &doc_ref) == kAXErrorSuccess && doc_ref) {
                        if (CFGetTypeID(doc_ref) == CFStringGetTypeID()) {
                            NSString *docStr = (__bridge NSString *)doc_ref;
                            if ([docStr hasPrefix:@"file://"]) {
                                resolved_doc = [NSURL URLWithString:docStr].path;
                            } else if ([docStr hasPrefix:@"/"]) {
                                resolved_doc = docStr;
                            }
                        }
                        CFRelease(doc_ref);
                    }
                    if (!resolved_doc) {
                        CFTypeRef proxy_ref = NULL;
                        if (AXUIElementCopyAttributeValue(w, kAXProxyAttribute, &proxy_ref) == kAXErrorSuccess && proxy_ref) {
                            CFTypeRef url_ref = NULL;
                            if (AXUIElementCopyAttributeValue((AXUIElementRef)proxy_ref, kAXURLAttribute, &url_ref) == kAXErrorSuccess && url_ref) {
                                if (CFGetTypeID(url_ref) == CFURLGetTypeID()) {
                                    resolved_doc = [(__bridge NSURL *)url_ref path];
                                } else if (CFGetTypeID(url_ref) == CFStringGetTypeID()) {
                                    NSString *u = (__bridge NSString *)url_ref;
                                    resolved_doc = [u hasPrefix:@"file://"] ? [NSURL URLWithString:u].path : u;
                                }
                                CFRelease(url_ref);
                            }
                            CFRelease(proxy_ref);
                        }
                    }
                    if (resolved_doc.length > 0) {
                        docs_out[@(wid)] = resolved_doc;
                    }
                }
            }
        }
    }
    CFRelease(ax_app);
    return titles;
}

static void fill_c_window_info(
    CWindowInfo *dst,
    NSDictionary *w,
    uint32_t wid,
    pid_t pid,
    uint64_t sid,
    CGRect bounds,
    NSRunningApplication *app,
    int cid,
    BOOL ax_trusted,
    NSSet<NSNumber *> *active_spaces,
    NSMutableDictionary<NSNumber *, NSMutableSet<NSNumber *> *> *std_cache,
    NSMutableDictionary<NSNumber *, NSDictionary<NSNumber *, NSString *> *> *titles_cache,
    NSMutableDictionary<NSNumber *, NSMutableDictionary<NSNumber *, NSString *> *> *docs_cache
) {
    int32_t is_std_on_cur = 1;
    NSString *win_title = w[(__bridge NSString *)kCGWindowName] ?: @"";
    NSString *doc_path = @"";

    if (ax_trusted && [active_spaces containsObject:@(sid)]) {
        NSMutableSet<NSNumber *> *std_set = std_cache[@(pid)];
        NSDictionary<NSNumber *, NSString *> *t_map = titles_cache[@(pid)];
        NSMutableDictionary<NSNumber *, NSString *> *d_map = docs_cache[@(pid)];
        if (!std_set) {
            std_set = [NSMutableSet set];
            d_map = [NSMutableDictionary dictionary];
            t_map = ax_standard_windows_for_pid(pid, std_set, d_map);
            std_cache[@(pid)] = std_set;
            titles_cache[@(pid)] = t_map;
            docs_cache[@(pid)] = d_map;
        }
        is_std_on_cur = [std_set containsObject:@(wid)] ? 1 : 0;
        if (t_map[@(wid)]) win_title = t_map[@(wid)];
        if (d_map[@(wid)]) doc_path = d_map[@(wid)];
    }

    int32_t is_sls_titled = 1;
    SLSGetWindowTagsFn sls_tags = resolve_sls_get_window_tags();
    if (sls_tags) {
        uint64_t tags[2] = {0, 0};
        if (sls_tags(cid, wid, tags, 64) == kCGErrorSuccess) {
            is_sls_titled = ((tags[0] & 0x2000ULL) != 0) ? 1 : 0;
        }
    }

    memset(dst, 0, sizeof(CWindowInfo));
    dst->win_id = wid;
    dst->pid = pid;
    dst->x = bounds.origin.x;
    dst->y = bounds.origin.y;
    dst->w = bounds.size.width;
    dst->h = bounds.size.height;
    dst->space_id = sid;
    dst->is_fullscreen = (SLSSpaceGetType(cid, sid) == 4) ? 1 : 0;
    dst->is_ax_standard_on_current = is_std_on_cur;
    dst->is_sls_titled = is_sls_titled;

    copy_nsstring(app.localizedName ?: @"", dst->app_name, sizeof(dst->app_name));
    copy_nsstring(app.bundleIdentifier ?: @"", dst->bundle_id, sizeof(dst->bundle_id));
    copy_nsstring(app.bundleURL.path ?: @"", dst->app_path, sizeof(dst->app_path));
    copy_nsstring(win_title, dst->title, sizeof(dst->title));
    copy_nsstring(doc_path, dst->document_path, sizeof(dst->document_path));
}

int32_t ss_list_all_windows(CWindowInfo *out_buf, int32_t max_count) {
    if (!out_buf || max_count <= 0) return 0;
    @autoreleasepool {
        int cid = get_cid();
        BOOL ax_trusted = AXIsProcessTrusted();

        NSMutableSet<NSNumber *> *active_spaces = [NSMutableSet set];
        NSMutableArray<NSNumber *> *ordered_spaces = [NSMutableArray array];
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
        for (NSDictionary *d in managed) {
            NSNumber *cs = d[@"Current Space"][@"id64"];
            if (cs) [active_spaces addObject:cs];
            for (NSDictionary *sp in d[@"Spaces"]) {
                uint64_t sid = [sp[@"id64"] unsignedLongLongValue];
                int stype = [sp[@"type"] intValue];
                if (sid != 0 && (stype == 0 || stype == 4)) {
                    [ordered_spaces addObject:@(sid)];
                }
            }
        }

        NSArray<NSRunningApplication *> *running = [[NSWorkspace sharedWorkspace] runningApplications];
        NSMutableDictionary<NSNumber *, NSRunningApplication *> *app_by_pid = [NSMutableDictionary dictionary];
        for (NSRunningApplication *a in running) {
            if (a.activationPolicy == NSApplicationActivationPolicyRegular) {
                app_by_pid[@(a.processIdentifier)] = a;
            }
        }

        NSMutableDictionary<NSNumber *, NSDictionary<NSNumber *, NSString *> *> *titles_cache = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSMutableSet<NSNumber *> *> *std_cache = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSMutableDictionary<NSNumber *, NSString *> *> *docs_cache = [NSMutableDictionary dictionary];

        CFArrayRef cg_list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
        if (!cg_list) return 0;
        NSArray *wins = CFBridgingRelease(cg_list);

        NSMutableDictionary<NSNumber *, NSDictionary *> *cg_by_wid = [NSMutableDictionary dictionary];
        for (NSDictionary *w in wins) {
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
            pid_t pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
            if (!app_by_pid[@(pid)]) continue;
            uint32_t wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
            if (wid == 0) continue;
            CGRect bounds = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
            if (bounds.size.width < 200.0 || bounds.size.height < 140.0) continue;
            cg_by_wid[@(wid)] = w;
        }

        int32_t written = 0;
        SLSCopyWindowsWithOptionsAndTagsFn sls_copy_wins = resolve_sls_copy_windows();

        if (sls_copy_wins && ordered_spaces.count > 0) {
            NSMutableSet<NSNumber *> *seen_wids = [NSMutableSet set];
            for (NSNumber *sid_num in ordered_spaces) {
                if (written >= max_count) break;
                uint64_t sid = [sid_num unsignedLongLongValue];
                uint64_t set_tags = 0, clear_tags = 0;
                CFArrayRef space_arr = (__bridge CFArrayRef)@[sid_num];
                // options = 0x2 returns ordered-in windows on this Space in strict front-to-back compositing Z-order
                CFArrayRef sw_ref = sls_copy_wins(cid, 0, space_arr, 0x2, &set_tags, &clear_tags);
                if (!sw_ref) continue;
                NSArray<NSNumber *> *sw_list = CFBridgingRelease(sw_ref);
                for (NSNumber *wid_num in sw_list) {
                    if (written >= max_count) break;
                    if ([seen_wids containsObject:wid_num]) continue;
                    NSDictionary *w = cg_by_wid[wid_num];
                    if (!w) continue;
                    [seen_wids addObject:wid_num];

                    pid_t pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
                    NSRunningApplication *app = app_by_pid[@(pid)];
                    if (!app) continue;
                    CGRect bounds = CGRectZero;
                    CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);

                    fill_c_window_info(
                        &out_buf[written],
                        w,
                        [wid_num unsignedIntValue],
                        pid,
                        sid,
                        bounds,
                        app,
                        cid,
                        ax_trusted,
                        active_spaces,
                        std_cache,
                        titles_cache,
                        docs_cache
                    );
                    written++;
                }
            }
            return written;
        }

        // Fallback if SLSCopyWindowsWithOptionsAndTags is unavailable
        for (NSDictionary *w in wins) {
            if (written >= max_count) break;
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;

            pid_t pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
            NSRunningApplication *app = app_by_pid[@(pid)];
            if (!app) continue;

            uint32_t wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
            if (wid == 0) continue;

            CGRect bounds = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
            if (bounds.size.width < 200.0 || bounds.size.height < 140.0) continue;

            uint64_t sid = primary_space_for_window(wid);
            if (sid == 0) continue;

            fill_c_window_info(
                &out_buf[written],
                w,
                wid,
                pid,
                sid,
                bounds,
                app,
                cid,
                ax_trusted,
                active_spaces,
                std_cache,
                titles_cache,
                docs_cache
            );
            written++;
        }
        return written;
    }
}

int32_t ss_list_running_apps(CRunningAppInfo *out_buf, int32_t max_count) {
    if (!out_buf || max_count <= 0) return 0;
    @autoreleasepool {
        NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
        int32_t n = 0;
        for (NSRunningApplication *a in apps) {
            if (n >= max_count) break;
            CRunningAppInfo *dst = &out_buf[n];
            memset(dst, 0, sizeof(CRunningAppInfo));
            dst->pid = a.processIdentifier;
            dst->is_hidden = a.isHidden ? 1 : 0;
            dst->is_regular = (a.activationPolicy == NSApplicationActivationPolicyRegular) ? 1 : 0;
            copy_nsstring(a.localizedName ?: @"", dst->app_name, sizeof(dst->app_name));
            copy_nsstring(a.bundleIdentifier ?: @"", dst->bundle_id, sizeof(dst->bundle_id));
            copy_nsstring(a.bundleURL.path ?: @"", dst->app_path, sizeof(dst->app_path));
            n++;
        }
        return n;
    }
}

// ============================================================================
// Cross-Space Window Move & Space Focus
// ============================================================================
int32_t ss_move_window_to_space(uint32_t win_id, uint64_t space_id, int32_t timeout_ms) {
    @autoreleasepool {
        if (primary_space_for_window(win_id) == space_id) return 1;

        int cid = get_cid();
        int owner_cid = 0;
        ProcessSerialNumber psn = {0, 0};
        BOOL has_psn = NO;
        if (SLSGetWindowOwner(cid, win_id, &owner_cid) == kCGErrorSuccess) {
            if (SLSGetConnectionPSN(owner_cid, &psn) == kCGErrorSuccess) {
                has_psn = YES;
            }
        }

        NSArray *win_arr = @[@(win_id)];
        BridgedPerformFn bridged = resolve_bridged_perform();
        Class op_cls = objc_getClass("SLSBridgedMoveWindowsToManagedSpaceOperation");

        if (bridged && op_cls) {
            SEL sel = sel_registerName("initWithWindows:spaceID:");
            id alloced = ((id(*)(Class, SEL))objc_msgSend)(op_cls, sel_registerName("alloc"));
            id op = ((id(*)(id, SEL, id, uint64_t))objc_msgSend)(alloced, sel, win_arr, space_id);
            if (op) {
                bridged(op);
            }
        } else {
            LegacyMoveFn legacy = (LegacyMoveFn)dlsym(RTLD_DEFAULT, "SLSMoveWindowsToManagedSpace");
            if (!legacy) return 0;
            legacy(cid, (__bridge CFArrayRef)win_arr, space_id);
        }

        if (has_psn) {
            SLSSpaceSetFrontPSN(cid, space_id, &psn);
        }

        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        double limit_ms = timeout_ms > 0 ? (double)timeout_ms : 400.0;
        while (primary_space_for_window(win_id) != space_id) {
            double elapsed = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6;
            if (elapsed >= limit_ms) return 0;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
        }
        return 1;
    }
}

int32_t ss_trigger_native_space_shortcut(int32_t space_index_1based) {
    if (space_index_1based < 1 || space_index_1based > 10) return 0;
    @autoreleasepool {
        NSString *plistPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.apple.symbolichotkeys.plist"];
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        NSString *keyId = [NSString stringWithFormat:@"%d", 117 + space_index_1based];
        NSDictionary *entry = root[@"AppleSymbolicHotKeys"][keyId];
        if (!entry || ![entry[@"enabled"] boolValue]) return 0;

        NSArray *params = entry[@"value"][@"parameters"];
        if (params.count < 3) return 0;
        CGKeyCode kc = (CGKeyCode)[params[1] unsignedShortValue];
        uint64_t raw_mods = [params[2] unsignedLongLongValue];

        CGEventFlags cg_flags = 0;
        if (raw_mods & NSEventModifierFlagControl) cg_flags |= kCGEventFlagMaskControl;
        if (raw_mods & NSEventModifierFlagOption)  cg_flags |= kCGEventFlagMaskAlternate;
        if (raw_mods & NSEventModifierFlagCommand) cg_flags |= kCGEventFlagMaskCommand;
        if (raw_mods & NSEventModifierFlagShift)   cg_flags |= kCGEventFlagMaskShift;

        CGEventRef down = CGEventCreateKeyboardEvent(NULL, kc, true);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, kc, false);
        if (!down || !up) {
            if (down) CFRelease(down);
            if (up) CFRelease(up);
            return 0;
        }
        CGEventSetFlags(down, cg_flags);
        CGEventSetFlags(up, cg_flags);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(down);
        CFRelease(up);
        return 1;
    }
}

static AXUIElementRef find_ax_by_identifier(AXUIElementRef root, NSString *ident, int depth) {
    if (!root || depth < 0) return NULL;
    CFTypeRef id_ref = NULL;
    if (AXUIElementCopyAttributeValue(root, CFSTR("AXIdentifier"), &id_ref) == kAXErrorSuccess && id_ref) {
        NSString *s = CFBridgingRelease(id_ref);
        if ([s isEqualToString:ident]) {
            return (AXUIElementRef)CFRetain(root);
        }
    }
    CFTypeRef kids_ref = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &kids_ref) == kAXErrorSuccess && kids_ref) {
        NSArray *kids = CFBridgingRelease(kids_ref);
        for (id child in kids) {
            AXUIElementRef found = find_ax_by_identifier((__bridge AXUIElementRef)child, ident, depth - 1);
            if (found) return found;
        }
    }
    return NULL;
}

static void pump_runloop_ms(double ms) {
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    while ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < ms) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, true);
    }
}

int32_t ss_focus_space_with_hint_pid(uint64_t space_id, int32_t space_index_1based, int32_t hint_pid, int32_t timeout_ms) {
    @autoreleasepool {
        int cid = get_cid();
        CFStringRef disp_uuid = SLSCopyManagedDisplayForSpace(cid, space_id);
        if (!disp_uuid) return 0;

        if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id) {
            CFRelease(disp_uuid);
            return 1;
        }

        // Fast path 1: Trigger user's enabled Mission Control Desktop shortcut (0ms instant!)
        if (space_index_1based >= 1 && space_index_1based <= 10) {
            if (ss_trigger_native_space_shortcut(space_index_1based)) {
                uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                while (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) != space_id) {
                    if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 > 450.0) break;
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
                }
                if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id) {
                    pump_runloop_ms(80.0);
                    CFRelease(disp_uuid);
                    return 1;
                }
            }
        }

        // Fast path 2: Direct native Dock auto-swoosh via an app living exclusively on target space_id
        // (Zero Mission Control overview flash, works even when Desktop 1..4 shortcuts are disabled!)
        if (hint_pid > 0) {
            NSRunningApplication *hintApp = [NSRunningApplication runningApplicationWithProcessIdentifier:hint_pid];
            if (hintApp && hintApp.bundleURL) {
                NSWorkspaceOpenConfiguration *conf = [NSWorkspaceOpenConfiguration configuration];
                conf.activates = YES;
                [[NSWorkspace sharedWorkspace] openApplicationAtURL:hintApp.bundleURL
                                                      configuration:conf
                                                  completionHandler:nil];
                [hintApp activateWithOptions:NSApplicationActivateIgnoringOtherApps];

                uint64_t t_sw = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                while (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) != space_id) {
                    if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_sw) / 1e6 > 650.0) break;
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, true);
                }
                if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id) {
                    // Let macOS Space slide animation settle before replaying Z-order focus
                    pump_runloop_ms(140.0);
                    CFRelease(disp_uuid);
                    return 1;
                }
            }
        }

        // Fast path 3: Mission Control AX Spaces bar press (works for empty Spaces or if auto-swoosh is off)
        CoreDockSendNotification(CFSTR("com.apple.expose.awake"), NULL);
        NSArray<NSString *> *mc_bundles = @[@"com.apple.WindowManager", @"com.apple.dock"];
        AXUIElementRef spaces_list = NULL;

        uint64_t wait_mc = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (!spaces_list && (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - wait_mc) / 1e6 < 1200.0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, true);
            for (NSString *bid in mc_bundles) {
                NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
                if (apps.count == 0) continue;
                AXUIElementRef ax_app = AXUIElementCreateApplication(apps[0].processIdentifier);
                if (!ax_app) continue;
                spaces_list = find_ax_by_identifier(ax_app, @"mc.spaces.list", 5);
                CFRelease(ax_app);
                if (spaces_list) break;
            }
        }

        if (spaces_list) {
            CFTypeRef kids_ref = NULL;
            if (AXUIElementCopyAttributeValue(spaces_list, kAXChildrenAttribute, &kids_ref) == kAXErrorSuccess && kids_ref) {
                NSArray *kids = CFBridgingRelease(kids_ref);
                int idx0 = space_index_1based - 1;
                if (idx0 >= 0 && idx0 < (int)kids.count) {
                    AXUIElementPerformAction((__bridge AXUIElementRef)kids[idx0], kAXPressAction);
                }
            }
            CFRelease(spaces_list);
        }

        uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        double limit = timeout_ms > 0 ? (double)timeout_ms : 1100.0;
        while (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) != space_id) {
            if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t1) / 1e6 >= limit) break;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, true);
        }

        BOOL ok = (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id);
        if (ok) {
            pump_runloop_ms(120.0);
        }
        CFRelease(disp_uuid);
        return ok ? 1 : 0;
    }
}

int32_t ss_focus_space(uint64_t space_id, int32_t space_index_1based, int32_t timeout_ms) {
    return ss_focus_space_with_hint_pid(space_id, space_index_1based, 0, timeout_ms);
}

// ============================================================================
// AXUIElement Window Manipulation (Zero-Delay Resize, Close, Focus)
// ============================================================================
static AXUIElementRef copy_ax_window_by_id(pid_t pid, uint32_t target_wid) {
    AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
    if (!ax_app) return NULL;
    AXUIElementSetMessagingTimeout(ax_app, 0.12f);
    CFTypeRef wins_ref = NULL;
    AXUIElementRef matched = NULL;
    if (AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
        NSArray *wins = CFBridgingRelease(wins_ref);
        for (id item in wins) {
            AXUIElementRef w = (__bridge AXUIElementRef)item;
            CGWindowID wid = 0;
            if (_AXUIElementGetWindow(w, &wid) == kAXErrorSuccess && wid == target_wid) {
                matched = (AXUIElementRef)CFRetain(w);
                break;
            }
        }
    }
    CFRelease(ax_app);
    return matched;
}

static AXUIElementRef copy_ax_window_by_id_retry(pid_t pid, uint32_t target_wid, double max_wait_ms) {
    AXUIElementRef matched = copy_ax_window_by_id(pid, target_wid);
    if (matched || max_wait_ms <= 0.0) return matched;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    while ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < max_wait_ms) {
        usleep(15000);
        matched = copy_ax_window_by_id(pid, target_wid);
        if (matched) break;
    }
    return matched;
}

int32_t ss_get_focused_window(CFocusedWindowInfo *out) {
    if (!out) return 0;
    memset(out, 0, sizeof(CFocusedWindowInfo));
    @autoreleasepool {
        NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
        if (!front) return 0;
        pid_t pid = front.processIdentifier;
        AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
        if (!ax_app) return 0;
        AXUIElementSetMessagingTimeout(ax_app, 0.10f);

        CFTypeRef fw_ref = NULL;
        if (AXUIElementCopyAttributeValue(ax_app, kAXFocusedWindowAttribute, &fw_ref) != kAXErrorSuccess || !fw_ref) {
            CFRelease(ax_app);
            return 0;
        }
        AXUIElementRef fw = (AXUIElementRef)fw_ref;
        CGWindowID wid = 0;
        _AXUIElementGetWindow(fw, &wid);

        CFTypeRef pos_ref = NULL, size_ref = NULL, fs_ref = NULL;
        CGPoint pt = CGPointZero;
        CGSize sz = CGSizeZero;
        if (AXUIElementCopyAttributeValue(fw, kAXPositionAttribute, &pos_ref) == kAXErrorSuccess && pos_ref) {
            AXValueGetValue((AXValueRef)pos_ref, kAXValueCGPointType, &pt);
            CFRelease(pos_ref);
        }
        if (AXUIElementCopyAttributeValue(fw, kAXSizeAttribute, &size_ref) == kAXErrorSuccess && size_ref) {
            AXValueGetValue((AXValueRef)size_ref, kAXValueCGSizeType, &sz);
            CFRelease(size_ref);
        }
        BOOL is_fs = NO;
        if (AXUIElementCopyAttributeValue(fw, CFSTR("AXFullScreen"), &fs_ref) == kAXErrorSuccess && fs_ref) {
            if (CFGetTypeID(fs_ref) == CFBooleanGetTypeID()) is_fs = CFBooleanGetValue((CFBooleanRef)fs_ref);
            CFRelease(fs_ref);
        }

        CFRelease(fw);
        CFRelease(ax_app);
        if (wid == 0 || sz.width <= 10.0) return 0;

        NSArray<NSScreen *> *screens = [NSScreen screens];
        if (screens.count == 0) return 0;
        CGFloat primary_h = screens[0].frame.size.height;
        CGRect best_vis = cocoa_to_cg_rect(usable_cocoa_rect_for_screen(screens[0]), primary_h);
        CGPoint center = CGPointMake(pt.x + sz.width * 0.5, pt.y + sz.height * 0.5);
        for (NSScreen *s in screens) {
            CGRect full = cocoa_to_cg_rect(s.frame, primary_h);
            if (CGRectContainsPoint(full, center)) {
                best_vis = cocoa_to_cg_rect(usable_cocoa_rect_for_screen(s), primary_h);
                break;
            }
        }

        out->found = 1;
        out->win_id = wid;
        out->pid = pid;
        out->is_fullscreen = is_fs ? 1 : 0;
        out->x = pt.x;
        out->y = pt.y;
        out->w = sz.width;
        out->h = sz.height;
        out->screen_x = best_vis.origin.x;
        out->screen_y = best_vis.origin.y;
        out->screen_w = best_vis.size.width;
        out->screen_h = best_vis.size.height;
        return 1;
    }
}

int32_t ss_set_window_frame_instant(int32_t pid, uint32_t win_id, double x, double y, double w, double h) {
    AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
    if (!ax_app) return 0;
    AXUIElementSetMessagingTimeout(ax_app, 0.15f);

    AXUIElementRef ax_win = copy_ax_window_by_id_retry(pid, win_id, 160.0);
    if (!ax_win) {
        CFRelease(ax_app);
        return 0;
    }

    // Unminimize if minimized
    CFTypeRef min_ref = NULL;
    if (AXUIElementCopyAttributeValue(ax_win, kAXMinimizedAttribute, &min_ref) == kAXErrorSuccess && min_ref) {
        if (CFGetTypeID(min_ref) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)min_ref)) {
            AXUIElementSetAttributeValue(ax_win, kAXMinimizedAttribute, kCFBooleanFalse);
        }
        CFRelease(min_ref);
    }

    // Temporarily disable AXEnhancedUserInterface on Chromium/Electron apps for 0ms exact snap
    BOOL was_enhanced = NO;
    CFTypeRef enh_ref = NULL;
    if (AXUIElementCopyAttributeValue(ax_app, CFSTR("AXEnhancedUserInterface"), &enh_ref) == kAXErrorSuccess && enh_ref) {
        if (CFGetTypeID(enh_ref) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)enh_ref)) {
            was_enhanced = YES;
            AXUIElementSetAttributeValue(ax_app, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse);
        }
        CFRelease(enh_ref);
    }

    CGPoint pt = CGPointMake(x, y);
    CGSize sz = CGSizeMake(w, h);
    AXValueRef pos_val = AXValueCreate(kAXValueCGPointType, &pt);
    AXValueRef size_val = AXValueCreate(kAXValueCGSizeType, &sz);

    // Pos -> Size -> Pos guarantees cross-display Retina DPI transitions never clip or misalign
    AXUIElementSetAttributeValue(ax_win, kAXPositionAttribute, pos_val);
    AXUIElementSetAttributeValue(ax_win, kAXSizeAttribute, size_val);
    AXUIElementSetAttributeValue(ax_win, kAXPositionAttribute, pos_val);

    if (pos_val) CFRelease(pos_val);
    if (size_val) CFRelease(size_val);

    if (was_enhanced) {
        AXUIElementSetAttributeValue(ax_app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    }

    CFRelease(ax_win);
    CFRelease(ax_app);
    return 1;
}

int32_t ss_set_window_fullscreen(int32_t pid, uint32_t win_id, int32_t fullscreen) {
    AXUIElementRef ax_win = copy_ax_window_by_id_retry(pid, win_id, 160.0);
    if (!ax_win) return 0;
    AXError err = AXUIElementSetAttributeValue(ax_win, CFSTR("AXFullScreen"), fullscreen ? kCFBooleanTrue : kCFBooleanFalse);
    CFRelease(ax_win);
    return err == kAXErrorSuccess ? 1 : 0;
}

int32_t ss_focus_window(int32_t pid, uint32_t win_id) {
    @autoreleasepool {
        int cid = get_cid();
        int owner_cid = 0;
        ProcessSerialNumber psn = {0, 0};
        BOOL has_psn = NO;
        if (SLSGetWindowOwner(cid, win_id, &owner_cid) == kCGErrorSuccess &&
            SLSGetConnectionPSN(owner_cid, &psn) == kCGErrorSuccess) {
            has_psn = YES;
        }

        SLPSSetFrontProcessFn slps_front = resolve_slps_set_front();
        if (slps_front && has_psn) {
            // kCPSUserGenerated (0x200): synchronously promotes target window & process in WindowServer
            slps_front(&psn, win_id, 0x200);
        }

        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app) {
            [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        }

        AXUIElementRef ax_win = copy_ax_window_by_id_retry(pid, win_id, 160.0);
        if (ax_win) {
            AXUIElementPerformAction(ax_win, kAXRaiseAction);
            AXUIElementSetAttributeValue(ax_win, kAXMainAttribute, kCFBooleanTrue);
            CFRelease(ax_win);
        }

        if (has_psn) {
            uint64_t sid = primary_space_for_window(win_id);
            if (sid != 0) {
                SLSSpaceSetFrontPSN(cid, sid, &psn);
            }
        }
        return (ax_win != NULL || has_psn) ? 1 : 0;
    }
}

int32_t ss_close_window(int32_t pid, uint32_t win_id) {
    AXUIElementRef ax_win = copy_ax_window_by_id_retry(pid, win_id, 160.0);
    if (!ax_win) return 0;
    CFTypeRef close_btn = NULL;
    int32_t ok = 0;
    if (AXUIElementCopyAttributeValue(ax_win, kAXCloseButtonAttribute, &close_btn) == kAXErrorSuccess && close_btn) {
        if (AXUIElementPerformAction((AXUIElementRef)close_btn, kAXPressAction) == kAXErrorSuccess) {
            ok = 1;
        }
        CFRelease(close_btn);
    }
    CFRelease(ax_win);
    return ok;
}

int32_t ss_close_finder_windows_except(const uint32_t *keep_wids, int32_t keep_count) {
    @autoreleasepool {
        NSArray<NSRunningApplication *> *finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
        if (finders.count == 0) return 0;
        AXUIElementRef ax_finder = AXUIElementCreateApplication(finders[0].processIdentifier);
        if (!ax_finder) return 0;
        AXUIElementSetMessagingTimeout(ax_finder, 0.25f);

        int32_t closed = 0;
        CFTypeRef wins_ref = NULL;
        if (AXUIElementCopyAttributeValue(ax_finder, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
            NSArray *wins = CFBridgingRelease(wins_ref);
            for (id item in wins) {
                AXUIElementRef w = (__bridge AXUIElementRef)item;
                CGWindowID wid = 0;
                _AXUIElementGetWindow(w, &wid);
                BOOL keep = NO;
                if (keep_wids && keep_count > 0 && wid != 0) {
                    for (int32_t i = 0; i < keep_count; i++) {
                        if (keep_wids[i] == wid) {
                            keep = YES;
                            break;
                        }
                    }
                }
                if (keep) continue;
                CFTypeRef close_btn = NULL;
                if (AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute, &close_btn) == kAXErrorSuccess && close_btn) {
                    if (AXUIElementPerformAction((AXUIElementRef)close_btn, kAXPressAction) == kAXErrorSuccess) {
                        closed++;
                    }
                    CFRelease(close_btn);
                }
            }
        }
        CFRelease(ax_finder);
        return closed;
    }
}

int32_t ss_close_all_finder_windows(void) {
    return ss_close_finder_windows_except(NULL, 0);
}

static NSString *escape_applescript_string(NSString *s) {
    NSString *out = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    return [out stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
}

int32_t ss_query_finder_window_targets(
    uint32_t *out_wids,
    double *out_rects4,
    char *out_paths,
    int32_t path_stride,
    char *out_titles,
    int32_t title_stride,
    int32_t max_count
) {
    if (max_count <= 0) return 0;
    @autoreleasepool {
        NSArray<NSRunningApplication *> *finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
        if (finders.count == 0) return 0;

        NSString *src =
            @"tell application \"Finder\"\n"
            @"  set outList to {}\n"
            @"  repeat with w in every Finder window\n"
            @"    set wid to id of w\n"
            @"    set b to bounds of w\n"
            @"    set wname to name of w\n"
            @"    set tpath to \"\"\n"
            @"    try\n"
            @"      set tpath to POSIX path of (target of w as alias)\n"
            @"    end try\n"
            @"    set end of outList to {wid, item 1 of b, item 2 of b, item 3 of b, item 4 of b, tpath, wname}\n"
            @"  end repeat\n"
            @"  return outList\n"
            @"end tell";

        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
        NSDictionary *err = nil;
        NSAppleEventDescriptor *res = [script executeAndReturnError:&err];
        if (err || !res) {
            return -1;
        }

        NSInteger n = res.numberOfItems;
        int32_t written = 0;
        for (NSInteger i = 1; i <= n && written < max_count; i++) {
            NSAppleEventDescriptor *row = [res descriptorAtIndex:i];
            if (!row || row.numberOfItems < 7) continue;

            uint32_t wid = (uint32_t)[[row descriptorAtIndex:1] int32Value];
            double l = (double)[[row descriptorAtIndex:2] int32Value];
            double t = (double)[[row descriptorAtIndex:3] int32Value];
            double r = (double)[[row descriptorAtIndex:4] int32Value];
            double b = (double)[[row descriptorAtIndex:5] int32Value];
            NSString *path = [[row descriptorAtIndex:6] stringValue] ?: @"";
            NSString *title = [[row descriptorAtIndex:7] stringValue] ?: @"";

            if (out_wids) out_wids[written] = wid;
            if (out_rects4) {
                out_rects4[written * 4 + 0] = l;
                out_rects4[written * 4 + 1] = t;
                out_rects4[written * 4 + 2] = MAX(0.0, r - l);
                out_rects4[written * 4 + 3] = MAX(0.0, b - t);
            }
            if (out_paths && path_stride > 0) {
                copy_nsstring(path, out_paths + (written * path_stride), (size_t)path_stride);
            }
            if (out_titles && title_stride > 0) {
                copy_nsstring(title, out_titles + (written * title_stride), (size_t)title_stride);
            }
            written++;
        }
        return written;
    }
}

static uint32_t find_finder_window_on_space(pid_t finder_pid, uint64_t space_id);

int32_t ss_open_finder_window(const char *folder_path) {
    @autoreleasepool {
        NSString *raw = folder_path ? [NSString stringWithUTF8String:folder_path] : @"";
        NSString *expanded = raw.length > 0 ? [raw stringByExpandingTildeInPath] : @"";
        BOOL isDir = NO;
        BOOL hasValidDir = expanded.length > 0 &&
            [[NSFileManager defaultManager] fileExistsAtPath:expanded isDirectory:&isDir] && isDir;

        NSString *src = hasValidDir
            ? [NSString stringWithFormat:@"tell application \"Finder\" to make new Finder window to (POSIX file \"%@\")", escape_applescript_string(expanded)]
            : @"tell application \"Finder\" to make new Finder window";

        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
        NSDictionary *err = nil;
        NSAppleEventDescriptor *res = [script executeAndReturnError:&err];
        if (!err && res) {
            return 1;
        }

        // Fallback if Automation permission for Finder is denied
        if (hasValidDir) {
            if ([[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:expanded]]) {
                return 1;
            }
        }
        NSArray<NSRunningApplication *> *finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
        if (finders.count > 0) {
            pid_t fpid = finders[0].processIdentifier;
            if (find_finder_window_on_space(fpid, 0) == 0) {
                return ss_reopen_running_app("com.apple.finder", "");
            }
            return ss_create_new_window_for_pid(fpid);
        }
        return ss_launch_or_unhide_app("com.apple.finder", "") > 0 ? 1 : 0;
    }
}

int32_t ss_set_finder_window_target(uint32_t win_id, const char *folder_path) {
    if (win_id == 0 || !folder_path || folder_path[0] == '\0') return 0;
    @autoreleasepool {
        NSString *raw = [NSString stringWithUTF8String:folder_path];
        NSString *expanded = [raw stringByExpandingTildeInPath];
        BOOL isDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:expanded isDirectory:&isDir] || !isDir) {
            return 0;
        }
        NSString *src = [NSString stringWithFormat:
            @"tell application \"Finder\"\n"
            @"  try\n"
            @"    set target of Finder window id %u to (POSIX file \"%@\")\n"
            @"    return true\n"
            @"  on error\n"
            @"    return false\n"
            @"  end try\n"
            @"end tell",
            win_id, escape_applescript_string(expanded)];
        NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
        NSDictionary *err = nil;
        NSAppleEventDescriptor *res = [script executeAndReturnError:&err];
        if (err || !res) return 0;
        return [res booleanValue] ? 1 : 0;
    }
}

int32_t ss_launch_or_unhide_app(const char *bundle_id, const char *app_path) {
    @autoreleasepool {
        NSString *bid = bundle_id ? [NSString stringWithUTF8String:bundle_id] : @"";
        NSString *path = app_path ? [NSString stringWithUTF8String:app_path] : @"";

        if (bid.length > 0) {
            NSArray<NSRunningApplication *> *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
            if (running.count > 0) {
                NSRunningApplication *app = running[0];
                if (app.isHidden) {
                    [app unhide];
                    uint64_t t_unhide = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                    while (app.isHidden && (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_unhide) / 1e6 < 350.0) {
                        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, true);
                    }
                    pump_runloop_ms(30.0);
                }
                return app.processIdentifier;
            }
        }

        NSURL *target_url = nil;
        if (bid.length > 0) {
            target_url = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bid];
        }
        if (!target_url && path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
            target_url = [NSURL fileURLWithPath:path];
        }
        if (!target_url) return -1;

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block pid_t launched_pid = -1;
        NSWorkspaceOpenConfiguration *conf = [NSWorkspaceOpenConfiguration configuration];
        conf.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:target_url
                                              configuration:conf
                                          completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (app && !error) {
                launched_pid = app.processIdentifier;
            }
            dispatch_semaphore_signal(sem);
        }];

        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (dispatch_semaphore_wait(sem, DISPATCH_TIME_NOW) != 0) {
            if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 > 6000.0) break;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, true);
        }
        return launched_pid;
    }
}

int32_t ss_reopen_running_app(const char *bundle_id, const char *app_path) {
    @autoreleasepool {
        NSString *bid = bundle_id ? [NSString stringWithUTF8String:bundle_id] : @"";
        NSString *path = app_path ? [NSString stringWithUTF8String:app_path] : @"";
        NSURL *target_url = nil;
        if (bid.length > 0) {
            target_url = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bid];
        }
        if (!target_url && path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
            target_url = [NSURL fileURLWithPath:path];
        }
        if (!target_url) return 0;

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block BOOL ok = NO;
        NSWorkspaceOpenConfiguration *conf = [NSWorkspaceOpenConfiguration configuration];
        conf.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:target_url
                                              configuration:conf
                                          completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (app && !error) ok = YES;
            dispatch_semaphore_signal(sem);
        }];

        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (dispatch_semaphore_wait(sem, DISPATCH_TIME_NOW) != 0) {
            if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 > 1200.0) break;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
        return ok ? 1 : 0;
    }
}

int32_t ss_unminimize_windows_for_pid(int32_t pid, int32_t max_count) {
    if (pid <= 0 || max_count <= 0 || !AXIsProcessTrusted()) return 0;
    @autoreleasepool {
        AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
        if (!ax_app) return 0;
        AXUIElementSetMessagingTimeout(ax_app, 0.25f);

        CFTypeRef wins_ref = NULL;
        if (AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute, &wins_ref) != kAXErrorSuccess || !wins_ref) {
            CFRelease(ax_app);
            return 0;
        }
        NSArray *wins = CFBridgingRelease(wins_ref);
        NSMutableArray *restored_ax = [NSMutableArray array];
        NSMutableArray<NSNumber *> *restored_wids = [NSMutableArray array];

        for (id item in wins) {
            if ((int32_t)restored_ax.count >= max_count) break;
            AXUIElementRef w = (__bridge AXUIElementRef)item;
            CFTypeRef min_ref = NULL;
            BOOL is_min = NO;
            if (AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute, &min_ref) == kAXErrorSuccess && min_ref) {
                if (CFGetTypeID(min_ref) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)min_ref)) {
                    is_min = YES;
                }
                CFRelease(min_ref);
            }
            if (!is_min) continue;

            CGWindowID wid = 0;
            _AXUIElementGetWindow(w, &wid);
            AXUIElementSetAttributeValue(w, kAXMinimizedAttribute, kCFBooleanFalse);
            [restored_ax addObject:item];
            [restored_wids addObject:@(wid)];
        }
        CFRelease(ax_app);

        if (restored_ax.count == 0) return 0;

        // Wait for macOS Dock unminimize animation to finish and re-attach windows to a Space
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < 750.0) {
            BOOL all_ready = YES;
            for (NSUInteger i = 0; i < restored_ax.count; i++) {
                AXUIElementRef w = (__bridge AXUIElementRef)restored_ax[i];
                CFTypeRef min_ref = NULL;
                BOOL still_min = NO;
                if (AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute, &min_ref) == kAXErrorSuccess && min_ref) {
                    if (CFGetTypeID(min_ref) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)min_ref)) {
                        still_min = YES;
                    }
                    CFRelease(min_ref);
                }
                uint32_t wid = [restored_wids[i] unsignedIntValue];
                if (still_min || (wid != 0 && primary_space_for_window(wid) == 0)) {
                    all_ready = NO;
                    break;
                }
            }
            if (all_ready) break;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
        pump_runloop_ms(45.0);
        return (int32_t)restored_ax.count;
    }
}

void ss_send_cmd_n_to_pid(int32_t pid) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0x2D /* N */, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0x2D /* N */, false);
    if (down && up) {
        CGEventSetFlags(down, kCGEventFlagMaskCommand);
        CGEventSetFlags(up, kCGEventFlagMaskCommand);
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static BOOL press_menu_cmd_n_in_element(AXUIElementRef menu_elem, int depth) {
    if (!menu_elem || depth < 0) return NO;
    CFTypeRef kids_ref = NULL;
    if (AXUIElementCopyAttributeValue(menu_elem, kAXChildrenAttribute, &kids_ref) != kAXErrorSuccess || !kids_ref) {
        return NO;
    }
    NSArray *kids = CFBridgingRelease(kids_ref);
    for (id item in kids) {
        AXUIElementRef child = (__bridge AXUIElementRef)item;
        CFTypeRef cmd_char_ref = NULL;
        if (AXUIElementCopyAttributeValue(child, CFSTR("AXMenuItemCmdChar"), &cmd_char_ref) == kAXErrorSuccess && cmd_char_ref) {
            NSString *ch = CFBridgingRelease(cmd_char_ref);
            if ([ch caseInsensitiveCompare:@"N"] == NSOrderedSame) {
                int mods = 0;
                CFTypeRef mod_ref = NULL;
                if (AXUIElementCopyAttributeValue(child, CFSTR("AXMenuItemCmdModifiers"), &mod_ref) == kAXErrorSuccess && mod_ref) {
                    if (CFGetTypeID(mod_ref) == CFNumberGetTypeID()) {
                        CFNumberGetValue((CFNumberRef)mod_ref, kCFNumberIntType, &mods);
                    }
                    CFRelease(mod_ref);
                }
                BOOL enabled = YES;
                CFTypeRef en_ref = NULL;
                if (AXUIElementCopyAttributeValue(child, kAXEnabledAttribute, &en_ref) == kAXErrorSuccess && en_ref) {
                    if (CFGetTypeID(en_ref) == CFBooleanGetTypeID()) {
                        enabled = CFBooleanGetValue((CFBooleanRef)en_ref);
                    }
                    CFRelease(en_ref);
                }
                if (mods == 0 && enabled) {
                    if (AXUIElementPerformAction(child, kAXPressAction) == kAXErrorSuccess) {
                        return YES;
                    }
                }
            }
        }
        if (depth > 0 && press_menu_cmd_n_in_element(child, depth - 1)) {
            return YES;
        }
    }
    return NO;
}

int32_t ss_create_new_window_for_pid(int32_t pid) {
    if (pid <= 0) return 0;
    @autoreleasepool {
        if (AXIsProcessTrusted()) {
            AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
            if (ax_app) {
                AXUIElementSetMessagingTimeout(ax_app, 0.25f);
                CFTypeRef mb_ref = NULL;
                if (AXUIElementCopyAttributeValue(ax_app, kAXMenuBarAttribute, &mb_ref) == kAXErrorSuccess && mb_ref) {
                    CFTypeRef top_ref = NULL;
                    if (AXUIElementCopyAttributeValue((AXUIElementRef)mb_ref, kAXChildrenAttribute, &top_ref) == kAXErrorSuccess && top_ref) {
                        NSArray *tops = CFBridgingRelease(top_ref);
                        NSUInteger limit = MIN(tops.count, (NSUInteger)4);
                        for (NSUInteger i = 1; i < limit; i++) {
                            if (press_menu_cmd_n_in_element((__bridge AXUIElementRef)tops[i], 2)) {
                                CFRelease(mb_ref);
                                CFRelease(ax_app);
                                return 1;
                            }
                        }
                    }
                    CFRelease(mb_ref);
                }
                CFRelease(ax_app);
            }
        }

        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app) {
            [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
            pump_runloop_ms(35.0);
        }
        ss_send_cmd_n_to_pid(pid);
        return 1;
    }
}

int32_t ss_pid_has_any_ax_window(int32_t pid) {
    if (pid <= 0 || !AXIsProcessTrusted()) return 0;
    @autoreleasepool {
        AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
        if (!ax_app) return 0;
        AXUIElementSetMessagingTimeout(ax_app, 0.12f);
        CFTypeRef wins_ref = NULL;
        int32_t has = 0;
        if (AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
            NSArray *wins = CFBridgingRelease(wins_ref);
            if (wins.count > 0) has = 1;
        }
        CFRelease(ax_app);
        return has;
    }
}

void ss_hide_or_quit_app(int32_t pid, int32_t quit) {
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app) return;
        if (quit) {
            [app terminate];
        } else {
            [app hide];
        }
    }
}

// ============================================================================
// Quick Launch (Current-Space Finder, App Library Toggle, Apps / Folders / URL)
// ============================================================================
static uint32_t find_finder_window_on_space(pid_t finder_pid, uint64_t space_id) {
    CFArrayRef cg_list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (!cg_list) return 0;
    NSArray *wins = CFBridgingRelease(cg_list);
    for (NSDictionary *w in wins) {
        if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
        if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] != finder_pid) continue;
        uint32_t wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
        if (wid == 0) continue;
        CGRect bounds = CGRectZero;
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
        if (bounds.size.width < 220.0 || bounds.size.height < 180.0) continue;
        if (space_id == 0 || primary_space_for_window(wid) == space_id) {
            return wid;
        }
    }
    return 0;
}

static void send_escape_key(void) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0x35, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0x35, false);
    if (down && up) {
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

int32_t ss_trigger_quick_launch(const char *target) {
    if (!target || target[0] == '\0') return 0;
    @autoreleasepool {
        NSString *raw = [[NSString stringWithUTF8String:target] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (raw.length == 0) return 0;

        // 1. URLs
        if ([raw hasPrefix:@"http://"] || [raw hasPrefix:@"https://"]) {
            NSURL *u = [NSURL URLWithString:raw];
            if (u) {
                [[NSWorkspace sharedWorkspace] openURL:u];
                return 1;
            }
            return 0;
        }

        NSString *expanded = [raw stringByExpandingTildeInPath];
        NSFileManager *fm = [NSFileManager defaultManager];

        // 2. macOS App Library (Apps.app on macOS 26/27+, fallback Launchpad.app on macOS 13..15)
        if ([expanded isEqualToString:@"/System/Applications/Apps.app"] ||
            [expanded isEqualToString:@"/System/Applications/Launchpad.app"]) {
            NSString *appPath = [fm fileExistsAtPath:expanded] ? expanded : @"/System/Applications/Launchpad.app";
            if (![fm fileExistsAtPath:appPath]) {
                appPath = @"/System/Applications/Apps.app";
            }
            NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
            NSString *frontPath = front.bundleURL.path ?: @"";
            NSString *frontBid = front.bundleIdentifier ?: @"";
            if ([frontPath isEqualToString:appPath] ||
                [frontBid isEqualToString:@"com.apple.exposelauncher"] ||
                [frontBid isEqualToString:@"com.apple.launchpad.launcher"] ||
                [frontBid isEqualToString:@"com.apple.Apps"]) {
                send_escape_key();
                [front hide];
                return 1;
            }
            NSURL *url = [NSURL fileURLWithPath:appPath];
            NSWorkspaceOpenConfiguration *conf = [NSWorkspaceOpenConfiguration configuration];
            conf.activates = YES;
            [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:conf completionHandler:nil];
            return 1;
        }

        // 3. Directory path or Finder -> open/focus Finder ON CURRENT SPACE without Space jumping!
        BOOL isDir = NO;
        BOOL exists = [fm fileExistsAtPath:expanded isDirectory:&isDir];
        BOOL isFinderTarget = [expanded isEqualToString:@"/System/Library/CoreServices/Finder.app"] ||
                              [raw caseInsensitiveCompare:@"Finder"] == NSOrderedSame ||
                              [raw isEqualToString:@"com.apple.finder"];
        if ((exists && isDir && ![expanded hasSuffix:@".app"]) || isFinderTarget) {
            NSString *folderPath = (exists && isDir && ![expanded hasSuffix:@".app"]) ? expanded : NSHomeDirectory();
            uint64_t cur_sid = ss_focused_space_id();

            NSArray<NSRunningApplication *> *finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
            pid_t finder_pid = finders.count > 0 ? finders[0].processIdentifier : 0;

            if (finder_pid > 0 && cur_sid != 0) {
                uint32_t existing_wid = find_finder_window_on_space(finder_pid, cur_sid);
                if (existing_wid > 0) {
                    ss_focus_window(finder_pid, existing_wid);
                    return 1;
                }
            }

            // Open the target folder in Finder
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:folderPath]];

            // Brief runloop pump to verify Finder stayed on cur_sid; if macOS jumped or reused an off-Space window, pull it here
            if (cur_sid != 0) {
                uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                while ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < 160.0) {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, true);
                    if (finder_pid > 0 && find_finder_window_on_space(finder_pid, cur_sid) > 0) {
                        break;
                    }
                }
                if (finder_pid == 0) {
                    finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
                    finder_pid = finders.count > 0 ? finders[0].processIdentifier : 0;
                }
                if (finder_pid > 0) {
                    uint32_t wid_here = find_finder_window_on_space(finder_pid, cur_sid);
                    if (wid_here == 0) {
                        uint32_t any_wid = find_finder_window_on_space(finder_pid, 0);
                        if (any_wid > 0) {
                            ss_move_window_to_space(any_wid, cur_sid, 350);
                            wid_here = any_wid;
                        }
                    }
                    if (wid_here > 0) {
                        ss_focus_window(finder_pid, wid_here);
                    }
                }
            }
            return 1;
        }

        // 4. App bundle path or Bundle ID
        NSURL *appURL = nil;
        if (exists) {
            appURL = [NSURL fileURLWithPath:expanded];
        } else {
            appURL = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:raw];
        }
        if (!appURL) return 0;

        NSWorkspaceOpenConfiguration *conf = [NSWorkspaceOpenConfiguration configuration];
        conf.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:appURL configuration:conf completionHandler:nil];
        return 1;
    }
}

// ============================================================================
// Native EventKit Apple Reminders Direct Writer (<2ms, Zero Reminders.app UI!)
// ============================================================================
static EKEventStore *g_event_store = nil;

static EKEventStore *shared_event_store(void) {
    if (!g_event_store) {
        g_event_store = [[EKEventStore alloc] init];
    }
    return g_event_store;
}

int32_t ss_reminders_auth_status(void) {
    return (int32_t)[EKEventStore authorizationStatusForEntityType:EKEntityTypeReminder];
}

int32_t ss_add_reminder(
    const char *title,
    const char *list_name,
    int64_t due_epoch_secs,
    char *out_err,
    int32_t err_cap
) {
    if (out_err && err_cap > 0) out_err[0] = '\0';
    if (!title || title[0] == '\0') {
        copy_nsstring(@"Reminder title cannot be empty", out_err, (size_t)MAX(0, err_cap));
        return 0;
    }
    @autoreleasepool {
        EKEventStore *store = shared_event_store();
        EKAuthorizationStatus st = [EKEventStore authorizationStatusForEntityType:EKEntityTypeReminder];

        if (st == EKAuthorizationStatusNotDetermined) {
            __block BOOL granted = NO;
            __block BOOL finished = NO;

            SEL fullSel = sel_registerName("requestFullAccessToRemindersWithCompletion:");
            if ([store respondsToSelector:fullSel]) {
                void (^completion)(BOOL, NSError *) = ^(BOOL ok, NSError *err) {
                    (void)err;
                    granted = ok;
                    finished = YES;
                };
                ((void (*)(id, SEL, id))objc_msgSend)(store, fullSel, completion);
            } else {
                [store requestAccessToEntityType:EKEntityTypeReminder completion:^(BOOL ok, NSError *err) {
                    (void)err;
                    granted = ok;
                    finished = YES;
                }];
            }

            uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            while (!finished && (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < 20000.0) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
            }
            if (!granted) {
                copy_nsstring(@"Reminders access denied (Enable in System Settings -> Privacy & Security -> Reminders)", out_err, (size_t)MAX(0, err_cap));
                return 0;
            }
        } else if (st == EKAuthorizationStatusDenied || st == EKAuthorizationStatusRestricted) {
            copy_nsstring(@"Reminders access denied (Enable in System Settings -> Privacy & Security -> Reminders)", out_err, (size_t)MAX(0, err_cap));
            return 0;
        }

        EKCalendar *targetCal = nil;
        if (list_name && list_name[0] != '\0') {
            NSString *want = [NSString stringWithUTF8String:list_name];
            NSArray<EKCalendar *> *cals = [store calendarsForEntityType:EKEntityTypeReminder];
            for (EKCalendar *c in cals) {
                if ([c.title caseInsensitiveCompare:want] == NSOrderedSame) {
                    targetCal = c;
                    break;
                }
            }
        }
        if (!targetCal) {
            targetCal = [store defaultCalendarForNewReminders];
        }
        if (!targetCal) {
            copy_nsstring(@"No default Reminders list found", out_err, (size_t)MAX(0, err_cap));
            return 0;
        }

        EKReminder *rem = [EKReminder reminderWithEventStore:store];
        rem.title = [NSString stringWithUTF8String:title];
        rem.calendar = targetCal;

        if (due_epoch_secs > 0) {
            NSDate *dueDate = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)due_epoch_secs];
            NSCalendar *cal = [NSCalendar currentCalendar];
            NSCalendarUnit units = NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                                   NSCalendarUnitHour | NSCalendarUnitMinute;
            rem.dueDateComponents = [cal components:units fromDate:dueDate];
            [rem addAlarm:[EKAlarm alarmWithAbsoluteDate:dueDate]];
        }

        NSError *saveErr = nil;
        BOOL ok = [store saveReminder:rem commit:YES error:&saveErr];
        if (!ok) {
            copy_nsstring(saveErr.localizedDescription ?: @"Failed to save reminder", out_err, (size_t)MAX(0, err_cap));
            return 0;
        }
        return 1;
    }
}

// ============================================================================
// Carbon Global Hotkeys + Surgical Left-Option CGEventTap
// ============================================================================
static HotkeyCallback g_on_hotkey = NULL;
static LeftOptCallback g_on_left_opt = NULL;
static PaletteQueryCallback g_on_palette_query = NULL;
static PaletteSelectCallback g_on_palette_select = NULL;
static PaletteDeleteCallback g_on_palette_delete = NULL;
static UrlActionCallback g_on_url = NULL;
static MenuActionCallback g_on_menu = NULL;
static SettingsSaveCallback g_on_settings_save = NULL;
static SettingsRecordingCallback g_on_settings_recording = NULL;
static SessionActionCallback g_on_session_action = NULL;
static LanguageChangeCallback g_on_language_change = NULL;
static int32_t g_ui_is_zh = 1;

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
static int32_t g_left_opt_max = 6;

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
        if (g_event_tap) CGEventTapEnable(g_event_tap, true);
        return event;
    }
    if (type != kCGEventKeyDown) return event;

    int digit = digit_for_keycode(CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode));
    if (digit <= 0 || digit > g_left_opt_max) return event;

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
        dispatch_async(dispatch_get_main_queue(), ^{
            g_on_left_opt(digit);
        });
    }
    return NULL;
}

void ss_configure_left_opt_tap(int32_t enabled, int32_t max_spaces) {
    g_left_opt_max = max_spaces;
    if (!enabled) {
        if (g_event_tap) {
            CGEventTapEnable(g_event_tap, false);
        }
        return;
    }
    if (!g_event_tap) {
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
            CFRunLoopAddSource(CFRunLoopGetMain(), g_event_tap_src, kCFRunLoopCommonModes);
        }
    }
    if (g_event_tap) {
        CGEventTapEnable(g_event_tap, true);
    }
}

// ============================================================================
// Native Frosted Glass HUD Toast & Command Palette UI (Zero WebView!)
// ============================================================================
static NSPanel *g_toast_panel = nil;
static NSTextField *g_toast_label = nil;
static NSTimer *g_toast_timer = nil;

void ss_show_toast(const char *message, double duration_sec) {
    if (!message) return;
    NSString *msg = [NSString stringWithUTF8String:message];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_toast_panel) {
            g_toast_panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 42)
                                                       styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
            g_toast_panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
            g_toast_panel.level = NSStatusWindowLevel;
            g_toast_panel.opaque = NO;
            g_toast_panel.backgroundColor = [NSColor clearColor];
            g_toast_panel.hasShadow = YES;
            g_toast_panel.ignoresMouseEvents = YES;
            g_toast_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorTransient;

            NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 420, 42)];
            vev.material = NSVisualEffectMaterialHUDWindow;
            vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
            vev.state = NSVisualEffectStateActive;
            vev.wantsLayer = YES;
            vev.layer.cornerRadius = 21.0;
            if (@available(macOS 10.15, *)) {
                vev.layer.cornerCurve = kCACornerCurveContinuous;
            }
            vev.layer.masksToBounds = YES;
            vev.layer.backgroundColor = [[NSColor colorWithSRGBRed:0.102 green:0.106 blue:0.118 alpha:0.88] CGColor];
            vev.layer.borderWidth = 0.5;
            vev.layer.borderColor = [[NSColor colorWithCalibratedWhite:1.0 alpha:0.16] CGColor];

            g_toast_label = [NSTextField labelWithString:@""];
            g_toast_label.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightMedium];
            g_toast_label.textColor = [NSColor colorWithCalibratedWhite:0.98 alpha:1.0];
            g_toast_label.alignment = NSTextAlignmentCenter;
            g_toast_label.translatesAutoresizingMaskIntoConstraints = NO;

            [vev addSubview:g_toast_label];
            [NSLayoutConstraint activateConstraints:@[
                [g_toast_label.centerXAnchor constraintEqualToAnchor:vev.centerXAnchor],
                [g_toast_label.centerYAnchor constraintEqualToAnchor:vev.centerYAnchor],
                [g_toast_label.leadingAnchor constraintGreaterThanOrEqualToAnchor:vev.leadingAnchor constant:20],
                [g_toast_label.trailingAnchor constraintLessThanOrEqualToAnchor:vev.trailingAnchor constant:-20],
            ]];
            g_toast_panel.contentView = vev;
        }

        g_toast_label.stringValue = msg;
        [g_toast_label sizeToFit];
        CGFloat w = MIN(660.0, MAX(220.0, g_toast_label.frame.size.width + 44.0));
        NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
        NSRect sf = usable_cocoa_rect_for_screen(scr);
        NSRect frame = NSMakeRect(round(sf.origin.x + (sf.size.width - w) * 0.5), round(sf.origin.y + 64.0), w, 42.0);
        [g_toast_panel setFrame:frame display:YES];
        g_toast_panel.contentView.frame = NSMakeRect(0, 0, w, 42.0);
        g_toast_panel.alphaValue = 1.0;
        [g_toast_panel orderFrontRegardless];

        [g_toast_timer invalidate];
        g_toast_timer = [NSTimer scheduledTimerWithTimeInterval:(duration_sec > 0.2 ? duration_sec : 1.8)
                                                        repeats:NO
                                                          block:^(NSTimer *t) {
            (void)t;
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                ctx.duration = 0.22;
                g_toast_panel.animator.alphaValue = 0.0;
            } completionHandler:^{
                [g_toast_panel orderOut:nil];
            }];
        }];
    });
}

int32_t ss_prompt_save_dialog(const char *summary_body, int32_t is_zh, char *out_name, int32_t max_len) {
    if (!out_name || max_len <= 0) return 0;
    @autoreleasepool {
        BOOL zh = (is_zh != 0);
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = zh ? @"保存桌面会话 (Spacemux)" : @"Save Desktop Session (Spacemux)";
        alert.informativeText = summary_body ? [NSString stringWithUTF8String:summary_body] : @"";
        [alert addButtonWithTitle:zh ? @"保存" : @"Save"];
        [alert addButtonWithTitle:zh ? @"取消" : @"Cancel"];

        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 340, 28)];
        input.placeholderString = zh ? @"例如: Base、工作、开发" : @"e.g. Base, Focus, Research";
        input.font = [NSFont systemFontOfSize:14.0];
        alert.accessoryView = input;
        alert.window.initialFirstResponder = input;

        NSModalResponse resp = [alert runModal];
        if (resp != NSAlertFirstButtonReturn) return 0;
        copy_nsstring(input.stringValue, out_name, (size_t)max_len);
        return strlen(out_name) > 0 ? 1 : 0;
    }
}

// ---- Native Alfred-Inspired Obsidian Glass Launcher & Quick Reminder Bar ----
@interface SSPaletteEntry : NSObject
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *subtitle;
@property(nonatomic, copy) NSString *badge;
@property(nonatomic, assign) int32_t iconKind;
@property(nonatomic, assign) int32_t slotNum;
@property(nonatomic, assign) BOOL canDelete;
@property(nonatomic, assign) BOOL isDestructive;
@end
@implementation SSPaletteEntry
@end

@interface SSPaletteRowView : NSTableRowView
@end
@implementation SSPaletteRowView
- (BOOL)isEmphasized { return YES; }
- (void)drawSelectionInRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (!self.selected) return;
    NSRect inset = NSInsetRect(self.bounds, 8.0, 1.5);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:inset xRadius:10.0 yRadius:10.0];
    [[NSColor colorWithCalibratedWhite:1.0 alpha:0.11] setFill];
    [path fill];
}
@end

@class SSPaletteController;

@interface SSKeyPanel : NSPanel
@property(nonatomic, weak) SSPaletteController *paletteController;
@end

@interface SSPaletteController : NSObject <NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@property(nonatomic, strong) SSKeyPanel *panel;
@property(nonatomic, strong) NSVisualEffectView *rootView;
@property(nonatomic, strong) NSView *darkBacking;
@property(nonatomic, strong) NSImageView *magView;
@property(nonatomic, strong) NSView *modePill;
@property(nonatomic, strong) NSImageView *modePillIcon;
@property(nonatomic, strong) NSTextField *modePillLabel;
@property(nonatomic, strong) NSTextField *searchField;
@property(nonatomic, strong) NSView *sepTop;
@property(nonatomic, strong) NSScrollView *scrollView;
@property(nonatomic, strong) NSTableView *tableView;
@property(nonatomic, strong) NSView *sepBot;
@property(nonatomic, strong) NSTextField *footerLabel;
@property(nonatomic, strong) NSArray<SSPaletteEntry *> *items;
@property(nonatomic, assign) int32_t mode; // 0 = Normal, 1 = Reminder, 2 = Delete
@property(nonatomic, assign) CGFloat anchorTopY;
- (BOOL)handlePanelKeyDown:(NSEvent *)event;
- (void)applyLanguage:(BOOL)isZh;
- (void)relayoutPanel;
- (void)showInMode:(int32_t)mode withQuery:(NSString *)initialQuery;
@end

@implementation SSKeyPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown && _paletteController) {
        if ([_paletteController handlePanelKeyDown:event]) {
            return;
        }
    }
    [super sendEvent:event];
}
@end

@implementation SSPaletteController

static const CGFloat kPalWidth = 620.0;
static const CGFloat kPalHeaderH = 60.0;
static const CGFloat kPalRowH = 50.0;
static const CGFloat kPalRowStride = 52.0;
static const CGFloat kPalFooterH = 30.0;

- (instancetype)init {
    self = [super init];
    if (self) {
        _items = @[];
        _mode = 0;
        NSRect rect = NSMakeRect(0, 0, kPalWidth, 260);
        _panel = [[SSKeyPanel alloc] initWithContentRect:rect
                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
        _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
        _panel.paletteController = self;
        _panel.level = NSFloatingWindowLevel;
        _panel.opaque = NO;
        _panel.backgroundColor = [NSColor clearColor];
        _panel.hasShadow = YES;
        _panel.delegate = self;
        _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;

        _rootView = [[NSVisualEffectView alloc] initWithFrame:rect];
        _rootView.material = NSVisualEffectMaterialHUDWindow;
        _rootView.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        _rootView.state = NSVisualEffectStateActive;
        _rootView.wantsLayer = YES;
        _rootView.layer.cornerRadius = 16.0;
        if (@available(macOS 10.15, *)) {
            _rootView.layer.cornerCurve = kCACornerCurveContinuous;
        }
        _rootView.layer.masksToBounds = YES;
        _rootView.layer.borderWidth = 0.5;
        _rootView.layer.borderColor = [[NSColor colorWithCalibratedWhite:1.0 alpha:0.16] CGColor];

        // Neutral obsidian dark glass tint (Alfred Modern Dark style)
        _darkBacking = [[NSView alloc] initWithFrame:rect];
        _darkBacking.wantsLayer = YES;
        _darkBacking.layer.backgroundColor = [[NSColor colorWithSRGBRed:0.102 green:0.106 blue:0.118 alpha:0.86] CGColor];
        [_rootView addSubview:_darkBacking];

        _magView = [[NSImageView alloc] initWithFrame:NSMakeRect(20, 220, 20, 20)];
        if (@available(macOS 11.0, *)) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:17.0 weight:NSFontWeightMedium];
            _magView.image = [[NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
            _magView.contentTintColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.46];
        }
        [_rootView addSubview:_magView];

        _modePill = [[NSView alloc] initWithFrame:NSMakeRect(16, 216, 68, 28)];
        _modePill.wantsLayer = YES;
        _modePill.layer.cornerRadius = 7.0;
        if (@available(macOS 10.15, *)) {
            _modePill.layer.cornerCurve = kCACornerCurveContinuous;
        }
        _modePill.layer.borderWidth = 0.5;
        _modePill.hidden = YES;

        _modePillIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(8, 6, 16, 16)];
        [_modePill addSubview:_modePillIcon];

        _modePillLabel = [NSTextField labelWithString:@""];
        _modePillLabel.frame = NSMakeRect(27, 5, 52, 18);
        _modePillLabel.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
        [_modePill addSubview:_modePillLabel];
        [_rootView addSubview:_modePill];

        _searchField = [[NSTextField alloc] initWithFrame:NSMakeRect(48, 216, kPalWidth - 68, 28)];
        _searchField.bordered = NO;
        _searchField.drawsBackground = NO;
        _searchField.focusRingType = NSFocusRingTypeNone;
        _searchField.font = [NSFont systemFontOfSize:21.0 weight:NSFontWeightRegular];
        _searchField.textColor = [NSColor colorWithCalibratedWhite:0.98 alpha:1.0];
        _searchField.delegate = self;
        [_rootView addSubview:_searchField];

        _sepTop = [[NSView alloc] initWithFrame:NSMakeRect(14, 200, kPalWidth - 28, 0.5)];
        _sepTop.wantsLayer = YES;
        _sepTop.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:1.0 alpha:0.09] CGColor];
        [_rootView addSubview:_sepTop];

        _scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 34, kPalWidth, 160)];
        _scrollView.drawsBackground = NO;
        _scrollView.hasVerticalScroller = YES;
        _scrollView.autohidesScrollers = YES;

        _tableView = [[NSTableView alloc] initWithFrame:_scrollView.bounds];
        _tableView.headerView = nil;
        _tableView.backgroundColor = [NSColor clearColor];
        _tableView.rowHeight = kPalRowH;
        _tableView.intercellSpacing = NSMakeSize(0, 2);
        _tableView.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
        if (@available(macOS 11.0, *)) {
            _tableView.style = NSTableViewStylePlain;
        }
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"main"];
        col.width = kPalWidth;
        [_tableView addTableColumn:col];
        _tableView.dataSource = self;
        _tableView.delegate = self;
        _tableView.target = self;
        _tableView.doubleAction = @selector(onDoubleClick:);
        _scrollView.documentView = _tableView;
        [_rootView addSubview:_scrollView];

        _sepBot = [[NSView alloc] initWithFrame:NSMakeRect(14, kPalFooterH, kPalWidth - 28, 0.5)];
        _sepBot.wantsLayer = YES;
        _sepBot.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:1.0 alpha:0.07] CGColor];
        [_rootView addSubview:_sepBot];

        _footerLabel = [NSTextField labelWithString:@""];
        _footerLabel.frame = NSMakeRect(18, 6, kPalWidth - 36, 17);
        _footerLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
        _footerLabel.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.38];
        _footerLabel.alignment = NSTextAlignmentCenter;
        [_rootView addSubview:_footerLabel];

        _panel.contentView = _rootView;
        [self applyLanguage:(g_ui_is_zh != 0)];
    }
    return self;
}

- (void)applyHeaderAndFooterForMode:(int32_t)mode isZh:(BOOL)isZh {
    NSString *ph = @"";
    NSString *footer = @"";
    if (mode == 1) {
        // Quick Reminder Mode (Amber pill)
        _modePill.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:0.624 blue:0.039 alpha:0.18] CGColor];
        _modePill.layer.borderColor = [[NSColor colorWithSRGBRed:1.0 green:0.624 blue:0.039 alpha:0.42] CGColor];
        _modePillLabel.stringValue = isZh ? @"提醒" : @"Remind";
        _modePillLabel.textColor = [NSColor colorWithSRGBRed:1.0 green:0.72 blue:0.20 alpha:1.0];
        if (@available(macOS 11.0, *)) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightSemibold];
            _modePillIcon.image = [[NSImage imageWithSystemSymbolName:@"checklist" accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
            _modePillIcon.contentTintColor = [NSColor colorWithSRGBRed:1.0 green:0.65 blue:0.08 alpha:1.0];
        }
        ph = isZh ? @"明天下午 3 点开会 #工作" : @"Tomorrow 3pm team sync #Work";
        footer = isZh
            ? @"自然语言识别「明天9点」「30分钟后」「#列表」    \u21a9 添加提醒    Esc 取消"
            : @"Natural dates like \"tomorrow 3pm\", \"in 30m\", \"#List\"    \u21a9 Add    Esc Cancel";
    } else if (mode == 2) {
        // Delete Session Mode (Coral pill)
        _modePill.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:0.271 blue:0.227 alpha:0.18] CGColor];
        _modePill.layer.borderColor = [[NSColor colorWithSRGBRed:1.0 green:0.271 blue:0.227 alpha:0.42] CGColor];
        _modePillLabel.stringValue = isZh ? @"删除" : @"Delete";
        _modePillLabel.textColor = [NSColor colorWithSRGBRed:1.0 green:0.46 blue:0.42 alpha:1.0];
        if (@available(macOS 11.0, *)) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightSemibold];
            _modePillIcon.image = [[NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
            _modePillIcon.contentTintColor = [NSColor colorWithSRGBRed:1.0 green:0.35 blue:0.30 alpha:1.0];
        }
        ph = isZh ? @"选择或搜索要删除的桌面会话…" : @"Select session to delete…";
        footer = isZh
            ? @"\u21a9 确认删除选中会话    Esc 取消"
            : @"\u21a9 Delete Selected Session    Esc Cancel";
    } else {
        ph = isZh ? @"搜索或新建桌面会话…" : @"Search or create session…";
        footer = isZh
            ? @"\u21a9 切换    \u2318\u21a9 覆盖    \u2318\u232b 删除    \u2325\u2318R 提醒"
            : @"\u21a9 Attach    \u2318\u21a9 Overwrite    \u2318\u232b Delete    \u2325\u2318R Remind";
    }
    NSDictionary *attrs = @{
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1.0 alpha:0.36],
        NSFontAttributeName: [NSFont systemFontOfSize:20.0 weight:NSFontWeightRegular],
    };
    _searchField.placeholderAttributedString = [[NSAttributedString alloc] initWithString:ph attributes:attrs];
    _footerLabel.stringValue = footer;
}

- (void)relayoutPanel {
    NSInteger visRows = MIN((NSInteger)_items.count, 6);
    CGFloat listH = (visRows > 0) ? ((CGFloat)visRows * kPalRowStride + 10.0) : 0.0;
    BOOL showFooter = (visRows > 0 || _mode != 0);
    CGFloat footerH = showFooter ? kPalFooterH : 0.0;
    CGFloat totalH = kPalHeaderH + listH + footerH;

    NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    NSRect sf = usable_cocoa_rect_for_screen(scr);
    if (_anchorTopY <= 10.0) {
        _anchorTopY = round(sf.origin.y + sf.size.height * 0.76);
    }
    CGFloat x = _panel.isVisible ? _panel.frame.origin.x : round(sf.origin.x + (sf.size.width - kPalWidth) * 0.5);
    CGFloat y = round(_anchorTopY - totalH);

    [_panel setFrame:NSMakeRect(x, y, kPalWidth, totalH) display:YES animate:NO];
    _rootView.frame = NSMakeRect(0, 0, kPalWidth, totalH);
    _darkBacking.frame = NSMakeRect(0, 0, kPalWidth, totalH);

    if (_mode == 0) {
        _modePill.hidden = YES;
        _magView.hidden = NO;
        _magView.frame = NSMakeRect(20, totalH - 40, 20, 20);
        _searchField.frame = NSMakeRect(48, totalH - 44, kPalWidth - 68, 28);
    } else {
        _magView.hidden = YES;
        _modePill.hidden = NO;
        CGFloat pillW = g_ui_is_zh ? 66.0 : 84.0;
        _modePill.frame = NSMakeRect(16, totalH - 44, pillW, 28);
        _modePillLabel.frame = NSMakeRect(27, 5, pillW - 32, 18);
        _searchField.frame = NSMakeRect(16 + pillW + 10, totalH - 44, kPalWidth - (16 + pillW + 26), 28);
    }

    _sepTop.hidden = (listH == 0 && !showFooter);
    _sepTop.frame = NSMakeRect(14, totalH - kPalHeaderH, kPalWidth - 28, 0.5);

    _scrollView.hidden = (visRows == 0);
    _scrollView.frame = NSMakeRect(0, footerH + 4.0, kPalWidth, MAX(0.0, listH - 8.0));

    _sepBot.hidden = (!showFooter || listH == 0);
    _sepBot.frame = NSMakeRect(14, footerH, kPalWidth - 28, 0.5);

    _footerLabel.hidden = !showFooter;
    _footerLabel.frame = NSMakeRect(18, 6, kPalWidth - 36, 17);
}

- (void)applyLanguage:(BOOL)isZh {
    [self applyHeaderAndFooterForMode:_mode isZh:isZh];
    [self relayoutPanel];
    [_tableView reloadData];
}

- (void)showInMode:(int32_t)mode withQuery:(NSString *)initialQuery {
    _mode = mode;
    NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    NSRect sf = usable_cocoa_rect_for_screen(scr);
    _anchorTopY = round(sf.origin.y + sf.size.height * 0.76);

    [self applyHeaderAndFooterForMode:mode isZh:(g_ui_is_zh != 0)];
    [self relayoutPanel];

    CGFloat x = round(sf.origin.x + (sf.size.width - kPalWidth) * 0.5);
    NSRect pf = _panel.frame;
    [_panel setFrameOrigin:NSMakePoint(x, round(_anchorTopY - pf.size.height))];

    NSString *q = initialQuery ?: @"";
    _searchField.stringValue = q;
    [NSApp activateIgnoringOtherApps:YES];
    [_panel makeKeyAndOrderFront:nil];
    [_panel makeFirstResponder:_searchField];
    if (q.length > 0) {
        NSText *editor = [_panel fieldEditor:YES forObject:_searchField];
        if (editor) {
            editor.selectedRange = NSMakeRange(q.length, 0);
        }
    }
    if (_items.count > 0) {
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    }
}

- (void)showCentered {
    [self showInMode:0 withQuery:@""];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    [_panel orderOut:nil];
}

- (void)controlTextDidChange:(NSNotification *)obj {
    (void)obj;
    if (g_on_palette_query) {
        const char *q = [_searchField.stringValue UTF8String] ?: "";
        g_on_palette_query(_mode, q);
    }
}

- (BOOL)deleteSelectedRow {
    NSInteger row = _tableView.selectedRow;
    if (row < 0 || row >= (NSInteger)_items.count) return NO;
    SSPaletteEntry *entry = _items[(NSUInteger)row];
    if (!entry.canDelete) return NO;
    if (g_on_palette_delete) {
        const char *q = [_searchField.stringValue UTF8String] ?: "";
        g_on_palette_delete(_mode, (int32_t)row, q);
    }
    return YES;
}

- (void)triggerSelectedRowWithCmd:(int32_t)cmd alt:(int32_t)alt {
    NSInteger row = _tableView.selectedRow;
    if (row < 0 || row >= (NSInteger)_items.count) return;
    if (alt && [self deleteSelectedRow]) {
        return;
    }
    if (g_on_palette_select) {
        g_on_palette_select((int32_t)row, cmd, alt);
    }
}

- (BOOL)handlePanelKeyDown:(NSEvent *)event {
    BOOL hasMarked = NO;
    if ([_panel.firstResponder isKindOfClass:[NSTextView class]]) {
        hasMarked = [(NSTextView *)_panel.firstResponder hasMarkedText];
    }
    unsigned short kc = event.keyCode;
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    BOOL cmd = (mods & NSEventModifierFlagCommand) != 0;
    BOOL alt = (mods & NSEventModifierFlagOption) != 0;
    BOOL ctrl = (mods & NSEventModifierFlagControl) != 0;

    // Cmd+Backspace (0x33) or Cmd+ForwardDelete (0x75) -> Delete selected session if deletable
    if ((kc == 0x33 || kc == 0x75) && cmd && !alt && !ctrl) {
        if ([self deleteSelectedRow]) {
            return YES;
        }
    }
    // Opt+Return -> Delete selected session if deletable
    if ((kc == 0x24 || kc == 0x4C) && alt && !cmd && !ctrl) {
        if ([self deleteSelectedRow]) {
            return YES;
        }
    }
    // Cmd+Return -> Overwrite selected session
    if ((kc == 0x24 || kc == 0x4C) && cmd && !alt && !ctrl && !hasMarked) {
        [self triggerSelectedRowWithCmd:1 alt:0];
        return YES;
    }
    return NO;
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    (void)control;
    (void)textView;
    if (commandSelector == @selector(moveDown:)) {
        NSInteger next = MIN((NSInteger)_items.count - 1, _tableView.selectedRow + 1);
        if (next >= 0) {
            [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)next] byExtendingSelection:NO];
            [_tableView scrollRowToVisible:next];
        }
        return YES;
    }
    if (commandSelector == @selector(moveUp:)) {
        NSInteger prev = MAX(0, _tableView.selectedRow - 1);
        if (_items.count > 0) {
            [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)prev] byExtendingSelection:NO];
            [_tableView scrollRowToVisible:prev];
        }
        return YES;
    }
    if (commandSelector == @selector(insertNewline:) || commandSelector == @selector(insertNewlineIgnoringFieldEditor:)) {
        [self triggerSelectedRow];
        return YES;
    }
    if (commandSelector == @selector(cancelOperation:)) {
        [_panel orderOut:nil];
        return YES;
    }
    return NO;
}

- (void)onDoubleClick:(id)sender {
    (void)sender;
    [self triggerSelectedRow];
}

- (void)onDeleteRowClicked:(NSButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= (NSInteger)_items.count) return;
    if (g_on_palette_delete) {
        const char *q = [_searchField.stringValue UTF8String] ?: "";
        g_on_palette_delete(_mode, (int32_t)row, q);
    }
    [_panel makeFirstResponder:_searchField];
}

- (void)triggerSelectedRow {
    NSEventModifierFlags flags = [NSEvent modifierFlags];
    int32_t cmd = (flags & NSEventModifierFlagCommand) ? 1 : 0;
    int32_t alt = (flags & NSEventModifierFlagOption) ? 1 : 0;
    [self triggerSelectedRowWithCmd:cmd alt:alt];
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    if (_items.count > 0) {
        NSIndexSet *allRows = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, _items.count)];
        NSIndexSet *col0 = [NSIndexSet indexSetWithIndex:0];
        [_tableView reloadDataForRowIndexes:allRows columnIndexes:col0];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)_items.count;
}

- (NSTableRowView *)tableView:(NSTableView *)tableView rowViewForRow:(NSInteger)row {
    (void)tableView;
    (void)row;
    return [[SSPaletteRowView alloc] initWithFrame:NSMakeRect(0, 0, kPalWidth, kPalRowH)];
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    (void)tableColumn;
    if (row < 0 || row >= (NSInteger)_items.count) return nil;
    SSPaletteEntry *entry = _items[(NSUInteger)row];
    BOOL isSelected = (tableView.selectedRow == row);

    NSView *cell = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kPalWidth, kPalRowH)];

    // Cohesive 34x34 squircle workspace/action badge on the left
    NSView *iconBg = [[NSView alloc] initWithFrame:NSMakeRect(18, 8, 34, 34)];
    iconBg.wantsLayer = YES;
    iconBg.layer.cornerRadius = 8.5;
    if (@available(macOS 10.15, *)) {
        iconBg.layer.cornerCurve = kCACornerCurveContinuous;
    }

    NSString *sym = @"squares.below.rectangle";
    NSColor *bgColor = [NSColor colorWithSRGBRed:0.39 green:0.82 blue:1.0 alpha:(isSelected ? 0.22 : 0.13)];
    NSColor *tint = [NSColor colorWithSRGBRed:0.42 green:0.82 blue:1.0 alpha:1.0];

    switch (entry.iconKind) {
        case 0: // Session
            sym = @"squares.below.rectangle";
            break;
        case 1: // Add / Save
            sym = @"plus";
            bgColor = [NSColor colorWithSRGBRed:0.19 green:0.82 blue:0.35 alpha:(isSelected ? 0.24 : 0.14)];
            tint = [NSColor colorWithSRGBRed:0.20 green:0.84 blue:0.36 alpha:1.0];
            break;
        case 2: // Reminder
            sym = @"checkmark.circle.fill";
            bgColor = [NSColor colorWithSRGBRed:1.0 green:0.62 blue:0.04 alpha:(isSelected ? 0.26 : 0.16)];
            tint = [NSColor colorWithSRGBRed:1.0 green:0.65 blue:0.08 alpha:1.0];
            break;
        case 3: // Delete
            sym = @"trash";
            bgColor = [NSColor colorWithSRGBRed:1.0 green:0.27 blue:0.23 alpha:(isSelected ? 0.26 : 0.16)];
            tint = [NSColor colorWithSRGBRed:1.0 green:0.40 blue:0.36 alpha:1.0];
            break;
        case 4: // Settings
            sym = @"slider.horizontal.3";
            bgColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.14 : 0.08)];
            tint = [NSColor colorWithCalibratedWhite:0.88 alpha:1.0];
            break;
        case 5: // Language
            sym = @"globe";
            bgColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.14 : 0.08)];
            tint = [NSColor colorWithCalibratedWhite:0.88 alpha:1.0];
            break;
        default: // Command
            sym = @"command";
            bgColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.14 : 0.08)];
            tint = [NSColor colorWithCalibratedWhite:0.86 alpha:1.0];
            break;
    }
    iconBg.layer.backgroundColor = [bgColor CGColor];

    if (@available(macOS 11.0, *)) {
        NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(7, 7, 20, 20)];
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14.5 weight:NSFontWeightMedium];
        iv.image = [[NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        iv.contentTintColor = tint;
        [iconBg addSubview:iv];
    }
    [cell addSubview:iconBg];

    BOOL showTrashBtn = (entry.canDelete && !entry.isDestructive);
    CGFloat textW = showTrashBtn ? 420.0 : 448.0;

    NSTextField *titleLbl = [NSTextField labelWithString:entry.title ?: @""];
    titleLbl.frame = NSMakeRect(64, 25, textW, 19);
    titleLbl.font = [NSFont systemFontOfSize:14.5 weight:NSFontWeightMedium];
    titleLbl.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.99 : 0.92)];
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:titleLbl];

    NSTextField *subLbl = [NSTextField labelWithString:entry.subtitle ?: @""];
    subLbl.frame = NSMakeRect(64, 7, textW, 16);
    subLbl.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    subLbl.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.72 : 0.46)];
    subLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:subLbl];

    if (entry.badge.length > 0) {
        NSRect badgeRect = showTrashBtn ? NSMakeRect(490, 16, 76, 18) : NSMakeRect(518, 16, 82, 18);
        NSTextField *badgeLbl = [NSTextField labelWithString:entry.badge];
        badgeLbl.frame = badgeRect;
        badgeLbl.font = [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightMedium];
        badgeLbl.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.72 : 0.34)];
        badgeLbl.alignment = NSTextAlignmentRight;
        [cell addSubview:badgeLbl];
    }

    if (showTrashBtn) {
        NSButton *delBtn = [[NSButton alloc] initWithFrame:NSMakeRect(574, 12, 26, 26)];
        delBtn.bordered = NO;
        delBtn.buttonType = NSButtonTypeMomentaryChange;
        delBtn.refusesFirstResponder = YES;
        delBtn.toolTip = g_ui_is_zh ? @"删除会话 (\u2318\u232b)" : @"Delete Session (\u2318\u232b)";
        if (@available(macOS 11.0, *)) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightRegular];
            delBtn.image = [[NSImage imageWithSystemSymbolName:@"trash" accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
            delBtn.contentTintColor = isSelected
                ? [NSColor colorWithSRGBRed:1.0 green:0.45 blue:0.42 alpha:0.88]
                : [NSColor colorWithCalibratedWhite:1.0 alpha:0.24];
        } else {
            delBtn.title = @"\u2715";
        }
        delBtn.tag = row;
        delBtn.target = self;
        delBtn.action = @selector(onDeleteRowClicked:);
        [cell addSubview:delBtn];
    }

    return cell;
}

@end

static SSPaletteController *g_palette = nil;

static SSPaletteController *ensure_palette(void) {
    if (!g_palette) {
        g_palette = [[SSPaletteController alloc] init];
    }
    return g_palette;
}

void ss_set_palette_items(const CPaletteItem *items, int32_t count, int32_t preferred_row) {
    @autoreleasepool {
        NSMutableArray<SSPaletteEntry *> *arr = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
        for (int32_t i = 0; i < count; i++) {
            SSPaletteEntry *e = [[SSPaletteEntry alloc] init];
            e.title = items[i].title ? [NSString stringWithUTF8String:items[i].title] : @"";
            e.subtitle = items[i].subtitle ? [NSString stringWithUTF8String:items[i].subtitle] : @"";
            e.badge = items[i].badge ? [NSString stringWithUTF8String:items[i].badge] : @"";
            e.iconKind = items[i].icon_kind;
            e.slotNum = items[i].slot_num;
            e.canDelete = (items[i].can_delete != 0);
            e.isDestructive = (items[i].is_destructive != 0);
            [arr addObject:e];
        }
        void (^applyBlock)(void) = ^{
            SSPaletteController *p = ensure_palette();
            p.items = arr;
            [p relayoutPanel];
            [p.tableView reloadData];
            if (arr.count > 0) {
                NSInteger target = preferred_row;
                if (target < 0) target = 0;
                if (target >= (NSInteger)arr.count) target = (NSInteger)arr.count - 1;
                [p.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)target] byExtendingSelection:NO];
                [p.tableView scrollRowToVisible:target];
            }
        };
        if ([NSThread isMainThread]) {
            applyBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), applyBlock);
        }
    }
}

void ss_open_palette(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [ensure_palette() showInMode:0 withQuery:@""];
    });
}

void ss_open_palette_mode(int32_t mode, const char *initial_query) {
    NSString *q = initial_query ? [NSString stringWithUTF8String:initial_query] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        [ensure_palette() showInMode:mode withQuery:q];
    });
}

void ss_close_palette(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_palette) {
            [g_palette.panel orderOut:nil];
        }
    });
}

// ============================================================================
// Native Graphical Settings & Interactive Shortcut Recorder (Zero WebView!)
// ============================================================================
static NSString *canonical_key_from_keycode(unsigned short kc) {
    switch (kc) {
        case 0x00: return @"a"; case 0x01: return @"s"; case 0x02: return @"d";
        case 0x03: return @"f"; case 0x04: return @"h"; case 0x05: return @"g";
        case 0x06: return @"z"; case 0x07: return @"x"; case 0x08: return @"c";
        case 0x09: return @"v"; case 0x0B: return @"b"; case 0x0C: return @"q";
        case 0x0D: return @"w"; case 0x0E: return @"e"; case 0x0F: return @"r";
        case 0x10: return @"y"; case 0x11: return @"t";
        case 0x12: return @"1"; case 0x13: return @"2"; case 0x14: return @"3";
        case 0x15: return @"4"; case 0x16: return @"6"; case 0x17: return @"5";
        case 0x18: return @"="; case 0x19: return @"9"; case 0x1A: return @"7";
        case 0x1B: return @"-"; case 0x1C: return @"8"; case 0x1D: return @"0";
        case 0x1E: return @"]"; case 0x1F: return @"o"; case 0x20: return @"u";
        case 0x21: return @"["; case 0x22: return @"i"; case 0x23: return @"p";
        case 0x24: return @"return"; case 0x25: return @"l"; case 0x26: return @"j";
        case 0x27: return @"'"; case 0x28: return @"k"; case 0x29: return @";";
        case 0x2A: return @"\\"; case 0x2B: return @","; case 0x2C: return @"/";
        case 0x2D: return @"n"; case 0x2E: return @"m"; case 0x2F: return @".";
        case 0x30: return @"tab"; case 0x31: return @"space"; case 0x32: return @"`";
        case 0x33: return @"delete";
        case 0x60: return @"f5"; case 0x61: return @"f6"; case 0x62: return @"f7";
        case 0x63: return @"f3"; case 0x64: return @"f8"; case 0x65: return @"f9";
        case 0x67: return @"f11"; case 0x6D: return @"f10"; case 0x6F: return @"f12";
        case 0x76: return @"f4"; case 0x78: return @"f2"; case 0x7A: return @"f1";
        case 0x7B: return @"left"; case 0x7C: return @"right";
        case 0x7D: return @"down"; case 0x7E: return @"up";
        default: return nil;
    }
}

static NSString *pretty_combo_display(NSString *canonical) {
    NSString *emptyTitle = g_ui_is_zh ? @"点击录制" : @"Click to record";
    if (!canonical || canonical.length == 0) return emptyTitle;
    NSArray<NSString *> *parts = [canonical componentsSeparatedByString:@"+"];
    if (parts.count == 0) return emptyTitle;
    NSMutableString *out = [NSMutableString string];
    BOOL hasCtrl = NO, hasAlt = NO, hasShift = NO, hasCmd = NO;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        NSString *m = [parts[i] lowercaseString];
        if ([m isEqualToString:@"ctrl"] || [m isEqualToString:@"control"]) hasCtrl = YES;
        else if ([m isEqualToString:@"alt"] || [m isEqualToString:@"opt"] || [m isEqualToString:@"option"]) hasAlt = YES;
        else if ([m isEqualToString:@"shift"]) hasShift = YES;
        else if ([m isEqualToString:@"cmd"] || [m isEqualToString:@"command"]) hasCmd = YES;
    }
    if (hasCtrl) [out appendString:@"\u2303"];
    if (hasAlt) [out appendString:@"\u2325"];
    if (hasShift) [out appendString:@"\u21e7"];
    if (hasCmd) [out appendString:@"\u2318"];
    NSString *k = [[parts lastObject] lowercaseString];
    if ([k isEqualToString:@"left"]) [out appendString:@"\u2190"];
    else if ([k isEqualToString:@"right"]) [out appendString:@"\u2192"];
    else if ([k isEqualToString:@"up"]) [out appendString:@"\u2191"];
    else if ([k isEqualToString:@"down"]) [out appendString:@"\u2193"];
    else if ([k isEqualToString:@"return"] || [k isEqualToString:@"enter"]) [out appendString:@"\u21a9"];
    else if ([k isEqualToString:@"space"]) [out appendString:@"Space"];
    else if ([k isEqualToString:@"tab"]) [out appendString:@"\u21e5"];
    else if ([k isEqualToString:@"delete"] || [k isEqualToString:@"backspace"]) [out appendString:@"\u232b"];
    else [out appendString:[k uppercaseString]];
    return out;
}

@class SSShortcutRecorderButton;
static __weak SSShortcutRecorderButton *g_active_recorder = nil;

@interface SSShortcutRecorderButton : NSButton
@property(nonatomic, copy) NSString *canonicalCombo;
@property(nonatomic, assign) BOOL recording;
@property(nonatomic, strong) id keyMonitor;
- (void)setComboValue:(NSString *)combo;
- (void)stopRecording;
- (void)refreshLocalizedTitle;
@end

@implementation SSShortcutRecorderButton

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.bezelStyle = NSBezelStyleRounded;
        self.font = [NSFont monospacedSystemFontOfSize:12.5 weight:NSFontWeightMedium];
        self.target = self;
        self.action = @selector(toggleRecording:);
        _canonicalCombo = @"";
        self.title = pretty_combo_display(@"");
    }
    return self;
}

- (void)refreshLocalizedTitle {
    if (_recording) {
        self.title = g_ui_is_zh ? @"请按快捷键… (Esc)" : @"Press keys… (Esc)";
    } else {
        self.title = pretty_combo_display(_canonicalCombo);
    }
}

- (void)setComboValue:(NSString *)combo {
    _canonicalCombo = combo ? [combo copy] : @"";
    if (!_recording) {
        self.title = pretty_combo_display(_canonicalCombo);
    }
}

- (void)stopRecording {
    if (!_recording) return;
    _recording = NO;
    if (_keyMonitor) {
        [NSEvent removeMonitor:_keyMonitor];
        _keyMonitor = nil;
    }
    if (g_active_recorder == self) {
        g_active_recorder = nil;
        if (g_on_settings_recording) {
            g_on_settings_recording(0);
        }
    }
    self.title = pretty_combo_display(_canonicalCombo);
}

- (void)toggleRecording:(id)sender {
    (void)sender;
    if (_recording) {
        [self stopRecording];
        return;
    }
    if (g_active_recorder && g_active_recorder != self) {
        [g_active_recorder stopRecording];
    }
    _recording = YES;
    g_active_recorder = self;
    self.title = g_ui_is_zh ? @"请按快捷键… (Esc)" : @"Press keys… (Esc)";
    if (g_on_settings_recording) {
        g_on_settings_recording(1);
    }
    __weak typeof(self) weakSelf = self;
    _keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        SSShortcutRecorderButton *strong = weakSelf;
        if (!strong || !strong.recording) return event;
        unsigned short kc = event.keyCode;
        if (kc == 0x35) { // Esc cancels
            [strong stopRecording];
            return nil;
        }
        NSString *keyName = canonical_key_from_keycode(kc);
        if (!keyName) return nil;
        NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (flags & NSEventModifierFlagControl) [parts addObject:@"ctrl"];
        if (flags & NSEventModifierFlagOption)  [parts addObject:@"alt"];
        if (flags & NSEventModifierFlagShift)   [parts addObject:@"shift"];
        if (flags & NSEventModifierFlagCommand) [parts addObject:@"cmd"];
        // Require at least one modifier unless it's a function key F1..F12
        if (parts.count == 0 && ![keyName hasPrefix:@"f"]) {
            NSBeep();
            return nil;
        }
        [parts addObject:keyName];
        strong.canonicalCombo = [parts componentsJoinedByString:@"+"];
        [strong stopRecording];
        return nil;
    }];
}

@end

@interface SSFlippedView : NSView
@end
@implementation SSFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface SSSessionRowModel : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *slotBadge;
@property(nonatomic, copy) NSString *summary;
@property(nonatomic, assign) int32_t slot;
@property(nonatomic, assign) int32_t windowCount;
@end
@implementation SSSessionRowModel
@end

@interface SSQuickLaunchRowModel : NSObject
@property(nonatomic, assign) BOOL enabled;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *target;
@property(nonatomic, copy) NSString *combo;
@end
@implementation SSQuickLaunchRowModel
@end

@interface SSSettingsController : NSObject <NSWindowDelegate, NSToolbarDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTabView *tabs;
@property(nonatomic, strong) NSToolbar *toolbar;
@property(nonatomic, strong) NSToolbarItem *tbGen;
@property(nonatomic, strong) NSToolbarItem *tbSessions;
@property(nonatomic, strong) NSToolbarItem *tbKeys;
@property(nonatomic, strong) NSToolbarItem *tbQL;
@property(nonatomic, copy) NSString *configDir;

// Tabs
@property(nonatomic, strong) NSTabViewItem *tabGen;
@property(nonatomic, strong) NSTabViewItem *tabSessions;
@property(nonatomic, strong) NSTabViewItem *tabKeys;
@property(nonatomic, strong) NSTabViewItem *tabQL;

// General labels & controls
@property(nonatomic, strong) NSTextField *lblGenSec1;
@property(nonatomic, strong) NSTextField *lblLanguage;
@property(nonatomic, strong) NSPopUpButton *popLanguage;
@property(nonatomic, strong) NSButton *chkAutoLaunch;
@property(nonatomic, strong) NSButton *chkShowMenuIcon;
@property(nonatomic, strong) NSTextField *lblMenuTip;
@property(nonatomic, strong) NSTextField *lblGenSec2;
@property(nonatomic, strong) NSTextField *lblOtherApps;
@property(nonatomic, strong) NSPopUpButton *popOtherApps;
@property(nonatomic, strong) NSButton *chkCloseFinder;
@property(nonatomic, strong) NSButton *chkLockSpaces;
@property(nonatomic, strong) NSTextField *lblGenSec3;
@property(nonatomic, strong) NSButton *chkLeftOpt;
@property(nonatomic, strong) NSTextField *lblLeftOptCount;
@property(nonatomic, strong) NSPopUpButton *popLeftOptCount;
@property(nonatomic, strong) NSButton *btnOpenCfg;

// Sessions tab controls
@property(nonatomic, strong) NSTextField *lblSessHeader;
@property(nonatomic, strong) NSMutableArray<SSSessionRowModel *> *sessModels;
@property(nonatomic, strong) SSFlippedView *sessContainer;
@property(nonatomic, strong) NSButton *btnSaveNewSession;
@property(nonatomic, strong) NSTextField *lblBackupTip;

// Shortcuts labels & controls
@property(nonatomic, strong) NSTextField *lblKeyHeader;
@property(nonatomic, strong) NSTextField *lblPalette;
@property(nonatomic, strong) NSTextField *lblSave;
@property(nonatomic, strong) NSTextField *lblDelete;
@property(nonatomic, strong) NSTextField *lblReminder;
@property(nonatomic, strong) NSTextField *lblReload;
@property(nonatomic, strong) NSTextField *lblSlotMods;
@property(nonatomic, strong) SSShortcutRecorderButton *recPalette;
@property(nonatomic, strong) SSShortcutRecorderButton *recSave;
@property(nonatomic, strong) SSShortcutRecorderButton *recDelete;
@property(nonatomic, strong) SSShortcutRecorderButton *recReminder;
@property(nonatomic, strong) SSShortcutRecorderButton *recReload;
@property(nonatomic, strong) NSPopUpButton *popSlotMods;
@property(nonatomic, strong) NSButton *chkWindowSnap;
@property(nonatomic, strong) NSTextField *lblSnapLeft;
@property(nonatomic, strong) NSTextField *lblSnapRight;
@property(nonatomic, strong) NSTextField *lblSnapTop;
@property(nonatomic, strong) NSTextField *lblSnapBottom;
@property(nonatomic, strong) NSTextField *lblSnapMax;
@property(nonatomic, strong) NSTextField *lblSnapThird;
@property(nonatomic, strong) NSTextField *lblSnapTwoThirds;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapLeft;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapRight;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapTop;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapBottom;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapMax;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapThird;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapTwoThirds;
@property(nonatomic, strong) NSButton *btnReset;

// Quick Launch controls
@property(nonatomic, strong) NSTextField *lblQLHeader;
@property(nonatomic, strong) NSButton *btnAddQL;
@property(nonatomic, strong) NSMutableArray<SSQuickLaunchRowModel *> *qlModels;
@property(nonatomic, strong) SSFlippedView *qlContainer;
@property(nonatomic, strong) NSMutableArray<NSButton *> *qlCheckboxes;
@property(nonatomic, strong) NSMutableArray<NSTextField *> *qlNameFields;
@property(nonatomic, strong) NSMutableArray<NSTextField *> *qlTargetFields;
@property(nonatomic, strong) NSMutableArray<SSShortcutRecorderButton *> *qlRecorders;

// Footer buttons
@property(nonatomic, strong) NSButton *btnCancel;
@property(nonatomic, strong) NSButton *btnSave;

- (void)applyLanguage:(BOOL)isZh;
- (void)loadSessionsFromModel:(const CSettingsModel *)m;
@end

@implementation SSSettingsController

static NSButton *make_checkbox(NSString *title, NSRect frame) {
    NSButton *b = [NSButton checkboxWithTitle:title target:nil action:nil];
    b.frame = frame;
    b.font = [NSFont systemFontOfSize:13.0];
    return b;
}

static NSTextField *make_label(NSString *text, NSRect frame, BOOL bold) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.frame = frame;
    l.font = bold ? [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold] : [NSFont systemFontOfSize:12.5];
    l.textColor = bold ? [NSColor labelColor] : [NSColor secondaryLabelColor];
    return l;
}

static NSView *make_group_card(NSRect frame) {
    NSView *card = [[NSView alloc] initWithFrame:frame];
    card.wantsLayer = YES;
    card.layer.cornerRadius = 10.0;
    if (@available(macOS 10.15, *)) {
        card.layer.cornerCurve = kCACornerCurveContinuous;
    }
    card.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:0.5 alpha:0.065] CGColor];
    card.layer.borderWidth = 0.5;
    card.layer.borderColor = [[NSColor separatorColor] CGColor];
    return card;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessModels = [NSMutableArray array];
        _qlModels = [NSMutableArray array];
        _qlCheckboxes = [NSMutableArray array];
        _qlNameFields = [NSMutableArray array];
        _qlTargetFields = [NSMutableArray array];
        _qlRecorders = [NSMutableArray array];

        NSRect frame = NSMakeRect(0, 0, 624, 478);
        _window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
        _window.delegate = self;
        _window.releasedWhenClosed = NO;

        _toolbar = [[NSToolbar alloc] initWithIdentifier:@"SpacemuxSettingsToolbar"];
        _toolbar.delegate = self;
        _toolbar.displayMode = NSToolbarDisplayModeIconAndLabel;
        _toolbar.allowsUserCustomization = NO;
        _toolbar.autosavesConfiguration = NO;
        _window.toolbar = _toolbar;
        if (@available(macOS 11.0, *)) {
            _window.toolbarStyle = NSWindowToolbarStylePreference;
        }
        _toolbar.selectedItemIdentifier = @"general";

        NSView *content = _window.contentView;
        _tabs = [[NSTabView alloc] initWithFrame:NSMakeRect(16, 52, 592, 412)];
        _tabs.tabViewType = NSNoTabsNoBorder;

        // ---- Tab 1: General ----
        _tabGen = [[NSTabViewItem alloc] initWithIdentifier:@"general"];
        NSView *genView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 592, 412)];

        // Card 1: Startup, Menu Bar & Language
        [genView addSubview:make_group_card(NSMakeRect(8, 250, 576, 152))];
        _lblGenSec1 = make_label(@"", NSMakeRect(22, 374, 420, 20), YES);
        [genView addSubview:_lblGenSec1];

        _lblLanguage = make_label(@"", NSMakeRect(24, 344, 136, 20), NO);
        [genView addSubview:_lblLanguage];
        _popLanguage = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(164, 340, 160, 26) pullsDown:NO];
        [_popLanguage addItemsWithTitles:@[@"中文", @"English"]];
        _popLanguage.target = self;
        _popLanguage.action = @selector(onLanguagePopupChanged:);
        [genView addSubview:_popLanguage];

        _chkAutoLaunch = make_checkbox(@"", NSMakeRect(24, 312, 530, 22));
        _chkShowMenuIcon = make_checkbox(@"", NSMakeRect(24, 284, 530, 22));
        [genView addSubview:_chkAutoLaunch];
        [genView addSubview:_chkShowMenuIcon];
        _lblMenuTip = make_label(@"", NSMakeRect(42, 260, 530, 18), NO);
        [genView addSubview:_lblMenuTip];

        // Card 2: Session Restore Behavior
        [genView addSubview:make_group_card(NSMakeRect(8, 122, 576, 118))];
        _lblGenSec2 = make_label(@"", NSMakeRect(22, 212, 380, 20), YES);
        [genView addSubview:_lblGenSec2];
        _lblOtherApps = make_label(@"", NSMakeRect(24, 182, 224, 20), NO);
        [genView addSubview:_lblOtherApps];
        _popOtherApps = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(252, 178, 316, 26) pullsDown:NO];
        [_popOtherApps addItemsWithTitles:@[@"", @"", @""]];
        [genView addSubview:_popOtherApps];

        _chkCloseFinder = make_checkbox(@"", NSMakeRect(24, 152, 530, 22));
        _chkLockSpaces = make_checkbox(@"", NSMakeRect(24, 128, 530, 22));
        [genView addSubview:_chkCloseFinder];
        [genView addSubview:_chkLockSpaces];

        // Card 3: Left-Option Desktop Switcher
        [genView addSubview:make_group_card(NSMakeRect(8, 52, 576, 60))];
        _lblGenSec3 = make_label(@"", NSMakeRect(22, 86, 380, 20), YES);
        [genView addSubview:_lblGenSec3];
        _chkLeftOpt = make_checkbox(@"", NSMakeRect(24, 60, 366, 22));
        [genView addSubview:_chkLeftOpt];
        _lblLeftOptCount = make_label(@"", NSMakeRect(398, 60, 72, 20), NO);
        [genView addSubview:_lblLeftOptCount];
        _popLeftOptCount = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(474, 56, 84, 26) pullsDown:NO];
        for (int i = 1; i <= 9; i++) {
            [_popLeftOptCount addItemWithTitle:[NSString stringWithFormat:@"%d", i]];
        }
        [genView addSubview:_popLeftOptCount];

        _btnOpenCfg = [NSButton buttonWithTitle:@"" target:self action:@selector(onOpenConfigFolder:)];
        _btnOpenCfg.frame = NSMakeRect(8, 10, 290, 28);
        [genView addSubview:_btnOpenCfg];

        _tabGen.view = genView;
        [_tabs addTabViewItem:_tabGen];

        // ---- Tab 2: Sessions ----
        _tabSessions = [[NSTabViewItem alloc] initWithIdentifier:@"sessions"];
        NSView *sessView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 592, 412)];
        _lblSessHeader = make_label(@"", NSMakeRect(12, 380, 568, 20), YES);
        [sessView addSubview:_lblSessHeader];

        NSScrollView *sessScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(10, 48, 572, 322)];
        sessScroll.hasVerticalScroller = YES;
        sessScroll.borderType = NSBezelBorder;
        _sessContainer = [[SSFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 554, 320)];
        sessScroll.documentView = _sessContainer;
        [sessView addSubview:sessScroll];

        _btnSaveNewSession = [NSButton buttonWithTitle:@"" target:self action:@selector(onSaveNewSession:)];
        _btnSaveNewSession.frame = NSMakeRect(10, 10, 210, 28);
        [sessView addSubview:_btnSaveNewSession];

        _lblBackupTip = make_label(@"", NSMakeRect(236, 14, 344, 18), NO);
        _lblBackupTip.alignment = NSTextAlignmentRight;
        [sessView addSubview:_lblBackupTip];

        _tabSessions.view = sessView;
        [_tabs addTabViewItem:_tabSessions];

        // ---- Tab 3: Shortcuts ----
        _tabKeys = [[NSTabViewItem alloc] initWithIdentifier:@"shortcuts"];
        NSView *keyView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 592, 412)];

        // Card 1: Core Hotkeys
        [keyView addSubview:make_group_card(NSMakeRect(8, 256, 576, 146))];
        _lblKeyHeader = make_label(@"", NSMakeRect(20, 374, 550, 20), YES);
        [keyView addSubview:_lblKeyHeader];

        _recPalette = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 342, 110, 26)];
        _recSave = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 342, 110, 26)];
        _recDelete = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 308, 110, 26)];
        _recReminder = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 308, 110, 26)];
        _recReload = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 272, 110, 26)];

        _lblPalette = make_label(@"", NSMakeRect(22, 345, 148, 20), NO);
        _lblSave = make_label(@"", NSMakeRect(310, 345, 140, 20), NO);
        _lblDelete = make_label(@"", NSMakeRect(22, 311, 148, 20), NO);
        _lblReminder = make_label(@"", NSMakeRect(310, 311, 140, 20), NO);
        _lblReload = make_label(@"", NSMakeRect(22, 275, 148, 20), NO);
        _lblSlotMods = make_label(@"", NSMakeRect(310, 275, 96, 20), NO);

        [keyView addSubview:_lblPalette]; [keyView addSubview:_recPalette];
        [keyView addSubview:_lblSave]; [keyView addSubview:_recSave];
        [keyView addSubview:_lblDelete]; [keyView addSubview:_recDelete];
        [keyView addSubview:_lblReminder]; [keyView addSubview:_recReminder];
        [keyView addSubview:_lblReload]; [keyView addSubview:_recReload];
        [keyView addSubview:_lblSlotMods];

        _popSlotMods = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(408, 271, 162, 26) pullsDown:NO];
        [_popSlotMods addItemsWithTitles:@[
            @"\u2303\u2325\u2318 + 1..9",
            @"\u2303\u2325 + 1..9",
            @"\u2325\u21e7\u2318 + 1..9",
            @"\u2303\u21e7\u2318 + 1..9"
        ]];
        [keyView addSubview:_popSlotMods];

        // Card 2: Window Snapping
        [keyView addSubview:make_group_card(NSMakeRect(8, 52, 576, 194))];
        _chkWindowSnap = make_checkbox(@"", NSMakeRect(22, 214, 520, 22));
        [keyView addSubview:_chkWindowSnap];

        _recSnapLeft = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 178, 110, 26)];
        _recSnapRight = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 178, 110, 26)];
        _recSnapTop = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 144, 110, 26)];
        _recSnapBottom = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 144, 110, 26)];
        _recSnapMax = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 110, 110, 26)];
        _recSnapThird = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 110, 110, 26)];
        _recSnapTwoThirds = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 74, 110, 26)];

        _lblSnapLeft = make_label(@"", NSMakeRect(22, 181, 148, 20), NO);
        _lblSnapRight = make_label(@"", NSMakeRect(310, 181, 140, 20), NO);
        _lblSnapTop = make_label(@"", NSMakeRect(22, 147, 148, 20), NO);
        _lblSnapBottom = make_label(@"", NSMakeRect(310, 147, 140, 20), NO);
        _lblSnapMax = make_label(@"", NSMakeRect(22, 113, 148, 20), NO);
        _lblSnapThird = make_label(@"", NSMakeRect(310, 113, 140, 20), NO);
        _lblSnapTwoThirds = make_label(@"", NSMakeRect(22, 77, 148, 20), NO);

        [keyView addSubview:_lblSnapLeft]; [keyView addSubview:_recSnapLeft];
        [keyView addSubview:_lblSnapRight]; [keyView addSubview:_recSnapRight];
        [keyView addSubview:_lblSnapTop]; [keyView addSubview:_recSnapTop];
        [keyView addSubview:_lblSnapBottom]; [keyView addSubview:_recSnapBottom];
        [keyView addSubview:_lblSnapMax]; [keyView addSubview:_recSnapMax];
        [keyView addSubview:_lblSnapThird]; [keyView addSubview:_recSnapThird];
        [keyView addSubview:_lblSnapTwoThirds]; [keyView addSubview:_recSnapTwoThirds];

        _btnReset = [NSButton buttonWithTitle:@"" target:self action:@selector(onResetDefaults:)];
        _btnReset.frame = NSMakeRect(8, 10, 220, 28);
        [keyView addSubview:_btnReset];

        _tabKeys.view = keyView;
        [_tabs addTabViewItem:_tabKeys];

        // ---- Tab 4: Quick Launch ----
        _tabQL = [[NSTabViewItem alloc] initWithIdentifier:@"quicklaunch"];
        NSView *qlView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 592, 412)];
        _lblQLHeader = make_label(@"", NSMakeRect(12, 380, 568, 20), YES);
        [qlView addSubview:_lblQLHeader];

        NSScrollView *qlScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(10, 48, 572, 322)];
        qlScroll.hasVerticalScroller = YES;
        qlScroll.borderType = NSBezelBorder;
        _qlContainer = [[SSFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 554, 320)];
        qlScroll.documentView = _qlContainer;
        [qlView addSubview:qlScroll];

        _btnAddQL = [NSButton buttonWithTitle:@"" target:self action:@selector(onAddQuickLaunch:)];
        _btnAddQL.frame = NSMakeRect(10, 10, 230, 28);
        [qlView addSubview:_btnAddQL];

        _tabQL.view = qlView;
        [_tabs addTabViewItem:_tabQL];

        [content addSubview:_tabs];

        // Footer Save / Cancel
        _btnCancel = [NSButton buttonWithTitle:@"" target:self action:@selector(onCancel:)];
        _btnCancel.frame = NSMakeRect(410, 12, 86, 30);
        _btnCancel.keyEquivalent = @"\033";
        [content addSubview:_btnCancel];

        _btnSave = [NSButton buttonWithTitle:@"" target:self action:@selector(onSave:)];
        _btnSave.frame = NSMakeRect(502, 12, 106, 30);
        _btnSave.keyEquivalent = @"\r";
        [content addSubview:_btnSave];

        [self applyLanguage:(g_ui_is_zh != 0)];
    }
    return self;
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar {
    (void)toolbar;
    return @[@"general", @"sessions", @"shortcuts", @"quicklaunch"];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar {
    (void)toolbar;
    return @[@"general", @"sessions", @"shortcuts", @"quicklaunch"];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarSelectableItemIdentifiers:(NSToolbar *)toolbar {
    (void)toolbar;
    return @[@"general", @"sessions", @"shortcuts", @"quicklaunch"];
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar itemForItemIdentifier:(NSToolbarItemIdentifier)ident willBeInsertedIntoToolbar:(BOOL)flag {
    (void)toolbar;
    (void)flag;
    BOOL isZh = (g_ui_is_zh != 0);
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:ident];
    item.target = self;
    item.action = @selector(onSelectToolbarTab:);
    NSString *sym = @"gearshape";
    if ([ident isEqualToString:@"general"]) {
        item.label = isZh ? @"通用" : @"General";
        sym = @"gearshape";
        _tbGen = item;
    } else if ([ident isEqualToString:@"sessions"]) {
        item.label = isZh ? @"会话管理" : @"Sessions";
        sym = @"squares.below.rectangle";
        _tbSessions = item;
    } else if ([ident isEqualToString:@"shortcuts"]) {
        item.label = isZh ? @"快捷键" : @"Shortcuts";
        sym = @"command";
        _tbKeys = item;
    } else if ([ident isEqualToString:@"quicklaunch"]) {
        item.label = isZh ? @"快捷启动" : @"Quick Launch";
        sym = @"bolt";
        _tbQL = item;
    }
    if (@available(macOS 11.0, *)) {
        item.image = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:item.label];
    }
    return item;
}

- (void)onSelectToolbarTab:(NSToolbarItem *)sender {
    [_tabs selectTabViewItemWithIdentifier:sender.itemIdentifier];
}

- (void)applyLanguage:(BOOL)isZh {
    _window.title = isZh ? @"Spacemux 设置" : @"Spacemux Settings";

    _tabGen.label = isZh ? @"通用" : @"General";
    _tabSessions.label = isZh ? @"会话管理" : @"Sessions";
    _tabKeys.label = isZh ? @"快捷键" : @"Shortcuts";
    _tabQL.label = isZh ? @"快捷启动" : @"Quick Launch";
    if (_tbGen) _tbGen.label = _tabGen.label;
    if (_tbSessions) _tbSessions.label = _tabSessions.label;
    if (_tbKeys) _tbKeys.label = _tabKeys.label;
    if (_tbQL) _tbQL.label = _tabQL.label;

    _lblGenSec1.stringValue = isZh ? @"启动、菜单栏与语言" : @"Startup, Menu Bar & Language";
    _lblLanguage.stringValue = isZh ? @"界面语言:" : @"Interface Language:";
    [_popLanguage selectItemAtIndex:(isZh ? 0 : 1)];
    _chkAutoLaunch.title = isZh ? @"登录 macOS 时自动启动 Spacemux" : @"Launch Spacemux automatically at login";
    _chkShowMenuIcon.title = isZh ? @"在顶部菜单栏显示 Spacemux 图标" : @"Show Spacemux icon in macOS Menu Bar";
    _lblMenuTip.stringValue = isZh
        ? @"提示：隐藏图标后，随时重新打开 Spacemux.app 即可唤出此设置窗口。"
        : @"Tip: If hidden, reopen Spacemux.app anytime to open this Settings window.";

    _lblGenSec2.stringValue = isZh ? @"会话恢复行为" : @"Session Restore Behavior";
    _lblOtherApps.stringValue = isZh ? @"未在目标会话中的其他应用:" : @"Other running apps not in session:";
    NSInteger oaIdx = _popOtherApps.indexOfSelectedItem;
    if (oaIdx < 0 || oaIdx > 2) oaIdx = 0;
    [_popOtherApps removeAllItems];
    [_popOtherApps addItemsWithTitles:isZh
        ? @[@"自动退出（释放内存，桌面最干净）", @"后台隐藏（保留未保存文档）", @"保持不动"]
        : @[@"Quit unused apps (frees RAM)", @"Hide unused apps in background", @"Leave untouched"]];
    [_popOtherApps selectItemAtIndex:oaIdx];

    _chkCloseFinder.title = isZh
        ? @"切换桌面会话时自动关闭多余的访达 (Finder) 窗口"
        : @"Close stray Finder windows when switching sessions";
    _chkLockSpaces.title = isZh
        ? @"锁定桌面空间顺序（禁止 macOS 自动重排桌面 1..9）"
        : @"Lock Mission Control Space order (prevent MRU shuffling)";

    _lblGenSec3.stringValue = isZh ? @"左 Option 极速切换桌面" : @"Left-Option Space Switcher";
    _chkLeftOpt.title = isZh
        ? @"启用 左 Option + 1..N 秒切桌面（不占用右 Option）"
        : @"Enable Left Option + 1..N Space switch (Right untouched)";
    _lblLeftOptCount.stringValue = isZh ? @"桌面数量:" : @"Spaces:";
    _btnOpenCfg.title = isZh ? @"打开配置目录 (~/.config/spacemux)" : @"Open Config Folder (~/.config/spacemux)";

    // Sessions tab
    _lblSessHeader.stringValue = isZh
        ? @"已保存的桌面会话（点击「切换」恢复布局，点击「删除」移除快照）"
        : @"Saved Desktop Sessions (click Attach to restore, or Delete to remove)";
    _btnSaveNewSession.title = isZh ? @"+ 保存当前桌面会话…" : @"+ Save Current Desktop…";
    _lblBackupTip.stringValue = isZh
        ? @"自动备份: ~/.config/spacemux/backups/"
        : @"Auto-backups: ~/.config/spacemux/backups/";

    // Shortcuts tab
    _lblKeyHeader.stringValue = isZh
        ? @"核心会话与提醒快捷键（点击按钮即可录制）"
        : @"Core Session & Reminder Hotkeys (click button to record)";
    _lblPalette.stringValue = isZh ? @"会话面板:" : @"Session Palette:";
    _lblSave.stringValue = isZh ? @"保存会话:" : @"Save Session:";
    _lblDelete.stringValue = isZh ? @"删除会话:" : @"Delete Session:";
    _lblReminder.stringValue = isZh ? @"快速提醒:" : @"Quick Reminder:";
    _lblReload.stringValue = isZh ? @"重载配置:" : @"Reload Config:";
    _lblSlotMods.stringValue = isZh ? @"槽位修饰键:" : @"Slot 1..9 Mods:";
    _chkWindowSnap.title = isZh ? @"启用内置 0ms 窗口分屏热键" : @"Enable Built-in 0ms Window Snapping";
    _lblSnapLeft.stringValue = isZh ? @"左半屏:" : @"Left Half:";
    _lblSnapRight.stringValue = isZh ? @"右半屏:" : @"Right Half:";
    _lblSnapTop.stringValue = isZh ? @"上半屏:" : @"Top Half:";
    _lblSnapBottom.stringValue = isZh ? @"下半屏:" : @"Bottom Half:";
    _lblSnapMax.stringValue = isZh ? @"最大化:" : @"Maximize:";
    _lblSnapThird.stringValue = isZh ? @"循环 1/3:" : @"Cycle 1/3:";
    _lblSnapTwoThirds.stringValue = isZh ? @"循环 2/3:" : @"Cycle 2/3:";
    _btnReset.title = isZh ? @"恢复默认快捷键" : @"Reset Default Shortcuts";

    NSArray<SSShortcutRecorderButton *> *allRecs = @[
        _recPalette, _recSave, _recDelete, _recReminder, _recReload,
        _recSnapLeft, _recSnapRight, _recSnapTop, _recSnapBottom,
        _recSnapMax, _recSnapThird, _recSnapTwoThirds
    ];
    for (SSShortcutRecorderButton *r in allRecs) {
        [r refreshLocalizedTitle];
    }

    // Quick Launch tab
    _lblQLHeader.stringValue = isZh
        ? @"自定义应用 / 文件夹 / 网址热键（如 ⌥⌘W 打开下载目录，⌘L 打开应用库）"
        : @"Custom App / Folder / URL Hotkeys (e.g. \u2325\u2318W Finder, \u2318L App Library)";
    _btnAddQL.title = isZh ? @"+ 添加应用 / 文件夹快捷键" : @"+ Add App / Folder Shortcut";

    _btnCancel.title = isZh ? @"取消" : @"Cancel";
    _btnSave.title = isZh ? @"保存并应用" : @"Save & Apply";

    [self rebuildSessionRows];
    [self syncQuickLaunchInputsToModels];
    [self rebuildQuickLaunchRows];
}

- (void)onLanguagePopupChanged:(id)sender {
    (void)sender;
    BOOL isZh = (_popLanguage.indexOfSelectedItem == 0);
    g_ui_is_zh = isZh ? 1 : 0;
    [self applyLanguage:isZh];
    if (g_on_language_change) {
        g_on_language_change(isZh ? 0 : 1);
    }
}

- (void)rebuildSessionRows {
    for (NSView *sub in [_sessContainer.subviews copy]) {
        [sub removeFromSuperview];
    }
    BOOL isZh = (g_ui_is_zh != 0);

    if (_sessModels.count == 0) {
        _sessContainer.frame = NSMakeRect(0, 0, 546, 310);
        NSTextField *empty = [NSTextField labelWithString:isZh
            ? @"暂无已保存的会话。按 ⌃⌥⌘S 或点击下方按钮即可保存当前桌面。"
            : @"No saved sessions yet. Press \u2303\u2325\u2318S or click below to save your desktop."];
        empty.frame = NSMakeRect(20, 136, 506, 24);
        empty.alignment = NSTextAlignmentCenter;
        empty.font = [NSFont systemFontOfSize:13.0];
        empty.textColor = [NSColor secondaryLabelColor];
        [_sessContainer addSubview:empty];
        return;
    }

    CGFloat rowH = 56.0;
    CGFloat totalH = MAX(310.0, (CGFloat)_sessModels.count * rowH + 14.0);
    _sessContainer.frame = NSMakeRect(0, 0, 546, totalH);

    for (NSUInteger i = 0; i < _sessModels.count; i++) {
        SSSessionRowModel *m = _sessModels[i];
        CGFloat y = 8.0 + (CGFloat)i * rowH;

        NSView *card = [[NSView alloc] initWithFrame:NSMakeRect(8, y, 530, 48)];
        card.wantsLayer = YES;
        card.layer.cornerRadius = 8.0;
        card.layer.backgroundColor = [[NSColor colorWithCalibratedWhite:0.5 alpha:0.08] CGColor];
        card.layer.borderWidth = 1.0;
        card.layer.borderColor = [[NSColor separatorColor] CGColor];

        NSTextField *nameLbl = [NSTextField labelWithString:m.name ?: @""];
        nameLbl.frame = NSMakeRect(12, 24, 210, 18);
        nameLbl.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
        nameLbl.textColor = [NSColor labelColor];
        nameLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [card addSubview:nameLbl];

        NSString *badgeText = m.slotBadge.length > 0 ? m.slotBadge : (isZh ? @"未分配槽位" : @"No slot");
        NSTextField *slotLbl = [NSTextField labelWithString:badgeText];
        slotLbl.frame = NSMakeRect(228, 24, 140, 18);
        slotLbl.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        slotLbl.textColor = [NSColor secondaryLabelColor];
        [card addSubview:slotLbl];

        NSTextField *sumLbl = [NSTextField labelWithString:m.summary ?: @""];
        sumLbl.frame = NSMakeRect(12, 6, 366, 16);
        sumLbl.font = [NSFont systemFontOfSize:11.5];
        sumLbl.textColor = [NSColor secondaryLabelColor];
        sumLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [card addSubview:sumLbl];

        NSButton *attachBtn = [NSButton buttonWithTitle:isZh ? @"切换" : @"Attach" target:self action:@selector(onAttachSessionRow:)];
        attachBtn.frame = NSMakeRect(386, 10, 66, 28);
        attachBtn.tag = (NSInteger)i;
        [card addSubview:attachBtn];

        NSButton *delBtn = [NSButton buttonWithTitle:isZh ? @"删除" : @"Delete" target:self action:@selector(onDeleteSessionRow:)];
        delBtn.frame = NSMakeRect(456, 10, 66, 28);
        if (@available(macOS 11.0, *)) {
            delBtn.contentTintColor = [NSColor systemRedColor];
        }
        delBtn.tag = (NSInteger)i;
        [card addSubview:delBtn];

        [_sessContainer addSubview:card];
    }
}

- (void)onAttachSessionRow:(NSButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)_sessModels.count) return;
    NSString *name = _sessModels[(NSUInteger)idx].name;
    if (g_on_session_action && name.length > 0) {
        g_on_session_action(0, [name UTF8String]);
    }
}

- (void)onDeleteSessionRow:(NSButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)_sessModels.count) return;
    NSString *name = _sessModels[(NSUInteger)idx].name;
    if (g_on_session_action && name.length > 0) {
        g_on_session_action(1, [name UTF8String]);
    }
}

- (void)onSaveNewSession:(id)sender {
    (void)sender;
    if (g_on_session_action) {
        g_on_session_action(2, "");
    }
}

- (void)loadSessionsFromModel:(const CSettingsModel *)m {
    if (!m) return;
    [_sessModels removeAllObjects];
    int32_t sc = m->session_count;
    if (sc > 64) sc = 64;
    for (int32_t i = 0; i < sc; i++) {
        SSSessionRowModel *rm = [[SSSessionRowModel alloc] init];
        rm.name = [NSString stringWithUTF8String:m->sessions[i].name];
        rm.slotBadge = [NSString stringWithUTF8String:m->sessions[i].slot_badge];
        rm.summary = [NSString stringWithUTF8String:m->sessions[i].summary];
        rm.slot = m->sessions[i].slot;
        rm.windowCount = m->sessions[i].window_count;
        [_sessModels addObject:rm];
    }
    [self rebuildSessionRows];
}

- (void)syncQuickLaunchInputsToModels {
    NSUInteger n = MIN(_qlModels.count, _qlCheckboxes.count);
    for (NSUInteger i = 0; i < n; i++) {
        _qlModels[i].enabled = (_qlCheckboxes[i].state == NSControlStateValueOn);
        _qlModels[i].name = _qlNameFields[i].stringValue ?: @"";
        _qlModels[i].target = _qlTargetFields[i].stringValue ?: @"";
        _qlModels[i].combo = _qlRecorders[i].canonicalCombo ?: @"";
    }
}

- (void)rebuildQuickLaunchRows {
    for (NSView *sub in [_qlContainer.subviews copy]) {
        [sub removeFromSuperview];
    }
    [_qlCheckboxes removeAllObjects];
    [_qlNameFields removeAllObjects];
    [_qlTargetFields removeAllObjects];
    [_qlRecorders removeAllObjects];

    BOOL isZh = (g_ui_is_zh != 0);
    CGFloat rowH = 38.0;
    CGFloat totalH = MAX(314.0, (CGFloat)_qlModels.count * rowH + 12.0);
    _qlContainer.frame = NSMakeRect(0, 0, 546, totalH);

    for (NSUInteger i = 0; i < _qlModels.count; i++) {
        SSQuickLaunchRowModel *m = _qlModels[i];
        CGFloat y = 6.0 + (CGFloat)i * rowH;

        NSButton *chk = [NSButton checkboxWithTitle:@"" target:nil action:nil];
        chk.frame = NSMakeRect(8, y + 7, 20, 22);
        chk.state = m.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        [_qlContainer addSubview:chk];
        [_qlCheckboxes addObject:chk];

        NSTextField *nameF = [[NSTextField alloc] initWithFrame:NSMakeRect(30, y + 6, 104, 24)];
        nameF.stringValue = m.name ?: @"";
        nameF.placeholderString = isZh ? @"名称" : @"Label";
        nameF.font = [NSFont systemFontOfSize:12.0];
        [_qlContainer addSubview:nameF];
        [_qlNameFields addObject:nameF];

        NSTextField *targetF = [[NSTextField alloc] initWithFrame:NSMakeRect(138, y + 6, 190, 24)];
        targetF.stringValue = m.target ?: @"";
        targetF.placeholderString = isZh ? @"/Applications/... 或 ~/Downloads" : @"/Applications/... or ~/Downloads";
        targetF.font = [NSFont systemFontOfSize:11.5];
        [_qlContainer addSubview:targetF];
        [_qlTargetFields addObject:targetF];

        NSButton *pickBtn = [NSButton buttonWithTitle:@"…" target:self action:@selector(onPickTarget:)];
        pickBtn.frame = NSMakeRect(332, y + 5, 32, 26);
        pickBtn.tag = (NSInteger)i;
        [_qlContainer addSubview:pickBtn];

        SSShortcutRecorderButton *rec = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(368, y + 5, 114, 26)];
        [rec setComboValue:m.combo];
        [_qlContainer addSubview:rec];
        [_qlRecorders addObject:rec];

        NSButton *delBtn = [NSButton buttonWithTitle:isZh ? @"删除" : @"Delete" target:self action:@selector(onRemoveQuickLaunch:)];
        delBtn.frame = NSMakeRect(486, y + 5, 54, 26);
        if (@available(macOS 11.0, *)) {
            delBtn.contentTintColor = [NSColor systemRedColor];
        }
        delBtn.tag = (NSInteger)i;
        [_qlContainer addSubview:delBtn];
    }
}

- (void)loadFromModel:(const CSettingsModel *)m {
    if (!m) return;
    g_ui_is_zh = (m->language == 0) ? 1 : 0;
    _configDir = [NSString stringWithUTF8String:m->config_dir];
    _chkAutoLaunch.state = m->auto_launch ? NSControlStateValueOn : NSControlStateValueOff;
    _chkShowMenuIcon.state = m->show_menu_icon ? NSControlStateValueOn : NSControlStateValueOff;
    _chkCloseFinder.state = m->close_finder_on_restore ? NSControlStateValueOn : NSControlStateValueOff;
    _chkLockSpaces.state = m->lock_space_order ? NSControlStateValueOn : NSControlStateValueOff;
    [_popOtherApps selectItemAtIndex:(m->other_apps_mode >= 0 && m->other_apps_mode <= 2) ? m->other_apps_mode : 0];
    _chkLeftOpt.state = m->enable_left_opt_space_switch ? NSControlStateValueOn : NSControlStateValueOff;
    int cnt = m->left_opt_space_count;
    if (cnt < 1) cnt = 1;
    if (cnt > 9) cnt = 9;
    [_popLeftOptCount selectItemAtIndex:(cnt - 1)];

    [_recPalette setComboValue:[NSString stringWithUTF8String:m->palette_combo]];
    [_recSave setComboValue:[NSString stringWithUTF8String:m->save_combo]];
    [_recDelete setComboValue:[NSString stringWithUTF8String:m->delete_combo]];
    [_recReminder setComboValue:[NSString stringWithUTF8String:m->reminder_combo]];
    [_recReload setComboValue:[NSString stringWithUTF8String:m->reload_combo]];

    NSString *lm = [[NSString stringWithUTF8String:m->layout_mods] lowercaseString];
    if ([lm isEqualToString:@"ctrl+alt"]) [_popSlotMods selectItemAtIndex:1];
    else if ([lm isEqualToString:@"alt+shift+cmd"]) [_popSlotMods selectItemAtIndex:2];
    else if ([lm isEqualToString:@"ctrl+shift+cmd"]) [_popSlotMods selectItemAtIndex:3];
    else [_popSlotMods selectItemAtIndex:0];

    _chkWindowSnap.state = m->enable_window_snap ? NSControlStateValueOn : NSControlStateValueOff;
    [_recSnapLeft setComboValue:[NSString stringWithUTF8String:m->snap_left]];
    [_recSnapRight setComboValue:[NSString stringWithUTF8String:m->snap_right]];
    [_recSnapTop setComboValue:[NSString stringWithUTF8String:m->snap_top]];
    [_recSnapBottom setComboValue:[NSString stringWithUTF8String:m->snap_bottom]];
    [_recSnapMax setComboValue:[NSString stringWithUTF8String:m->snap_max]];
    [_recSnapThird setComboValue:[NSString stringWithUTF8String:m->snap_third]];
    [_recSnapTwoThirds setComboValue:[NSString stringWithUTF8String:m->snap_two_thirds]];

    [_qlModels removeAllObjects];
    int32_t qc = m->quick_launch_count;
    if (qc > 16) qc = 16;
    for (int32_t i = 0; i < qc; i++) {
        SSQuickLaunchRowModel *rm = [[SSQuickLaunchRowModel alloc] init];
        rm.enabled = m->quick_launch[i].enabled != 0;
        rm.name = [NSString stringWithUTF8String:m->quick_launch[i].name];
        rm.target = [NSString stringWithUTF8String:m->quick_launch[i].target];
        rm.combo = [NSString stringWithUTF8String:m->quick_launch[i].combo];
        [_qlModels addObject:rm];
    }
    [self loadSessionsFromModel:m];
    [self applyLanguage:(g_ui_is_zh != 0)];
}

- (void)showCenteredWithModel:(const CSettingsModel *)m {
    [self loadFromModel:m];
    [_window center];
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
}

- (void)onOpenConfigFolder:(id)sender {
    (void)sender;
    if (_configDir.length > 0) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:_configDir]];
    }
}

- (void)onResetDefaults:(id)sender {
    (void)sender;
    [_recPalette setComboValue:@"ctrl+alt+cmd+w"];
    [_recSave setComboValue:@"ctrl+alt+cmd+s"];
    [_recDelete setComboValue:@"ctrl+alt+cmd+d"];
    [_recReminder setComboValue:@"alt+cmd+r"];
    [_recReload setComboValue:@"ctrl+alt+cmd+r"];
    [_popSlotMods selectItemAtIndex:0];
    [_recSnapLeft setComboValue:@"alt+cmd+left"];
    [_recSnapRight setComboValue:@"alt+cmd+right"];
    [_recSnapTop setComboValue:@"alt+cmd+up"];
    [_recSnapBottom setComboValue:@"alt+cmd+down"];
    [_recSnapMax setComboValue:@"alt+cmd+return"];
    [_recSnapThird setComboValue:@"ctrl+cmd+t"];
    [_recSnapTwoThirds setComboValue:@"ctrl+cmd+y"];
}

- (void)onAddQuickLaunch:(id)sender {
    (void)sender;
    [self syncQuickLaunchInputsToModels];
    if (_qlModels.count >= 16) {
        NSBeep();
        return;
    }
    SSQuickLaunchRowModel *rm = [[SSQuickLaunchRowModel alloc] init];
    rm.enabled = YES;
    rm.name = g_ui_is_zh ? @"新应用" : @"New App";
    rm.target = @"/Applications/";
    rm.combo = @"";
    [_qlModels addObject:rm];
    [self rebuildQuickLaunchRows];
}

- (void)onRemoveQuickLaunch:(NSButton *)sender {
    [self syncQuickLaunchInputsToModels];
    NSInteger idx = sender.tag;
    if (idx >= 0 && idx < (NSInteger)_qlModels.count) {
        [_qlModels removeObjectAtIndex:(NSUInteger)idx];
        [self rebuildQuickLaunchRows];
    }
}

- (void)onPickTarget:(NSButton *)sender {
    [self syncQuickLaunchInputsToModels];
    NSInteger idx = sender.tag;
    if (idx < 0 || idx >= (NSInteger)_qlModels.count) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.treatsFilePackagesAsDirectories = NO;
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        NSString *p = panel.URL.path ?: @"";
        _qlModels[(NSUInteger)idx].target = p;
        NSString *base = [[p lastPathComponent] stringByDeletingPathExtension];
        NSString *curName = _qlModels[(NSUInteger)idx].name;
        if (base.length > 0 && ([curName isEqualToString:@"New App"] || [curName isEqualToString:@"新应用"] || curName.length == 0)) {
            _qlModels[(NSUInteger)idx].name = base;
        }
        [self rebuildQuickLaunchRows];
    }
}

- (void)onCancel:(id)sender {
    (void)sender;
    if (g_active_recorder) [g_active_recorder stopRecording];
    [_window orderOut:nil];
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (g_active_recorder) [g_active_recorder stopRecording];
}

- (void)onSave:(id)sender {
    (void)sender;
    if (g_active_recorder) [g_active_recorder stopRecording];
    [self syncQuickLaunchInputsToModels];

    CSettingsModel out;
    memset(&out, 0, sizeof(CSettingsModel));
    out.language = (_popLanguage.indexOfSelectedItem == 0) ? 0 : 1;
    out.auto_launch = (_chkAutoLaunch.state == NSControlStateValueOn) ? 1 : 0;
    out.show_menu_icon = (_chkShowMenuIcon.state == NSControlStateValueOn) ? 1 : 0;
    out.other_apps_mode = (int32_t)_popOtherApps.indexOfSelectedItem;
    out.close_finder_on_restore = (_chkCloseFinder.state == NSControlStateValueOn) ? 1 : 0;
    out.lock_space_order = (_chkLockSpaces.state == NSControlStateValueOn) ? 1 : 0;
    out.enable_left_opt_space_switch = (_chkLeftOpt.state == NSControlStateValueOn) ? 1 : 0;
    out.left_opt_space_count = (int32_t)(_popLeftOptCount.indexOfSelectedItem + 1);
    out.enable_window_snap = (_chkWindowSnap.state == NSControlStateValueOn) ? 1 : 0;

    NSArray<NSString *> *slotOpts = @[@"ctrl+alt+cmd", @"ctrl+alt", @"alt+shift+cmd", @"ctrl+shift+cmd"];
    NSInteger sIdx = _popSlotMods.indexOfSelectedItem;
    NSString *lm = (sIdx >= 0 && sIdx < (NSInteger)slotOpts.count) ? slotOpts[(NSUInteger)sIdx] : @"ctrl+alt+cmd";
    copy_nsstring(lm, out.layout_mods, sizeof(out.layout_mods));

    copy_nsstring(_recPalette.canonicalCombo, out.palette_combo, sizeof(out.palette_combo));
    copy_nsstring(_recSave.canonicalCombo, out.save_combo, sizeof(out.save_combo));
    copy_nsstring(_recDelete.canonicalCombo, out.delete_combo, sizeof(out.delete_combo));
    copy_nsstring(_recReminder.canonicalCombo, out.reminder_combo, sizeof(out.reminder_combo));
    copy_nsstring(_recReload.canonicalCombo, out.reload_combo, sizeof(out.reload_combo));

    copy_nsstring(_recSnapLeft.canonicalCombo, out.snap_left, sizeof(out.snap_left));
    copy_nsstring(_recSnapRight.canonicalCombo, out.snap_right, sizeof(out.snap_right));
    copy_nsstring(_recSnapTop.canonicalCombo, out.snap_top, sizeof(out.snap_top));
    copy_nsstring(_recSnapBottom.canonicalCombo, out.snap_bottom, sizeof(out.snap_bottom));
    copy_nsstring(_recSnapMax.canonicalCombo, out.snap_max, sizeof(out.snap_max));
    copy_nsstring(_recSnapThird.canonicalCombo, out.snap_third, sizeof(out.snap_third));
    copy_nsstring(_recSnapTwoThirds.canonicalCombo, out.snap_two_thirds, sizeof(out.snap_two_thirds));

    int32_t written = 0;
    for (SSQuickLaunchRowModel *rm in _qlModels) {
        if (written >= 16) break;
        if (rm.target.length == 0) continue;
        copy_nsstring(rm.name.length > 0 ? rm.name : @"App", out.quick_launch[written].name, sizeof(out.quick_launch[written].name));
        copy_nsstring(rm.target, out.quick_launch[written].target, sizeof(out.quick_launch[written].target));
        copy_nsstring(rm.combo ?: @"", out.quick_launch[written].combo, sizeof(out.quick_launch[written].combo));
        out.quick_launch[written].enabled = rm.enabled ? 1 : 0;
        written++;
    }
    out.quick_launch_count = written;

    if (g_on_settings_save) {
        g_on_settings_save(&out);
    }
    [_window orderOut:nil];
}

@end

static SSSettingsController *g_settings = nil;

void ss_set_ui_language(int32_t is_zh) {
    g_ui_is_zh = is_zh ? 1 : 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_palette) {
            [g_palette applyLanguage:(g_ui_is_zh != 0)];
        }
        if (g_settings) {
            [g_settings applyLanguage:(g_ui_is_zh != 0)];
        }
    });
}

void ss_open_settings(const CSettingsModel *model) {
    if (!model) return;
    CSettingsModel copy = *model;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_settings) {
            g_settings = [[SSSettingsController alloc] init];
        }
        [g_settings showCenteredWithModel:&copy];
    });
}

void ss_refresh_settings_sessions(const CSettingsModel *model) {
    if (!model) return;
    CSettingsModel copy = *model;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_settings) {
            [g_settings loadSessionsFromModel:&copy];
        }
    });
}

// ============================================================================
// Status Bar Menu + URL Scheme + Reopen Safety Net + App Lifecycle
// ============================================================================
@interface SSAppDelegate : NSObject <NSApplicationDelegate>
@property(nonatomic, strong) NSStatusItem *statusItem;
@end

@implementation SSAppDelegate

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    (void)application;
    for (NSURL *u in urls) {
        const char *s = [u.absoluteString UTF8String];
        if (s && g_on_url) {
            g_on_url(s);
        }
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    // Reopening Spacemux.app while hidden in background opens Settings so users are never locked out!
    if (g_on_menu) {
        g_on_menu(4, 0);
    }
    return YES;
}

- (void)onMenuItem:(NSMenuItem *)sender {
    int32_t tag = (int32_t)sender.tag;
    if (tag >= 2000) {
        if (g_on_menu) g_on_menu(200, tag - 2000);
    } else if (tag >= 1000) {
        if (g_on_menu) g_on_menu(100, tag - 1000);
    } else if (g_on_menu) {
        g_on_menu(tag, 0);
    }
}

@end

static SSAppDelegate *g_app_delegate = nil;

void ss_set_menu_icon_visible(int32_t visible) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_delegate) return;
        if (visible) {
            if (!g_app_delegate.statusItem) {
                g_app_delegate.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
                if (@available(macOS 11.0, *)) {
                    NSImage *img = [NSImage imageWithSystemSymbolName:@"rectangle.split.2x1" accessibilityDescription:@"Spacemux"];
                    img.template = YES;
                    g_app_delegate.statusItem.button.image = img;
                } else {
                    g_app_delegate.statusItem.button.title = @"SM";
                }
            }
        } else {
            if (g_app_delegate.statusItem) {
                [[NSStatusBar systemStatusBar] removeStatusItem:g_app_delegate.statusItem];
                g_app_delegate.statusItem = nil;
            }
        }
    });
}

static NSImage *menu_sf_icon(NSString *symbolName) {
    if (@available(macOS 11.0, *)) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:13.0 weight:NSFontWeightRegular];
        NSImage *img = [[NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        img.template = YES;
        return img;
    }
    return nil;
}

void ss_update_menu_state(
    int32_t is_zh,
    int32_t auto_launch,
    const char *const *names,
    const int32_t *slots,
    int32_t count
) {
    g_ui_is_zh = is_zh ? 1 : 0;
    BOOL zh = (is_zh != 0);
    NSMutableArray<NSString *> *nameList = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
    NSMutableArray<NSNumber *> *slotList = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
    for (int32_t i = 0; i < count; i++) {
        [nameList addObject:(names && names[i]) ? [NSString stringWithUTF8String:names[i]] : @"Session"];
        [slotList addObject:@(slots ? slots[i] : 0)];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_delegate || !g_app_delegate.statusItem) return;
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Spacemux"];

        // 1. Primary Quick Entries (Level 1)
        NSMenuItem *pal = [[NSMenuItem alloc] initWithTitle:(zh ? @"打开搜索面板…" : @"Search Sessions…") action:@selector(onMenuItem:) keyEquivalent:@"w"];
        pal.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        pal.image = menu_sf_icon(@"magnifyingglass");
        pal.target = g_app_delegate;
        pal.tag = 1;
        [menu addItem:pal];

        NSMenuItem *rem = [[NSMenuItem alloc] initWithTitle:(zh ? @"快速添加提醒…" : @"Quick Reminder…") action:@selector(onMenuItem:) keyEquivalent:@"r"];
        rem.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
        rem.image = menu_sf_icon(@"checklist");
        rem.target = g_app_delegate;
        rem.tag = 2;
        [menu addItem:rem];

        [menu addItem:[NSMenuItem separatorItem]];

        // 2. Sessions Submenu (Level 2)
        NSString *sessTitle = zh
            ? (nameList.count > 0 ? [NSString stringWithFormat:@"桌面会话 (%lu)", (unsigned long)nameList.count] : @"桌面会话")
            : (nameList.count > 0 ? [NSString stringWithFormat:@"Sessions (%lu)", (unsigned long)nameList.count] : @"Sessions");
        NSMenuItem *sessParent = [[NSMenuItem alloc] initWithTitle:sessTitle action:nil keyEquivalent:@""];
        sessParent.image = menu_sf_icon(@"squares.below.rectangle");
        NSMenu *sessSub = [[NSMenu alloc] initWithTitle:sessTitle];

        if (nameList.count == 0) {
            NSMenuItem *emptyIt = [[NSMenuItem alloc] initWithTitle:(zh ? @"暂无已保存会话" : @"No Saved Sessions") action:nil keyEquivalent:@""];
            emptyIt.enabled = NO;
            [sessSub addItem:emptyIt];
        } else {
            for (NSUInteger i = 0; i < nameList.count; i++) {
                int32_t sl = [slotList[i] intValue];
                NSString *ke = (sl >= 1 && sl <= 9) ? [NSString stringWithFormat:@"%d", sl] : @"";
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:nameList[i] action:@selector(onMenuItem:) keyEquivalent:ke];
                if (ke.length > 0) {
                    it.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
                }
                it.image = menu_sf_icon(@"macwindow");
                it.target = g_app_delegate;
                it.tag = (NSInteger)(1000 + i);
                [sessSub addItem:it];
            }
        }

        [sessSub addItem:[NSMenuItem separatorItem]];

        NSMenuItem *sav = [[NSMenuItem alloc] initWithTitle:(zh ? @"保存当前桌面…" : @"Save Current Desktop…") action:@selector(onMenuItem:) keyEquivalent:@"s"];
        sav.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        sav.image = menu_sf_icon(@"plus.square.on.square");
        sav.target = g_app_delegate;
        sav.tag = 3;
        [sessSub addItem:sav];

        if (nameList.count > 0) {
            NSMenuItem *delParent = [[NSMenuItem alloc] initWithTitle:(zh ? @"删除会话" : @"Delete Session") action:nil keyEquivalent:@""];
            delParent.image = menu_sf_icon(@"trash");
            NSMenu *delSub = [[NSMenu alloc] initWithTitle:delParent.title];
            for (NSUInteger i = 0; i < nameList.count; i++) {
                NSMenuItem *dit = [[NSMenuItem alloc] initWithTitle:nameList[i] action:@selector(onMenuItem:) keyEquivalent:@""];
                dit.target = g_app_delegate;
                dit.tag = (NSInteger)(2000 + i);
                [delSub addItem:dit];
            }
            [delSub addItem:[NSMenuItem separatorItem]];
            NSMenuItem *openDel = [[NSMenuItem alloc] initWithTitle:(zh ? @"打开删除面板…" : @"Open Delete Palette…") action:@selector(onMenuItem:) keyEquivalent:@"d"];
            openDel.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
            openDel.target = g_app_delegate;
            openDel.tag = 12;
            [delSub addItem:openDel];

            delParent.submenu = delSub;
            [sessSub addItem:delParent];
        }
        sessParent.submenu = sessSub;
        [menu addItem:sessParent];

        // 3. Preferences Submenu (Level 2)
        NSMenuItem *prefParent = [[NSMenuItem alloc] initWithTitle:(zh ? @"偏好设置" : @"Preferences") action:nil keyEquivalent:@""];
        prefParent.image = menu_sf_icon(@"gearshape");
        NSMenu *prefSub = [[NSMenu alloc] initWithTitle:prefParent.title];

        NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:(zh ? @"设置与快捷键…" : @"Settings & Shortcuts…") action:@selector(onMenuItem:) keyEquivalent:@","];
        settings.image = menu_sf_icon(@"slider.horizontal.3");
        settings.target = g_app_delegate;
        settings.tag = 4;
        [prefSub addItem:settings];

        [prefSub addItem:[NSMenuItem separatorItem]];

        NSMenuItem *login = [[NSMenuItem alloc] initWithTitle:(zh ? @"开机自动启动" : @"Launch at Login") action:@selector(onMenuItem:) keyEquivalent:@""];
        login.state = auto_launch ? NSControlStateValueOn : NSControlStateValueOff;
        login.target = g_app_delegate;
        login.tag = 5;
        [prefSub addItem:login];

        NSMenuItem *langParent = [[NSMenuItem alloc] initWithTitle:(zh ? @"界面语言" : @"Language") action:nil keyEquivalent:@""];
        langParent.image = menu_sf_icon(@"globe");
        NSMenu *langSub = [[NSMenu alloc] initWithTitle:langParent.title];
        NSMenuItem *langZh = [[NSMenuItem alloc] initWithTitle:@"中文" action:@selector(onMenuItem:) keyEquivalent:@""];
        langZh.state = zh ? NSControlStateValueOn : NSControlStateValueOff;
        langZh.target = g_app_delegate;
        langZh.tag = 8;
        [langSub addItem:langZh];
        NSMenuItem *langEn = [[NSMenuItem alloc] initWithTitle:@"English" action:@selector(onMenuItem:) keyEquivalent:@""];
        langEn.state = !zh ? NSControlStateValueOn : NSControlStateValueOff;
        langEn.target = g_app_delegate;
        langEn.tag = 9;
        [langSub addItem:langEn];
        langParent.submenu = langSub;
        [prefSub addItem:langParent];

        NSMenuItem *reloadItem = [[NSMenuItem alloc] initWithTitle:(zh ? @"重新加载配置" : @"Reload Configuration") action:@selector(onMenuItem:) keyEquivalent:@"r"];
        reloadItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        reloadItem.image = menu_sf_icon(@"arrow.clockwise");
        reloadItem.target = g_app_delegate;
        reloadItem.tag = 10;
        [prefSub addItem:reloadItem];

        NSMenuItem *editCfg = [[NSMenuItem alloc] initWithTitle:(zh ? @"编辑配置文件…" : @"Edit config.toml…") action:@selector(onMenuItem:) keyEquivalent:@""];
        editCfg.image = menu_sf_icon(@"doc.text");
        editCfg.target = g_app_delegate;
        editCfg.tag = 11;
        [prefSub addItem:editCfg];

        [prefSub addItem:[NSMenuItem separatorItem]];

        NSMenuItem *hideIcon = [[NSMenuItem alloc] initWithTitle:(zh ? @"隐藏菜单栏图标" : @"Hide Menu Bar Icon") action:@selector(onMenuItem:) keyEquivalent:@""];
        hideIcon.image = menu_sf_icon(@"eye.slash");
        hideIcon.target = g_app_delegate;
        hideIcon.tag = 6;
        [prefSub addItem:hideIcon];

        prefParent.submenu = prefSub;
        [menu addItem:prefParent];

        [menu addItem:[NSMenuItem separatorItem]];

        // 4. Quit (Level 1)
        NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:(zh ? @"退出 Spacemux" : @"Quit Spacemux") action:@selector(onMenuItem:) keyEquivalent:@"q"];
        quit.target = g_app_delegate;
        quit.tag = 7;
        [menu addItem:quit];

        g_app_delegate.statusItem.menu = menu;
    });
}

void ss_open_file_in_editor(const char *path) {
    if (!path) return;
    @autoreleasepool {
        NSString *p = [NSString stringWithUTF8String:path];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:p]];
    }
}

void ss_run_app(
    HotkeyCallback on_hotkey,
    LeftOptCallback on_left_opt,
    PaletteQueryCallback on_palette_query,
    PaletteSelectCallback on_palette_select,
    PaletteDeleteCallback on_palette_delete,
    UrlActionCallback on_url,
    MenuActionCallback on_menu,
    SettingsSaveCallback on_settings_save,
    SettingsRecordingCallback on_settings_recording,
    SessionActionCallback on_session_action,
    LanguageChangeCallback on_language_change
) {
    @autoreleasepool {
        g_on_hotkey = on_hotkey;
        g_on_left_opt = on_left_opt;
        g_on_palette_query = on_palette_query;
        g_on_palette_select = on_palette_select;
        g_on_palette_delete = on_palette_delete;
        g_on_url = on_url;
        g_on_menu = on_menu;
        g_on_settings_save = on_settings_save;
        g_on_settings_recording = on_settings_recording;
        g_on_session_action = on_session_action;
        g_on_language_change = on_language_change;

        NSApplication *app = [NSApplication sharedApplication];
        // LSUIElement / Accessory policy: 0 Dock icons, 0 Cmd+Tab clutter!
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        g_app_delegate = [[SSAppDelegate alloc] init];
        app.delegate = g_app_delegate;

        [app run];
    }
}

void ss_quit_app(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
}
