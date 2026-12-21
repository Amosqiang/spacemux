#include "bridge_internal.h"

// ============================================================================
// Native Frosted Glass HUD Toast & Command Palette UI (Zero WebView!)
// ============================================================================
static NSPanel *g_toast_panel = nil;
static NSTextField *g_toast_label = nil;
static NSTimer *g_toast_timer = nil;

static NSScreen *active_mouse_screen(void) {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) {
            return s;
        }
    }
    return [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
}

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
        NSScreen *scr = active_mouse_screen();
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

@interface SSPaletteCellView : NSTableCellView
@property(nonatomic, strong) NSView *iconBg;
@property(nonatomic, strong) NSImageView *iconImg;
@property(nonatomic, strong) NSTextField *titleLbl;
@property(nonatomic, strong) NSTextField *subLbl;
@property(nonatomic, strong) NSTextField *badgeLbl;
@property(nonatomic, strong) NSButton *delBtn;
@end

@implementation SSPaletteCellView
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
@property(nonatomic, assign) NSInteger lastSelectedRow;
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
        _lastSelectedRow = -1;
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

    NSScreen *scr = active_mouse_screen();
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
    NSScreen *scr = active_mouse_screen();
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

static NSImage *cached_palette_symbol(NSString *sym, CGFloat ptSize, NSFontWeight weight) {
    if (@available(macOS 11.0, *)) {
        static NSMutableDictionary<NSString *, NSImage *> *cache = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
        NSString *key = [NSString stringWithFormat:@"%@:%.1f:%.2f", sym, ptSize, weight];
        NSImage *img = cache[key];
        if (!img) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:ptSize weight:weight];
            img = [[NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
            if (img) cache[key] = img;
        }
        return img;
    }
    return nil;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    (void)notification;
    NSInteger newRow = _tableView.selectedRow;
    NSInteger oldRow = _lastSelectedRow;
    _lastSelectedRow = newRow;
    if (_items.count == 0) return;

    NSMutableIndexSet *dirty = [NSMutableIndexSet indexSet];
    if (oldRow >= 0 && oldRow < (NSInteger)_items.count) {
        [dirty addIndex:(NSUInteger)oldRow];
    }
    if (newRow >= 0 && newRow < (NSInteger)_items.count) {
        [dirty addIndex:(NSUInteger)newRow];
    }
    if (dirty.count > 0) {
        [_tableView reloadDataForRowIndexes:dirty columnIndexes:[NSIndexSet indexSetWithIndex:0]];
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

    SSPaletteCellView *cell = [tableView makeViewWithIdentifier:@"SSPaletteCell" owner:self];
    if (!cell) {
        cell = [[SSPaletteCellView alloc] initWithFrame:NSMakeRect(0, 0, kPalWidth, kPalRowH)];
        cell.identifier = @"SSPaletteCell";

        NSView *iconBg = [[NSView alloc] initWithFrame:NSMakeRect(18, 8, 34, 34)];
        iconBg.wantsLayer = YES;
        iconBg.layer.cornerRadius = 8.5;
        if (@available(macOS 10.15, *)) {
            iconBg.layer.cornerCurve = kCACornerCurveContinuous;
        }
        if (@available(macOS 11.0, *)) {
            NSImageView *iconImg = [[NSImageView alloc] initWithFrame:NSMakeRect(7, 7, 20, 20)];
            [iconBg addSubview:iconImg];
            cell.iconImg = iconImg;
        }
        [cell addSubview:iconBg];
        cell.iconBg = iconBg;

        NSTextField *titleLbl = [NSTextField labelWithString:@""];
        titleLbl.font = [NSFont systemFontOfSize:14.5 weight:NSFontWeightMedium];
        titleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:titleLbl];
        cell.titleLbl = titleLbl;

        NSTextField *subLbl = [NSTextField labelWithString:@""];
        subLbl.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
        subLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:subLbl];
        cell.subLbl = subLbl;

        NSTextField *badgeLbl = [NSTextField labelWithString:@""];
        badgeLbl.font = [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightMedium];
        badgeLbl.alignment = NSTextAlignmentRight;
        [cell addSubview:badgeLbl];
        cell.badgeLbl = badgeLbl;

        NSButton *delBtn = [[NSButton alloc] initWithFrame:NSMakeRect(574, 12, 26, 26)];
        delBtn.bordered = NO;
        delBtn.buttonType = NSButtonTypeMomentaryChange;
        delBtn.refusesFirstResponder = YES;
        delBtn.target = self;
        delBtn.action = @selector(onDeleteRowClicked:);
        [cell addSubview:delBtn];
        cell.delBtn = delBtn;
    }

    NSView *iconBg = cell.iconBg;
    NSImageView *iconImg = cell.iconImg;
    NSTextField *titleLbl = cell.titleLbl;
    NSTextField *subLbl = cell.subLbl;
    NSTextField *badgeLbl = cell.badgeLbl;
    NSButton *delBtn = cell.delBtn;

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
    if (iconImg) {
        iconImg.image = cached_palette_symbol(sym, 14.5, NSFontWeightMedium);
        iconImg.contentTintColor = tint;
    }

    BOOL showTrashBtn = (entry.canDelete && !entry.isDestructive);
    CGFloat textW = showTrashBtn ? 420.0 : 448.0;

    titleLbl.stringValue = entry.title ?: @"";
    titleLbl.frame = NSMakeRect(64, 25, textW, 19);
    titleLbl.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.99 : 0.92)];

    subLbl.stringValue = entry.subtitle ?: @"";
    subLbl.frame = NSMakeRect(64, 7, textW, 16);
    subLbl.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.72 : 0.46)];

    if (entry.badge.length > 0) {
        badgeLbl.hidden = NO;
        badgeLbl.stringValue = entry.badge;
        badgeLbl.frame = showTrashBtn ? NSMakeRect(490, 16, 76, 18) : NSMakeRect(518, 16, 82, 18);
        badgeLbl.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:(isSelected ? 0.72 : 0.34)];
    } else {
        badgeLbl.hidden = YES;
    }

    if (showTrashBtn) {
        delBtn.hidden = NO;
        delBtn.toolTip = g_ui_is_zh ? @"删除会话 (\u2318\u232b)" : @"Delete Session (\u2318\u232b)";
        if (@available(macOS 11.0, *)) {
            delBtn.image = cached_palette_symbol(@"trash", 12.5, NSFontWeightRegular);
            delBtn.contentTintColor = isSelected
                ? [NSColor colorWithSRGBRed:1.0 green:0.45 blue:0.42 alpha:0.88]
                : [NSColor colorWithCalibratedWhite:1.0 alpha:0.24];
        } else {
            delBtn.title = @"\u2715";
        }
        delBtn.tag = row;
    } else {
        delBtn.hidden = YES;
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


void ss_palette_apply_language(BOOL is_zh) {
    if (g_palette) {
        [g_palette applyLanguage:is_zh];
    }
}
