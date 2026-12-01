#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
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
// Carbon Global Hotkeys + Surgical Left-Option CGEventTap
// ============================================================================
static HotkeyCallback g_on_hotkey = NULL;
static LeftOptCallback g_on_left_opt = NULL;
static PaletteQueryCallback g_on_palette_query = NULL;
static PaletteSelectCallback g_on_palette_select = NULL;
static UrlActionCallback g_on_url = NULL;
static MenuActionCallback g_on_menu = NULL;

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
        alert.messageText = @"Save Workspace Snapshot (SpaceSnap)";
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
        _searchField.placeholderString = @"Search workspace, or type 'save <name>' / 'del <name>'…";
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

- (void)showCentered {
    NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    NSRect sf = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    NSRect pf = _panel.frame;
    CGFloat x = sf.origin.x + (sf.size.width - pf.size.width) * 0.5;
    CGFloat y = sf.origin.y + sf.size.height * 0.58 - pf.size.height * 0.5;
    [_panel setFrameOrigin:NSMakePoint(x, y)];

    _searchField.stringValue = @"";
    [NSApp activateIgnoringOtherApps:YES];
    [_panel makeKeyAndOrderFront:nil];
    [_panel makeFirstResponder:_searchField];
    if (_items.count > 0) {
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    }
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
        NSString *sym = [entry.title hasPrefix:@"+"] ? @"plus.square.on.square" : @"rectangle.3.group";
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

void ss_close_palette(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_palette) {
            [g_palette.panel orderOut:nil];
        }
    });
}

// ============================================================================
// Optional Status Bar Menu + URL Scheme + App Lifecycle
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
                    NSImage *img = [NSImage imageWithSystemSymbolName:@"rectangle.split.2x1" accessibilityDescription:@"SpaceSnap"];
                    img.template = YES;
                    g_app_delegate.statusItem.button.image = img;
                } else {
                    g_app_delegate.statusItem.button.title = @"SS";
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

void ss_update_menu_layouts(const char *const *names, const int32_t *slots, int32_t count) {
    if (!g_app_delegate || !g_app_delegate.statusItem) return;
    @autoreleasepool {
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"SpaceSnap"];

        NSMenuItem *pal = [[NSMenuItem alloc] initWithTitle:@"Open Workspace Palette…" action:@selector(onMenuItem:) keyEquivalent:@"w"];
        pal.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        pal.target = g_app_delegate;
        pal.tag = 1;
        [menu addItem:pal];

        NSMenuItem *sav = [[NSMenuItem alloc] initWithTitle:@"Save Current Workspace…" action:@selector(onMenuItem:) keyEquivalent:@"s"];
        sav.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        sav.target = g_app_delegate;
        sav.tag = 2;
        [menu addItem:sav];

        [menu addItem:[NSMenuItem separatorItem]];

        for (int32_t i = 0; i < count; i++) {
            NSString *nm = names[i] ? [NSString stringWithUTF8String:names[i]] : @"Workspace";
            NSString *ke = (slots[i] >= 1 && slots[i] <= 9) ? [NSString stringWithFormat:@"%d", slots[i]] : @"";
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:nm action:@selector(onMenuItem:) keyEquivalent:ke];
            if (ke.length > 0) {
                it.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
            }
            it.target = g_app_delegate;
            it.tag = 1000 + i;
            [menu addItem:it];
        }

        if (count > 0) {
            [menu addItem:[NSMenuItem separatorItem]];
        }

        NSMenuItem *cfg = [[NSMenuItem alloc] initWithTitle:@"Edit config.toml…" action:@selector(onMenuItem:) keyEquivalent:@","];
        cfg.target = g_app_delegate;
        cfg.tag = 3;
        [menu addItem:cfg];

        NSMenuItem *rel = [[NSMenuItem alloc] initWithTitle:@"Reload Configuration" action:@selector(onMenuItem:) keyEquivalent:@"r"];
        rel.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        rel.target = g_app_delegate;
        rel.tag = 4;
        [menu addItem:rel];

        [menu addItem:[NSMenuItem separatorItem]];

        NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit SpaceSnap" action:@selector(onMenuItem:) keyEquivalent:@"q"];
        quit.target = g_app_delegate;
        quit.tag = 5;
        [menu addItem:quit];

        g_app_delegate.statusItem.menu = menu;
    }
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
    MenuActionCallback on_menu
) {
    @autoreleasepool {
        g_on_hotkey = on_hotkey;
        g_on_left_opt = on_left_opt;
        g_on_palette_query = on_palette_query;
        g_on_palette_select = on_palette_select;
        g_on_url = on_url;
        g_on_menu = on_menu;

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
