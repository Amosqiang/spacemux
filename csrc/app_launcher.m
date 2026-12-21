#include "bridge_internal.h"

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

        static dispatch_once_t queryScriptOnce;
        static NSAppleScript *cachedQueryScript = nil;
        dispatch_once(&queryScriptOnce, ^{
            NSString *src =
                @"with timeout of 2 seconds\n"
                @"  tell application \"Finder\"\n"
                @"    set outList to {}\n"
                @"    repeat with w in every Finder window\n"
                @"      set wid to id of w\n"
                @"      set b to bounds of w\n"
                @"      set wname to name of w\n"
                @"      set tpath to \"\"\n"
                @"      try\n"
                @"        set tpath to POSIX path of (target of w as alias)\n"
                @"      end try\n"
                @"      set end of outList to {wid, item 1 of b, item 2 of b, item 3 of b, item 4 of b, tpath, wname}\n"
                @"    end repeat\n"
                @"    return outList\n"
                @"  end tell\n"
                @"end timeout";
            cachedQueryScript = [[NSAppleScript alloc] initWithSource:src];
            NSDictionary *compileErr = nil;
            [cachedQueryScript compileAndReturnError:&compileErr];
        });

        __block NSDictionary *err = nil;
        __block NSAppleEventDescriptor *res = nil;
        dispatch_sync(shared_applescript_queue(), ^{
            res = [cachedQueryScript executeAndReturnError:&err];
        });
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
            ? [NSString stringWithFormat:@"with timeout of 2 seconds\ntell application \"Finder\" to make new Finder window to (POSIX file \"%@\")\nend timeout", escape_applescript_string(expanded)]
            : @"with timeout of 2 seconds\ntell application \"Finder\" to make new Finder window\nend timeout";

        __block NSDictionary *err = nil;
        __block NSAppleEventDescriptor *res = nil;
        dispatch_sync(shared_applescript_queue(), ^{
            NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
            res = [script executeAndReturnError:&err];
        });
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
            @"with timeout of 2 seconds\n"
            @"  tell application \"Finder\"\n"
            @"    try\n"
            @"      set target of Finder window id %u to (POSIX file \"%@\")\n"
            @"      return true\n"
            @"    on error\n"
            @"      return false\n"
            @"    end try\n"
            @"  end tell\n"
            @"end timeout",
            win_id, escape_applescript_string(expanded)];
        __block NSDictionary *err = nil;
        __block NSAppleEventDescriptor *res = nil;
        dispatch_sync(shared_applescript_queue(), ^{
            NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
            res = [script executeAndReturnError:&err];
        });
        if (err || !res) return 0;
        return [res booleanValue] ? 1 : 0;
    }
}

int32_t ss_set_finder_window_bounds(uint32_t win_id, int32_t x, int32_t y, int32_t w, int32_t h) {
    if (win_id == 0 || w <= 0 || h <= 0) return 0;
    @autoreleasepool {
        int32_t r = x + w;
        int32_t b = y + h;
        NSString *src = [NSString stringWithFormat:
            @"with timeout of 2 seconds\n"
            @"  tell application \"Finder\"\n"
            @"    try\n"
            @"      set bounds of Finder window id %u to {%d, %d, %d, %d}\n"
            @"      return true\n"
            @"    on error\n"
            @"      return false\n"
            @"    end try\n"
            @"  end tell\n"
            @"end timeout",
            win_id, x, y, r, b];
        __block NSDictionary *err = nil;
        __block NSAppleEventDescriptor *res = nil;
        dispatch_sync(shared_applescript_queue(), ^{
            NSAppleScript *script = [[NSAppleScript alloc] initWithSource:src];
            res = [script executeAndReturnError:&err];
        });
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
                    ss_wait_until(350.0, 15.0, ^BOOL{ return !app.isHidden; });
                    ss_sleep_ms(25.0);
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
        conf.activates = NO;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:target_url
                                              configuration:conf
                                          completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (app && !error) {
                launched_pid = app.processIdentifier;
            }
            dispatch_semaphore_signal(sem);
        }];

        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC)));
        if (launched_pid <= 0 && bid.length > 0) {
            NSArray<NSRunningApplication *> *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
            if (running.count == 0) {
                ss_sleep_ms(350.0);
                running = [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
            }
            if (running.count > 0) {
                launched_pid = running[0].processIdentifier;
            }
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

        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)));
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
            ss_sleep_ms(20.0);
        }
        ss_sleep_ms(35.0);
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

int32_t ss_set_app_hidden(int32_t pid, int32_t hidden) {
    if (pid <= 0) return 0;
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app) return 0;
        if (hidden) {
            if (app.isHidden) return 1;
            return [app hide] ? 1 : 0;
        } else {
            if (!app.isHidden) return 1;
            return [app unhide] ? 1 : 0;
        }
    }
}

// ============================================================================
// Quick Launch (Current-Space Finder, App Library Toggle, Apps / Folders / URL)
// ============================================================================
static uint32_t find_finder_window_on_space(pid_t finder_pid, uint64_t space_id) {
    SLSCopyWindowsWithOptionsAndTagsFn sls_copy_wins = resolve_sls_copy_windows();
    if (space_id != 0 && sls_copy_wins) {
        int cid = get_cid();
        uint64_t set_tags = 0, clear_tags = 0;
        CFArrayRef sw_ref = sls_copy_wins(cid, 0, (__bridge CFArrayRef)@[@(space_id)], 0x2, &set_tags, &clear_tags);
        if (!sw_ref) return 0;
        NSArray<NSNumber *> *sw_list = CFBridgingRelease(sw_ref);
        if (sw_list.count == 0) return 0;
        NSArray<NSDictionary *> *wins = copy_cg_descriptions_for_wids(sw_list);
        if (wins.count == 0) return 0;
        for (NSDictionary *w in wins) {
            if ([w[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
            if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] != finder_pid) continue;
            uint32_t wid = [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
            if (wid == 0) continue;
            CGRect bounds = CGRectZero;
            CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge NSString *)kCGWindowBounds], &bounds);
            if (bounds.size.width < 220.0 || bounds.size.height < 180.0) continue;
            return wid;
        }
        return 0;
    }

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

void send_escape_key(void) {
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
                    BOOL target_matches = YES;
                    if (exists && isDir && ![expanded hasSuffix:@".app"]) {
                        uint32_t fwids[32];
                        char fpaths[32 * 384];
                        int32_t fcount = ss_query_finder_window_targets(fwids, NULL, fpaths, 384, NULL, 0, 32);
                        if (fcount > 0) {
                            NSString *wantClean = [expanded stringByStandardizingPath];
                            if ([wantClean hasSuffix:@"/"] && wantClean.length > 1) {
                                wantClean = [wantClean substringToIndex:wantClean.length - 1];
                            }
                            uint32_t matched_wid = 0;
                            for (int32_t i = 0; i < fcount; i++) {
                                NSString *fp = [[NSString stringWithUTF8String:&fpaths[i * 384]] stringByStandardizingPath];
                                if ([fp hasSuffix:@"/"] && fp.length > 1) {
                                    fp = [fp substringToIndex:fp.length - 1];
                                }
                                if ([fp isEqualToString:wantClean] && primary_space_for_window(fwids[i]) == cur_sid) {
                                    matched_wid = fwids[i];
                                    break;
                                }
                            }
                            if (matched_wid > 0) {
                                ss_focus_window(finder_pid, matched_wid);
                                return 1;
                            }
                            target_matches = NO;
                        }
                    }
                    if (target_matches) {
                        ss_focus_window(finder_pid, existing_wid);
                        return 1;
                    }
                }
            }

            // Open the target folder in Finder
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:folderPath]];

            // Brief wait to verify Finder stayed on cur_sid; if macOS jumped or reused an off-Space window, pull it here
            if (cur_sid != 0) {
                ss_wait_until(160.0, 15.0, ^BOOL{
                    return finder_pid > 0 && find_finder_window_on_space(finder_pid, cur_sid) > 0;
                });
                if (finder_pid == 0) {
                    finders = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"];
                    finder_pid = finders.count > 0 ? finders[0].processIdentifier : 0;
                }
                if (finder_pid > 0) {
                    uint32_t wid_here = find_finder_window_on_space(finder_pid, cur_sid);
                    if (wid_here == 0) {
                        uint32_t any_wid = find_finder_window_on_space(finder_pid, 0);
                        if (any_wid > 0) {
                            if (ss_move_window_to_space(any_wid, cur_sid, 240)) {
                                wid_here = any_wid;
                            } else if (ss_count_windows_for_pid(finder_pid) <= 1 &&
                                       ss_move_pid_windows_to_space(finder_pid, &any_wid, 1, cur_sid, 0, 240)) {
                                wid_here = any_wid;
                            } else {
                                ss_open_finder_window(folderPath.UTF8String);
                                ss_wait_until(200.0, 15.0, ^BOOL{
                                    return find_finder_window_on_space(finder_pid, cur_sid) > 0;
                                });
                                wid_here = find_finder_window_on_space(finder_pid, cur_sid);
                            }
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
static EKEventStore *shared_event_store(void) {
    static dispatch_once_t once;
    static EKEventStore *store = nil;
    dispatch_once(&once, ^{
        store = [[EKEventStore alloc] init];
    });
    return store;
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
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL granted = NO;

            SEL fullSel = sel_registerName("requestFullAccessToRemindersWithCompletion:");
            if ([store respondsToSelector:fullSel]) {
                void (^completion)(BOOL, NSError *) = ^(BOOL ok, NSError *err) {
                    (void)err;
                    granted = ok;
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id))objc_msgSend)(store, fullSel, completion);
            } else {
                [store requestAccessToEntityType:EKEntityTypeReminder completion:^(BOOL ok, NSError *err) {
                    (void)err;
                    granted = ok;
                    dispatch_semaphore_signal(sem);
                }];
            }

            dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC));
            long waited = dispatch_semaphore_wait(sem, timeout);
            if (waited != 0 || !granted) {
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

