#include "bridge_internal.h"

extern void CoreDockSendNotification(CFStringRef notification, void *unknown);

typedef Boolean (*CoreDockGetAutoHideEnabledFn)(void);
static BOOL is_dock_autohide_enabled(void) {
    static dispatch_once_t once;
    static CoreDockGetAutoHideEnabledFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (CoreDockGetAutoHideEnabledFn)dlsym(RTLD_DEFAULT, "CoreDockGetAutoHideEnabled");
    });
    if (fn) return fn() ? YES : NO;
    return CFPreferencesGetAppBooleanValue(CFSTR("autohide"), CFSTR("com.apple.dock"), NULL) ? YES : NO;
}

@interface NSObject (SSSLSBridgedMoveOp)
- (instancetype)initWithWindows:(NSArray *)windows spaceID:(uint64_t)spaceID;
@end

void ensure_global_ax_timeout(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AXUIElementRef sys = AXUIElementCreateSystemWide();
        if (sys) {
            AXUIElementSetMessagingTimeout(sys, 0.25f);
            CFRelease(sys);
        }
    });
}


dispatch_queue_t shared_applescript_queue(void) {
    static dispatch_once_t once;
    static dispatch_queue_t q = NULL;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("io.github.amosqiang.spacemux.applescript", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

void ss_sleep_ms(double ms) {
    if (ms <= 0.0) return;
    usleep((useconds_t)(ms * 1000.0));
}

BOOL ss_wait_until(double timeout_ms, double step_ms, BOOL (^predicate)(void)) {
    if (predicate && predicate()) return YES;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double step = step_ms > 0.0 ? step_ms : 10.0;
    while ((double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < timeout_ms) {
        ss_sleep_ms(step);
        if (predicate && predicate()) return YES;
    }
    return NO;
}


SLSGetWindowTagsFn resolve_sls_get_window_tags(void) {
    static dispatch_once_t once;
    static SLSGetWindowTagsFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSGetWindowTagsFn)dlsym(RTLD_DEFAULT, "SLSGetWindowTags");
    });
    return fn;
}

SLSCopyWindowsWithOptionsAndTagsFn resolve_sls_copy_windows(void) {
    static dispatch_once_t once;
    static SLSCopyWindowsWithOptionsAndTagsFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSCopyWindowsWithOptionsAndTagsFn)dlsym(RTLD_DEFAULT, "SLSCopyWindowsWithOptionsAndTags");
    });
    return fn;
}

SLPSSetFrontProcessFn resolve_slps_set_front(void) {
    static dispatch_once_t once;
    static SLPSSetFrontProcessFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLPSSetFrontProcessFn)dlsym(RTLD_DEFAULT, "_SLPSSetFrontProcessWithOptions");
    });
    return fn;
}

int get_cid(void) {
    static dispatch_once_t once;
    static int cid = 0;
    dispatch_once(&once, ^{
        cid = SLSMainConnectionID();
    });
    return cid;
}

void copy_nsstring(NSString *src, char *dst, size_t cap) {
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
    static dispatch_once_t once;
    static BridgedPerformFn cached = NULL;
    dispatch_once(&once, ^{
        if (!objc_getClass("SLSBridgedMoveWindowsToManagedSpaceOperation")) {
            return;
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
                    return;
                }
            }
            break;
        }
    });
    return cached;
}

typedef void (*CoreDockSendDragWindowMessageFn)(int msg, uint32_t wid);
typedef CGError (*SLSGetSymbolicHotKeyValueFn)(uint32_t key, uint16_t *value, uint16_t *keycode, uint32_t *modifiers);
typedef bool (*SLSIsSymbolicHotKeyEnabledFn)(uint32_t key);
typedef CGError (*SLSSetSymbolicHotKeyEnabledFn)(uint32_t key, bool enabled);

static CoreDockSendDragWindowMessageFn resolve_coredock_drag_msg(void) {
    static dispatch_once_t once;
    static CoreDockSendDragWindowMessageFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (CoreDockSendDragWindowMessageFn)dlsym(RTLD_DEFAULT, "CoreDockSendDragWindowMessage");
        if (!fn) {
            void *h = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_LAZY);
            if (h) {
                fn = (CoreDockSendDragWindowMessageFn)dlsym(h, "CoreDockSendDragWindowMessage");
            }
        }
    });
    return fn;
}

static SLSGetSymbolicHotKeyValueFn resolve_sls_get_symbolic_hotkey(void) {
    static dispatch_once_t once;
    static SLSGetSymbolicHotKeyValueFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSGetSymbolicHotKeyValueFn)dlsym(RTLD_DEFAULT, "SLSGetSymbolicHotKeyValue");
    });
    return fn;
}

static SLSIsSymbolicHotKeyEnabledFn resolve_sls_is_symbolic_hotkey_enabled(void) {
    static dispatch_once_t once;
    static SLSIsSymbolicHotKeyEnabledFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSIsSymbolicHotKeyEnabledFn)dlsym(RTLD_DEFAULT, "SLSIsSymbolicHotKeyEnabled");
    });
    return fn;
}

static SLSSetSymbolicHotKeyEnabledFn resolve_sls_set_symbolic_hotkey_enabled(void) {
    static dispatch_once_t once;
    static SLSSetSymbolicHotKeyEnabledFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSSetSymbolicHotKeyEnabledFn)dlsym(RTLD_DEFAULT, "SLSSetSymbolicHotKeyEnabled");
    });
    return fn;
}

int32_t ss_is_macos_27_3_or_newer(void) {
    static dispatch_once_t once;
    static int32_t result = 0;
    dispatch_once(&once, ^{
        NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
        if (v.majorVersion > 27 || (v.majorVersion == 27 && v.minorVersion >= 3)) {
            result = 1;
        }
    });
    return result;
}

int32_t ss_has_accessibility_permission(int32_t prompt) {
    if (prompt) {
        NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
    }
    return AXIsProcessTrusted() ? 1 : 0;
}

int32_t ss_has_post_event_access(void) {
    return CGPreflightPostEventAccess() ? 1 : 0;
}

int32_t ss_coredock_drag_available(void) {
    return (resolve_coredock_drag_msg() != NULL &&
            resolve_sls_get_symbolic_hotkey() != NULL &&
            resolve_sls_is_symbolic_hotkey_enabled() != NULL &&
            resolve_sls_set_symbolic_hotkey_enabled() != NULL) ? 1 : 0;
}

int32_t ss_bridged_move_available(void) {
    // On macOS 27.3+ (26C62), WindowManager unconditionally rejects SLSBridgedMoveWindowsToManagedSpaceOperation.
    // Report real availability via the SIP-safe CoreDock drag + symbolic hotkey path instead.
    if (ss_is_macos_27_3_or_newer()) {
        return ss_coredock_drag_available();
    }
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

NSArray<NSDictionary *> *copy_cg_descriptions_for_wids(NSArray<NSNumber *> *wid_nums) {
    NSUInteger count = wid_nums.count;
    if (count == 0) return @[];
    const void **raw = (const void **)malloc(sizeof(const void *) * count);
    if (!raw) return @[];
    for (NSUInteger i = 0; i < count; i++) {
        CGWindowID wid = [wid_nums[i] unsignedIntValue];
        raw[i] = (const void *)(uintptr_t)wid;
    }
    CFArrayRef wid_arr = CFArrayCreate(kCFAllocatorDefault, raw, (CFIndex)count, NULL);
    free(raw);
    if (!wid_arr) return @[];
    CFArrayRef desc = CGWindowListCreateDescriptionFromArray(wid_arr);
    CFRelease(wid_arr);
    if (!desc) return @[];
    return CFBridgingRelease(desc);
}

uint64_t primary_space_for_window(uint32_t wid) {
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

NSRect usable_cocoa_rect_for_screen(NSScreen *scr) {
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

CGRect cocoa_to_cg_rect(NSRect r, CGFloat primary_h) {
    return CGRectMake(r.origin.x, primary_h - (r.origin.y + r.size.height), r.size.width, r.size.height);
}

int32_t ss_list_displays_and_spaces(CDisplaySpaceInfo *out_buf, int32_t max_count) {
    if (!out_buf || max_count <= 0) return 0;
    __block int32_t written = 0;
    void (^work)(void) = ^{
        @autoreleasepool {
            NSArray<NSScreen *> *screens = [NSScreen screens];
            if (screens.count == 0) return;
            CGFloat primary_h = screens[0].frame.size.height;

            int cid = get_cid();
            NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));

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
        }
    };
    if ([NSThread isMainThread] || NSApp == nil || ![NSApp isRunning]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    return written;
}

typedef uint64_t (*SLSGetActiveSpaceFn)(int cid);
static SLSGetActiveSpaceFn resolve_sls_get_active_space(void) {
    static dispatch_once_t once;
    static SLSGetActiveSpaceFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSGetActiveSpaceFn)dlsym(RTLD_DEFAULT, "SLSGetActiveSpace");
    });
    return fn;
}

uint64_t ss_focused_space_id(void) {
    @autoreleasepool {
        int cid = get_cid();
        SLSGetActiveSpaceFn active_fn = resolve_sls_get_active_space();
        if (active_fn) {
            uint64_t active = active_fn(cid);
            if (active != 0) return active;
        }
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
        if (managed.count > 0) {
            NSDictionary *cur = managed[0][@"Current Space"];
            if (cur[@"id64"]) return [cur[@"id64"] unsignedLongLongValue];
        }
        return 0;
    }
}

static void fill_c_window_info(
    CWindowInfo *dst,
    NSDictionary *w,
    uint32_t wid,
    pid_t pid,
    uint64_t sid,
    BOOL is_fullscreen_space,
    CGRect bounds,
    NSRunningApplication *app,
    int cid
) {
    NSString *win_title = w[(__bridge NSString *)kCGWindowName] ?: @"";
    int32_t is_sls_titled = sls_window_is_titled(cid, wid);

    memset(dst, 0, sizeof(CWindowInfo));
    dst->win_id = wid;
    dst->pid = pid;
    dst->x = bounds.origin.x;
    dst->y = bounds.origin.y;
    dst->w = bounds.size.width;
    dst->h = bounds.size.height;
    dst->space_id = sid;
    dst->is_fullscreen = is_fullscreen_space ? 1 : 0;
    dst->is_ax_standard_on_current = is_sls_titled;
    dst->is_sls_titled = is_sls_titled;

    copy_nsstring(app.localizedName ?: @"", dst->app_name, sizeof(dst->app_name));
    copy_nsstring(app.bundleIdentifier ?: @"", dst->bundle_id, sizeof(dst->bundle_id));
    copy_nsstring(app.bundleURL.path ?: @"", dst->app_path, sizeof(dst->app_path));
    copy_nsstring(win_title, dst->title, sizeof(dst->title));
    dst->document_path[0] = '\0';
}

int32_t ss_list_all_windows_ex(CWindowInfo *out_buf, int32_t max_count, int32_t include_ax_docs) {
    if (!out_buf || max_count <= 0) return 0;
    @autoreleasepool {
        int cid = get_cid();

        NSMutableArray<NSNumber *> *ordered_spaces = [NSMutableArray array];
        NSMutableSet<NSNumber *> *fullscreen_spaces = [NSMutableSet set];
        NSMutableSet<NSNumber *> *current_spaces = [NSMutableSet set];
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
        for (NSDictionary *d in managed) {
            NSDictionary *cur = d[@"Current Space"];
            if (cur[@"id64"]) {
                uint64_t csid = [cur[@"id64"] unsignedLongLongValue];
                if (csid != 0) [current_spaces addObject:@(csid)];
            }
            for (NSDictionary *sp in d[@"Spaces"]) {
                uint64_t sid = [sp[@"id64"] unsignedLongLongValue];
                int stype = [sp[@"type"] intValue];
                if (sid != 0 && (stype == 0 || stype == 4)) {
                    [ordered_spaces addObject:@(sid)];
                    if (stype == 4) {
                        [fullscreen_spaces addObject:@(sid)];
                    }
                }
            }
        }

        BOOL do_ax_check = (include_ax_docs != 0 && ss_is_macos_27_3_or_newer() && AXIsProcessTrusted());
        NSMutableDictionary<NSNumber *, NSSet<NSNumber *> *> *ax_std_by_pid = do_ax_check ? [NSMutableDictionary dictionary] : nil;

        NSArray<NSRunningApplication *> *running = [[NSWorkspace sharedWorkspace] runningApplications];
        NSMutableDictionary<NSNumber *, NSRunningApplication *> *app_by_pid = [NSMutableDictionary dictionary];
        for (NSRunningApplication *a in running) {
            if (a.activationPolicy == NSApplicationActivationPolicyRegular) {
                app_by_pid[@(a.processIdentifier)] = a;
            }
        }

        int32_t written = 0;
        SLSCopyWindowsWithOptionsAndTagsFn sls_copy_wins = resolve_sls_copy_windows();

        if (sls_copy_wins && ordered_spaces.count > 0) {
            // Collect strictly Z-ordered (sid, wid) pairs across Spaces first, then query CGWindowList
            // ONLY for those specific window IDs instead of all 1000+ system/menubar windows (zero AX calls!).
            NSMutableArray<NSNumber *> *ordered_wids = [NSMutableArray arrayWithCapacity:64];
            NSMutableArray<NSNumber *> *ordered_sids = [NSMutableArray arrayWithCapacity:64];
            NSMutableSet<NSNumber *> *seen_wids = [NSMutableSet set];
            for (NSNumber *sid_num in ordered_spaces) {
                uint64_t set_tags = 0, clear_tags = 0;
                CFArrayRef space_arr = (__bridge CFArrayRef)@[sid_num];
                CFArrayRef sw_ref = sls_copy_wins(cid, 0, space_arr, 0x2, &set_tags, &clear_tags);
                if (!sw_ref) continue;
                NSArray<NSNumber *> *sw_list = CFBridgingRelease(sw_ref);
                for (NSNumber *wid_num in sw_list) {
                    if ([seen_wids containsObject:wid_num]) continue;
                    [seen_wids addObject:wid_num];
                    [ordered_wids addObject:wid_num];
                    [ordered_sids addObject:sid_num];
                }
            }
            if (ordered_wids.count == 0) return 0;

            NSArray<NSDictionary *> *desc_list = copy_cg_descriptions_for_wids(ordered_wids);
            if (desc_list.count == 0) return 0;
            NSMutableDictionary<NSNumber *, NSDictionary *> *cg_by_wid = [NSMutableDictionary dictionaryWithCapacity:desc_list.count];
            for (NSDictionary *w in desc_list) {
                if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
                NSNumber *alphaNum = w[(__bridge NSString *)kCGWindowAlpha];
                if (alphaNum && [alphaNum doubleValue] <= 0.01) continue;
                pid_t pid = [w[(__bridge NSString *)kCGWindowOwnerPID] intValue];
                if (!app_by_pid[@(pid)]) continue;
                uint32_t wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
                if (wid == 0) continue;
                CGRect bounds = CGRectZero;
                CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
                if (bounds.size.width < 200.0 || bounds.size.height < 140.0) continue;
                cg_by_wid[@(wid)] = w;
            }

            NSUInteger total = ordered_wids.count;
            for (NSUInteger i = 0; i < total && written < max_count; i++) {
                NSNumber *wid_num = ordered_wids[i];
                NSDictionary *w = cg_by_wid[wid_num];
                if (!w) continue;
                NSNumber *sid_num = ordered_sids[i];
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
                    [sid_num unsignedLongLongValue],
                    [fullscreen_spaces containsObject:sid_num],
                    bounds,
                    app,
                    cid
                );
                if (do_ax_check && ![fullscreen_spaces containsObject:sid_num] && [current_spaces containsObject:sid_num]) {
                    NSSet<NSNumber *> *std_set = ax_std_by_pid[@(pid)];
                    if (!std_set) {
                        NSMutableSet<NSNumber *> *found = [NSMutableSet set];
                        ensure_global_ax_timeout();
                        AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
                        if (ax_app) {
                            AXUIElementSetMessagingTimeout(ax_app, 0.12f);
                            CFTypeRef wins_ref = NULL;
                            if (AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
                                NSArray *ax_wins = CFBridgingRelease(wins_ref);
                                for (id item in ax_wins) {
                                    AXUIElementRef axw = (__bridge AXUIElementRef)item;
                                    CGWindowID awid = 0;
                                    if (_AXUIElementGetWindow(axw, &awid) == kAXErrorSuccess && awid != 0) {
                                        CFTypeRef sub_ref = NULL;
                                        BOOL is_std = YES;
                                        if (AXUIElementCopyAttributeValue(axw, kAXSubroleAttribute, &sub_ref) == kAXErrorSuccess && sub_ref) {
                                            if (CFGetTypeID(sub_ref) == CFStringGetTypeID()) {
                                                NSString *sr = (__bridge NSString *)sub_ref;
                                                is_std = [sr isEqualToString:(__bridge NSString *)kAXStandardWindowSubrole];
                                            }
                                            CFRelease(sub_ref);
                                        }
                                        if (is_std) [found addObject:@(awid)];
                                    }
                                }
                            }
                            CFRelease(ax_app);
                        }
                        std_set = found;
                        ax_std_by_pid[@(pid)] = std_set;
                    }
                    if (std_set.count > 0 && ![std_set containsObject:wid_num]) {
                        out_buf[written].is_ax_standard_on_current = 0;
                    }
                }
                written++;
            }
            return written;
        }

        // Fallback if SLSCopyWindowsWithOptionsAndTags is unavailable
        CFArrayRef cg_list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
        if (!cg_list) return 0;
        NSArray *wins = CFBridgingRelease(cg_list);
        for (NSDictionary *w in wins) {
            if (written >= max_count) break;
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
            NSNumber *alphaNum = w[(__bridge NSString *)kCGWindowAlpha];
            if (alphaNum && [alphaNum doubleValue] <= 0.01) continue;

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

            BOOL is_fs = [fullscreen_spaces containsObject:@(sid)] || (SLSSpaceGetType(cid, sid) == 4);
            fill_c_window_info(
                &out_buf[written],
                w,
                wid,
                pid,
                sid,
                is_fs,
                bounds,
                app,
                cid
            );
            written++;
        }
        return written;
    }
}

int32_t ss_list_all_windows(CWindowInfo *out_buf, int32_t max_count) {
    return ss_list_all_windows_ex(out_buf, max_count, 1);
}

int32_t sls_window_is_titled(int cid, uint32_t wid) {
    if (wid == 0) return 0;
    // On macOS 27.3+ (26C62), WindowServer no longer exposes SLSGetWindowTags bit 0x2000
    // reliably for foreign-process windows, which dropped all non-fullscreen windows.
    if (ss_is_macos_27_3_or_newer()) {
        return 1;
    }
    SLSGetWindowTagsFn sls_tags = resolve_sls_get_window_tags();
    if (!sls_tags) return 1;
    uint64_t tags[2] = {0, 0};
    if (sls_tags(cid, wid, tags, 64) == kCGErrorSuccess) {
        if (tags[0] == 0 && tags[1] == 0) return 1;
        return ((tags[0] & 0x2000ULL) != 0) ? 1 : 0;
    }
    return 1;
}

int32_t ss_count_windows_for_pid(int32_t target_pid) {
    if (target_pid <= 0) return 0;
    @autoreleasepool {
        int cid = get_cid();
        SLSCopyWindowsWithOptionsAndTagsFn sls_copy_wins = resolve_sls_copy_windows();
        NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
        if (!sls_copy_wins || managed.count == 0) {
            CFArrayRef cg_list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
            if (!cg_list) return 0;
            NSArray *wins = CFBridgingRelease(cg_list);
            int32_t fallback_count = 0;
            for (NSDictionary *w in wins) {
                if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
                NSNumber *alphaNum = w[(__bridge NSString *)kCGWindowAlpha];
                if (alphaNum && [alphaNum doubleValue] <= 0.01) continue;
                if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] != target_pid) continue;
                CGRect bounds = CGRectZero;
                CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
                if (bounds.size.width < 200.0 || bounds.size.height < 140.0) continue;
                fallback_count++;
            }
            return fallback_count;
        }

        NSMutableArray<NSNumber *> *all_wids = [NSMutableArray arrayWithCapacity:64];
        NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
        NSMutableSet<NSNumber *> *fs_spaces = [NSMutableSet set];
        for (NSDictionary *d in managed) {
            for (NSDictionary *sp in d[@"Spaces"]) {
                uint64_t sid = [sp[@"id64"] unsignedLongLongValue];
                int stype = [sp[@"type"] intValue];
                if (sid == 0 || (stype != 0 && stype != 4)) continue;
                if (stype == 4) [fs_spaces addObject:@(sid)];
                uint64_t set_tags = 0, clear_tags = 0;
                CFArrayRef sw_ref = sls_copy_wins(cid, 0, (__bridge CFArrayRef)@[@(sid)], 0x2, &set_tags, &clear_tags);
                if (!sw_ref) continue;
                NSArray<NSNumber *> *sw_list = CFBridgingRelease(sw_ref);
                for (NSNumber *wn in sw_list) {
                    if (![seen containsObject:wn]) {
                        [seen addObject:wn];
                        [all_wids addObject:wn];
                    }
                }
            }
        }
        if (all_wids.count == 0) return 0;
        NSArray<NSDictionary *> *desc_list = copy_cg_descriptions_for_wids(all_wids);
        if (desc_list.count == 0) return 0;
        int32_t count = 0;
        for (NSDictionary *w in desc_list) {
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
            NSNumber *alphaNum = w[(__bridge NSString *)kCGWindowAlpha];
            if (alphaNum && [alphaNum doubleValue] <= 0.01) continue;
            if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] != target_pid) continue;
            CGRect bounds = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
            if (bounds.size.width < 200.0 || bounds.size.height < 140.0) continue;
            uint32_t wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
            if (wid != 0) {
                uint64_t sid = primary_space_for_window(wid);
                if (![fs_spaces containsObject:@(sid)] && !sls_window_is_titled(cid, wid)) {
                    continue;
                }
            }
            count++;
        }
        return count;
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
typedef CGError (*SLSProcessAssignToSpaceFn)(int cid, pid_t pid, uint64_t sid);

static SLSProcessAssignToSpaceFn resolve_sls_process_assign_to_space(void) {
    static dispatch_once_t once;
    static SLSProcessAssignToSpaceFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (SLSProcessAssignToSpaceFn)dlsym(RTLD_DEFAULT, "SLSProcessAssignToSpace");
    });
    return fn;
}

static LegacyMoveFn resolve_legacy_move(void) {
    static dispatch_once_t once;
    static LegacyMoveFn fn = NULL;
    dispatch_once(&once, ^{
        fn = (LegacyMoveFn)dlsym(RTLD_DEFAULT, "SLSMoveWindowsToManagedSpace");
    });
    return fn;
}

static NSWindow *shared_space_switch_helper_window(void) {
    static NSWindow *helper = nil;
    if (!helper) {
        if (NSApp == nil) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        }
        helper = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 2, 2)
                                             styleMask:NSWindowStyleMaskTitled
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
        helper.alphaValue = 0.0;
        helper.hasShadow = NO;
        helper.ignoresMouseEvents = YES;
        helper.releasedWhenClosed = NO;
        helper.collectionBehavior = NSWindowCollectionBehaviorDefault;
    }
    return helper;
}

uint64_t ss_window_space_id(uint32_t win_id) {
    if (win_id == 0) return 0;
    return primary_space_for_window(win_id);
}

int32_t ss_assign_process_to_space(int32_t pid, uint64_t space_id) {
    if (pid <= 0) return 0;
    SLSProcessAssignToSpaceFn fn = resolve_sls_process_assign_to_space();
    if (!fn) return 0;
    return fn(get_cid(), (pid_t)pid, space_id) == kCGErrorSuccess ? 1 : 0;
}

int32_t ss_move_pid_windows_to_space(
    int32_t pid,
    const uint32_t *win_ids,
    int32_t count,
    uint64_t space_id,
    int32_t keep_bound,
    int32_t timeout_ms
) {
    if (pid <= 0 || space_id == 0) return 0;
    @autoreleasepool {
        NSMutableArray<NSNumber *> *targets = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(0, count)];
        BOOL all_already_there = YES;
        if (win_ids && count > 0) {
            for (int32_t i = 0; i < count; i++) {
                uint32_t wid = win_ids[i];
                if (wid == 0) continue;
                [targets addObject:@(wid)];
                if (primary_space_for_window(wid) != space_id) {
                    all_already_there = NO;
                }
            }
        } else {
            all_already_there = NO;
        }

        if (targets.count > 0 && all_already_there) {
            ss_assign_process_to_space(pid, keep_bound ? space_id : 0);
            return 1;
        }

        SLSProcessAssignToSpaceFn assign_fn = resolve_sls_process_assign_to_space();
        if (assign_fn) {
            int cid = get_cid();
            if (assign_fn(cid, (pid_t)pid, space_id) == kCGErrorSuccess) {
                BOOL moved = YES;
                if (targets.count > 0) {
                    double wait_ms = timeout_ms > 0 ? MIN((double)timeout_ms, 240.0) : 180.0;
                    moved = ss_wait_until(wait_ms, 6.0, ^BOOL{
                        for (NSNumber *wn in targets) {
                            if (primary_space_for_window([wn unsignedIntValue]) != space_id) {
                                return NO;
                            }
                        }
                        return YES;
                    });
                }
                if (!keep_bound) {
                    assign_fn(cid, (pid_t)pid, 0);
                }
                if (moved) {
                    if (targets.count > 0) {
                        uint32_t last_wid = [[targets lastObject] unsignedIntValue];
                        int owner_cid = 0;
                        ProcessSerialNumber psn = {0, 0};
                        if (SLSGetWindowOwner(cid, last_wid, &owner_cid) == kCGErrorSuccess &&
                            SLSGetConnectionPSN(owner_cid, &psn) == kCGErrorSuccess) {
                            SLSSpaceSetFrontPSN(cid, space_id, &psn);
                        }
                    }
                    return 1;
                }
            }
        }

        if (win_ids && count > 0) {
            return ss_move_windows_to_space(win_ids, count, space_id, timeout_ms);
        }
        return 0;
    }
}

int32_t ss_set_current_space(uint64_t space_id) {
    if (space_id == 0) return 0;
    @autoreleasepool {
        int cid = get_cid();
        CFStringRef disp_uuid = SLSCopyManagedDisplayForSpace(cid, space_id);
        if (!disp_uuid) return 0;
        if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id) {
            CFRelease(disp_uuid);
            return 1;
        }

        // Only normal Desktop Spaces (type 0) accept an invisible helper NSWindow;
        // Fullscreen Spaces (type 4) are handled by app activation in ss_focus_space_with_hint_pid.
        if (SLSSpaceGetType(cid, space_id) != 0) {
            CFRelease(disp_uuid);
            return 0;
        }

        SLSProcessAssignToSpaceFn assign_fn = resolve_sls_process_assign_to_space();
        LegacyMoveFn move_fn = resolve_legacy_move();
        if (!assign_fn && !move_fn) {
            CFRelease(disp_uuid);
            return 0;
        }

        BOOL on_main = [NSThread isMainThread];
        BOOL app_running = (NSApp != nil && [NSApp isRunning]);
        BOOL ok = NO;

        if (on_main) {
            if (assign_fn) assign_fn(cid, getpid(), space_id);
            NSWindow *helper = shared_space_switch_helper_window();
            [helper orderFront:nil];
            uint32_t hwid = (uint32_t)helper.windowNumber;
            if (move_fn && hwid != 0) {
                move_fn(cid, (__bridge CFArrayRef)@[@(hwid)], space_id);
            }
            [helper makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];

            uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            while ((double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 < 680.0) {
                if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id) {
                    ok = YES;
                    break;
                }
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.008]];
            }
            [helper orderOut:nil];
            if (assign_fn) assign_fn(cid, getpid(), 0);
        } else if (app_running) {
            if (assign_fn) assign_fn(cid, getpid(), space_id);
            dispatch_sync(dispatch_get_main_queue(), ^{
                NSWindow *helper = shared_space_switch_helper_window();
                [helper orderFront:nil];
                uint32_t hwid = (uint32_t)helper.windowNumber;
                if (move_fn && hwid != 0) {
                    move_fn(cid, (__bridge CFArrayRef)@[@(hwid)], space_id);
                }
                [helper makeKeyAndOrderFront:nil];
                [NSApp activateIgnoringOtherApps:YES];
            });

            ok = ss_wait_until(680.0, 8.0, ^BOOL{
                return SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id;
            });

            dispatch_sync(dispatch_get_main_queue(), ^{
                [shared_space_switch_helper_window() orderOut:nil];
            });
            if (assign_fn) assign_fn(cid, getpid(), 0);
        }

        if (ok) {
            ss_sleep_ms(25.0);
        }
        CFRelease(disp_uuid);
        return ok ? 1 : 0;
    }
}

// Returns 1-based flattened global index among all user Spaces (type == 0), matching Dock's Workspaces1..16 (IDs 118..133).
static int32_t global_user_space_index_for_sid(int cid, uint64_t target_sid, uint64_t *out_alt_sid_on_same_display) {
    if (out_alt_sid_on_same_display) *out_alt_sid_on_same_display = 0;
    NSArray *managed = CFBridgingRelease(SLSCopyManagedDisplaySpaces(cid));
    int32_t idx = 0;
    int32_t found_idx = 0;
    for (NSDictionary *d in managed) {
        uint64_t first_other_on_disp = 0;
        BOOL disp_has_target = NO;
        for (NSDictionary *sp in d[@"Spaces"]) {
            uint64_t sid = [sp[@"id64"] unsignedLongLongValue];
            int stype = [sp[@"type"] intValue];
            if (sid == 0 || stype != 0) continue;
            idx++;
            if (sid == target_sid) {
                found_idx = idx;
                disp_has_target = YES;
            } else if (first_other_on_disp == 0) {
                first_other_on_disp = sid;
            }
        }
        if (disp_has_target) {
            if (out_alt_sid_on_same_display) *out_alt_sid_on_same_display = first_other_on_disp;
            return found_idx;
        }
    }
    return 0;
}

static int32_t post_symbolic_hotkey_hid(uint32_t sym_id) {
    SLSGetSymbolicHotKeyValueFn get_fn = resolve_sls_get_symbolic_hotkey();
    SLSIsSymbolicHotKeyEnabledFn is_en_fn = resolve_sls_is_symbolic_hotkey_enabled();
    SLSSetSymbolicHotKeyEnabledFn set_en_fn = resolve_sls_set_symbolic_hotkey_enabled();
    if (!get_fn || !is_en_fn || !set_en_fn) return 0;
    if (!CGPreflightPostEventAccess()) return 0;

    uint16_t val = 0, kc = 0;
    uint32_t mods = 0;
    if (get_fn(sym_id, &val, &kc, &mods) != kCGErrorSuccess) {
        return 0;
    }

    bool was_enabled = is_en_fn(sym_id);
    if (!was_enabled) {
        if (set_en_fn(sym_id, true) != kCGErrorSuccess) {
            return 0;
        }
        ss_sleep_ms(8.0);
    }

    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down = CGEventCreateKeyboardEvent(src, (CGKeyCode)kc, true);
    CGEventRef up = CGEventCreateKeyboardEvent(src, (CGKeyCode)kc, false);
    int32_t posted = 0;
    if (down && up) {
        CGEventSetFlags(down, (CGEventFlags)mods);
        CGEventSetFlags(up, (CGEventFlags)mods);
        CGEventPost(kCGHIDEventTap, down);
        ss_sleep_ms(12.0);
        CGEventPost(kCGHIDEventTap, up);
        posted = 1;
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    if (src) CFRelease(src);

    if (!was_enabled) {
        ss_sleep_ms(18.0);
        set_en_fn(sym_id, false);
    }
    return posted;
}

// SIP-safe per-window cross-Space move for macOS 27.3+ (26C62):
// Arms Dock's dragWindow via CoreDockSendDragWindowMessage(1, wid), triggers the target Space's
// Workspaces1..16 symbolic hotkey so Dock moves the single window via its own universal-owner
// connection, and always clears dragWindow with CoreDockSendDragWindowMessage(2, wid).
static int32_t move_single_window_via_coredock_drag(int cid, uint32_t wid, uint64_t target_sid, double timeout_ms) {
    CoreDockSendDragWindowMessageFn drag_fn = resolve_coredock_drag_msg();
    if (!drag_fn || !ss_coredock_drag_available() || !CGPreflightPostEventAccess()) return 0;
    if (SLSSpaceGetType(cid, target_sid) != 0) return 0;

    uint64_t alt_sid = 0;
    int32_t target_global_idx = global_user_space_index_for_sid(cid, target_sid, &alt_sid);
    if (target_global_idx < 1 || target_global_idx > 16) return 0;

    CFStringRef disp_uuid = SLSCopyManagedDisplayForSpace(cid, target_sid);
    if (!disp_uuid) return 0;

    // Dock's switchToUserSpace: returns early if target_sid == currentDisplaySpace.
    // Bounce briefly to another user Space on the same display first if pulling a hidden window onto the active Space.
    if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == target_sid && alt_sid != 0) {
        int32_t alt_idx = global_user_space_index_for_sid(cid, alt_sid, NULL);
        if (alt_idx >= 1 && alt_idx <= 16) {
            if (post_symbolic_hotkey_hid((uint32_t)(117 + alt_idx))) {
                ss_wait_until(420.0, 10.0, ^BOOL{
                    return SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == alt_sid;
                });
                ss_sleep_ms(30.0);
            }
        }
    }

    double wait_limit = timeout_ms > 550.0 ? timeout_ms : 550.0;
    BOOL moved = NO;
    drag_fn(1, wid);
    ss_sleep_ms(10.0);
    if (post_symbolic_hotkey_hid((uint32_t)(117 + target_global_idx))) {
        moved = ss_wait_until(wait_limit, 10.0, ^BOOL{
            return primary_space_for_window(wid) == target_sid;
        });
    }
    // Guaranteed cleanup on every path so Dock never retains dragWindow != 0.
    drag_fn(2, wid);
    ss_sleep_ms(20.0);

    CFRelease(disp_uuid);
    return moved ? 1 : 0;
}

int32_t ss_move_windows_to_space(const uint32_t *win_ids, int32_t count, uint64_t space_id, int32_t timeout_ms) {
    if (!win_ids || count <= 0 || space_id == 0) return 0;
    @autoreleasepool {
        NSMutableArray<NSNumber *> *to_move = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
        for (int32_t i = 0; i < count; i++) {
            uint32_t wid = win_ids[i];
            if (wid != 0 && primary_space_for_window(wid) != space_id) {
                [to_move addObject:@(wid)];
            }
        }
        if (to_move.count == 0) return 1;

        int cid = get_cid();
        uint32_t last_wid = [[to_move lastObject] unsignedIntValue];
        int owner_cid = 0;
        ProcessSerialNumber psn = {0, 0};
        BOOL has_psn = NO;
        if (SLSGetWindowOwner(cid, last_wid, &owner_cid) == kCGErrorSuccess &&
            SLSGetConnectionPSN(owner_cid, &psn) == kCGErrorSuccess) {
            has_psn = YES;
        }

        // macOS 27.3+ (26C62): WindowManager unconditionally rejects SLSBridgedMoveWindowsToManagedSpaceOperation.
        // Route directly through the SIP-safe CoreDock drag + symbolic hotkey path with zero WindowManager rejection logs.
        if (ss_is_macos_27_3_or_newer()) {
            double per_win_timeout = timeout_ms > 0 ? (double)timeout_ms : 550.0;
            BOOL all_moved = YES;
            for (NSNumber *wn in to_move) {
                if (!move_single_window_via_coredock_drag(cid, [wn unsignedIntValue], space_id, per_win_timeout)) {
                    all_moved = NO;
                }
            }
            if (has_psn && all_moved) {
                SLSSpaceSetFrontPSN(cid, space_id, &psn);
            }
            return all_moved ? 1 : 0;
        }

        BridgedPerformFn bridged = resolve_bridged_perform();
        Class op_cls = objc_getClass("SLSBridgedMoveWindowsToManagedSpaceOperation");

        if (bridged && op_cls) {
            id op = [[op_cls alloc] initWithWindows:to_move spaceID:space_id];
            if (op) {
                bridged(op);
            }
        } else {
            LegacyMoveFn legacy = (LegacyMoveFn)dlsym(RTLD_DEFAULT, "SLSMoveWindowsToManagedSpace");
            if (!legacy) return 0;
            legacy(cid, (__bridge CFArrayRef)to_move, space_id);
        }

        if (has_psn) {
            SLSSpaceSetFrontPSN(cid, space_id, &psn);
        }

        double limit_ms = timeout_ms > 0 ? (double)timeout_ms : 320.0;
        if (limit_ms > 320.0) limit_ms = 320.0;
        BOOL moved = ss_wait_until(limit_ms, 8.0, ^BOOL{
            for (NSNumber *wn in to_move) {
                if (primary_space_for_window([wn unsignedIntValue]) != space_id) {
                    return NO;
                }
            }
            return YES;
        });
        return moved ? 1 : 0;
    }
}

int32_t ss_move_window_to_space(uint32_t win_id, uint64_t space_id, int32_t timeout_ms) {
    return ss_move_windows_to_space(&win_id, 1, space_id, timeout_ms);
}

static NSDictionary *cached_symbolic_hotkeys(void) {
    static NSDictionary *cached = nil;
    static uint64_t cached_ns = 0;
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });

    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    @synchronized(lock) {
        if (cached && (now - cached_ns) < 10ULL * NSEC_PER_SEC) {
            return cached;
        }
        CFPreferencesAppSynchronize(CFSTR("com.apple.symbolichotkeys"));
        CFPropertyListRef val = CFPreferencesCopyAppValue(
            CFSTR("AppleSymbolicHotKeys"),
            CFSTR("com.apple.symbolichotkeys")
        );
        if (val && CFGetTypeID(val) == CFDictionaryGetTypeID()) {
            cached = CFBridgingRelease(val);
            cached_ns = now;
            return cached;
        }
        if (val) CFRelease(val);
        NSString *plistPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.apple.symbolichotkeys.plist"];
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        NSDictionary *dict = root[@"AppleSymbolicHotKeys"];
        if ([dict isKindOfClass:[NSDictionary class]]) {
            cached = dict;
            cached_ns = now;
        }
        return cached;
    }
}

static int32_t ss_trigger_symbolic_hotkey(int32_t symbolic_id) {
    @autoreleasepool {
        NSDictionary *hotkeys = cached_symbolic_hotkeys();
        NSString *keyId = [NSString stringWithFormat:@"%d", symbolic_id];
        NSDictionary *entry = hotkeys[keyId];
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
        CGEventPost(kCGSessionEventTap, down);
        ss_sleep_ms(14.0);
        CGEventPost(kCGSessionEventTap, up);
        CFRelease(down);
        CFRelease(up);
        return 1;
    }
}

int32_t ss_trigger_native_space_shortcut(int32_t space_index_1based) {
    if (space_index_1based < 1 || space_index_1based > 16) return 0;
    if (post_symbolic_hotkey_hid((uint32_t)(117 + space_index_1based))) {
        return 1;
    }
    if (space_index_1based <= 10) {
        return ss_trigger_symbolic_hotkey(117 + space_index_1based);
    }
    return 0;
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

void pump_runloop_ms(double ms) {
    ss_sleep_ms(ms);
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

        // Fast paths 1 & 2 rely on AppleSpacesSwitchOnActivate; skip them immediately if the user turned it off
        // so we don't stall for 1.33s before reaching the instant symbolic hotkey path.
        Boolean sw_ok = false;
        Boolean sw_on_activate = CFPreferencesGetAppBooleanValue(CFSTR("AppleSpacesSwitchOnActivate"), kCFPreferencesAnyApplication, &sw_ok);
        BOOL can_auto_swoosh = (!sw_ok || sw_on_activate);

        if (can_auto_swoosh) {
            // Fast path 1: Zero-bleed WindowManager Space switch via invisible helper NSWindow (0 CGEventPost, 0 AX, works even on empty Spaces!)
            if (ss_set_current_space(space_id)) {
                CFRelease(disp_uuid);
                return 1;
            }

            // Fast path 2: Direct native Dock auto-swoosh via an app living exclusively on target space_id (handles Fullscreen Spaces too!)
            if (hint_pid > 0) {
                NSRunningApplication *hintApp = [NSRunningApplication runningApplicationWithProcessIdentifier:hint_pid];
                if (hintApp && hintApp.bundleURL) {
                    NSWorkspaceOpenConfiguration *conf = [NSWorkspaceOpenConfiguration configuration];
                    conf.activates = YES;
                    [[NSWorkspace sharedWorkspace] openApplicationAtURL:hintApp.bundleURL
                                                          configuration:conf
                                                      completionHandler:nil];
                    [hintApp activateWithOptions:NSApplicationActivateIgnoringOtherApps];

                    BOOL switched = ss_wait_until(650.0, 15.0, ^BOOL{
                        return SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id;
                    });
                    if (switched) {
                        ss_sleep_ms(60.0);
                        CFRelease(disp_uuid);
                        return 1;
                    }
                }
            }
        }

        // Fast path 3: User's enabled Mission Control Desktop shortcut (if configured)
        if (space_index_1based >= 1 && space_index_1based <= 10) {
            if (ss_trigger_native_space_shortcut(space_index_1based)) {
                BOOL switched = ss_wait_until(450.0, 10.0, ^BOOL{
                    return SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id;
                });
                if (switched) {
                    ss_sleep_ms(55.0);
                    CFRelease(disp_uuid);
                    return 1;
                }
            }
        }

        // Fast path 4: Mission Control AX Spaces bar press
        CoreDockSendNotification(CFSTR("com.apple.expose.awake"), NULL);
        NSArray<NSString *> *mc_bundles = @[@"com.apple.WindowManager", @"com.apple.dock"];
        AXUIElementRef spaces_list = NULL;

        uint64_t wait_mc = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (!spaces_list && (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - wait_mc) / 1e6 < 1200.0) {
            if (SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id) {
                CFRelease(disp_uuid);
                return 1;
            }
            ss_sleep_ms(25.0);
            for (NSString *bid in mc_bundles) {
                NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
                if (apps.count == 0) continue;
                AXUIElementRef ax_app = AXUIElementCreateApplication(apps[0].processIdentifier);
                if (!ax_app) continue;
                AXUIElementSetMessagingTimeout(ax_app, 0.12f);
                spaces_list = find_ax_by_identifier(ax_app, @"mc.spaces.list", 5);
                CFRelease(ax_app);
                if (spaces_list) break;
            }
        }

        BOOL pressed_mc = NO;
        if (spaces_list) {
            CFTypeRef kids_ref = NULL;
            if (AXUIElementCopyAttributeValue(spaces_list, kAXChildrenAttribute, &kids_ref) == kAXErrorSuccess && kids_ref) {
                NSArray *kids = CFBridgingRelease(kids_ref);
                int idx0 = space_index_1based - 1;
                if (idx0 >= 0 && idx0 < (int)kids.count) {
                    AXUIElementRef target_item = (__bridge AXUIElementRef)kids[idx0];
                    AXUIElementSetMessagingTimeout(target_item, 0.15f);
                    AXUIElementPerformAction(target_item, kAXPressAction);
                    pressed_mc = YES;
                }
            }
            CFRelease(spaces_list);
        }
        if (!pressed_mc) {
            send_escape_key();
        }

        double limit = timeout_ms > 0 ? (double)timeout_ms : 1100.0;
        BOOL ok = ss_wait_until(limit, 15.0, ^BOOL{
            return SLSManagedDisplayGetCurrentSpace(cid, disp_uuid) == space_id;
        });
        if (ok) {
            ss_sleep_ms(90.0);
        }
        CFRelease(disp_uuid);
        return ok ? 1 : 0;
    }
}

int32_t ss_focus_space(uint64_t space_id, int32_t space_index_1based, int32_t timeout_ms) {
    return ss_focus_space_with_hint_pid(space_id, space_index_1based, 0, timeout_ms);
}

