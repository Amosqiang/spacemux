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

typedef void (*BridgedPerformFn)(id operation);
typedef void (*LegacyMoveFn)(int cid, CFArrayRef window_list, uint64_t sid);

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

            CGRect vis = cocoa_to_cg_rect(scr.visibleFrame, primary_h);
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

static NSDictionary<NSNumber *, NSString *> *ax_standard_windows_for_pid(pid_t pid, NSMutableSet<NSNumber *> *std_set) {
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
            }
        }
    }
    CFRelease(ax_app);
    return titles;
}

int32_t ss_list_all_windows(CWindowInfo *out_buf, int32_t max_count) {
    if (!out_buf || max_count <= 0) return 0;
    @autoreleasepool {
        int cid = get_cid();
        BOOL ax_trusted = AXIsProcessTrusted();

        NSMutableSet<NSNumber *> *active_spaces = [NSMutableSet set];
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
        for (NSDictionary *d in managed) {
            NSNumber *cs = d[@"Current Space"][@"id64"];
            if (cs) [active_spaces addObject:cs];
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

        CFArrayRef cg_list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
        if (!cg_list) return 0;
        NSArray *wins = CFBridgingRelease(cg_list);

        int32_t written = 0;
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
            if (bounds.size.width <= 50.0 || bounds.size.height <= 50.0) continue;

            uint64_t sid = primary_space_for_window(wid);
            if (sid == 0) continue;

            int32_t is_std_on_cur = 1;
            NSString *win_title = w[(__bridge NSString *)kCGWindowName] ?: @"";

            if (ax_trusted && [active_spaces containsObject:@(sid)]) {
                NSMutableSet<NSNumber *> *std_set = std_cache[@(pid)];
                NSDictionary<NSNumber *, NSString *> *t_map = titles_cache[@(pid)];
                if (!std_set) {
                    std_set = [NSMutableSet set];
                    t_map = ax_standard_windows_for_pid(pid, std_set);
                    std_cache[@(pid)] = std_set;
                    titles_cache[@(pid)] = t_map;
                }
                is_std_on_cur = [std_set containsObject:@(wid)] ? 1 : 0;
                if (t_map[@(wid)]) win_title = t_map[@(wid)];
            }

            CWindowInfo *dst = &out_buf[written];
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

            copy_nsstring(app.localizedName ?: @"", dst->app_name, sizeof(dst->app_name));
            copy_nsstring(app.bundleIdentifier ?: @"", dst->bundle_id, sizeof(dst->bundle_id));
            copy_nsstring(app.bundleURL.path ?: @"", dst->app_path, sizeof(dst->app_path));
            copy_nsstring(win_title, dst->title, sizeof(dst->title));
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

int32_t ss_focus_space(uint64_t space_id, int32_t space_index_1based, int32_t timeout_ms) {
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
                    CFRelease(disp_uuid);
                    return 1;
                }
            }
        }

        // Fast path 2: Mission Control AX Spaces bar press (works on macOS 14..27 including WindowManager)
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
        double limit = timeout_ms > 0 ? (double)timeout_ms : 800.0;
        while (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) != space_id) {
            if ((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t1) / 1e6 >= limit) break;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.015, true);
        }

        BOOL ok = (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id);
        CFRelease(disp_uuid);
        return ok ? 1 : 0;
    }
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
        CGRect best_vis = cocoa_to_cg_rect(screens[0].visibleFrame, primary_h);
        CGPoint center = CGPointMake(pt.x + sz.width * 0.5, pt.y + sz.height * 0.5);
        for (NSScreen *s in screens) {
            CGRect full = cocoa_to_cg_rect(s.frame, primary_h);
            if (CGRectContainsPoint(full, center)) {
                best_vis = cocoa_to_cg_rect(s.visibleFrame, primary_h);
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

    AXUIElementRef ax_win = copy_ax_window_by_id(pid, win_id);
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
    AXUIElementRef ax_win = copy_ax_window_by_id(pid, win_id);
    if (!ax_win) return 0;
    AXError err = AXUIElementSetAttributeValue(ax_win, CFSTR("AXFullScreen"), fullscreen ? kCFBooleanTrue : kCFBooleanFalse);
    CFRelease(ax_win);
    return err == kAXErrorSuccess ? 1 : 0;
}

int32_t ss_focus_window(int32_t pid, uint32_t win_id) {
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app) {
            [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        }
        AXUIElementRef ax_win = copy_ax_window_by_id(pid, win_id);
        if (!ax_win) return 0;
        AXUIElementPerformAction(ax_win, kAXRaiseAction);
        AXUIElementSetAttributeValue(ax_win, kAXMainAttribute, kCFBooleanTrue);
        CFRelease(ax_win);
        return 1;
    }
}

int32_t ss_close_window(int32_t pid, uint32_t win_id) {
    AXUIElementRef ax_win = copy_ax_window_by_id(pid, win_id);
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

int32_t ss_close_all_finder_windows(void) {
    @autoreleasepool {
        NSArray<NSRunningApplication *> *finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
        if (finders.count == 0) return 0;
        AXUIElementRef ax_finder = AXUIElementCreateApplication(finders[0].processIdentifier);
        if (!ax_finder) return 0;

        int32_t closed = 0;
        CFTypeRef wins_ref = NULL;
        if (AXUIElementCopyAttributeValue(ax_finder, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
            NSArray *wins = CFBridgingRelease(wins_ref);
            for (id item in wins) {
                AXUIElementRef w = (__bridge AXUIElementRef)item;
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

int32_t ss_launch_or_unhide_app(const char *bundle_id, const char *app_path) {
    @autoreleasepool {
        NSString *bid = bundle_id ? [NSString stringWithUTF8String:bundle_id] : @"";
        NSString *path = app_path ? [NSString stringWithUTF8String:app_path] : @"";

        if (bid.length > 0) {
            NSArray<NSRunningApplication *> *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
            if (running.count > 0) {
                NSRunningApplication *app = running[0];
                if (app.isHidden) [app unhide];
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
static UrlActionCallback g_on_url = NULL;
static MenuActionCallback g_on_menu = NULL;
static SettingsSaveCallback g_on_settings_save = NULL;
static SettingsRecordingCallback g_on_settings_recording = NULL;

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
            g_toast_panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 460, 52)
                                                       styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
            g_toast_panel.level = NSStatusWindowLevel;
            g_toast_panel.opaque = NO;
            g_toast_panel.backgroundColor = [NSColor clearColor];
            g_toast_panel.hasShadow = YES;
            g_toast_panel.ignoresMouseEvents = YES;
            g_toast_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorTransient;

            NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 460, 52)];
            vev.material = NSVisualEffectMaterialHUDWindow;
            vev.state = NSVisualEffectStateActive;
            vev.wantsLayer = YES;
            vev.layer.cornerRadius = 26.0;
            vev.layer.masksToBounds = YES;

            g_toast_label = [NSTextField labelWithString:@""];
            g_toast_label.font = [NSFont systemFontOfSize:15.5 weight:NSFontWeightSemibold];
            g_toast_label.textColor = [NSColor labelColor];
            g_toast_label.alignment = NSTextAlignmentCenter;
            g_toast_label.translatesAutoresizingMaskIntoConstraints = NO;

            [vev addSubview:g_toast_label];
            [NSLayoutConstraint activateConstraints:@[
                [g_toast_label.centerXAnchor constraintEqualToAnchor:vev.centerXAnchor],
                [g_toast_label.centerYAnchor constraintEqualToAnchor:vev.centerYAnchor],
                [g_toast_label.leadingAnchor constraintGreaterThanOrEqualToAnchor:vev.leadingAnchor constant:24],
                [g_toast_label.trailingAnchor constraintLessThanOrEqualToAnchor:vev.trailingAnchor constant:-24],
            ]];
            g_toast_panel.contentView = vev;
        }

        g_toast_label.stringValue = msg;
        [g_toast_label sizeToFit];
        CGFloat w = MIN(720.0, MAX(280.0, g_toast_label.frame.size.width + 56.0));
        NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
        NSRect sf = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        NSRect frame = NSMakeRect(sf.origin.x + (sf.size.width - w) * 0.5, sf.origin.y + 84.0, w, 50.0);
        [g_toast_panel setFrame:frame display:YES];
        g_toast_panel.contentView.frame = NSMakeRect(0, 0, w, 50.0);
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

int32_t ss_prompt_save_dialog(const char *summary_body, char *out_name, int32_t max_len) {
    if (!out_name || max_len <= 0) return 0;
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Save Desktop Session (Spacemux)";
        alert.informativeText = summary_body ? [NSString stringWithUTF8String:summary_body] : @"";
        [alert addButtonWithTitle:@"Save"];
        [alert addButtonWithTitle:@"Cancel"];

        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 340, 28)];
        input.placeholderString = @"e.g. Base, Focus, Research";
        input.font = [NSFont systemFontOfSize:14.0];
        alert.accessoryView = input;
        alert.window.initialFirstResponder = input;

        NSModalResponse resp = [alert runModal];
        if (resp != NSAlertFirstButtonReturn) return 0;
        copy_nsstring(input.stringValue, out_name, (size_t)max_len);
        return strlen(out_name) > 0 ? 1 : 0;
    }
}

// ---- Native Frosted Glass Command Palette ----
@interface SSPaletteEntry : NSObject
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *subtitle;
@property(nonatomic, copy) NSString *badge;
@property(nonatomic, copy) NSString *appPath;
@end
@implementation SSPaletteEntry
@end

@interface SSKeyPanel : NSPanel
@end
@implementation SSKeyPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

@interface SSPaletteController : NSObject <NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@property(nonatomic, strong) SSKeyPanel *panel;
@property(nonatomic, strong) NSTextField *searchField;
@property(nonatomic, strong) NSTableView *tableView;
@property(nonatomic, strong) NSArray<SSPaletteEntry *> *items;
@end

@implementation SSPaletteController

- (instancetype)init {
    self = [super init];
    if (self) {
        _items = @[];
        NSRect rect = NSMakeRect(0, 0, 680, 430);
        _panel = [[SSKeyPanel alloc] initWithContentRect:rect
                                               styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
        _panel.level = NSFloatingWindowLevel;
        _panel.opaque = NO;
        _panel.backgroundColor = [NSColor clearColor];
        _panel.hasShadow = YES;
        _panel.delegate = self;
        _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;

        NSVisualEffectView *root = [[NSVisualEffectView alloc] initWithFrame:rect];
        root.material = NSVisualEffectMaterialPopover;
        root.state = NSVisualEffectStateActive;
        root.wantsLayer = YES;
        root.layer.cornerRadius = 20.0;
        root.layer.masksToBounds = YES;
        root.layer.borderWidth = 1.0;
        root.layer.borderColor = [[NSColor separatorColor] CGColor];

        NSImageView *magView = [[NSImageView alloc] initWithFrame:NSMakeRect(22, 374, 24, 24)];
        if (@available(macOS 11.0, *)) {
            magView.image = [NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:nil];
            magView.contentTintColor = [NSColor secondaryLabelColor];
        }
        [root addSubview:magView];

        _searchField = [[NSTextField alloc] initWithFrame:NSMakeRect(56, 368, 600, 34)];
        _searchField.bordered = NO;
        _searchField.drawsBackground = NO;
        _searchField.focusRingType = NSFocusRingTypeNone;
        _searchField.font = [NSFont systemFontOfSize:21.0 weight:NSFontWeightMedium];
        _searchField.placeholderString = @"Search session, 'save <name>', or 'r <reminder>'…";
        _searchField.delegate = self;
        [root addSubview:_searchField];

        NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(0, 356, 680, 1)];
        sep.boxType = NSBoxSeparator;
        [root addSubview:sep];

        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(10, 42, 660, 306)];
        scroll.drawsBackground = NO;
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;

        _tableView = [[NSTableView alloc] initWithFrame:scroll.bounds];
        _tableView.headerView = nil;
        _tableView.backgroundColor = [NSColor clearColor];
        _tableView.rowHeight = 56.0;
        _tableView.intercellSpacing = NSMakeSize(0, 4);
        if (@available(macOS 11.0, *)) {
            _tableView.style = NSTableViewStyleInset;
        }
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"main"];
        col.width = 640;
        [_tableView addTableColumn:col];
        _tableView.dataSource = self;
        _tableView.delegate = self;
        _tableView.target = self;
        _tableView.doubleAction = @selector(onDoubleClick:);
        scroll.documentView = _tableView;
        [root addSubview:scroll];

        NSTextField *footer = [NSTextField labelWithString:@"\u21a9 Switch     \u2318\u21a9 Overwrite     \u2325\u21a9 Delete     Esc Close"];
        footer.frame = NSMakeRect(24, 11, 632, 20);
        footer.font = [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightMedium];
        footer.textColor = [NSColor secondaryLabelColor];
        footer.alignment = NSTextAlignmentCenter;
        [root addSubview:footer];

        _panel.contentView = root;
    }
    return self;
}

- (void)showCenteredWithQuery:(NSString *)initialQuery {
    NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    NSRect sf = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    NSRect pf = _panel.frame;
    CGFloat x = sf.origin.x + (sf.size.width - pf.size.width) * 0.5;
    CGFloat y = sf.origin.y + sf.size.height * 0.58 - pf.size.height * 0.5;
    [_panel setFrameOrigin:NSMakePoint(x, y)];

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
    [self showCenteredWithQuery:@""];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    [_panel orderOut:nil];
}

- (void)controlTextDidChange:(NSNotification *)obj {
    (void)obj;
    if (g_on_palette_query) {
        const char *q = [_searchField.stringValue UTF8String] ?: "";
        g_on_palette_query(q);
    }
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
    if (commandSelector == @selector(insertNewline:)) {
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

- (void)triggerSelectedRow {
    NSInteger row = _tableView.selectedRow;
    if (row < 0 || row >= (NSInteger)_items.count) return;
    NSEventModifierFlags flags = [NSEvent modifierFlags];
    int32_t cmd = (flags & NSEventModifierFlagCommand) ? 1 : 0;
    int32_t alt = (flags & NSEventModifierFlagOption) ? 1 : 0;
    if (g_on_palette_select) {
        g_on_palette_select((int32_t)row, cmd, alt);
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)_items.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    (void)tableView;
    (void)tableColumn;
    if (row < 0 || row >= (NSInteger)_items.count) return nil;
    SSPaletteEntry *entry = _items[(NSUInteger)row];

    NSView *cell = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 56)];

    NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(12, 10, 36, 36)];
    if (entry.appPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:entry.appPath]) {
        iconView.image = [[NSWorkspace sharedWorkspace] iconForFile:entry.appPath];
    } else if (@available(macOS 11.0, *)) {
        NSString *sym = @"rectangle.3.group";
        if ([entry.title hasPrefix:@"+ Reminder"] || [entry.title hasPrefix:@"Add to Apple Reminders"]) {
            sym = @"checklist";
        } else if ([entry.title hasPrefix:@"+"]) {
            sym = @"plus.square.on.square";
        } else if ([entry.title hasPrefix:@"Settings"]) {
            sym = @"gearshape";
        }
        iconView.image = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil];
        iconView.contentTintColor = [NSColor controlAccentColor];
    }
    [cell addSubview:iconView];

    NSTextField *titleLbl = [NSTextField labelWithString:entry.title ?: @""];
    titleLbl.frame = NSMakeRect(60, 28, 450, 20);
    titleLbl.font = [NSFont systemFontOfSize:15.0 weight:NSFontWeightSemibold];
    titleLbl.textColor = [NSColor labelColor];
    titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:titleLbl];

    NSTextField *subLbl = [NSTextField labelWithString:entry.subtitle ?: @""];
    subLbl.frame = NSMakeRect(60, 7, 460, 17);
    subLbl.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    subLbl.textColor = [NSColor secondaryLabelColor];
    subLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:subLbl];

    NSTextField *badgeLbl = [NSTextField labelWithString:entry.badge ?: @""];
    badgeLbl.frame = NSMakeRect(526, 17, 94, 22);
    badgeLbl.font = [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightBold];
    badgeLbl.textColor = [NSColor secondaryLabelColor];
    badgeLbl.alignment = NSTextAlignmentRight;
    [cell addSubview:badgeLbl];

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

void ss_set_palette_items(const CPaletteItem *items, int32_t count) {
    @autoreleasepool {
        SSPaletteController *p = ensure_palette();
        NSMutableArray<SSPaletteEntry *> *arr = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
        for (int32_t i = 0; i < count; i++) {
            SSPaletteEntry *e = [[SSPaletteEntry alloc] init];
            e.title = items[i].title ? [NSString stringWithUTF8String:items[i].title] : @"";
            e.subtitle = items[i].subtitle ? [NSString stringWithUTF8String:items[i].subtitle] : @"";
            e.badge = items[i].badge ? [NSString stringWithUTF8String:items[i].badge] : @"";
            e.appPath = items[i].app_path ? [NSString stringWithUTF8String:items[i].app_path] : @"";
            [arr addObject:e];
        }
        p.items = arr;
        [p.tableView reloadData];
        if (arr.count > 0) {
            [p.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        }
    }
}

void ss_open_palette(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [ensure_palette() showCentered];
    });
}

void ss_open_palette_with_query(const char *initial_query) {
    NSString *q = initial_query ? [NSString stringWithUTF8String:initial_query] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        [ensure_palette() showCenteredWithQuery:q];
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
    if (!canonical || canonical.length == 0) return @"Click to record";
    NSArray<NSString *> *parts = [canonical componentsSeparatedByString:@"+"];
    if (parts.count == 0) return @"Click to record";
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
        self.title = @"Click to record";
    }
    return self;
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
    self.title = @"Press keys… (Esc)";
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

@interface SSQuickLaunchRowModel : NSObject
@property(nonatomic, assign) BOOL enabled;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *target;
@property(nonatomic, copy) NSString *combo;
@end
@implementation SSQuickLaunchRowModel
@end

@interface SSSettingsController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, copy) NSString *configDir;

// General controls
@property(nonatomic, strong) NSButton *chkAutoLaunch;
@property(nonatomic, strong) NSButton *chkShowMenuIcon;
@property(nonatomic, strong) NSButton *chkCloseFinder;
@property(nonatomic, strong) NSButton *chkLockSpaces;
@property(nonatomic, strong) NSPopUpButton *popOtherApps;
@property(nonatomic, strong) NSButton *chkLeftOpt;
@property(nonatomic, strong) NSPopUpButton *popLeftOptCount;

// Shortcuts controls
@property(nonatomic, strong) SSShortcutRecorderButton *recPalette;
@property(nonatomic, strong) SSShortcutRecorderButton *recSave;
@property(nonatomic, strong) SSShortcutRecorderButton *recReminder;
@property(nonatomic, strong) SSShortcutRecorderButton *recReload;
@property(nonatomic, strong) NSPopUpButton *popSlotMods;
@property(nonatomic, strong) NSButton *chkWindowSnap;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapLeft;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapRight;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapTop;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapBottom;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapMax;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapThird;
@property(nonatomic, strong) SSShortcutRecorderButton *recSnapTwoThirds;

// Quick Launch controls
@property(nonatomic, strong) NSMutableArray<SSQuickLaunchRowModel *> *qlModels;
@property(nonatomic, strong) NSView *qlContainer;
@property(nonatomic, strong) NSMutableArray<NSButton *> *qlCheckboxes;
@property(nonatomic, strong) NSMutableArray<NSTextField *> *qlNameFields;
@property(nonatomic, strong) NSMutableArray<NSTextField *> *qlTargetFields;
@property(nonatomic, strong) NSMutableArray<SSShortcutRecorderButton *> *qlRecorders;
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

- (instancetype)init {
    self = [super init];
    if (self) {
        _qlModels = [NSMutableArray array];
        _qlCheckboxes = [NSMutableArray array];
        _qlNameFields = [NSMutableArray array];
        _qlTargetFields = [NSMutableArray array];
        _qlRecorders = [NSMutableArray array];

        NSRect frame = NSMakeRect(0, 0, 640, 520);
        _window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
        _window.title = @"Spacemux Settings & Shortcuts";
        _window.delegate = self;
        _window.releasedWhenClosed = NO;

        NSView *content = _window.contentView;
        NSTabView *tabs = [[NSTabView alloc] initWithFrame:NSMakeRect(16, 56, 608, 450)];

        // ---- Tab 1: General ----
        NSTabViewItem *tabGen = [[NSTabViewItem alloc] initWithIdentifier:@"general"];
        tabGen.label = @"General 通用";
        NSView *genView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 588, 405)];

        [genView addSubview:make_label(@"Startup & Menu Bar", NSMakeRect(20, 368, 300, 20), YES)];
        _chkAutoLaunch = make_checkbox(@"Launch Spacemux automatically at login (开机自动启动)", NSMakeRect(24, 338, 520, 22));
        _chkShowMenuIcon = make_checkbox(@"Show Spacemux icon in macOS Menu Bar (显示顶部菜单栏图标)", NSMakeRect(24, 310, 520, 22));
        [genView addSubview:_chkAutoLaunch];
        [genView addSubview:_chkShowMenuIcon];
        [genView addSubview:make_label(@"Tip: If hidden, reopen Spacemux.app anytime to open Settings and re-enable the icon.", NSMakeRect(42, 288, 520, 18), NO)];

        [genView addSubview:make_label(@"Session Restore Behavior", NSMakeRect(20, 248, 300, 20), YES)];
        [genView addSubview:make_label(@"Other running apps not in target session:", NSMakeRect(24, 218, 270, 20), NO)];
        _popOtherApps = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(298, 214, 250, 26) pullsDown:NO];
        [_popOtherApps addItemsWithTitles:@[
            @"Quit unused apps (退出释放内存)",
            @"Hide unused apps (后台隐藏)",
            @"Keep untouched (保持不动)"
        ]];
        [genView addSubview:_popOtherApps];

        _chkCloseFinder = make_checkbox(@"Close stray Finder windows when switching sessions (切换时关闭多余 Finder)", NSMakeRect(24, 182, 540, 22));
        _chkLockSpaces = make_checkbox(@"Lock macOS Mission Control Space order (禁止系统自动重排桌面顺序)", NSMakeRect(24, 154, 540, 22));
        [genView addSubview:_chkCloseFinder];
        [genView addSubview:_chkLockSpaces];

        [genView addSubview:make_label(@"Left-Option Desktop Switcher", NSMakeRect(20, 114, 340, 20), YES)];
        _chkLeftOpt = make_checkbox(@"Enable Left Option + 1..N instant Space switching (仅拦截左 Option)", NSMakeRect(24, 84, 540, 22));
        [genView addSubview:_chkLeftOpt];
        [genView addSubview:make_label(@"Desktop count (左 Option + 1..N 数量):", NSMakeRect(42, 54, 260, 20), NO)];
        _popLeftOptCount = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(306, 50, 90, 26) pullsDown:NO];
        for (int i = 1; i <= 9; i++) {
            [_popLeftOptCount addItemWithTitle:[NSString stringWithFormat:@"%d", i]];
        }
        [genView addSubview:_popLeftOptCount];

        NSButton *btnOpenCfg = [NSButton buttonWithTitle:@"Open Config Folder (~/.config/spacemux)" target:self action:@selector(onOpenConfigFolder:)];
        btnOpenCfg.frame = NSMakeRect(20, 12, 280, 28);
        [genView addSubview:btnOpenCfg];

        tabGen.view = genView;
        [tabs addTabViewItem:tabGen];

        // ---- Tab 2: Shortcuts ----
        NSTabViewItem *tabKeys = [[NSTabViewItem alloc] initWithIdentifier:@"shortcuts"];
        tabKeys.label = @"Shortcuts 快捷键";
        NSView *keyView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 588, 405)];

        [keyView addSubview:make_label(@"Core Session & Reminder Hotkeys (click button to record)", NSMakeRect(16, 372, 540, 20), YES)];
        _recPalette = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 340, 110, 26)];
        _recSave = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 340, 110, 26)];
        _recReminder = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 306, 110, 26)];
        _recReload = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 306, 110, 26)];

        [keyView addSubview:make_label(@"Session Palette:", NSMakeRect(18, 343, 150, 20), NO)];
        [keyView addSubview:_recPalette];
        [keyView addSubview:make_label(@"Save Session:", NSMakeRect(310, 343, 140, 20), NO)];
        [keyView addSubview:_recSave];
        [keyView addSubview:make_label(@"Quick Reminder:", NSMakeRect(18, 309, 150, 20), NO)];
        [keyView addSubview:_recReminder];
        [keyView addSubview:make_label(@"Reload Config:", NSMakeRect(310, 309, 140, 20), NO)];
        [keyView addSubview:_recReload];

        [keyView addSubview:make_label(@"Restore Slots 1..9 Modifiers:", NSMakeRect(18, 272, 195, 20), NO)];
        _popSlotMods = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(216, 268, 210, 26) pullsDown:NO];
        [_popSlotMods addItemsWithTitles:@[
            @"\u2303\u2325\u2318 + 1..9 (ctrl+alt+cmd)",
            @"\u2303\u2325 + 1..9 (ctrl+alt)",
            @"\u2325\u21e7\u2318 + 1..9 (alt+shift+cmd)",
            @"\u2303\u21e7\u2318 + 1..9 (ctrl+shift+cmd)"
        ]];
        [keyView addSubview:_popSlotMods];

        NSBox *sep1 = [[NSBox alloc] initWithFrame:NSMakeRect(16, 250, 556, 1)];
        sep1.boxType = NSBoxSeparator;
        [keyView addSubview:sep1];

        _chkWindowSnap = make_checkbox(@"Enable Built-in 0ms Window Snapping (启用内置极速分屏)", NSMakeRect(18, 218, 460, 22));
        [keyView addSubview:_chkWindowSnap];

        _recSnapLeft = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 182, 110, 26)];
        _recSnapRight = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 182, 110, 26)];
        _recSnapTop = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 148, 110, 26)];
        _recSnapBottom = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 148, 110, 26)];
        _recSnapMax = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 114, 110, 26)];
        _recSnapThird = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(458, 114, 110, 26)];
        _recSnapTwoThirds = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(175, 80, 110, 26)];

        [keyView addSubview:make_label(@"Left Half (左半屏):", NSMakeRect(18, 185, 150, 20), NO)];
        [keyView addSubview:_recSnapLeft];
        [keyView addSubview:make_label(@"Right Half (右半屏):", NSMakeRect(310, 185, 140, 20), NO)];
        [keyView addSubview:_recSnapRight];
        [keyView addSubview:make_label(@"Top Half (上半屏):", NSMakeRect(18, 151, 150, 20), NO)];
        [keyView addSubview:_recSnapTop];
        [keyView addSubview:make_label(@"Bottom Half (下半屏):", NSMakeRect(310, 151, 140, 20), NO)];
        [keyView addSubview:_recSnapBottom];
        [keyView addSubview:make_label(@"Maximize (最大化):", NSMakeRect(18, 117, 150, 20), NO)];
        [keyView addSubview:_recSnapMax];
        [keyView addSubview:make_label(@"Cycle 1/3 (三分之一):", NSMakeRect(310, 117, 140, 20), NO)];
        [keyView addSubview:_recSnapThird];
        [keyView addSubview:make_label(@"Cycle 2/3 (三分之二):", NSMakeRect(18, 83, 150, 20), NO)];
        [keyView addSubview:_recSnapTwoThirds];

        NSButton *btnReset = [NSButton buttonWithTitle:@"Reset Default Shortcuts (恢复默认快捷键)" target:self action:@selector(onResetDefaults:)];
        btnReset.frame = NSMakeRect(18, 16, 260, 28);
        [keyView addSubview:btnReset];

        tabKeys.view = keyView;
        [tabs addTabViewItem:tabKeys];

        // ---- Tab 3: Quick Launch ----
        NSTabViewItem *tabQL = [[NSTabViewItem alloc] initWithIdentifier:@"quicklaunch"];
        tabQL.label = @"Quick Launch 快捷启动";
        NSView *qlView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 588, 405)];
        [qlView addSubview:make_label(@"Instant App / Folder / URL Hotkeys (e.g. \u2325\u2318W Finder, \u2318L App Library)", NSMakeRect(14, 372, 560, 20), YES)];

        NSScrollView *qlScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 48, 564, 316)];
        qlScroll.hasVerticalScroller = YES;
        qlScroll.borderType = NSBezelBorder;
        _qlContainer = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 546, 316)];
        qlScroll.documentView = _qlContainer;
        [qlView addSubview:qlScroll];

        NSButton *btnAddQL = [NSButton buttonWithTitle:@"+ Add App / Folder Shortcut" target:self action:@selector(onAddQuickLaunch:)];
        btnAddQL.frame = NSMakeRect(12, 10, 210, 28);
        [qlView addSubview:btnAddQL];

        tabQL.view = qlView;
        [tabs addTabViewItem:tabQL];

        [content addSubview:tabs];

        // Footer Save / Cancel
        NSButton *btnCancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(onCancel:)];
        btnCancel.frame = NSMakeRect(426, 14, 86, 30);
        btnCancel.keyEquivalent = @"\033";
        [content addSubview:btnCancel];

        NSButton *btnSave = [NSButton buttonWithTitle:@"Save & Apply" target:self action:@selector(onSave:)];
        btnSave.frame = NSMakeRect(518, 14, 106, 30);
        btnSave.keyEquivalent = @"\r";
        [content addSubview:btnSave];
    }
    return self;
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

    CGFloat rowH = 38.0;
    CGFloat totalH = MAX(314.0, (CGFloat)_qlModels.count * rowH + 12.0);
    _qlContainer.frame = NSMakeRect(0, 0, 546, totalH);

    for (NSUInteger i = 0; i < _qlModels.count; i++) {
        SSQuickLaunchRowModel *m = _qlModels[i];
        CGFloat y = totalH - (CGFloat)(i + 1) * rowH - 4.0;

        NSButton *chk = [NSButton checkboxWithTitle:@"" target:nil action:nil];
        chk.frame = NSMakeRect(8, y + 7, 20, 22);
        chk.state = m.enabled ? NSControlStateValueOn : NSControlStateValueOff;
        [_qlContainer addSubview:chk];
        [_qlCheckboxes addObject:chk];

        NSTextField *nameF = [[NSTextField alloc] initWithFrame:NSMakeRect(30, y + 6, 112, 24)];
        nameF.stringValue = m.name ?: @"";
        nameF.placeholderString = @"Label";
        nameF.font = [NSFont systemFontOfSize:12.0];
        [_qlContainer addSubview:nameF];
        [_qlNameFields addObject:nameF];

        NSTextField *targetF = [[NSTextField alloc] initWithFrame:NSMakeRect(148, y + 6, 198, 24)];
        targetF.stringValue = m.target ?: @"";
        targetF.placeholderString = @"/Applications/... or ~/Downloads";
        targetF.font = [NSFont systemFontOfSize:11.5];
        [_qlContainer addSubview:targetF];
        [_qlTargetFields addObject:targetF];

        NSButton *pickBtn = [NSButton buttonWithTitle:@"…" target:self action:@selector(onPickTarget:)];
        pickBtn.frame = NSMakeRect(350, y + 5, 34, 26);
        pickBtn.tag = (NSInteger)i;
        [_qlContainer addSubview:pickBtn];

        SSShortcutRecorderButton *rec = [[SSShortcutRecorderButton alloc] initWithFrame:NSMakeRect(388, y + 5, 116, 26)];
        [rec setComboValue:m.combo];
        [_qlContainer addSubview:rec];
        [_qlRecorders addObject:rec];

        NSButton *delBtn = [NSButton buttonWithTitle:@"\u2715" target:self action:@selector(onRemoveQuickLaunch:)];
        delBtn.frame = NSMakeRect(508, y + 5, 30, 26);
        delBtn.tag = (NSInteger)i;
        [_qlContainer addSubview:delBtn];
    }
}

- (void)loadFromModel:(const CSettingsModel *)m {
    if (!m) return;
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
    [self rebuildQuickLaunchRows];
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
    rm.name = @"New App";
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
        if (base.length > 0 && ([_qlModels[(NSUInteger)idx].name isEqualToString:@"New App"] || _qlModels[(NSUInteger)idx].name.length == 0)) {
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
    if (tag >= 1000) {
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

void ss_update_menu_state(
    int32_t auto_launch,
    const char *const *names,
    const int32_t *slots,
    int32_t count
) {
    NSMutableArray<NSString *> *nameList = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
    NSMutableArray<NSNumber *> *slotList = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
    for (int32_t i = 0; i < count; i++) {
        [nameList addObject:(names && names[i]) ? [NSString stringWithUTF8String:names[i]] : @"Session"];
        [slotList addObject:@(slots ? slots[i] : 0)];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_app_delegate || !g_app_delegate.statusItem) return;
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Spacemux"];

        NSMenuItem *pal = [[NSMenuItem alloc] initWithTitle:@"Open Session Palette…" action:@selector(onMenuItem:) keyEquivalent:@"w"];
        pal.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        pal.target = g_app_delegate;
        pal.tag = 1;
        [menu addItem:pal];

        NSMenuItem *rem = [[NSMenuItem alloc] initWithTitle:@"Quick Add Reminder…" action:@selector(onMenuItem:) keyEquivalent:@"r"];
        rem.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
        rem.target = g_app_delegate;
        rem.tag = 2;
        [menu addItem:rem];

        NSMenuItem *sav = [[NSMenuItem alloc] initWithTitle:@"Save Current Session…" action:@selector(onMenuItem:) keyEquivalent:@"s"];
        sav.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        sav.target = g_app_delegate;
        sav.tag = 3;
        [menu addItem:sav];

        [menu addItem:[NSMenuItem separatorItem]];

        for (NSUInteger i = 0; i < nameList.count; i++) {
            int32_t sl = [slotList[i] intValue];
            NSString *ke = (sl >= 1 && sl <= 9) ? [NSString stringWithFormat:@"%d", sl] : @"";
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:nameList[i] action:@selector(onMenuItem:) keyEquivalent:ke];
            if (ke.length > 0) {
                it.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
            }
            it.target = g_app_delegate;
            it.tag = (NSInteger)(1000 + i);
            [menu addItem:it];
        }

        if (nameList.count > 0) {
            [menu addItem:[NSMenuItem separatorItem]];
        }

        NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:@"Settings & Shortcuts…" action:@selector(onMenuItem:) keyEquivalent:@","];
        settings.target = g_app_delegate;
        settings.tag = 4;
        [menu addItem:settings];

        NSMenuItem *login = [[NSMenuItem alloc] initWithTitle:@"Launch at Login" action:@selector(onMenuItem:) keyEquivalent:@""];
        login.state = auto_launch ? NSControlStateValueOn : NSControlStateValueOff;
        login.target = g_app_delegate;
        login.tag = 5;
        [menu addItem:login];

        NSMenuItem *hideIcon = [[NSMenuItem alloc] initWithTitle:@"Hide Menu Bar Icon" action:@selector(onMenuItem:) keyEquivalent:@""];
        hideIcon.target = g_app_delegate;
        hideIcon.tag = 6;
        [menu addItem:hideIcon];

        [menu addItem:[NSMenuItem separatorItem]];

        NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit Spacemux" action:@selector(onMenuItem:) keyEquivalent:@"q"];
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
    UrlActionCallback on_url,
    MenuActionCallback on_menu,
    SettingsSaveCallback on_settings_save,
    SettingsRecordingCallback on_settings_recording
) {
    @autoreleasepool {
        g_on_hotkey = on_hotkey;
        g_on_left_opt = on_left_opt;
        g_on_palette_query = on_palette_query;
        g_on_palette_select = on_palette_select;
        g_on_url = on_url;
        g_on_menu = on_menu;
        g_on_settings_save = on_settings_save;
        g_on_settings_recording = on_settings_recording;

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
