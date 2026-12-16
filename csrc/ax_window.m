#include "bridge_internal.h"

// ============================================================================
// AXUIElement Window Manipulation (Zero-Delay Resize, Close, Focus)
// ============================================================================
static AXUIElementRef copy_ax_window_by_id(pid_t pid, uint32_t target_wid) {
    ensure_global_ax_timeout();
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
                AXUIElementSetMessagingTimeout(w, 0.15f);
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

int32_t ss_set_window_frames_for_pid(int32_t pid, const uint32_t *win_ids, const double *rects4, int32_t count) {
    if (pid <= 0 || !win_ids || !rects4 || count <= 0) return 0;
    @autoreleasepool {
        ensure_global_ax_timeout();
        AXUIElementRef ax_app = AXUIElementCreateApplication(pid);
        if (!ax_app) return 0;
        AXUIElementSetMessagingTimeout(ax_app, 0.15f);

        // Fetch kAXWindowsAttribute ONCE per PID (retry briefly only if any target wid is missing)
        NSMutableDictionary<NSNumber *, id> *ax_by_wid = [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)count];
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (YES) {
            [ax_by_wid removeAllObjects];
            CFTypeRef wins_ref = NULL;
            if (AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute, &wins_ref) == kAXErrorSuccess && wins_ref) {
                NSArray *wins = CFBridgingRelease(wins_ref);
                for (id item in wins) {
                    AXUIElementRef w = (__bridge AXUIElementRef)item;
                    CGWindowID wid = 0;
                    if (_AXUIElementGetWindow(w, &wid) == kAXErrorSuccess && wid != 0) {
                        AXUIElementSetMessagingTimeout(w, 0.15f);
                        ax_by_wid[@(wid)] = item;
                    }
                }
            }
            BOOL all_found = YES;
            for (int32_t i = 0; i < count; i++) {
                if (!ax_by_wid[@(win_ids[i])]) {
                    all_found = NO;
                    break;
                }
            }
            if (all_found || (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6 >= 120.0) {
                break;
            }
            usleep(15000);
        }

        if (ax_by_wid.count == 0) {
            CFRelease(ax_app);
            return 0;
        }

        // Toggle AXEnhancedUserInterface ONCE per PID instead of once per window
        BOOL was_enhanced = NO;
        CFTypeRef enh_ref = NULL;
        if (AXUIElementCopyAttributeValue(ax_app, CFSTR("AXEnhancedUserInterface"), &enh_ref) == kAXErrorSuccess && enh_ref) {
            if (CFGetTypeID(enh_ref) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)enh_ref)) {
                was_enhanced = YES;
                AXUIElementSetAttributeValue(ax_app, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse);
            }
            CFRelease(enh_ref);
        }

        int32_t updated = 0;
        for (int32_t i = 0; i < count; i++) {
            id item = ax_by_wid[@(win_ids[i])];
            if (!item) continue;
            AXUIElementRef ax_win = (__bridge AXUIElementRef)item;

            CFTypeRef min_ref = NULL;
            if (AXUIElementCopyAttributeValue(ax_win, kAXMinimizedAttribute, &min_ref) == kAXErrorSuccess && min_ref) {
                if (CFGetTypeID(min_ref) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)min_ref)) {
                    AXUIElementSetAttributeValue(ax_win, kAXMinimizedAttribute, kCFBooleanFalse);
                }
                CFRelease(min_ref);
            }

            CGPoint pt = CGPointMake(rects4[i * 4 + 0], rects4[i * 4 + 1]);
            CGSize sz = CGSizeMake(rects4[i * 4 + 2], rects4[i * 4 + 3]);
            AXValueRef pos_val = AXValueCreate(kAXValueCGPointType, &pt);
            AXValueRef size_val = AXValueCreate(kAXValueCGSizeType, &sz);

            AXUIElementSetAttributeValue(ax_win, kAXPositionAttribute, pos_val);
            AXUIElementSetAttributeValue(ax_win, kAXSizeAttribute, size_val);
            AXUIElementSetAttributeValue(ax_win, kAXPositionAttribute, pos_val);

            if (pos_val) CFRelease(pos_val);
            if (size_val) CFRelease(size_val);
            updated++;
        }

        if (was_enhanced) {
            AXUIElementSetAttributeValue(ax_app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        }

        CFRelease(ax_app);
        return updated;
    }
}

int32_t ss_set_window_frame_instant(int32_t pid, uint32_t win_id, double x, double y, double w, double h) {
    double rect4[4] = {x, y, w, h};
    return ss_set_window_frames_for_pid(pid, &win_id, rect4, 1) > 0 ? 1 : 0;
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

        uint64_t sid = primary_space_for_window(win_id);

        SLPSSetFrontProcessFn slps_front = resolve_slps_set_front();
        if (slps_front && has_psn) {
            // kCPSUserGenerated (0x200): synchronously promotes target window & process in WindowServer (zero AX!)
            slps_front(&psn, win_id, 0x200);
        }

        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (app) {
            [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        }

        if (has_psn && sid != 0) {
            SLSSpaceSetFrontPSN(cid, sid, &psn);
        }

        // Only touch AXUIElement if this process owns >= 2 titled windows on the SAME Space
        // (where intra-app window raising is required) or if SkyLight PSN front-promotion was unavailable.
        BOOL need_ax_raise = !(slps_front && has_psn);
        if (!need_ax_raise && sid != 0 && owner_cid != 0) {
            SLSCopyWindowsWithOptionsAndTagsFn sls_copy_wins = resolve_sls_copy_windows();
            SLSGetWindowTagsFn sls_tags = resolve_sls_get_window_tags();
            if (sls_copy_wins) {
                uint64_t set_tags = 0, clear_tags = 0;
                CFArrayRef sw_ref = sls_copy_wins(cid, owner_cid, (__bridge CFArrayRef)@[@(sid)], 0x2, &set_tags, &clear_tags);
                if (sw_ref) {
                    NSArray<NSNumber *> *sw_list = CFBridgingRelease(sw_ref);
                    int titled_on_space = 0;
                    for (NSNumber *wn in sw_list) {
                        uint32_t w = [wn unsignedIntValue];
                        if (w == 0) continue;
                        if (sls_tags) {
                            uint64_t tags[2] = {0, 0};
                            if (sls_tags(cid, w, tags, 64) == kCGErrorSuccess && (tags[0] & 0x2000ULL) == 0) {
                                continue;
                            }
                        }
                        titled_on_space++;
                        if (titled_on_space > 1) {
                            need_ax_raise = YES;
                            break;
                        }
                    }
                }
            }
        }

        AXUIElementRef ax_win = NULL;
        if (need_ax_raise) {
            ax_win = copy_ax_window_by_id_retry(pid, win_id, 160.0);
            if (ax_win) {
                AXUIElementPerformAction(ax_win, kAXRaiseAction);
                AXUIElementSetAttributeValue(ax_win, kAXMainAttribute, kCFBooleanTrue);
                CFRelease(ax_win);
            }
        }

        return (has_psn || ax_win != NULL) ? 1 : 0;
    }
}

int32_t ss_close_window(int32_t pid, uint32_t win_id) {
    AXUIElementRef ax_win = copy_ax_window_by_id_retry(pid, win_id, 160.0);
    if (!ax_win) return 0;
    CFTypeRef close_btn = NULL;
    int32_t ok = 0;
    if (AXUIElementCopyAttributeValue(ax_win, kAXCloseButtonAttribute, &close_btn) == kAXErrorSuccess && close_btn) {
        AXUIElementSetMessagingTimeout((AXUIElementRef)close_btn, 0.15f);
        if (AXUIElementPerformAction((AXUIElementRef)close_btn, kAXPressAction) == kAXErrorSuccess) {
            ok = 1;
        }
        CFRelease(close_btn);
    }
    CFRelease(ax_win);
    return ok;
}

int32_t ss_minimize_window(int32_t pid, uint32_t win_id) {
    AXUIElementRef ax_win = copy_ax_window_by_id_retry(pid, win_id, 120.0);
    if (!ax_win) return 0;
    AXError err = AXUIElementSetAttributeValue(ax_win, kAXMinimizedAttribute, kCFBooleanTrue);
    CFRelease(ax_win);
    return err == kAXErrorSuccess ? 1 : 0;
}

int32_t ss_close_finder_windows_except(const uint32_t *keep_wids, int32_t keep_count) {
    @autoreleasepool {
        NSArray<NSRunningApplication *> *finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
        if (finders.count == 0) return 0;

        NSMutableString *keepList = [NSMutableString stringWithString:@"{"];
        if (keep_wids && keep_count > 0) {
            for (int32_t i = 0; i < keep_count; i++) {
                if (i > 0) [keepList appendString:@", "];
                [keepList appendFormat:@"%u", keep_wids[i]];
            }
        }
        [keepList appendString:@"}"];

        NSString *src = [NSString stringWithFormat:
            @"with timeout of 2 seconds\n"
            @"  tell application \"Finder\"\n"
            @"    set keepIds to %@\n"
            @"    set closedCount to 0\n"
            @"    set winList to every Finder window\n"
            @"    repeat with w in winList\n"
            @"      try\n"
            @"        if (id of w) is not in keepIds then\n"
            @"          close w\n"
            @"          set closedCount to closedCount + 1\n"
            @"        end if\n"
            @"      end try\n"
            @"    end repeat\n"
            @"    return closedCount\n"
            @"  end tell\n"
            @"end timeout",
            keepList];

        __block NSDictionary *err = nil;
        __block NSAppleEventDescriptor *res = nil;
        dispatch_sync(shared_applescript_queue(), ^{
            NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
            res = [script executeAndReturnError:&err];
        });
        if (!err && res) {
            return (int32_t)[res int32Value];
        }

        // Fallback to AX only if Automation permission for Finder is unavailable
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
