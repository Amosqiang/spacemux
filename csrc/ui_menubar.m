#include "bridge_internal.h"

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
        NSString *name = [sender.representedObject isKindOfClass:[NSString class]] ? sender.representedObject : nil;
        if (name.length > 0 && g_on_session_action) {
            g_on_session_action(1, [name UTF8String]);
        } else if (g_on_menu) {
            g_on_menu(200, tag - 2000);
        }
    } else if (tag >= 1000) {
        NSString *name = [sender.representedObject isKindOfClass:[NSString class]] ? sender.representedObject : nil;
        if (name.length > 0 && g_on_session_action) {
            g_on_session_action(0, [name UTF8String]);
        } else if (g_on_menu) {
            g_on_menu(100, tag - 1000);
        }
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
                it.representedObject = nameList[i];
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
                dit.representedObject = nameList[i];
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
