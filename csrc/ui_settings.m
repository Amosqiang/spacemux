#include "bridge_internal.h"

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
@property(nonatomic, strong) NSTextField *lblExtraWins;
@property(nonatomic, strong) NSPopUpButton *popExtraWins;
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
        [genView addSubview:make_group_card(NSMakeRect(8, 114, 576, 130))];
        _lblGenSec2 = make_label(@"", NSMakeRect(22, 216, 380, 20), YES);
        [genView addSubview:_lblGenSec2];
        _lblOtherApps = make_label(@"", NSMakeRect(24, 188, 224, 20), NO);
        [genView addSubview:_lblOtherApps];
        _popOtherApps = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(252, 184, 316, 26) pullsDown:NO];
        [_popOtherApps addItemsWithTitles:@[@"", @"", @""]];
        [genView addSubview:_popOtherApps];

        _lblExtraWins = make_label(@"", NSMakeRect(24, 160, 224, 20), NO);
        [genView addSubview:_lblExtraWins];
        _popExtraWins = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(252, 156, 316, 26) pullsDown:NO];
        [_popExtraWins addItemsWithTitles:@[@"", @"", @""]];
        [genView addSubview:_popExtraWins];

        _chkCloseFinder = make_checkbox(@"", NSMakeRect(24, 134, 530, 20));
        _chkLockSpaces = make_checkbox(@"", NSMakeRect(24, 116, 530, 20));
        [genView addSubview:_chkCloseFinder];
        [genView addSubview:_chkLockSpaces];

        // Card 3: Option Desktop Switcher
        [genView addSubview:make_group_card(NSMakeRect(8, 46, 576, 60))];
        _lblGenSec3 = make_label(@"", NSMakeRect(22, 80, 380, 20), YES);
        [genView addSubview:_lblGenSec3];
        _chkLeftOpt = make_checkbox(@"", NSMakeRect(24, 54, 366, 22));
        [genView addSubview:_chkLeftOpt];
        _lblLeftOptCount = make_label(@"", NSMakeRect(398, 54, 72, 20), NO);
        [genView addSubview:_lblLeftOptCount];
        _popLeftOptCount = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(474, 50, 84, 26) pullsDown:NO];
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

    _lblExtraWins.stringValue = isZh ? @"会话应用的多余窗口:" : @"Extra windows of session apps:";
    NSInteger ewIdx = _popExtraWins.indexOfSelectedItem;
    if (ewIdx < 0 || ewIdx > 2) ewIdx = 0;
    [_popExtraWins removeAllItems];
    [_popExtraWins addItemsWithTitles:isZh
        ? @[@"保持打开（安全默认）", @"最小化到程序坞", @"关闭窗口"]
        : @[@"Keep open (safe default)", @"Minimize to Dock", @"Close window"]];
    [_popExtraWins selectItemAtIndex:ewIdx];

    _chkCloseFinder.title = isZh
        ? @"切换桌面会话时自动关闭多余的访达 (Finder) 窗口"
        : @"Close stray Finder windows when switching sessions";
    _chkLockSpaces.title = isZh
        ? @"锁定桌面空间顺序（禁止 macOS 自动重排桌面 1..9）"
        : @"Lock Mission Control Space order (prevent MRU shuffling)";

    _lblGenSec3.stringValue = isZh ? @"原生多桌面极速切换" : @"Native Multi-Desktop Switcher";
    _chkLeftOpt.title = isZh
        ? @"Option + 1..N 切桌面 / ⇧⌥1..N 移至桌面（零键盘监控）"
        : @"Option + 1..N switch / ⇧⌥1..N send to Desktop (zero monitoring)";
    _lblLeftOptCount.stringValue = isZh ? @"桌面数量:" : @"Desktops:";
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
    [_popExtraWins selectItemAtIndex:(m->extra_windows_mode >= 0 && m->extra_windows_mode <= 2) ? m->extra_windows_mode : 0];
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
    NSArray<NSString *> *presetSlotMods = @[@"ctrl+alt+cmd", @"ctrl+alt", @"alt+shift+cmd", @"ctrl+shift+cmd"];
    [_popSlotMods removeAllItems];
    [_popSlotMods addItemsWithTitles:@[
        @"\u2303\u2325\u2318 + 1..9",
        @"\u2303\u2325 + 1..9",
        @"\u2325\u21e7\u2318 + 1..9",
        @"\u2303\u21e7\u2318 + 1..9"
    ]];
    NSUInteger presetIdx = [presetSlotMods indexOfObject:lm];
    if (presetIdx != NSNotFound) {
        [_popSlotMods selectItemAtIndex:(NSInteger)presetIdx];
    } else if (lm.length > 0) {
        NSMenuItem *customItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ + 1..9", lm] action:nil keyEquivalent:@""];
        customItem.representedObject = lm;
        [_popSlotMods.menu addItem:customItem];
        [_popSlotMods selectItem:customItem];
    } else {
        [_popSlotMods selectItemAtIndex:0];
    }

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
    out.extra_windows_mode = (int32_t)_popExtraWins.indexOfSelectedItem;
    out.close_finder_on_restore = (_chkCloseFinder.state == NSControlStateValueOn) ? 1 : 0;
    out.lock_space_order = (_chkLockSpaces.state == NSControlStateValueOn) ? 1 : 0;
    out.enable_left_opt_space_switch = (_chkLeftOpt.state == NSControlStateValueOn) ? 1 : 0;
    out.left_opt_space_count = (int32_t)(_popLeftOptCount.indexOfSelectedItem + 1);
    out.enable_window_snap = (_chkWindowSnap.state == NSControlStateValueOn) ? 1 : 0;

    NSArray<NSString *> *slotOpts = @[@"ctrl+alt+cmd", @"ctrl+alt", @"alt+shift+cmd", @"ctrl+shift+cmd"];
    NSInteger sIdx = _popSlotMods.indexOfSelectedItem;
    NSString *lm = @"ctrl+alt+cmd";
    if (sIdx >= 0 && sIdx < (NSInteger)slotOpts.count) {
        lm = slotOpts[(NSUInteger)sIdx];
    } else if ([_popSlotMods.selectedItem.representedObject isKindOfClass:[NSString class]]) {
        lm = _popSlotMods.selectedItem.representedObject;
    }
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
        ss_palette_apply_language(g_ui_is_zh != 0);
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


void ss_settings_apply_language(BOOL is_zh) {
    if (g_settings) {
        [g_settings applyLanguage:is_zh];
    }
}

void ss_settings_show_existing_if_any(void) {
    if (g_settings && g_settings.window) {
        [NSApp activateIgnoringOtherApps:YES];
        [g_settings.window makeKeyAndOrderFront:nil];
    }
}
