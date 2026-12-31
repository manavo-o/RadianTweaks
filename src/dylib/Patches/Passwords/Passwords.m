#import "StdPatch/Web.h"
#import "StdPatch/CEF.h"
#import "RadianTweaks-Swift.h"
#import <Carbon/Carbon.h>
#import <dlfcn.h>
#import <mach-o/getsect.h>
#import <sys/stat.h>
#import <sys/xattr.h>

// Fills logins from Apple Passwords. Apple only answers browsers it has approved, so apple-passwords (src/passwords) runs
// one you have, without a window, and asks through that. The menu is a panel of our own, so pages never see what's in it.

enum {
    kMaxPageMessageLength = 65536,
    kMaxBridgeLineLength = 1 << 20,
    kMaxUsernameLength = 1024,
    kMaxPasswordLength = 4096,
    kBridgeStartupTimeoutSeconds = 60,
};

static RTPatch *sPatch;
static RTPageScript *sScript;
static NSMutableSet<RTWebPage *> *sPages;

static NSTask *sBridge;
static NSFileHandle *sBridgeInput;
static BOOL sBridgeReady;
static NSMutableArray<void (^)(BOOL ok, NSString *error)> *sBridgeWaiters;
static NSMutableDictionary<NSNumber *, void (^)(NSDictionary *reply)> *sPending;
static int sNextID;
static NSString *sState = @"disconnected";
static NSString *sLastError;
static BOOL sPinOpen;
static NSAlert *sPinAlert;
static NSTimeInterval sReturnPressed;  // on a keyboard

static NSString *StateDir(void) { return RTSupport(@"passwords"); }

static NSData *Embedded(const char *section) {
    Dl_info here;
    unsigned long size = 0;
    dladdr(&sPatch, &here);
    const uint8_t *bytes = getsectiondata(here.dli_fbase, "__TEXT", section, &size);
    return [NSData dataWithBytesNoCopy:(void *)bytes length:size freeWhenDone:NO];
}

/// apple-passwords is inside this add-on, because the installer of an older RadianTweaks leaves out files it doesn't know.
static NSString *Helper(void) {
    const char *test = getenv("RADIANTWEAKS_APPLE_PASSWORDS");
    if (test) return @(test);
    NSString *path = [StateDir() stringByAppendingPathComponent:@"apple-passwords"];
    NSData *helper = Embedded("__apple_pw");
    if (![helper isEqual:[NSData dataWithContentsOfFile:path]]) {
        [helper writeToFile:path atomically:YES];
        removexattr(path.fileSystemRepresentation, "com.apple.quarantine", 0);
        chmod(path.fileSystemRepresentation, 0700);
    }
    return path;
}
static BOOL Available(void) { return RTHasWebPages(); }

static BOOL IsAllowedState(NSString *state) {
    return [@[ @"disconnected", @"needs_pin", @"unlocked", @"no_helper" ] containsObject:state ?: @""];
}

static BOOL IsValidFieldString(id value, NSUInteger maxLen, BOOL allowEmpty) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *text = value;
    if ((!allowEmpty && !text.length) || text.length > maxLen) return NO;
    return [text rangeOfString:@"\0"].location == NSNotFound;
}

static BOOL IsFiniteNumber(id value) {
    return [value isKindOfClass:NSNumber.class] && isfinite([value doubleValue]);
}

static BOOL IsValidHelperExecutable(NSString *path) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    return S_ISREG(st.st_mode) && st.st_uid == getuid() && (st.st_mode & 0022) == 0;
}

static BOOL EnsurePrivateStateDir(NSString *path) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == 0) {
        if (!S_ISDIR(st.st_mode) || st.st_uid != getuid()) return NO;
        return chmod(path.fileSystemRepresentation, 0700) == 0;
    }
    if (![NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:@{ NSFilePosixPermissions : @0700 } error:nil]) return NO;
    return lstat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid() && chmod(path.fileSystemRepresentation, 0700) == 0;
}

static NSURLComponents *AllowedComponents(NSString *url) {
    if (![url isKindOfClass:NSString.class] || !url.length || url.length > 2048) return nil;
    NSCharacterSet *disallowed = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n"];
    if ([url rangeOfCharacterFromSet:disallowed].location != NSNotFound ||
        [url rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:url];
    if (!comp || comp.user.length || comp.password.length) return nil;
    NSString *scheme = comp.scheme.lowercaseString;
    NSString *host = comp.host.lowercaseString;
    if ([scheme isEqual:@"https"]) return host.length ? comp : nil;
    if ([scheme isEqual:@"http"] && [@[ @"localhost", @"127.0.0.1", @"[::1]", @"::1" ] containsObject:host]) return comp;
    return nil;
}

static BOOL IsAllowedURL(NSString *url) { return AllowedComponents(url) != nil; }

static NSString *OriginOfURL(NSString *url) {
    NSURLComponents *comp = AllowedComponents(url);
    if (!comp) return nil;
    NSString *scheme = comp.scheme.lowercaseString;
    NSString *host = comp.host.lowercaseString;
    if ([host containsString:@":"]) host = [NSString stringWithFormat:@"[%@]", host];
    NSNumber *port = comp.port;
    BOOL defaultPort = !port || ([scheme isEqual:@"https"] && port.intValue == 443) || ([scheme isEqual:@"http"] && port.intValue == 80);
    return defaultPort
        ? [NSString stringWithFormat:@"%@://%@", scheme, host]
        : [NSString stringWithFormat:@"%@://%@:%@", scheme, host, port];
}

static void Broadcast(NSString *channel, NSDictionary *detail) {
    for (RTWebPage *page in [sPages copy]) {
        [page send:channel detail:detail];
    }
}

static void BroadcastLock(void) { Broadcast(@"__lock", @{ @"locked" : @YES }); }

static void DismissPanel(BOOL notifyPage);

static void SetState(NSString *next) {
    if (!IsAllowedState(next)) return;
    BOOL wasUnlocked = [sState isEqual:@"unlocked"];
    sState = next;
    if (wasUnlocked && ![next isEqual:@"unlocked"]) {
        DismissPanel(YES);
        BroadcastLock();
    }
}

#pragma mark Native Autofill Panel

static NSImage *VerticalKeyImage(void) {
    static NSImage *img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        img = [NSImage imageWithSize:NSMakeSize(12, 22) flipped:YES drawingHandler:^BOOL(NSRect rect) {
            [NSColor.labelColor setStroke];
            NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(2.0, 1.5, 8.0, 8.0)];
            ring.lineWidth = 1.6;
            [ring stroke];
            NSBezierPath *stem = [NSBezierPath bezierPath];
            stem.lineWidth = 1.6;
            stem.lineCapStyle = NSLineCapStyleRound;
            [stem moveToPoint:NSMakePoint(6.0, 9.5)];
            [stem lineToPoint:NSMakePoint(6.0, 20.0)];
            [stem moveToPoint:NSMakePoint(6.0, 14.5)];
            [stem lineToPoint:NSMakePoint(9.5, 14.5)];
            [stem moveToPoint:NSMakePoint(6.0, 18.0)];
            [stem lineToPoint:NSMakePoint(8.8, 18.0)];
            [stem stroke];
            return YES;
        }];
        [img setTemplate:YES];
    });
    return img;
}

static NSImage *HeaderKeysImage(void) {
    static NSImage *img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        img = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:YES drawingHandler:^BOOL(NSRect rect) {
            CGFloat xs[3] = { 4.2, 9.0, 13.8 };
            for (int i = 0; i < 3; i++) {
                [[NSColor.labelColor colorWithAlphaComponent:0.75 + i * 0.12] setStroke];
                NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(xs[i] - 1.9, 2.2, 3.8, 3.8)];
                ring.lineWidth = 1.25;
                [ring stroke];
                NSBezierPath *stem = [NSBezierPath bezierPath];
                stem.lineWidth = 1.25;
                stem.lineCapStyle = NSLineCapStyleRound;
                [stem moveToPoint:NSMakePoint(xs[i], 6.0)];
                [stem lineToPoint:NSMakePoint(xs[i], 15.2)];
                [stem moveToPoint:NSMakePoint(xs[i], 11.4 + (i == 1 ? 0.8 : 0.0))];
                [stem lineToPoint:NSMakePoint(xs[i] + 1.4, 11.4 + (i == 1 ? 0.8 : 0.0))];
                [stem stroke];
            }
            return YES;
        }];
        [img setTemplate:YES];
    });
    return img;
}

static NSImage *PasswordsAppIcon(void) {
    static NSImage *img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *appPath = @"/System/Applications/Passwords.app";
        if ([NSFileManager.defaultManager fileExistsAtPath:appPath]) {
            img = [NSWorkspace.sharedWorkspace iconForFile:appPath];
        }
    });
    return img;
}

@interface RTPasswordsPanel : NSPanel
@end
@implementation RTPasswordsPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface RTFlippedView : NSView
@end
@implementation RTFlippedView
- (BOOL)isFlipped { return YES; }
@end

static const CGFloat kPanelPadding = 5.0, kDividerSpace = 9.0;

@interface RTPasswordsRowView : NSView
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, copy) void (^onHover)(NSInteger index, BOOL inside);
@property (nonatomic, copy) void (^onClick)(NSInteger index);
@end

@implementation RTPasswordsRowView {
    NSTrackingArea *_tracking;
}

- (BOOL)isFlipped { return YES; }

- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

- (NSView *)hitTest:(NSPoint)point {
    if (self.hidden || self.alphaValue <= 0.01) return nil;
    return NSPointInRect(point, self.frame) ? self : nil;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                               owner:self
                                            userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)setActive:(BOOL)active {
    if (_active == active) return;
    _active = active;
    [self setNeedsDisplay:YES];
}

- (void)mouseEntered:(NSEvent *)event {
    if (self.onHover) self.onHover(self.index, YES);
}

- (void)mouseExited:(NSEvent *)event {
    if (self.onHover) self.onHover(self.index, NO);
}

- (void)mouseDown:(NSEvent *)event {}

- (void)mouseUp:(NSEvent *)event {
    if (!NSPointInRect([self convertPoint:event.locationInWindow fromView:nil], self.visibleRect)) return;
    if (self.onClick) self.onClick(self.index);
}

- (void)drawRect:(NSRect)dirtyRect {
    if (!self.active) return;
    BOOL dark = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]] == NSAppearanceNameDarkAqua;
    [[NSColor colorWithWhite:dark ? 1.0 : 0.0 alpha:dark ? 0.12 : 0.07] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, kPanelPadding, 0) xRadius:9 yRadius:9] fill];
}

@end

static RTPasswordsPanel *sPanel;
static __weak RTWebPage *sPanelPage;
static __weak NSWindow *sPanelHostWindow;
static NSString *sPanelFieldId;
static NSString *sPanelFieldKind;
static NSString *sPanelExpectedOrigin;
static NSString *sPanelTyped = @"";
static BOOL sPanelIsNewPassword;
static BOOL sPanelHasPasswordField;
static BOOL sPanelHasValue;
static BOOL sPanelForce;
static BOOL sPanelLoading;
static NSInteger sPanelInputVersion;
static NSRect sPanelFieldRect;
static NSSize sPanelViewport;
static NSArray<NSDictionary *> *sAllLogins = @[];
static NSArray<NSDictionary *> *sAllOtps = @[];
static NSArray<NSDictionary *> *sPanelItems = @[];
static NSString *sPanelNote;
static BOOL sPanelShowHeader;
static NSInteger sSelectedIndex = -1;
static NSUInteger sQueryGen;
static NSUInteger sMenuGen;
static NSMutableArray<RTPasswordsRowView *> *sRowViews;
static NSScrollView *sScrollView;

static __weak RTWebPage *sUnlockPage;
static NSString *sUnlockFieldId;

static void ClearPendingUnlock(void) {
    sUnlockPage = nil;
    sUnlockFieldId = nil;
}

static void SendPanelState(void) {
    if (!sPanelPage) return;
    BOOL open = sPanel != nil && sPanel.visible && sPanelItems.count > 0;
    [sPanelPage send:@"__panel" detail:@{ @"open" : @(open), @"hasSelection" : @(open && sSelectedIndex >= 0 && (NSUInteger)sSelectedIndex < sPanelItems.count) }];
}

static void DismissPanel(BOOL notifyPage) {
    sQueryGen++;
    sMenuGen++;
    RTWebPage *prevPage = sPanelPage;
    BOOL wasOpen = sPanel != nil && sPanel.visible;
    if (sPanel) {
        sPanel.ignoresMouseEvents = YES;
        NSUInteger closing = sMenuGen;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.12;
            sPanel.animator.alphaValue = 0;
        } completionHandler:^{
            if (closing != sMenuGen || sPanelItems.count) return;
            if (sPanel.parentWindow) [sPanel.parentWindow removeChildWindow:sPanel];
            [sPanel orderOut:nil];
        }];
    }
    sPanelItems = @[];
    sPanelNote = nil;
    sRowViews = nil;
    sScrollView = nil;
    sSelectedIndex = -1;
    sPanelLoading = NO;
    sPanelHostWindow = nil;
    if (notifyPage && prevPage && wasOpen) {
        [prevPage send:@"__panel" detail:@{ @"open" : @NO, @"hasSelection" : @NO }];
    }
    sPanelPage = nil;
    sPanelFieldId = nil;
    sPanelFieldKind = nil;
    sPanelExpectedOrigin = nil;
}

static void UpdateRowHighlight(BOOL scrollToVisible) {
    for (RTPasswordsRowView *row in sRowViews) {
        row.active = (row.index == sSelectedIndex);
        if (row.active && scrollToVisible && sScrollView) {
            [row scrollRectToVisible:row.bounds];
        }
    }
    SendPanelState();
}

static NSString *DisplayHost(NSString *url) {
    NSURLComponents *comp = [NSURLComponents componentsWithString:url ?: @""];
    return comp.host.lowercaseString ?: @"";
}

static NSArray<NSString *> *DisplayDomains(NSArray<NSDictionary *> *entries, NSString *fallbackHost) {
    NSMutableArray<NSString *> *raw = [NSMutableArray arrayWithCapacity:entries.count];
    NSMutableArray<NSString *> *clean = [NSMutableArray arrayWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {
        NSArray *sites = [entry[@"sites"] isKindOfClass:NSArray.class] ? entry[@"sites"] : nil;
        NSString *site = (sites.count && [sites.firstObject isKindOfClass:NSString.class] && [sites.firstObject length]) ? sites.firstObject : fallbackHost;
        [raw addObject:site];
        NSString *trimmed = site;
        if ([trimmed hasPrefix:@"www."]) trimmed = [trimmed substringFromIndex:4];
        else if ([trimmed hasPrefix:@"m."]) trimmed = [trimmed substringFromIndex:2];
        [clean addObject:trimmed];
    }
    for (NSUInteger i = 0; i < entries.count; i++) {
        for (NSUInteger j = 0; j < entries.count; j++) {
            if (i != j && [entries[i][@"username"] isEqual:entries[j][@"username"]] && [clean[i] isEqual:clean[j]]) {
                clean[i] = raw[i];
                break;
            }
        }
    }
    return clean;
}

static NSTextField *MakeLabel(NSString *text, NSFont *font, NSColor *color, BOOL wrap) {
    NSTextField *label = [NSTextField labelWithString:text ?: @""];
    label.font = font;
    label.textColor = color;
    label.lineBreakMode = wrap ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    label.maximumNumberOfLines = wrap ? 3 : 1;
    label.selectable = NO;
    return label;
}

static void ActivateItemAtIndex(NSInteger index);

static BOOL IsEligibleHostWindow(NSWindow *window) {
    return window && window.visible && !window.miniaturized && window.isKeyWindow && !window.attachedSheet && NSApp.active;
}

static NSScreen *ScreenForAnchor(NSPoint anchor, NSRect fallbackRect, NSWindow *hostWindow) {
    for (NSScreen *screen in NSScreen.screens) {
        if (NSPointInRect(anchor, screen.frame)) return screen;
    }
    NSScreen *best = nil;
    CGFloat bestArea = 0;
    for (NSScreen *screen in NSScreen.screens) {
        NSRect inter = NSIntersectionRect(fallbackRect, screen.frame);
        CGFloat area = NSWidth(inter) * NSHeight(inter);
        if (area > bestArea) {
            bestArea = area;
            best = screen;
        }
    }
    return best ?: hostWindow.screen ?: NSScreen.mainScreen;
}

static BOOL ComputePanelPlacement(NSWindow *hostWindow, NSView *view, CGFloat panelWidth, CGFloat headerHeight, CGFloat totalListHeight, CGFloat maxListHeight, NSRect *outFrame, CGFloat *outVisibleListHeight) {
    NSRect vis = view ? view.visibleRect : NSZeroRect;
    if (!view || view.window != hostWindow || NSIsEmptyRect(vis)) return NO;
    NSRect viewScreen = [hostWindow convertRectToScreen:[view convertRect:vis toView:nil]];
    if (NSIsEmptyRect(viewScreen)) return NO;

    CGFloat vw = MAX(1.0, sPanelViewport.width);
    CGFloat vh = MAX(1.0, sPanelViewport.height);
    CGFloat sx = NSWidth(viewScreen) / vw;
    CGFloat sy = NSHeight(viewScreen) / vh;
    CGFloat fieldLeft = NSMinX(viewScreen) + sPanelFieldRect.origin.x * sx;
    CGFloat fieldTop = NSMaxY(viewScreen) - sPanelFieldRect.origin.y * sy;
    CGFloat fieldBottom = NSMaxY(viewScreen) - (sPanelFieldRect.origin.y + sPanelFieldRect.size.height) * sy;

    NSScreen *screen = ScreenForAnchor(NSMakePoint(fieldLeft, fieldBottom), viewScreen, hostWindow);
    NSRect visible = screen.visibleFrame;
    const CGFloat margin = 8.0;
    const CGFloat gap = 2.0;

    CGFloat spaceBelow = fieldBottom - gap - (NSMinY(visible) + margin);
    CGFloat spaceAbove = (NSMaxY(visible) - margin) - (fieldTop + gap);
    CGFloat desiredList = MIN(totalListHeight, maxListHeight);
    CGFloat desiredHeight = headerHeight + desiredList;

    BOOL placeBelow = YES;
    CGFloat visibleList = desiredList;
    if (spaceBelow >= desiredHeight) {
        placeBelow = YES;
    } else if (spaceAbove >= desiredHeight) {
        placeBelow = NO;
    } else {
        placeBelow = (spaceBelow >= spaceAbove);
        CGFloat avail = MAX(0.0, (placeBelow ? spaceBelow : spaceAbove) - headerHeight);
        visibleList = MIN(desiredList, MAX(MIN(totalListHeight, 44.0), avail));
    }

    CGFloat panelHeight = headerHeight + visibleList;
    CGFloat x = MAX(NSMinX(visible) + margin, MIN(round(fieldLeft), NSMaxX(visible) - panelWidth - margin));
    CGFloat y = placeBelow ? round(fieldBottom - gap - panelHeight) : round(fieldTop + gap);
    y = MAX(NSMinY(visible) + margin, MIN(y, NSMaxY(visible) - panelHeight - margin));
    *outFrame = NSMakeRect(x, y, panelWidth, panelHeight);
    *outVisibleListHeight = visibleList;
    return YES;
}

static void RenderPanel(void) {
    if (!sPanelPage || (!sPanelItems.count && !sPanelNote.length)) {
        DismissPanel(YES);
        return;
    }
    NSView *browserView = RTBrowserView(sPanelPage.tabID);
    NSWindow *hostWindow = browserView.window;
    if (!browserView || browserView.hiddenOrHasHiddenAncestor || !IsEligibleHostWindow(hostWindow)) {
        DismissPanel(YES);
        return;
    }

    if (!sPanel) {
        sPanel = [[RTPasswordsPanel alloc] initWithContentRect:NSMakeRect(0, 0, 260, 80)
                                                     styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
        sPanel.opaque = NO;
        sPanel.backgroundColor = NSColor.clearColor;
        sPanel.hasShadow = YES;
        sPanel.collectionBehavior = NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
    }
    sPanel.level = hostWindow.level;

    BOOL dark = [hostWindow.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]] == NSAppearanceNameDarkAqua;
    sPanel.appearance = hostWindow.effectiveAppearance;

    CGFloat panelWidth = 286.0;
    CGFloat maxListHeight = 240.0;
    CGFloat headerHeight = sPanelShowHeader ? 28.0 : 0.0;
    BOOL (^hasDivider)(NSUInteger) = ^BOOL(NSUInteger i) {
        return (i > 0 || sPanelNote.length) && [@[ @"openPasswords", @"createPassword" ] containsObject:sPanelItems[i][@"kind"]];
    };

    // Measure rows.
    NSMutableArray<NSNumber *> *rowHeights = [NSMutableArray arrayWithCapacity:sPanelItems.count];
    CGFloat totalListHeight = kPanelPadding * (sPanelShowHeader ? 1 : 2);
    if (sPanelNote.length) {
        totalListHeight += 46.0;
    }
    for (NSUInteger i = 0; i < sPanelItems.count; i++) {
        NSDictionary *item = sPanelItems[i];
        NSString *kind = item[@"kind"];
        CGFloat h = 44.0;
        if (hasDivider(i)) totalListHeight += kDividerSpace;
        if ([kind isEqual:@"unlock"] || [kind isEqual:@"busy"]) h = 52.0;
        else if ([kind isEqual:@"openPasswords"] || [kind isEqual:@"createPassword"]) h = [item[@"subtitle"] length] ? 46.0 : 32.0;
        [rowHeights addObject:@(h)];
        totalListHeight += h;
    }

    NSRect panelFrame;
    CGFloat visibleListHeight = 0;
    if (!ComputePanelPlacement(hostWindow, browserView, panelWidth, headerHeight, totalListHeight, maxListHeight, &panelFrame, &visibleListHeight)) {
        DismissPanel(YES);
        return;
    }

    NSUInteger menuGen = ++sMenuGen;
    RTWebPage *boundPage = sPanelPage;
    NSString *boundFieldId = [sPanelFieldId copy];

    NSVisualEffectView *effect = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, panelWidth, NSHeight(panelFrame))];
    effect.material = NSVisualEffectMaterialPopover;
    effect.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    effect.state = NSVisualEffectStateActive;
    effect.wantsLayer = YES;
    effect.layer.cornerRadius = 14.0;
    effect.layer.cornerCurve = kCACornerCurveContinuous;
    effect.layer.masksToBounds = YES;
    effect.layer.borderWidth = 1.0;
    effect.layer.borderColor = (dark ? [NSColor colorWithWhite:1.0 alpha:0.14] : [NSColor colorWithWhite:0.0 alpha:0.12]).CGColor;

    // The page would show through too much otherwise: gray over a white one, in dark mode.
    RTFlippedView *root = [[RTFlippedView alloc] initWithFrame:effect.bounds];
    root.wantsLayer = YES;
    root.layer.backgroundColor = (dark ? [NSColor colorWithWhite:0.13 alpha:0.86] : [NSColor colorWithWhite:1.0 alpha:0.7]).CGColor;
    [effect addSubview:root];

    CGFloat y = 0;
    if (sPanelShowHeader) {
        RTFlippedView *hdr = [[RTFlippedView alloc] initWithFrame:NSMakeRect(0, 0, panelWidth, headerHeight)];
        NSImageView *icon = [NSImageView imageViewWithImage:HeaderKeysImage()];
        icon.frame = NSMakeRect(13, 8, 16, 16);
        NSTextField *title = MakeLabel(@"iCloud Passwords", [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], NSColor.secondaryLabelColor, NO);
        title.frame = NSMakeRect(36, 8, panelWidth - 50, 16);
        [hdr addSubview:icon];
        [hdr addSubview:title];
        [root addSubview:hdr];
        y = headerHeight;
    }

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, y, panelWidth, visibleListHeight)];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = totalListHeight > visibleListHeight;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    sScrollView = scroll;

    RTFlippedView *doc = [[RTFlippedView alloc] initWithFrame:NSMakeRect(0, 0, panelWidth, totalListHeight)];
    CGFloat rowY = sPanelShowHeader ? 0 : kPanelPadding;
    if (sPanelNote.length) {
        NSTextField *note = MakeLabel(sPanelNote, [NSFont systemFontOfSize:13 weight:NSFontWeightRegular],
                                      NSColor.secondaryLabelColor, YES);
        note.frame = NSMakeRect(14, rowY + 6, panelWidth - 28, 34);
        [doc addSubview:note];
        rowY += 46.0;
    }

    sRowViews = [NSMutableArray arrayWithCapacity:sPanelItems.count];
    for (NSUInteger i = 0; i < sPanelItems.count; i++) {
        NSDictionary *item = sPanelItems[i];
        NSString *kind = item[@"kind"];
        CGFloat h = rowHeights[i].doubleValue;
        if (hasDivider(i)) {
            NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(14, rowY + 4, panelWidth - 28, 1)];
            divider.boxType = NSBoxSeparator;
            [doc addSubview:divider];
            rowY += kDividerSpace;
        }
        RTPasswordsRowView *row = [[RTPasswordsRowView alloc] initWithFrame:NSMakeRect(0, rowY, panelWidth, h)];
        row.index = (NSInteger)i;
        row.active = ((NSInteger)i == sSelectedIndex);
        row.onHover = ^(NSInteger idx, BOOL inside) {
            if (menuGen != sMenuGen || sPanelPage != boundPage || ![sPanelFieldId isEqual:boundFieldId]) return;
            if (inside && ![kind isEqual:@"busy"]) {
                sSelectedIndex = idx;
                UpdateRowHighlight(NO);
            } else if (sSelectedIndex == idx) {
                sSelectedIndex = -1;
                UpdateRowHighlight(NO);
            }
        };
        row.onClick = ^(NSInteger idx) {
            if (menuGen != sMenuGen || sPanelPage != boundPage || ![sPanelFieldId isEqual:boundFieldId]) return;
            ActivateItemAtIndex(idx);
        };

        CGFloat textX = 12.0;
        if ([kind isEqual:@"unlock"] || [kind isEqual:@"busy"]) {
            NSImage *appIcon = PasswordsAppIcon();
            if (appIcon) {
                NSImageView *iv = [NSImageView imageViewWithImage:appIcon];
                iv.frame = NSMakeRect(12, 8, 36, 36);
                [row addSubview:iv];
            }
            if ([kind isEqual:@"busy"]) {
                NSProgressIndicator *spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(panelWidth - 32, 18, 16, 16)];
                spinner.style = NSProgressIndicatorStyleSpinning;
                spinner.controlSize = NSControlSizeSmall;
                [spinner startAnimation:nil];
                [row addSubview:spinner];
            }
            textX = 56.0;
            NSTextField *t = MakeLabel(item[@"title"], [NSFont systemFontOfSize:14 weight:NSFontWeightRegular], NSColor.labelColor, NO);
            CGFloat textWidth = panelWidth - textX - ([kind isEqual:@"busy"] ? 38 : 14);
            t.frame = NSMakeRect(textX, 8, textWidth, 18);
            NSTextField *sub = MakeLabel(item[@"subtitle"], [NSFont systemFontOfSize:12 weight:NSFontWeightRegular], NSColor.secondaryLabelColor, NO);
            sub.frame = NSMakeRect(textX, 27, textWidth, 16);
            [row addSubview:t];
            [row addSubview:sub];
        } else if ([kind isEqual:@"createPassword"]) {
            NSImage *appIcon = PasswordsAppIcon();
            if (appIcon) {
                NSImageView *iv = [NSImageView imageViewWithImage:appIcon];
                iv.frame = NSMakeRect(14, (h - 20) / 2.0, 20, 20);
                [row addSubview:iv];
            }
            textX = 42.0;
            NSTextField *t = MakeLabel(item[@"title"], [NSFont systemFontOfSize:14 weight:NSFontWeightRegular], NSColor.labelColor, NO);
            t.frame = NSMakeRect(textX, (h - 18) / 2.0, panelWidth - textX - 12, 18);
            [row addSubview:t];
        } else if ([kind isEqual:@"openPasswords"]) {
            NSString *subtitle = item[@"subtitle"];
            if (subtitle.length) {
                NSTextField *t = MakeLabel(item[@"title"], [NSFont systemFontOfSize:14 weight:NSFontWeightRegular], NSColor.labelColor, NO);
                t.frame = NSMakeRect(14, 5, panelWidth - 28, 18);
                NSTextField *sub = MakeLabel(subtitle, [NSFont systemFontOfSize:12 weight:NSFontWeightRegular], NSColor.secondaryLabelColor, NO);
                sub.frame = NSMakeRect(14, 24, panelWidth - 28, 16);
                [row addSubview:t];
                [row addSubview:sub];
            } else {
                NSTextField *t = MakeLabel(item[@"title"], [NSFont systemFontOfSize:14 weight:NSFontWeightRegular], NSColor.labelColor, NO);
                t.frame = NSMakeRect(14, (h - 18) / 2.0, panelWidth - 28, 18);
                [row addSubview:t];
            }
        } else {
            NSImageView *iv = [NSImageView imageViewWithImage:VerticalKeyImage()];
            iv.frame = NSMakeRect(15, (h - 22) / 2.0, 12, 22);
            iv.contentTintColor = [NSColor.labelColor colorWithAlphaComponent:dark ? 0.78 : 0.6];
            textX = 36.0;
            BOOL emptyTitle = [item[@"emptyTitle"] boolValue];
            NSTextField *t = MakeLabel(item[@"title"], [NSFont systemFontOfSize:14 weight:NSFontWeightRegular],
                                       emptyTitle ? [NSColor.labelColor colorWithAlphaComponent:0.38] : NSColor.labelColor, NO);
            t.frame = NSMakeRect(textX, 5, panelWidth - textX - 12, 18);
            NSTextField *sub = MakeLabel(item[@"subtitle"], [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular], NSColor.secondaryLabelColor, NO);
            sub.frame = NSMakeRect(textX, 23, panelWidth - textX - 12, 16);
            [row addSubview:iv];
            [row addSubview:t];
            [row addSubview:sub];
        }

        [doc addSubview:row];
        [sRowViews addObject:row];
        rowY += h;
    }

    scroll.documentView = doc;
    [root addSubview:scroll];
    sPanel.contentView = effect;
    sPanelHostWindow = hostWindow;

    BOOL appears = !sPanel.visible || sPanel.ignoresMouseEvents;
    sPanel.ignoresMouseEvents = NO;
    if (appears && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        // Out of the field, which is above it or, if there's no room, below.
        NSRect field = [browserView.window convertRectToScreen:[browserView convertRect:browserView.bounds toView:nil]];
        BOOL below = NSMidY(panelFrame) < NSMaxY(field) - sPanelFieldRect.origin.y * NSHeight(field) / MAX(sPanelViewport.height, 1);
        [sPanel setFrame:NSOffsetRect(panelFrame, 0, below ? 8 : -8) display:YES];
    } else {
        [sPanel setFrame:panelFrame display:YES];
    }
    if (appears) sPanel.alphaValue = 0;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.2;
        context.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.2 :0.9 :0.3 :1];
        [sPanel.animator setFrame:panelFrame display:YES];
        sPanel.animator.alphaValue = 1;
    }];
    if (sPanel.parentWindow != hostWindow) {
        if (sPanel.parentWindow) [sPanel.parentWindow removeChildWindow:sPanel];
        [hostWindow addChildWindow:sPanel ordered:NSWindowAbove];
    }
    [sPanel orderFront:nil];
    SendPanelState();
}

static void BuildUnlockedMenu(void) {
    NSString *typed = [sPanelFieldKind isEqual:@"username"] ? (sPanelTyped ?: @"") : @"";
    NSString *typedLower = typed.lowercaseString;
    NSString *localMatch = [typedLower containsString:@"@"] ? [typedLower componentsSeparatedByString:@"@"].firstObject : @"";
    NSString *fallbackHost = DisplayHost(sPanelExpectedOrigin);

    if ([sPanelFieldKind isEqual:@"otp"]) {
        NSMutableArray<NSDictionary *> *built = [NSMutableArray array];
        for (NSDictionary *e in sAllOtps) {
            if (![e isKindOfClass:NSDictionary.class]) continue;
            NSString *domain = [e[@"domain"] isKindOfClass:NSString.class] ? e[@"domain"] : @"";
            NSString *username = [e[@"username"] isKindOfClass:NSString.class] ? e[@"username"] : @"";
            NSString *source = [e[@"source"] isKindOfClass:NSString.class] ? e[@"source"] : @"";
            [built addObject:@{
                @"kind" : @"otp",
                @"username" : username,
                @"domain" : domain,
                @"source" : source,
                @"title" : domain.length ? [NSString stringWithFormat:@"Verification code for “%@”", domain] : @"Verification code",
                @"subtitle" : username.length ? username : @"iCloud Passwords",
            }];
        }
        [built addObject:@{
            @"kind" : @"openPasswords",
            @"title" : @"Open Passwords App",
            @"subtitle" : built.count ? @"" : @"Look up and create passwords.",
        }];
        sPanelItems = built;
        sPanelNote = nil;
        sPanelShowHeader = YES;
        sSelectedIndex = sAllOtps.count ? 0 : -1;
        RenderPanel();
        return;
    }

    if ([sPanelFieldKind isEqual:@"password"] && sPanelIsNewPassword) {
        sPanelItems = @[ @{ @"kind" : @"createPassword", @"title" : @"Create New Strong Password…" } ];
        sPanelNote = @"You can create a strong password in the Passwords app.";
        sPanelShowHeader = YES;
        sSelectedIndex = -1;
        RenderPanel();
        return;
    }

    NSArray<NSString *> *domains = DisplayDomains(sAllLogins, fallbackHost);
    NSMutableArray<NSDictionary *> *primary = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *secondary = [NSMutableArray array];
    for (NSUInteger i = 0; i < sAllLogins.count; i++) {
        NSDictionary *e = sAllLogins[i];
        NSString *u = [e[@"username"] isKindOfClass:NSString.class] ? e[@"username"] : @"";
        NSString *uLower = u.lowercaseString;
        NSDictionary *item = @{
            @"kind" : @"login",
            @"username" : u,
            @"emptyTitle" : @(u.length == 0),
            @"title" : u.length ? u : @"no user name",
            @"subtitle" : domains[i],
        };
        if (!typedLower.length || [uLower hasPrefix:typedLower]) [primary addObject:item];
        else if (localMatch.length && [uLower hasPrefix:localMatch]) [secondary addObject:item];
    }
    NSMutableArray<NSDictionary *> *matched = [NSMutableArray arrayWithArray:primary];
    [matched addObjectsFromArray:secondary];
    if (!matched.count && typed.length > 0) {
        DismissPanel(YES);
        return;
    }
    [matched addObject:@{
        @"kind" : @"openPasswords",
        @"title" : @"Open Passwords App",
        @"subtitle" : matched.count ? @"" : @"Look up and create passwords.",
    }];
    sPanelItems = matched;
    sPanelNote = nil;
    sPanelShowHeader = YES;
    sSelectedIndex = -1;
    RenderPanel();
}

/// Until the code is on screen. The browser takes seconds to start, and longer the first time.
static void ShowBusyPanel(void) {
    sPanelItems = @[ @{
        @"kind" : @"busy",
        @"title" : @"Connecting to Passwords…",
        @"subtitle" : @"This can take a few seconds.",
    } ];
    sPanelNote = nil;
    sPanelShowHeader = NO;
    sPanelLoading = YES;
    sSelectedIndex = -1;
    RenderPanel();
}

static void ShowLockedPanel(void) {
    sPanelItems = @[ @{
        @"kind" : @"unlock",
        @"title" : @"Enable Password AutoFill",
        @"subtitle" : @"Fill in logins from iCloud.",
    } ];
    sPanelNote = nil;
    sPanelShowHeader = NO;
    sSelectedIndex = 0;
    RenderPanel();
}

#pragma mark Anonymous-Pipe Bridge

static NSString *const kNoBrowser = @"No browser that Apple has approved is installed.";

static void Explain(NSString *missing) {
    BOOL browser = [missing isEqual:@"browser"];
    NSAlert *alert = [NSAlert new];
    alert.messageText = browser ? @"Passwords Needs Another Browser" : @"Apple Passwords Didn’t Answer";
    alert.informativeText = browser
        ? @"Apple only shares passwords with browsers it has approved. Install Chrome, Firefox, Edge, Brave, Vivaldi, Zen or Helium. You don’t have to open it."
        : @"Make sure the Passwords app is set up on this Mac, then try again.";
    NSWindow *window = NSApp.mainWindow;
    if (window) [alert beginSheetModalForWindow:window completionHandler:nil];
    else [alert runModal];
}

static void FailAll(NSString *error) {
    NSArray *waiters = [sBridgeWaiters copy];
    [sBridgeWaiters removeAllObjects];
    for (void (^waiter)(BOOL, NSString *) in waiters) waiter(NO, error);

    NSDictionary *pending = [sPending copy];
    [sPending removeAllObjects];
    for (void (^reply)(NSDictionary *) in pending.allValues) reply(@{ @"ok" : @NO, @"error" : error ?: @"Passwords bridge stopped." });
}

static void StopBridge(NSString *error) {
    DismissPanel(YES);
    BroadcastLock();
    [sBridgeInput closeAndReturnError:nil];
    sBridgeInput = nil;
    if (sBridge.running) [sBridge terminate];
    sBridge = nil;
    sBridgeReady = NO;
    sState = @"disconnected";
    if (sPinAlert) {
        NSWindow *sheet = sPinAlert.window;
        if (sheet.sheetParent) [sheet.sheetParent endSheet:sheet returnCode:NSModalResponseAbort];
        else [NSApp abortModal];
        sPinAlert = nil;
    }
    sPinOpen = NO;
    ClearPendingUnlock();
    FailAll(error);
    sLastError = nil;
}

static void QueryAndShow(RTWebPage *page, NSString *fieldId, NSString *fieldKind);

static void HandleBridgeMessage(NSData *data) {
    NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![msg isKindOfClass:NSDictionary.class]) return;
    if ([msg[@"missing"] isKindOfClass:NSString.class]) {
        NSString *missing = msg[@"missing"];
        StopBridge(kNoBrowser);
        Explain(missing);
        return;
    }
    if ([msg[@"error"] isKindOfClass:NSString.class] && !msg[@"id"]) {
        sLastError = msg[@"error"];
        return;
    }
    if ([msg[@"event"] isEqual:@"state"]) {
        if ([msg[@"state"] isKindOfClass:NSString.class]) SetState(msg[@"state"]);
        return;
    }
    if ([msg[@"event"] isEqual:@"oneTimeCodeAvailable"]) {
        if (sPanelPage && [sPanelFieldKind isEqual:@"otp"] && sBridgeReady && [sState isEqual:@"unlocked"]) {
            QueryAndShow(sPanelPage, sPanelFieldId, @"otp");
        }
        return;
    }
    if ([msg[@"state"] isKindOfClass:NSString.class]) SetState(msg[@"state"]);

    NSNumber *identifier = [msg[@"id"] isKindOfClass:NSNumber.class] ? msg[@"id"] : nil;
    if (!identifier) return;
    void (^reply)(NSDictionary *) = sPending[identifier];
    if (!reply) return;
    [sPending removeObjectForKey:identifier];
    reply(msg);
}

static NSTimeInterval DeadlineSecondsForAction(NSString *action) {
    if ([action isEqual:@"getPassword"] || [action isEqual:@"readOneTimeCode"]) return 70;
    if ([action isEqual:@"verifyPin"]) return 20;
    return 10;
}

static void SendBridge(NSString *action, NSDictionary *params, void (^done)(NSDictionary *reply)) {
    if (!sBridgeInput) return done ? done(@{ @"ok" : @NO, @"error" : @"Not connected." }) : (void)0;
    if (!sBridgeReady && ![action isEqual:@"status"]) return done ? done(@{ @"ok" : @NO, @"error" : @"Bridge is starting." }) : (void)0;
    NSTimeInterval timeoutSeconds = DeadlineSecondsForAction(action);
    uint64_t deadlineMs = (uint64_t)(NSDate.date.timeIntervalSince1970 * 1000.0) + (uint64_t)(timeoutSeconds * 1000.0);
    NSNumber *identifier = @(++sNextID);
    NSMutableDictionary *payload = [NSMutableDictionary dictionaryWithDictionary:params ?: @{}];
    payload[@"id"] = identifier;
    payload[@"action"] = action;
    payload[@"deadlineMs"] = @(deadlineMs);
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json || json.length > kMaxBridgeLineLength) return done ? done(@{ @"ok" : @NO, @"error" : @"Invalid request." }) : (void)0;
    if (done) {
        sPending[identifier] = done;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            void (^expired)(NSDictionary *) = sPending[identifier];
            if (!expired) return;
            [sPending removeObjectForKey:identifier];
            expired(@{ @"ok" : @NO, @"error" : @"Timed out waiting for Apple Passwords." });
        });
    }
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    NSError *writeError = nil;
    if (![sBridgeInput writeData:line error:&writeError]) {
        StopBridge(@"The Passwords bridge disconnected.");
    }
}

static void EnsureBridge(void (^done)(BOOL ok, NSString *error)) {
    if (sBridgeReady && sBridgeInput) return done(YES, nil);
    if (!sBridgeWaiters) sBridgeWaiters = [NSMutableArray array];
    if (!sPending) sPending = [NSMutableDictionary dictionary];
    [sBridgeWaiters addObject:done];
    if (sBridge) return;

    sLastError = nil;
    NSString *dir = StateDir();
    if (!EnsurePrivateStateDir(dir)) return StopBridge(@"Couldn’t prepare the Passwords folder.");
    NSString *helper = Helper();
    if (!IsValidHelperExecutable(helper)) return StopBridge(@"apple-passwords has invalid permissions.");

    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:helper];
    task.arguments = @[ @"--bridge", dir ];
    NSPipe *inPipe = [NSPipe pipe], *outPipe = [NSPipe pipe];
    task.standardInput = inPipe;
    task.standardOutput = outPipe;
    if (![task launchAndReturnError:nil]) return StopBridge(@"Couldn’t start apple-passwords.");

    sBridge = task;
    sBridgeInput = inPipe.fileHandleForWriting;
    sBridgeReady = NO;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileHandle *out = outPipe.fileHandleForReading;
        NSMutableData *buf = [NSMutableData data];
        for (;;) {
            NSData *chunk = [out availableData];
            if (!chunk.length) break;
            [buf appendData:chunk];
            for (;;) {
                NSRange nl = [buf rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0, buf.length)];
                if (nl.location == NSNotFound) break;
                if (nl.location > kMaxBridgeLineLength) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (sBridge == task) StopBridge(@"Passwords bridge sent an oversized response.");
                    });
                    return;
                }
                NSData *line = [buf subdataWithRange:NSMakeRange(0, nl.location)];
                [buf replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
                if (!line.length) continue;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (sBridge != task) return;
                    NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
                    if ([msg isKindOfClass:NSDictionary.class] && [msg[@"ready"] boolValue]) {
                        SendBridge(@"status", nil, ^(NSDictionary *reply) {
                            if (sBridge != task) return;
                            BOOL ok = [reply[@"ok"] boolValue];
                            if ([reply[@"state"] isKindOfClass:NSString.class]) SetState(reply[@"state"]);
                            sBridgeReady = ok;
                            NSArray *waiters = [sBridgeWaiters copy];
                            [sBridgeWaiters removeAllObjects];
                            for (void (^waiter)(BOOL, NSString *) in waiters) {
                                waiter(ok, ok ? nil : (reply[@"error"] ?: @"Couldn’t connect to Apple Passwords."));
                            }
                            if (!ok) StopBridge(reply[@"error"] ?: @"Couldn’t connect to Apple Passwords.");
                        });
                        return;
                    }
                    HandleBridgeMessage(line);
                });
            }
            if (buf.length > kMaxBridgeLineLength) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (sBridge == task) StopBridge(@"Passwords bridge sent an oversized response.");
                });
                return;
            }
        }
        [task waitUntilExit];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sBridge != task) return;
            StopBridge(sLastError ?: @"The Passwords bridge stopped.");
        });
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kBridgeStartupTimeoutSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (sBridge == task && !sBridgeReady) StopBridge(sLastError ?: @"Timed out starting Apple Passwords.");
    });
}

#pragma mark Native 6-Digit PIN Dialog

static NSString *DigitsOnly(NSString *raw) {
    NSCharacterSet *nonDigits = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    return [[raw componentsSeparatedByCharactersInSet:nonDigits] componentsJoinedByString:@""];
}

@interface RTPINView : NSView
@property (nonatomic, copy, readonly) NSString *code;
@property (nonatomic, copy) void (^onComplete)(NSString *code);
- (void)clearDigits;
@end

@implementation RTPINView {
    unichar _digits[6];
    NSUInteger _cursor;
    BOOL _focused;
}

- (instancetype)init {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, 260, 46)])) return nil;
    _cursor = 0;
    return self;
}

- (void)dealloc { memset_s(_digits, sizeof(_digits), 0, sizeof(_digits)); }

- (void)clearDigits {
    memset_s(_digits, sizeof(_digits), 0, sizeof(_digits));
    _cursor = 0;
    [self setNeedsDisplay:YES];
}

- (BOOL)acceptsFirstResponder { return YES; }

- (BOOL)canBecomeKeyView { return YES; }

- (BOOL)becomeFirstResponder {
    _focused = YES;
    [self setNeedsDisplay:YES];
    return YES;
}

- (BOOL)resignFirstResponder {
    _focused = NO;
    [self setNeedsDisplay:YES];
    return YES;
}

- (NSString *)code {
    NSMutableString *out = [NSMutableString stringWithCapacity:6];
    for (NSUInteger i = 0; i < 6; i++) if (_digits[i]) [out appendFormat:@"%C", _digits[i]];
    return out;
}

- (BOOL)isComplete {
    for (NSUInteger i = 0; i < 6; i++) if (!_digits[i]) return NO;
    return YES;
}

- (void)fireIfComplete {
    if ([self isComplete] && self.onComplete) self.onComplete(self.code);
}

- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _cursor = MIN(5, (NSUInteger)MAX(0, floor(pt.x / 44.0)));
    [self setNeedsDisplay:YES];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if ((event.modifierFlags & NSEventModifierFlagCommand) && [event.charactersIgnoringModifiers.lowercaseString isEqual:@"v"]) {
        [self paste:nil];
        return YES;
    }
    return [super performKeyEquivalent:event];
}

- (void)paste:(id)sender {
    NSString *digits = DigitsOnly([NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString]);
    if (!digits.length) return;
    NSUInteger start = digits.length >= 6 ? 0 : _cursor;
    for (NSUInteger i = 0; i < digits.length && start + i < 6; i++) {
        _digits[start + i] = [digits characterAtIndex:i];
        _cursor = MIN(5, start + i + 1);
    }
    [self setNeedsDisplay:YES];
    [self fireIfComplete];
}

- (void)keyDown:(NSEvent *)event {
    NSString *chars = event.characters;
    if (!chars.length) return;
    unichar ch = [chars characterAtIndex:0];
    if (ch >= '0' && ch <= '9') {
        _digits[_cursor] = ch;
        if (_cursor < 5) _cursor++;
        [self setNeedsDisplay:YES];
        [self fireIfComplete];
        return;
    }
    if (ch == NSDeleteCharacter || ch == NSBackspaceCharacter || ch == 0x7f) {
        if (_digits[_cursor]) _digits[_cursor] = 0;
        else if (_cursor > 0) {
            _cursor--;
            _digits[_cursor] = 0;
        }
        [self setNeedsDisplay:YES];
        return;
    }
    if (ch == NSLeftArrowFunctionKey) { if (_cursor > 0) _cursor--; [self setNeedsDisplay:YES]; return; }
    if (ch == NSRightArrowFunctionKey) { if (_cursor < 5) _cursor++; [self setNeedsDisplay:YES]; return; }
    [super keyDown:event];
}

- (void)drawRect:(NSRect)dirtyRect {
    CGFloat boxW = 36, boxH = 42, gap = 8;
    CGFloat y = (NSHeight(self.bounds) - boxH) / 2.0;
    NSDictionary *attrs = @{
        NSFontAttributeName : [NSFont monospacedDigitSystemFontOfSize:22 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName : NSColor.labelColor,
    };
    for (NSUInteger i = 0; i < 6; i++) {
        NSRect rect = NSMakeRect(i * (boxW + gap) + 1, y, boxW, boxH);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:6 yRadius:6];
        [NSColor.textBackgroundColor setFill];
        [path fill];
        BOOL active = _focused && i == _cursor;
        [active ? NSColor.controlAccentColor : [NSColor.separatorColor colorWithAlphaComponent:0.8] setStroke];
        path.lineWidth = active ? 2.0 : 1.0;
        [path stroke];
        if (_digits[i]) {
            NSString *s = [NSString stringWithCharacters:&_digits[i] length:1];
            NSSize sz = [s sizeWithAttributes:attrs];
            [s drawAtPoint:NSMakePoint(NSMidX(rect) - sz.width / 2.0, NSMidY(rect) - sz.height / 2.0) withAttributes:attrs];
        }
    }
}

@end

static void ShowAlert(NSString *title, NSString *message, NSWindow *hostWindow) {
    if (!message.length) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = title ?: @"Apple Passwords";
    alert.informativeText = message;
    [alert addButtonWithTitle:@"OK"];
    NSWindow *window = (hostWindow && hostWindow.visible && !hostWindow.miniaturized && !hostWindow.attachedSheet)
        ? hostWindow
        : ((NSApp.keyWindow && !NSApp.keyWindow.attachedSheet) ? NSApp.keyWindow : nil);
    if (window) [alert beginSheetModalForWindow:window completionHandler:nil];
    else [alert runModal];
}

static void ShowUnlockError(NSString *error, NSWindow *hostWindow) {
    ShowAlert(@"Couldn’t Unlock Apple Passwords", error, hostWindow);
}

static BOOL IsHelperOrSelfFrontmost(void) {
    NSString *front = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
    if (!front.length || [front isEqual:NSBundle.mainBundle.bundleIdentifier]) return YES;
    for (NSString *prefix in @[
        @"com.apple.PasswordManager",
        @"com.apple.Passwords",
        @"com.apple.AuthenticationServices",
        @"com.apple.CoreServicesUIAgent",
        @"com.apple.UserNotificationCenter",
        @"com.apple.notificationcenterui",
    ]) {
        if ([front hasPrefix:prefix]) return YES;
    }
    return NO;
}

static void PromptPIN(NSWindow *hostWindow, NSString *message, void (^done)(BOOL unlocked, NSString *error, BOOL explained)) {
    NSAlert *alert = [NSAlert new];
    NSImage *icon = PasswordsAppIcon();
    if (icon) alert.icon = icon;
    alert.messageText = @"Enable Password AutoFill";
    alert.informativeText = message ?: @"A verification code has been generated by your Mac. Enter the code to continue.";
    RTPINView *pinView = [RTPINView new];
    alert.accessoryView = pinView;
    [alert addButtonWithTitle:@"Unlock"];
    [alert addButtonWithTitle:@"Cancel"];
    __weak NSAlert *weakAlert = alert;
    pinView.onComplete = ^(NSString *code) { [weakAlert.buttons.firstObject performClick:nil]; };
    [alert layout];
    alert.window.initialFirstResponder = pinView;
    NSDate *openedAt = [NSDate date];
    __block BOOL reclaiming = NO;
    __block NSMutableArray *observers = [NSMutableArray array];

    void (^removeObservers)(void) = ^{
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        NSNotificationCenter *wnc = NSWorkspace.sharedWorkspace.notificationCenter;
        for (id obs in observers) {
            [nc removeObserver:obs];
            [wnc removeObserver:obs];
        }
        [observers removeAllObjects];
    };

    void (^focusPIN)(BOOL allowActivate) = ^(BOOL allowActivate) {
        if (sPinAlert != alert || !alert.window.isVisible) return;
        if (!NSApp.active) {
            if (!allowActivate || !IsHelperOrSelfFrontmost()) return;
            [NSApp activate];
        }
        if (!alert.window.isKeyWindow) [alert.window makeKeyAndOrderFront:nil];
        if (alert.window.firstResponder != pinView) [alert.window makeFirstResponder:pinView];
    };

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    NSNotificationCenter *wnc = NSWorkspace.sharedWorkspace.notificationCenter;
    [observers addObject:[nc addObserverForName:NSWindowDidBecomeKeyNotification object:alert.window queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (sPinAlert == alert && alert.window.firstResponder != pinView) {
            [alert.window makeFirstResponder:pinView];
        }
    }]];
    // Apple's PasswordManagerBrowserExtensionHelper (LSUIElement) can steal focus shortly after
    // requestChallenge displays the 6-digit code; reclaim focus once settled, without fighting
    // the user if they switch to another regular app.
    void (^maybeReclaim)(void) = ^{
        if (sPinAlert != alert || reclaiming || -[openedAt timeIntervalSinceNow] > 2.5) return;
        if (!IsHelperOrSelfFrontmost()) return;
        reclaiming = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            reclaiming = NO;
            focusPIN(YES);
        });
    };
    [observers addObject:[nc addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        maybeReclaim();
    }]];
    [observers addObject:[wnc addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        maybeReclaim();
    }]];
    // Stop retrying once the user has left Radian after the initial pairing handoff.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2600 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (sPinAlert != alert) return;
        for (id obs in [observers copy]) {
            [nc removeObserver:obs];
            [wnc removeObserver:obs];
        }
        [observers removeAllObjects];
    });

    [NSApp activate];

    void (^handled)(NSModalResponse) = ^(NSModalResponse response) {
        removeObservers();
        sPinAlert = nil;
        NSString *pin = DigitsOnly(pinView.code);
        [pinView clearDigits];
        if (response != NSAlertFirstButtonReturn) {
            if (response != NSModalResponseAbort && sBridgeReady) SendBridge(@"cancelChallenge", nil, nil);
            sPinOpen = NO;
            return done(NO, nil, YES);
        }
        if (pin.length != 6) {
            dispatch_async(dispatch_get_main_queue(), ^{
                PromptPIN(hostWindow, @"Enter the 6-digit verification code.", done);
            });
            return;
        }
        SendBridge(@"verifyPin", @{ @"pin" : pin }, ^(NSDictionary *reply) {
            if ([reply[@"state"] isKindOfClass:NSString.class]) SetState(reply[@"state"]);
            if ([reply[@"ok"] boolValue] && [sState isEqual:@"unlocked"]) {
                sPinOpen = NO;
                return done(YES, nil, NO);
            }
            if ([sState isEqual:@"no_helper"] || !sBridgeReady) {
                sPinOpen = NO;
                if ([sState isEqual:@"no_helper"]) Explain(@"no_helper");
                return done(NO, reply[@"error"] ?: @"Apple Passwords helper disconnected.", [sState isEqual:@"no_helper"]);
            }
            NSString *nextMsg = [reply[@"newCode"] boolValue]
                ? @"That code didn’t work. Enter the new 6-digit code shown on your screen."
                : (reply[@"error"] ?: @"Incorrect code. Try again.");
            dispatch_async(dispatch_get_main_queue(), ^{
                PromptPIN(hostWindow, nextMsg, done);
            });
        });
    };

    sPinAlert = alert;
    NSWindow *window = (hostWindow && hostWindow.visible && !hostWindow.miniaturized && !hostWindow.attachedSheet)
        ? hostWindow
        : ((NSApp.keyWindow && !NSApp.keyWindow.attachedSheet) ? NSApp.keyWindow : nil);
    dispatch_async(dispatch_get_main_queue(), ^{ focusPIN(YES); });
    if (window) {
        [window makeKeyAndOrderFront:nil];
        [alert beginSheetModalForWindow:window completionHandler:handled];
        for (NSNumber *ms in @[ @50, @200, @450, @900 ]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms.integerValue * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                focusPIN(YES);
            });
        }
    } else {
        handled([alert runModal]);
    }
}

static void Unlock(NSWindow *hostWindow, void (^done)(BOOL unlocked, NSString *error, BOOL explained)) {
    if (sPinOpen) return done(NO, @"Pairing is already open.", YES);
    sPinOpen = YES;
    EnsureBridge(^(BOOL ok, NSString *error) {
        if (!ok) {
            sPinOpen = NO;
            BOOL explained = [error isEqual:kNoBrowser];
            return done(NO, error, explained);
        }
        if ([sState isEqual:@"unlocked"]) {
            sPinOpen = NO;
            return done(YES, nil, NO);
        }
        if ([sState isEqual:@"no_helper"]) {
            sPinOpen = NO;
            Explain(@"no_helper");
            return done(NO, @"Apple Passwords helper unavailable.", YES);
        }
        SendBridge(@"requestChallenge", @{ @"ifNeeded" : @YES }, ^(NSDictionary *reply) {
            if ([reply[@"state"] isKindOfClass:NSString.class]) SetState(reply[@"state"]);
            if ([sState isEqual:@"unlocked"]) {
                sPinOpen = NO;
                return done(YES, nil, NO);
            }
            if (![reply[@"ok"] boolValue]) {
                sPinOpen = NO;
                return done(NO, reply[@"error"] ?: @"Couldn’t start pairing.", NO);
            }
            PromptPIN(hostWindow, nil, done);
        });
    });
}

#pragma mark Panel Actions & Page Protocol

static void QueryAndShow(RTWebPage *page, NSString *fieldId, NSString *fieldKind) {
    NSUInteger gen = ++sQueryGen;
    if (!sBridgeReady || ![sState isEqual:@"unlocked"]) {
        sPanelLoading = NO;
        if (sPanelHasValue && !sPanelForce) DismissPanel(YES);
        else ShowLockedPanel();
        return;
    }
    sPanelLoading = YES;
    [page findURL:^(NSString *url) {
        NSString *expectedOrigin = OriginOfURL(url);
        if (gen != sQueryGen || sPanelPage != page || ![sPanelFieldId isEqual:fieldId]) return;
        if (!expectedOrigin || !NSApp.active) return DismissPanel(YES);
        sPanelExpectedOrigin = expectedOrigin;
        if ([fieldKind isEqual:@"otp"]) {
            SendBridge(@"getOneTimeCodes", @{ @"tabId" : @(page.tabID), @"url" : url }, ^(NSDictionary *reply) {
                if (gen != sQueryGen || sPanelPage != page || ![sPanelFieldId isEqual:fieldId]) return;
                sPanelLoading = NO;
                if (![reply[@"ok"] boolValue]) {
                    if (![sState isEqual:@"unlocked"]) ShowLockedPanel();
                    else DismissPanel(YES);
                    return;
                }
                [page findCommittedURL:^(NSString *currentURL) {
                    if (gen != sQueryGen || sPanelPage != page || ![sPanelFieldId isEqual:fieldId]) return;
                    if (![OriginOfURL(currentURL) isEqual:expectedOrigin]) return DismissPanel(YES);
                    NSArray *entries = [reply[@"entries"] isKindOfClass:NSArray.class] ? reply[@"entries"] : @[];
                    sAllOtps = entries;
                    BuildUnlockedMenu();
                }];
            });
        } else {
            SendBridge(@"getLogins", @{ @"tabId" : @(page.tabID), @"url" : url }, ^(NSDictionary *reply) {
                if (gen != sQueryGen || sPanelPage != page || ![sPanelFieldId isEqual:fieldId]) return;
                sPanelLoading = NO;
                if (![reply[@"ok"] boolValue]) {
                    if (![sState isEqual:@"unlocked"]) ShowLockedPanel();
                    else DismissPanel(YES);
                    return;
                }
                [page findCommittedURL:^(NSString *currentURL) {
                    if (gen != sQueryGen || sPanelPage != page || ![sPanelFieldId isEqual:fieldId]) return;
                    if (![OriginOfURL(currentURL) isEqual:expectedOrigin]) return DismissPanel(YES);
                    NSArray *logins = [reply[@"logins"] isKindOfClass:NSArray.class] ? reply[@"logins"] : @[];
                    sAllLogins = logins;
                    BuildUnlockedMenu();
                }];
            });
        }
    }];
}

static NSDictionary *MatchUniqueOtp(NSArray *entries, NSString *username, NSString *domain, NSString *source) {
    if (![entries isKindOfClass:NSArray.class] || !entries.count) return nil;
    BOOL anyUser = NO, anyDomain = NO, anySource = NO;
    for (id item in entries) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        if ([item[@"username"] isKindOfClass:NSString.class] && [item[@"username"] length]) anyUser = YES;
        if ([item[@"domain"] isKindOfClass:NSString.class] && [item[@"domain"] length]) anyDomain = YES;
        if ([item[@"source"] isKindOfClass:NSString.class] && [item[@"source"] length]) anySource = YES;
    }
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSMutableSet<NSString *> *codes = [NSMutableSet set];
    for (id item in entries) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *u = [item[@"username"] isKindOfClass:NSString.class] ? item[@"username"] : @"";
        NSString *d = [item[@"domain"] isKindOfClass:NSString.class] ? item[@"domain"] : @"";
        NSString *s = [item[@"source"] isKindOfClass:NSString.class] ? item[@"source"] : @"";
        NSString *code = [item[@"code"] isKindOfClass:NSString.class] ? item[@"code"] : @"";
        if (!code.length) continue;
        if ((username.length && u.length && ![u isEqual:username]) || (username.length && anyUser && !u.length)) continue;
        if ((domain.length && d.length && ![d isEqual:domain]) || (domain.length && anyDomain && !d.length)) continue;
        if ((source.length && s.length && ![s isEqual:source]) || (source.length && anySource && !s.length)) continue;
        [matches addObject:item];
        [codes addObject:code];
    }
    return (matches.count && codes.count == 1) ? matches.firstObject : nil;
}

static void OpenPasswordsFallback(void) {
    NSString *appPath = @"/System/Applications/Passwords.app";
    if ([NSFileManager.defaultManager fileExistsAtPath:appPath]) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:appPath]];
    }
}

static void ActivateItemAtIndex(NSInteger index) {
    if (index < 0 || (NSUInteger)index >= sPanelItems.count || !sPanelPage) return;
    NSDictionary *item = sPanelItems[index];
    RTWebPage *page = sPanelPage;
    NSString *fieldId = sPanelFieldId;
    NSString *expectedOrigin = sPanelExpectedOrigin;
    BOOL hasPasswordField = sPanelHasPasswordField;
    NSInteger inputVersion = sPanelInputVersion;
    NSString *kind = item[@"kind"];
    if ([kind isEqual:@"busy"]) return;

    if ([kind isEqual:@"unlock"] && !sBridgeReady && !sPinOpen && !sUnlockPage) ShowBusyPanel();
    else DismissPanel(YES);

    if ([kind isEqual:@"unlock"]) {
        if (sPinOpen || sUnlockPage != nil) return;
        NSWindow *hostWindow = RTBrowserView(page.tabID).window;
        // The view inside the browser view that has the keyboard. The browser view itself doesn't pass keys on.
        __weak NSView *typing = [hostWindow.firstResponder isKindOfClass:NSView.class] ? (NSView *)hostWindow.firstResponder : nil;
        [page findURL:^(NSString *url) {
            if (sPinOpen || sUnlockPage != nil || !IsAllowedURL(url) || !NSApp.active) return DismissPanel(YES);
            sUnlockPage = page;
            sUnlockFieldId = fieldId;
            Unlock(hostWindow, ^(BOOL unlocked, NSString *error, BOOL explained) {
                RTWebPage *pendingPage = sUnlockPage;
                NSString *pendingFieldId = sUnlockFieldId;
                if (pendingPage == page && [pendingFieldId isEqual:fieldId]) ClearPendingUnlock();
                if (sPanelItems.count && [sPanelItems[0][@"kind"] isEqual:@"busy"]) DismissPanel(YES);
                if (!unlocked) {
                    if (!explained && error.length) ShowUnlockError(error, hostWindow);
                    return;
                }
                if (pendingPage != page || ![sPages containsObject:page]) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSView *bv = RTBrowserView(page.tabID);
                    NSWindow *win = bv.window;
                    if (bv && win && !bv.hiddenOrHasHiddenAncestor && NSApp.active) {
                        [win makeKeyAndOrderFront:nil];
                        [win makeFirstResponder:[typing isDescendantOf:bv] ? typing : bv];
                    }
                    // Wait briefly for CEF to finish restoring focus after the sheet closes, then refresh
                    // fresh geometry/inputVersion from the active field (so clicks always pass findURL:).
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        if (![sPages containsObject:page] || ![sState isEqual:@"unlocked"]) return;
                        if (sPanelPage && sPanelPage != page) return;
                        [page send:@"__refresh" detail:@{ @"fieldId" : pendingFieldId ?: @"", @"force" : @YES }];
                    });
                });
            });
        }];
        return;
    }

    if ([kind isEqual:@"openPasswords"] || [kind isEqual:@"createPassword"]) {
        NSString *paramKey = [kind isEqual:@"createPassword"] ? @"newPasswordUrl" : @"searchUrl";
        [page findURL:^(NSString *url) {
            if (!IsAllowedURL(url) || !NSApp.active) return;
            EnsureBridge(^(BOOL ok, NSString *error) {
                if (!ok) return OpenPasswordsFallback();
                SendBridge(@"launchPasswordsApp", @{ paramKey : url }, ^(NSDictionary *reply) {
                    if (![reply[@"ok"] boolValue]) OpenPasswordsFallback();
                });
            });
        }];
        return;
    }

    if ([kind isEqual:@"login"]) {
        NSString *username = [item[@"username"] isKindOfClass:NSString.class] ? item[@"username"] : @"";
        if (!hasPasswordField && username.length) {
            [page send:@"__fill" detail:@{ @"kind" : @"username", @"fieldId" : fieldId, @"username" : username, @"inputVersion" : @(inputVersion) }];
            return;
        }
        if (!sBridgeReady || ![sState isEqual:@"unlocked"]) return;
        NSWindow *hostWindow = RTBrowserView(page.tabID).window;
        [page findURL:^(NSString *url) {
            NSString *origin = OriginOfURL(url);
            if (!origin || !NSApp.active || (expectedOrigin && ![origin isEqual:expectedOrigin])) return;
            SendBridge(@"getPassword", @{ @"tabId" : @(page.tabID), @"url" : url, @"username" : username }, ^(NSDictionary *reply) {
                if (![reply[@"ok"] boolValue]) {
                    ShowAlert(@"Couldn’t Fill Password", reply[@"error"] ?: @"Apple Passwords didn’t return a password.", hostWindow);
                    return;
                }
                id credObj = reply[@"credential"];
                if (![credObj isKindOfClass:NSDictionary.class]) {
                    ShowAlert(@"Couldn’t Fill Password", @"Multiple or unavailable passwords matched this username. Open the Passwords app to choose one.", hostWindow);
                    return;
                }
                NSString *credUser = [credObj[@"username"] isKindOfClass:NSString.class] ? credObj[@"username"] : @"";
                NSString *credPass = [credObj[@"password"] isKindOfClass:NSString.class] ? credObj[@"password"] : @"";
                if (!credPass.length) {
                    ShowAlert(@"Couldn’t Fill Password", @"That saved account has no password. Open the Passwords app to inspect it.", hostWindow);
                    return;
                }
                [page findCommittedURL:^(NSString *currentURL) {
                    if (![sPages containsObject:page] || ![OriginOfURL(currentURL) isEqual:origin]) return;
                    [page send:@"__fill" detail:@{
                        @"kind" : @"password",
                        @"fieldId" : fieldId,
                        @"username" : credUser,
                        @"password" : credPass,
                        @"inputVersion" : @(inputVersion),
                    }];
                }];
            });
        }];
        return;
    }

    if ([kind isEqual:@"otp"]) {
        if (!sBridgeReady || ![sState isEqual:@"unlocked"]) return;
        NSString *username = [item[@"username"] isKindOfClass:NSString.class] ? item[@"username"] : @"";
        NSString *domain = [item[@"domain"] isKindOfClass:NSString.class] ? item[@"domain"] : @"";
        NSString *source = [item[@"source"] isKindOfClass:NSString.class] ? item[@"source"] : @"";
        NSWindow *hostWindow = RTBrowserView(page.tabID).window;
        [page findURL:^(NSString *url) {
            NSString *origin = OriginOfURL(url);
            if (!origin || !NSApp.active || (expectedOrigin && ![origin isEqual:expectedOrigin])) return;
            SendBridge(@"readOneTimeCode", @{ @"tabId" : @(page.tabID), @"url" : url, @"username" : username }, ^(NSDictionary *reply) {
                if (![reply[@"ok"] boolValue]) {
                    ShowAlert(@"Couldn’t Fill Verification Code", reply[@"error"] ?: @"Apple Passwords didn’t return a verification code.", hostWindow);
                    return;
                }
                NSDictionary *match = MatchUniqueOtp(reply[@"entries"], username, domain, source);
                NSString *code = match[@"code"];
                if (!code.length) {
                    ShowAlert(@"Couldn’t Fill Verification Code", @"No unique verification code matched this account. Open the Passwords app to copy it.", hostWindow);
                    return;
                }
                [page findCommittedURL:^(NSString *currentURL) {
                    if (![sPages containsObject:page] || ![OriginOfURL(currentURL) isEqual:origin]) return;
                    [page send:@"__fill" detail:@{
                        @"kind" : @"otp",
                        @"fieldId" : fieldId,
                        @"code" : code,
                        @"inputVersion" : @(inputVersion),
                    }];
                }];
            });
        }];
    }
}

/// Also YES if its window is gone, because then nobody knows.
static BOOL IsPrivate(RTWebPage *page) {
    NSWindow *window = RTBrowserView(page.tabID).window;
    for (RTBrowserWindow *each in RTBrowserWindow.all) if (each.window == window) return each.isPrivate;
    return YES;
}

static BOOL ParseGeometry(NSDictionary *msg, NSRect *outRect, NSSize *outViewport) {
    NSDictionary *r = [msg[@"rect"] isKindOfClass:NSDictionary.class] ? msg[@"rect"] : nil;
    NSDictionary *v = [msg[@"viewport"] isKindOfClass:NSDictionary.class] ? msg[@"viewport"] : nil;
    if (!r || !v) return NO;
    if (!IsFiniteNumber(r[@"x"]) || !IsFiniteNumber(r[@"y"]) || !IsFiniteNumber(r[@"width"]) || !IsFiniteNumber(r[@"height"])) return NO;
    if (!IsFiniteNumber(v[@"width"]) || !IsFiniteNumber(v[@"height"])) return NO;
    double vw = [v[@"width"] doubleValue], vh = [v[@"height"] doubleValue];
    if (vw <= 0 || vh <= 0 || vw > 20000 || vh > 20000) return NO;
    *outRect = NSMakeRect([r[@"x"] doubleValue], [r[@"y"] doubleValue], [r[@"width"] doubleValue], [r[@"height"] doubleValue]);
    *outViewport = NSMakeSize(vw, vh);
    return YES;
}

static void Received(RTWebPage *page, NSString *text) {
    if (!text) {
        if (sPanelPage == page) DismissPanel(NO);
        [sPages removeObject:page];
        return;
    }
    if (text.length > kMaxPageMessageLength) return;
    [sPages addObject:page];
    NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![msg isKindOfClass:NSDictionary.class]) return;
    NSString *kind = [msg[@"kind"] isKindOfClass:NSString.class] ? msg[@"kind"] : nil;
    if (!kind || !sPatch->on) return;

    if ([kind isEqual:@"dismiss"]) {
        NSString *fieldId = [msg[@"fieldId"] isKindOfClass:NSString.class] ? msg[@"fieldId"] : nil;
        if (sPanelPage == page && (!fieldId || [sPanelFieldId isEqual:fieldId])) DismissPanel(YES);
        return;
    }

    if ([kind isEqual:@"focus"]) {
        NSString *fieldId = [msg[@"fieldId"] isKindOfClass:NSString.class] ? msg[@"fieldId"] : nil;
        NSString *fieldKind = [msg[@"field"] isKindOfClass:NSString.class] ? msg[@"field"] : nil;
        if (!IsValidFieldString(fieldId, 64, NO) || ![@[ @"username", @"password", @"otp" ] containsObject:fieldKind ?: @""]) return;
        NSRect rect;
        NSSize viewport;
        if (!ParseGeometry(msg, &rect, &viewport)) return;
        NSString *typed = [msg[@"value"] isKindOfClass:NSString.class] ? msg[@"value"] : @"";
        if (typed.length > kMaxUsernameLength) return;

        // Avoid cancelling or flickering an active PIN pairing flow on the same field when focus returns.
        if (sPinOpen && sUnlockPage == page && [sUnlockFieldId isEqual:fieldId]) {
            sPanelFieldRect = rect;
            sPanelViewport = viewport;
            sPanelTyped = typed;
            sPanelInputVersion = [msg[@"inputVersion"] isKindOfClass:NSNumber.class] ? [msg[@"inputVersion"] integerValue] : sPanelInputVersion;
            return;
        }

        DismissPanel(YES);
        sPanelPage = page;
        sPanelFieldId = fieldId;
        sPanelFieldKind = fieldKind;
        sPanelIsNewPassword = [msg[@"isNewPassword"] boolValue];
        sPanelHasPasswordField = [msg[@"hasPasswordField"] boolValue];
        sPanelHasValue = [msg[@"hasValue"] boolValue];
        sPanelForce = [msg[@"force"] boolValue];
        sPanelTyped = typed;
        sPanelInputVersion = [msg[@"inputVersion"] isKindOfClass:NSNumber.class] ? [msg[@"inputVersion"] integerValue] : 0;
        sPanelFieldRect = rect;
        sPanelViewport = viewport;
        sAllLogins = @[];
        sAllOtps = @[];
        QueryAndShow(page, fieldId, fieldKind);
        return;
    }

    if ([kind isEqual:@"update"]) {
        NSString *fieldId = [msg[@"fieldId"] isKindOfClass:NSString.class] ? msg[@"fieldId"] : nil;
        if (sPanelPage != page || ![sPanelFieldId isEqual:fieldId]) return;
        NSRect rect;
        NSSize viewport;
        if (!ParseGeometry(msg, &rect, &viewport)) return;
        NSString *typed = [msg[@"value"] isKindOfClass:NSString.class] ? msg[@"value"] : @"";
        if (typed.length > kMaxUsernameLength) return;
        sPanelTyped = typed;
        sPanelFieldRect = rect;
        sPanelViewport = viewport;
        sPanelInputVersion = [msg[@"inputVersion"] isKindOfClass:NSNumber.class] ? [msg[@"inputVersion"] integerValue] : sPanelInputVersion;
        if (sPanelLoading) return;
        if (sBridgeReady && [sState isEqual:@"unlocked"]) BuildUnlockedMenu();
        else if (!typed.length) ShowLockedPanel();
        else DismissPanel(YES);
        return;
    }

    if ([kind isEqual:@"key"]) {
        NSString *fieldId = [msg[@"fieldId"] isKindOfClass:NSString.class] ? msg[@"fieldId"] : nil;
        NSString *key = [msg[@"key"] isKindOfClass:NSString.class] ? msg[@"key"] : nil;
        if (sPanelPage != page || ![sPanelFieldId isEqual:fieldId] || !sPanel.visible || !sPanelItems.count) return;
        if ([key isEqual:@"Escape"]) return DismissPanel(YES);
        if ([key isEqual:@"ArrowDown"]) {
            sSelectedIndex = sSelectedIndex < 0 ? 0 : (sSelectedIndex + 1) % (NSInteger)sPanelItems.count;
            UpdateRowHighlight(YES);
            return;
        }
        if ([key isEqual:@"ArrowUp"]) {
            sSelectedIndex = sSelectedIndex <= 0 ? (NSInteger)sPanelItems.count - 1 : sSelectedIndex - 1;
            UpdateRowHighlight(YES);
            return;
        }
        if ([key isEqual:@"Enter"] && sSelectedIndex >= 0 && NSProcessInfo.processInfo.systemUptime - sReturnPressed < 1) {
            sReturnPressed = 0;
            ActivateItemAtIndex(sSelectedIndex);
        }
        return;
    }

    if ([kind isEqual:@"save"]) {
        if (!sBridgeReady || ![sState isEqual:@"unlocked"] || IsPrivate(page)) return;
        NSString *username = [msg[@"username"] isKindOfClass:NSString.class] ? msg[@"username"] : @"";
        NSString *password = [msg[@"password"] isKindOfClass:NSString.class] ? msg[@"password"] : nil;
        if (!IsValidFieldString(username, kMaxUsernameLength, YES) || !IsValidFieldString(password, kMaxPasswordLength, NO)) return;
        [page findURL:^(NSString *url) {
            if (!IsAllowedURL(url) || !NSApp.active) return;
            SendBridge(@"saveLogin", @{ @"tabId" : @(page.tabID), @"url" : url, @"username" : username, @"password" : password }, ^(NSDictionary *reply) {
                (void)reply;
            });
        }];
    }
}

static void Install(RTPatch *patch) {
    sPatch = patch;
    sPages = [NSMutableSet set];
    // Programs can press keys in pages with the radian command. Those don't come through here, and mustn't fill a password they could read.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        if (event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter) sReturnPressed = NSProcessInfo.processInfo.systemUptime;
        return event;
    }];
    sScript = RTInstallIsolatedPageScript([[NSString alloc] initWithData:Embedded("__passwords_js") encoding:NSUTF8StringEncoding], ^(RTWebPage *page, NSString *text) { Received(page, text); }, ^{
        sPatch->unavailable = YES;
        RTSetPatch(sPatch, NO);
        RTPostStateChanged();
    });
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        DismissPanel(YES);
    }];
    for (NSNotificationName name in @[
        NSWindowDidResignKeyNotification,
        NSWindowWillCloseNotification,
        NSWindowWillBeginSheetNotification,
        NSWindowDidChangeScreenNotification,
        NSWindowDidResizeNotification,
        NSWindowDidMoveNotification,
    ]) {
        [nc addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            if (sPanelHostWindow && note.object == sPanelHostWindow) DismissPanel(YES);
        }];
    }
    [nc addObserverForName:NSApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        StopBridge(nil);
    }];
}

static void Apply(RTPatch *patch) {
    if (!patch->on) {
        StopBridge(nil);
        NSString *folder = StateDir();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [NSFileManager.defaultManager removeItemAtPath:folder error:nil]; });
    }
    Broadcast(@"__state", @{ @"enabled" : @(patch->on) });
    RTSetPageScriptOn(sScript, patch->on);
}

RT_PATCH(Passwords) {
    .key = @"passwords",
    .order = 115,
    .title = @"Passwords",
    .detail = @"Fills and saves logins and verification codes with Apple Passwords. Needs Chrome, Firefox or another browser Apple has approved.",
    .section = @"Websites",
    .color = RTColorGreen,
    .glyph = @"<circle cx='16' cy='22' r='7.5'/><path d='M23.5 22H37M31.5 22V28M37 22V27'/>",
    .available = Available,
    .install = Install,
    .apply = Apply,
};
