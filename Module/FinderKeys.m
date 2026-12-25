// FinderKeys: runs inside Finder. Every hook checks that the private class and method exist first,
// so a macOS update turns a feature off instead of breaking Finder.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#import "FolderGlyph.h"

static void sessionChanged(void), sessionReopen(void), sessionIgnore(NSWindow *w);
static BOOL sessionCanReopen(void);
static os_log_t gLog;
static NSUserDefaults *gPrefs;

static BOOL on(NSString *key) { return [gPrefs boolForKey:key]; }

/// Replaces a method. If only a superclass has it, an override is added to `cls` alone.
static BOOL hook(Class cls, NSString *name, IMP replacement, IMP *original) {
    SEL sel = NSSelectorFromString(name);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { os_log_error(gLog, "missing %{public}@ %{public}@", cls, name); return NO; }
    *original = method_getImplementation(m);
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) method_setImplementation(m, replacement);
    return YES;
}

static void perform(NSString *action) { [NSApp sendAction:NSSelectorFromString(action) to:nil from:nil]; }

static BOOL isBrowser(NSWindow *w) {
    Class c = NSClassFromString(@"TBrowserWindow");
    return c && [w isKindOfClass:c] && w.isVisible && !w.isMiniaturized;
}

static NSArray<NSWindow *> *browsers(void) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSWindow *w in NSApp.orderedWindows) if (isBrowser(w)) [r addObject:w];
    return r;
}

/// Opens a window on the folder of the front one, or on the default folder.
static NSWindow *openBrowser(BOOL sameFolder) {
    NSArray *before = browsers();
    NSString *src = sameFolder
        ? @"tell application \"Finder\"\ntry\nset t to (target of Finder window 1) as alias\nmake new Finder window to t\non error\nmake new Finder window\nend try\nend tell"
        : @"tell application \"Finder\" to make new Finder window";
    NSDictionary *err = nil;
    [[[NSAppleScript alloc] initWithSource:src] executeAndReturnError:&err];
    if (err) os_log_error(gLog, "new window failed: %{public}@", err[NSAppleScriptErrorMessage]);
    for (NSWindow *w in browsers()) if (![before containsObject:w]) return w;
    return nil;
}

#pragma mark - The folder a window shows

static char kFolder;

/// The folder of a Finder window, or nil for views without one, such as Recents.
/// Finder keeps it in the window controller. If a macOS update takes that away, Finder is asked by
/// AppleScript instead, once per window title, because that is much slower.
static NSString *folderOf(NSWindow *w) {
    if (!w) return nil;             // a tab can be drawn once more after its window is gone
    SEL sel = NSSelectorFromString(@"restorableStateRepresentedURL");
    id c = w.windowController;
    if ([c respondsToSelector:sel]) {
        NSURL *u = ((id (*)(id, SEL))objc_msgSend)(c, sel);
        if ([u isKindOfClass:NSURL.class] && u.isFileURL) return u.path;
    }
    NSArray *known = objc_getAssociatedObject(w, &kFolder);       // title, path
    NSString *title = w.title ?: @"";
    if (![known.firstObject isEqual:title]) {
        NSString *src = [NSString stringWithFormat:@"tell application \"Finder\" to get POSIX path of (target of Finder window id %ld as alias)", w.windowNumber];
        NSString *p = [[[NSAppleScript alloc] initWithSource:src] executeAndReturnError:NULL].stringValue;
        known = @[title, p.length > 1 && [p hasSuffix:@"/"] ? [p substringToIndex:p.length - 1] : p ?: @""];
        objc_setAssociatedObject(w, &kFolder, known, OBJC_ASSOCIATION_RETAIN);
    }
    return [known[1] length] ? known[1] : nil;
}

#pragma mark - File nodes

/// The file behind a Finder view that keeps its node in the `_node` ivar.
static NSURL *urlOfNodeIn(id view) {
    Ivar iv = class_getInstanceVariable(object_getClass(view), "_node");
    if (!iv) return nil;
    void *ref = *(void **)((char *)(__bridge void *)view + ivar_getOffset(iv));
    Class c = NSClassFromString(@"FINode");
    SEL make = NSSelectorFromString(@"nodeFromNodeRef:"), url = NSSelectorFromString(@"fileURL");
    if (!ref || ![c respondsToSelector:make]) return nil;
    id node = ((id (*)(id, SEL, void *))objc_msgSend)(c, make, ref);
    NSURL *u = [node respondsToSelector:url] ? ((id (*)(id, SEL))objc_msgSend)(node, url) : nil;
    SEL launch = NSSelectorFromString(@"launchURL");         // sidebar entries only have this one
    if (!u && [node respondsToSelector:launch]) u = ((id (*)(id, SEL))objc_msgSend)(node, launch);
    return [u isKindOfClass:NSURL.class] && u.isFileURL ? u : nil;
}

static void eachView(NSView *v, Class c, void (^f)(id)) {
    if (!c) return;
    if ([v isKindOfClass:c]) f(v);
    for (NSView *s in v.subviews.copy) eachView(s, c, f);
}

#pragma mark - Cut and paste

static NSInteger gCutCount = -1;

static BOOL boardHasFiles(void) { return [NSPasteboard.generalPasteboard.types containsObject:NSPasteboardTypeFileURL]; }
static BOOL cutPending(void) { return gCutCount == NSPasteboard.generalPasteboard.changeCount && boardHasFiles(); }

static void cutFiles(void) {
    NSInteger before = NSPasteboard.generalPasteboard.changeCount;
    perform(@"copy:");
    NSInteger after = NSPasteboard.generalPasteboard.changeCount;
    gCutCount = (after != before && boardHasFiles()) ? after : -1;
}

/// YES when the keyboard acts on files: a browser window or the desktop, and no text field being edited.
static BOOL filesHaveFocus(void) {
    NSWindow *w = NSApp.keyWindow;
    if ([w.firstResponder isKindOfClass:NSText.class]) return NO;
    return isBrowser(w) || [w isKindOfClass:NSClassFromString(@"TDesktopWindow")];
}

#pragma mark - Dual mode: two windows that behave as one

@interface FKDual : NSObject
+ (instancetype)shared;
- (void)toggle:(id)sender;
@end

@implementation FKDual {
    NSWindow *_left, *_right;
    NSRect _leftWas, _rightWas, _l, _r;
    BOOL _created, _wasTab, _syncing;
}
+ (instancetype)shared { static FKDual *s; static dispatch_once_t t; dispatch_once(&t, ^{ s = [self new]; }); return s; }

- (instancetype)init {
    self = [super init];
    NSNotificationCenter *n = NSNotificationCenter.defaultCenter;
    [n addObserver:self selector:@selector(changed:) name:NSWindowDidMoveNotification object:nil];
    [n addObserver:self selector:@selector(changed:) name:NSWindowDidResizeNotification object:nil];
    [n addObserver:self selector:@selector(becameKey:) name:NSWindowDidBecomeKeyNotification object:nil];
    [n addObserver:self selector:@selector(minimised:) name:NSWindowDidMiniaturizeNotification object:nil];
    [n addObserver:self selector:@selector(restored:) name:NSWindowDidDeminiaturizeNotification object:nil];
    [n addObserver:self selector:@selector(closing:) name:NSWindowWillCloseNotification object:nil];
    return self;
}

- (NSWindow *)partnerOf:(NSWindow *)w { return !_left || !w ? nil : w == _left ? _right : w == _right ? _left : nil; }

- (void)toggle:(id)sender {
    if (_left) return [self leave];
    NSArray<NSWindow *> *all = browsers();
    if (!all.count) { openBrowser(NO); all = browsers(); }
    NSWindow *a = all.firstObject, *b = nil;
    if (!a) return;
    _created = _wasTab = NO;
    NSArray<NSWindow *> *tabs = a.tabbedWindows;
    if (tabs.count > 1) {           // like TotalFinder: this tab and its neighbour
        NSUInteger i = [tabs indexOfObject:a];
        b = i + 1 < tabs.count ? tabs[i + 1] : tabs[i - 1];
        [a.tabGroup removeWindow:b];
        [b orderFront:nil];
        _wasTab = YES;
    } else if (all.count > 1) b = all[1];
    else { b = openBrowser(YES); _created = YES; }
    if (!b) return;
    _leftWas = a.frame; _rightWas = b.frame;
    NSRect area = on(@"dualFillsScreen") ? (a.screen ?: NSScreen.mainScreen).visibleFrame : a.frame;
    CGFloat w = floor(area.size.width / 2);
    _left = a; _right = b;
    [self setLeft:NSMakeRect(NSMinX(area), NSMinY(area), w, NSHeight(area))
            right:NSMakeRect(NSMinX(area) + w, NSMinY(area), NSWidth(area) - w, NSHeight(area))];
    [b orderFront:nil];
    [a makeKeyAndOrderFront:nil];
}

- (void)setLeft:(NSRect)l right:(NSRect)r {
    _syncing = YES;
    if (!NSEqualRects(_left.frame, l)) [_left setFrame:l display:YES];
    if (!NSEqualRects(_right.frame, r)) [_right setFrame:r display:YES];
    _l = _left.frame; _r = _right.frame;
    _syncing = NO;
}

- (void)leave {
    NSWindow *a = _left, *b = _right;
    _left = _right = nil;
    [a setFrame:_leftWas display:YES];
    if (_wasTab) [a addTabbedWindow:b ordered:NSWindowAbove];
    else if (_created && b.tabbedWindows.count < 2) { sessionIgnore(b); [b performClose:nil]; }
    else [b setFrame:_rightWas display:YES];
    [a makeKeyAndOrderFront:nil];
}

- (void)changed:(NSNotification *)n {
    NSWindow *w = n.object;
    if (_syncing || ![self partnerOf:w]) return;
    NSRect l = _left.frame, r = _right.frame;
    if (w == _left) {
        BOOL moved = NSEqualSizes(l.size, _l.size);
        CGFloat width = moved ? NSWidth(_r) : MAX(NSMaxX(_r) - NSMaxX(l), 300);
        r = NSMakeRect(NSMaxX(l), NSMinY(l), width, NSHeight(l));
    } else {
        BOOL moved = NSEqualSizes(r.size, _r.size);
        CGFloat width = moved ? NSWidth(_l) : MAX(NSMinX(r) - NSMinX(_l), 300);
        l = NSMakeRect(NSMinX(r) - width, NSMinY(r), width, NSHeight(r));
    }
    [self setLeft:l right:r];
}
- (void)becameKey:(NSNotification *)n {
    NSWindow *k = n.object;
    if (_left && ![self partnerOf:k]) {     // another tab of one of the two windows came to the front
        if ([k.tabbedWindows containsObject:_left]) _left = k; else if ([k.tabbedWindows containsObject:_right]) _right = k;
    }
    NSWindow *o = [self partnerOf:n.object];
    if (o && o.isVisible) [o orderWindow:NSWindowBelow relativeTo:[n.object windowNumber]];
}
- (void)minimised:(NSNotification *)n { NSWindow *o = [self partnerOf:n.object]; if (o && !o.isMiniaturized) [o miniaturize:nil]; }
- (void)restored:(NSNotification *)n { NSWindow *o = [self partnerOf:n.object]; if (o.isMiniaturized) [o deminiaturize:nil]; }
- (void)closing:(NSNotification *)n {
    NSWindow *w = n.object, *next = nil;
    if (![self partnerOf:w]) return;
    for (NSWindow *t in w.tabbedWindows) if (t != w) next = t;
    if (!next) _left = _right = nil; else if (w == _left) _left = next; else _right = next;
}
@end

#pragma mark - Visor: a Finder window that slides in on a system-wide shortcut

@interface FKVisor : NSObject
+ (instancetype)shared;
- (void)toggle;
- (void)hide;
- (void)updateHotKey;
@property (readonly) NSWindow *window;
@property (readonly) BOOL shown;
@end

static OSStatus hotKeyPressed(EventHandlerCallRef c, EventRef e, void *x) {
    EventHotKeyID k = {0};
    GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof k, NULL, &k);
    if (k.signature != 'FKey') return eventNotHandledErr;
    dispatch_async(dispatch_get_main_queue(), ^{ [FKVisor.shared toggle]; });
    return noErr;
}

@implementation FKVisor { EventHotKeyRef _key; NSRunningApplication *_previous; NSWindowLevel _level; NSWindowCollectionBehavior _behaviour; NSRect _was; }
+ (instancetype)shared { static FKVisor *s; static dispatch_once_t t; dispatch_once(&t, ^{ s = [self new]; }); return s; }

- (instancetype)init {
    self = [super init];
    EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
    InstallEventHandler(GetEventDispatcherTarget(), hotKeyPressed, 1, &spec, NULL, NULL);
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if (n.object == self->_window) { self->_window = nil; self->_shown = NO; }
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if (self->_shown && !on(@"visorPinned")) { self->_previous = nil; [self hide]; }
    }];
    return self;
}

- (void)updateHotKey {
    if (_key) { UnregisterEventHotKey(_key); _key = NULL; }
    if (!on(@"visor")) { [self dissolve]; return; }
    NSUInteger m = [gPrefs integerForKey:@"visorModifiers"];
    UInt32 carbon = (m & NSEventModifierFlagCommand ? cmdKey : 0) | (m & NSEventModifierFlagOption ? optionKey : 0)
                  | (m & NSEventModifierFlagControl ? controlKey : 0) | (m & NSEventModifierFlagShift ? shiftKey : 0);
    EventHotKeyID ident = {'FKey', 1};
    OSStatus s = RegisterEventHotKey((UInt32)[gPrefs integerForKey:@"visorKeyCode"], carbon, ident, GetEventDispatcherTarget(), 0, &_key);
    if (s) os_log_error(gLog, "visor shortcut refused: %d", (int)s);
}

- (NSRect)frameShown:(BOOL)shown {
    NSScreen *screen = NSScreen.mainScreen;
    NSRect v = screen.visibleFrame;
    CGFloat h = floor(NSHeight(v) * MIN(MAX([gPrefs doubleForKey:@"visorHeight"], 0.2), 1));
    return NSMakeRect(NSMinX(v), shown ? NSMinY(v) : NSMinY(screen.frame) - h, NSWidth(v), h);
}

- (void)toggle { _shown ? [self hide] : [self show]; }

- (void)show {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    _previous = front.processIdentifier == getpid() ? nil : front;
    if (!_window) {
        _window = openBrowser(NO);
        if (!_window) return;
        _level = _window.level; _behaviour = _window.collectionBehavior; _was = _window.frame;
        _window.level = NSFloatingWindowLevel;
        _window.collectionBehavior = (_behaviour & ~NSWindowCollectionBehaviorMoveToActiveSpace) | NSWindowCollectionBehaviorCanJoinAllSpaces;
    }
    _shown = YES;
    _window.alphaValue = 0;
    [_window setFrame:[self frameShown:NO] display:NO];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self slide:YES then:nil];
}

- (void)hide {
    if (!_shown) return;
    _shown = NO;
    NSRunningApplication *back = _previous; _previous = nil;
    [self slide:NO then:^{
        if (self->_shown) return;
        [self->_window orderOut:nil];
        [back activateWithOptions:0];
    }];
}

- (void)slide:(BOOL)in then:(void (^)(void))done {
    NSWindow *w = _window;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? 0 : 0.22;
        c.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [w.animator setFrame:[self frameShown:in] display:YES];
        w.animator.alphaValue = in ? 1 : 0;
    } completionHandler:done];
}

/// Turns the visor back into an ordinary window when the feature is switched off.
- (void)dissolve {
    NSWindow *w = _window;
    if (!w) return;
    _window = nil; _shown = NO;
    w.level = _level; w.collectionBehavior = _behaviour; w.alphaValue = 1;
    [w setFrame:_was display:YES];
    [w orderFront:nil];
}
@end

#pragma mark - Tabs on top of the window

// Every tab stays one of Finder's own window tabs. This strip replaces Apple's bar below the toolbar. It is a view
// in the window's own title bar: AppKit's "expanded" toolbar style gives the window buttons a row above the toolbar,
// and the tabs fill the rest of that row. So the strip minimises, zooms, moves and casts its shadow with the window.

static const CGFloat kStrip = 32;                 // height of that row
static const CGFloat kLead = 78, kInset = 14;     // tabs start after the window buttons and end before the right corner
static const CGFloat kSlant = 17;                 // width of a tab's slanted side
static const CGFloat kNav = 28, kNavStep = 34;    // centres of Back and Forward, above the sidebar
static const CGFloat kItems = 14;                 // centre of the toolbar's buttons, from its top

static NSArray<NSWindow *> *tabsOf(NSWindow *w) { NSArray *t = w.tabbedWindows; return t.count ? t : w ? @[w] : @[]; }
static BOOL isDark(NSView *v) { return [[v.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua]; }
static void newTab(NSWindow *w) {
    [w makeKeyAndOrderFront:nil];
    if (![w tryToPerform:@selector(newWindowForTab:) with:nil]) NSBeep();     // works while Finder is still becoming active
}

/// Where a mouse event happened on the screen.
static NSPoint screenPoint(NSEvent *e) { return e.window ? [e.window convertPointToScreen:e.locationInWindow] : e.locationInWindow; }

@class FKStrip;

@interface FKTab : NSView
@property (weak) NSWindow *target;
@property BOOL active, hover, overClose;
@property (readonly) BOOL showsClose;
@property (weak) FKStrip *strip;
@property BOOL dragged;             // follows the mouse, so the strip leaves its frame alone
@property NSRect from, goal;        // where a move started and where it ends
@end

@interface FKStrip : NSView
@property (weak) NSWindow *owner;
- (void)attachTo:(NSWindow *)w;
- (void)reload;
- (void)place;
- (void)settle;
- (void)expect:(void (^)(void))open;
- (NSUInteger)indexAt:(CGFloat)x;
- (void)moveTo:(NSWindow *)w;
- (void)leave;
- (void)recolour;
- (NSRect)screenFrame;
@property (readonly) NSMutableArray<FKTab *> *tabs;
@end

@interface FKTabs : NSObject
+ (instancetype)shared;
- (void)sync;
- (void)soon;
- (void)follow:(NSWindow *)w;
- (void)prepare:(NSWindow *)w from:(NSWindow *)old;
- (void)opening:(NSWindow *)w by:(void (^)(void))open;
- (FKStrip *)stripAt:(NSPoint)screenPoint;
@end

@implementation FKTab { NSTrackingArea *_area; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
// The close button is on the right, and narrow tabs only show it when they are selected.
- (BOOL)showsClose { return NSWidth(self.bounds) > (self.active ? 56 : 90); }
- (NSRect)closeRect { return NSMakeRect(NSWidth(self.bounds) - kSlant - 14, NSHeight(self.bounds) / 2 - 7, 14, 14); }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_area) [self removeTrackingArea:_area];
    _area = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil];
    [self addTrackingArea:_area];
}
- (void)mouseEntered:(NSEvent *)e { self.hover = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e { self.hover = self.overClose = NO; self.needsDisplay = YES; }
- (void)mouseMoved:(NSEvent *)e {
    BOOL c = NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.closeRect);
    if (c != self.overClose) { self.overClose = c; self.needsDisplay = YES; }
}

/// Chrome's classic outline: slanted sides that curve into the bar below and into the flat top.
- (NSBezierPath *)outline {
    CGFloat w = NSWidth(self.bounds), h = NSHeight(self.bounds) - 0.5, s = kSlant, y = 0;
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(0, y)];
    [p curveToPoint:NSMakePoint(s / 2, y + (h - y) / 2) controlPoint1:NSMakePoint(s * 0.3, y) controlPoint2:NSMakePoint(s * 0.36, y + (h - y) * 0.2)];
    [p curveToPoint:NSMakePoint(s, h) controlPoint1:NSMakePoint(s * 0.64, y + (h - y) * 0.8) controlPoint2:NSMakePoint(s * 0.7, h)];
    [p lineToPoint:NSMakePoint(w - s, h)];
    [p curveToPoint:NSMakePoint(w - s / 2, y + (h - y) / 2) controlPoint1:NSMakePoint(w - s * 0.7, h) controlPoint2:NSMakePoint(w - s * 0.64, y + (h - y) * 0.8)];
    [p curveToPoint:NSMakePoint(w, y) controlPoint1:NSMakePoint(w - s * 0.36, y + (h - y) * 0.2) controlPoint2:NSMakePoint(w - s * 0.3, y)];
    return p;
}

/// The slanted corners belong to the neighbouring tab.
- (NSView *)hitTest:(NSPoint)p {
    NSBezierPath *o = self.outline;
    [o closePath];
    return [o containsPoint:[self convertPoint:p fromView:self.superview]] ? self : nil;
}

- (void)drawRect:(NSRect)dirty {
    BOOL dark = isDark(self);
    NSRect b = self.bounds;
    CGFloat w = NSWidth(b);
    NSBezierPath *line = self.outline, *body = line.copy;
    [body closePath];
    CGFloat top = dark ? (self.active ? 0.20 : self.hover ? 0.155 : 0.115) : (self.active ? 1 : self.hover ? 0.90 : 0.84);
    CGFloat low = dark ? (self.active ? 0.14 : top - 0.015) : (self.active ? 0.965 : top - 0.03);
    [[[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:low alpha:1] endingColor:[NSColor colorWithWhite:top alpha:1]] drawInBezierPath:body angle:90];
    line.lineWidth = 1;
    [[NSColor colorWithWhite:dark ? 1 : 0 alpha:dark ? (self.active ? 0.26 : 0.15) : (self.active ? 0.30 : 0.20)] set];
    [line stroke];
    CGFloat ink = self.active ? 0.95 : 0.62;
    if (!NSApp.isActive) ink *= 0.75;
    NSColor *text = [NSColor colorWithWhite:dark ? 1 : 0 alpha:ink];
    NSString *folder = folderOf(self.target);
    NSImage *icon = folder ? [NSWorkspace.sharedWorkspace iconForFile:folder] : [NSImage imageNamed:NSImageNameFolder];
    CGFloat mid = NSHeight(b) / 2, x = kSlant + 1;
    if (w > 52) [icon drawInRect:NSMakeRect(x, mid - 8, 16, 16) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:self.active ? 1 : 0.7 respectFlipped:YES hints:nil];
    x += 21;
    CGFloat end = w - kSlant;
    if (self.showsClose) {
        NSRect c = self.closeRect, q = NSInsetRect(c, 4.5, 4.5);
        if (self.overClose) { [[NSColor colorWithSRGBRed:0.82 green:0.24 blue:0.20 alpha:1] set]; [[NSBezierPath bezierPathWithOvalInRect:c] fill]; }
        NSBezierPath *k = [NSBezierPath bezierPath];
        [k moveToPoint:q.origin]; [k lineToPoint:NSMakePoint(NSMaxX(q), NSMaxY(q))];
        [k moveToPoint:NSMakePoint(NSMinX(q), NSMaxY(q))]; [k lineToPoint:NSMakePoint(NSMaxX(q), NSMinY(q))];
        k.lineWidth = 1.4; k.lineCapStyle = NSLineCapStyleRound;
        [(self.overClose ? NSColor.whiteColor : [text colorWithAlphaComponent:0.6]) set]; [k stroke];
        end = NSMinX(c) - 4;
    }
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary *a = @{NSFontAttributeName: [NSFont systemFontOfSize:12 weight:self.active ? NSFontWeightMedium : NSFontWeightRegular], NSForegroundColorAttributeName: text, NSParagraphStyleAttributeName: ps};
    if (end - x > 8) [self.target.title drawWithRect:NSMakeRect(x, mid - 4, end - x, 16) options:0 attributes:a context:nil];
}

- (void)select {
    NSWindow *w = self.target;
    if (!w) return;
    w.tabGroup.selectedWindow = w;
    [w makeKeyAndOrderFront:nil];
    [FKTabs.shared sync];
}
- (void)close { [self.target performClose:nil]; [FKTabs.shared soon]; }
- (void)otherMouseUp:(NSEvent *)e { if (e.buttonNumber == 2) [self close]; }

- (void)mouseDown:(NSEvent *)e {
    if (self.showsClose && NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.closeRect)) {
        NSEvent *up = [self.window nextEventMatchingMask:NSEventMaskLeftMouseUp];
        if (NSPointInRect([self convertPoint:up.locationInWindow fromView:nil], self.closeRect)) [self close];
        return;
    }
    [self.strip settle];
    NSPoint start = screenPoint(e), p = start;
    CGFloat grab = [self convertPoint:e.locationInWindow fromView:nil].x;
    [self select];
    FKStrip *home = self.strip;
    NSWindow *w = self.target;
    NSRect bar = home.screenFrame;
    BOOL dragging = NO;
    for (;;) {
        NSEvent *n = [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged untilDate:NSDate.distantFuture inMode:NSEventTrackingRunLoopMode dequeue:YES];
        p = screenPoint(n);
        if (n.type == NSEventTypeLeftMouseUp) break;
        if (!dragging && hypot(p.x - start.x, p.y - start.y) < 5) continue;
        dragging = self.dragged = YES;
        CGFloat x = p.x - NSMinX(bar) - grab;
        [self setFrameOrigin:NSMakePoint(MAX(kLead - kInset, MIN(x, NSWidth(bar) - NSWidth(self.frame))), NSMinY(self.frame))];
        self.alphaValue = fabs(p.y - NSMidY(bar)) > 60 ? 0.5 : 1;
    }
    self.alphaValue = 1;
    self.dragged = NO;
    if (dragging) [self dropped:w at:p from:home];
    [home reload];
    [FKTabs.shared soon];
}

/// Ends a drag: a new place in this strip, another window's strip, or a window of its own.
- (void)dropped:(NSWindow *)w at:(NSPoint)p from:(FKStrip *)home {
    FKStrip *there = [FKTabs.shared stripAt:p];
    if (there && there != home) {
        NSWindow *host = there.owner;
        NSUInteger i = MIN([there indexAt:p.x - NSMinX(there.screenFrame)], tabsOf(host).count);
        [w.tabGroup removeWindow:w];
        if (host.tabGroup) [host.tabGroup insertWindow:w atIndex:i]; else [host addTabbedWindow:w ordered:NSWindowAbove];
        w.tabGroup.selectedWindow = w;
        [w makeKeyAndOrderFront:nil];
    } else if (fabs(p.y - NSMidY(home.screenFrame)) <= 60) {
        NSUInteger to = [home indexAt:NSMidX(self.frame)], from = [tabsOf(w) indexOfObject:w];
        NSWindowTabGroup *g = w.tabGroup;
        if (g && to != from && to < g.windows.count) {
            [g removeWindow:w]; [g insertWindow:w atIndex:to];
            g.selectedWindow = w; [w makeKeyAndOrderFront:nil];
        }
    } else if (tabsOf(w).count > 1) {
        NSRect f = w.frame;
        [w.tabGroup removeWindow:w];
        f.origin = NSMakePoint(p.x - 80, p.y - NSHeight(f) + kStrip / 2);
        [w setFrame:f display:YES];
        [w makeKeyAndOrderFront:nil];
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)e {
    NSMenu *m = [NSMenu new];
    BOOL many = tabsOf(self.target).count > 1;
    m.autoenablesItems = NO;
    [m addItemWithTitle:@"New Tab" action:@selector(menuNew:) keyEquivalent:@""];
    [m addItemWithTitle:@"Duplicate Tab" action:@selector(menuDuplicate:) keyEquivalent:@""];
    [m addItemWithTitle:@"Move Tab to New Window" action:@selector(menuDetach:) keyEquivalent:@""].enabled = many;
    if (on(@"reopenTab")) [m addItemWithTitle:@"Reopen Closed Tab" action:@selector(menuReopen:) keyEquivalent:@""].enabled = sessionCanReopen();
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Close Tab" action:@selector(menuClose:) keyEquivalent:@""];
    [m addItemWithTitle:@"Close Other Tabs" action:@selector(menuCloseOthers:) keyEquivalent:@""].enabled = many;
    for (NSMenuItem *i in m.itemArray) i.target = self;
    return m;
}
- (void)menuNew:(id)s { newTab(self.strip.owner); [FKTabs.shared soon]; }
- (void)menuDuplicate:(id)s {
    NSWindow *w = self.target;
    [self select];
    NSWindow *n = openBrowser(YES);
    if (n && ![tabsOf(w) containsObject:n]) [w addTabbedWindow:n ordered:NSWindowAbove];
    [n makeKeyAndOrderFront:nil];
    [FKTabs.shared soon];
}
- (void)menuDetach:(id)s {
    NSWindow *w = self.target;
    NSRect f = NSOffsetRect(w.frame, 30, -30);
    [w.tabGroup removeWindow:w];
    [w setFrame:f display:YES];
    [w makeKeyAndOrderFront:nil];
    [FKTabs.shared soon];
}
- (void)menuReopen:(id)s { sessionReopen(); }
- (void)menuClose:(id)s { [self close]; }
- (void)menuCloseOthers:(id)s {
    NSWindow *keep = self.target;
    [self select];
    for (NSWindow *w in tabsOf(keep).copy) if (w != keep) [w performClose:nil];
    [FKTabs.shared soon];
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityRadioButtonRole; }
- (NSString *)accessibilityLabel { return self.target.title; }
- (id)accessibilityValue { return @(self.active); }
- (BOOL)accessibilityPerformPress { [self select]; return YES; }
- (NSArray *)accessibilityCustomActions { return @[[[NSAccessibilityCustomAction alloc] initWithName:@"Close Tab" target:self selector:@selector(accessibilityClose)]]; }
- (BOOL)accessibilityClose { [self close]; return YES; }
@end

#pragma mark - Back and Forward above the sidebar

/// The object in a Finder window that goes back and forward: Finder's own menu commands end there too.
static id navigator(NSWindow *w) {
    SEL back = NSSelectorFromString(@"cmdBack:"), container = NSSelectorFromString(@"container");
    if ([w respondsToSelector:container]) {
        id c = ((id (*)(id, SEL))objc_msgSend)(w, container);
        if ([c respondsToSelector:back]) return c;
    }
    for (NSResponder *r = w.firstResponder; r; r = r.nextResponder) if ([r respondsToSelector:back]) return r;
    return nil;
}
static BOOL canGo(NSWindow *w, BOOL back) {
    id n = navigator(w);
    SEL ask = NSSelectorFromString(back ? @"validateBack:" : @"validateForward:");
    return [n respondsToSelector:ask] ? ((BOOL (*)(id, SEL, id))objc_msgSend)(n, ask, nil) : n != nil;
}
static NSToolbarItem *navItem(NSWindow *w) {
    for (NSToolbarItem *i in w.toolbar.items) if ([i.itemIdentifier hasSuffix:@".BACK"]) return i;
    return nil;
}

/// Back or Forward, in the title bar of its Finder window. Holding it or a right click shows Finder's list of earlier folders.
@interface FKNav : NSButton
@property BOOL back;
- (instancetype)initBack:(BOOL)back;
- (void)refresh:(CGFloat)middle;
@end
@implementation FKNav
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (instancetype)initBack:(BOOL)back {
    self = [super initWithFrame:NSMakeRect(0, 0, 32, 30)];
    NSString *name = back ? @"Back" : @"Forward";
    NSImage *i = [NSImage imageWithSystemSymbolName:back ? @"chevron.left" : @"chevron.right" accessibilityDescription:name];
    self.image = [i imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:19 weight:NSFontWeightMedium]];
    self.back = back; self.bordered = NO; self.imagePosition = NSImageOnly; self.toolTip = name;
    self.target = self; self.action = @selector(go:);
    return self;
}
- (void)go:(id)s {
    NSWindow *w = self.window;
    [w makeKeyAndOrderFront:nil];
    SEL go = NSSelectorFromString(self.back ? @"cmdBack:" : @"cmdForward:");
    id to = navigator(w);
    if ([to respondsToSelector:go]) ((void (*)(id, SEL, id))objc_msgSend)(to, go, self); else NSBeep();
    [FKTabs.shared soon];
}
/// Takes its place, and is dim when there is nowhere to go.
- (void)refresh:(CGFloat)middle {
    self.autoresizingMask = self.superview.flipped ? NSViewMaxYMargin : NSViewMinYMargin;       // the title bar changes its height
    NSRect f = NSMakeRect(kNav + (self.back ? 0 : kNavStep) - 16, middle - 15, 32, 30);
    if (!NSEqualRects(f, self.frame)) self.frame = f;
    BOOL can = canGo(self.window, self.back);
    NSColor *c = [NSColor colorWithWhite:isDark(self) ? 1 : 0 alpha:!can ? 0.25 : NSApp.isActive && self.window.isMainWindow ? 0.85 : 0.5];
    if (self.enabled != can) self.enabled = can;
    if (![self.contentTintColor isEqual:c]) self.contentTintColor = c;
}
- (BOOL)showHistory {
    NSToolbarItem *i = navItem(self.window);
    NSSegmentedControl *s = (NSSegmentedControl *)i.view;
    NSInteger n = self.back ? 0 : 1;
    if (!self.enabled || ![s isKindOfClass:NSSegmentedControl.class] || s.segmentCount <= n) return NO;
    NSMenu *m = [s menuForSegment:n];
    if (!m) return NO;
    [self.window makeKeyAndOrderFront:nil];
    return [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, self.flipped ? NSHeight(self.bounds) + 4 : -4) inView:self];
}
- (void)rightMouseDown:(NSEvent *)e { [self showHistory]; }
- (void)mouseDown:(NSEvent *)e {
    if (!self.enabled) return;
    self.highlighted = YES;
    NSEvent *up = [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp untilDate:[NSDate dateWithTimeIntervalSinceNow:0.4] inMode:NSEventTrackingRunLoopMode dequeue:YES];
    if (!up) {
        if ([self showHistory]) { self.highlighted = NO; return; }
        up = [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp untilDate:NSDate.distantFuture inMode:NSEventTrackingRunLoopMode dequeue:YES];
    }
    self.highlighted = NO;
    if (NSPointInRect([self convertPoint:[self.window convertPointFromScreen:screenPoint(up)] fromView:nil], self.bounds)) [self sendAction:self.action to:self.target];
}
@end

/// The view that holds the window's own buttons, and the toolbar in it.
static NSView *titlebar(NSWindow *w) { return [w standardWindowButton:NSWindowCloseButton].superview; }
static NSView *toolbarView(NSWindow *w) {
    for (NSView *v in titlebar(w).subviews) if ([v isKindOfClass:NSClassFromString(@"NSToolbarView")]) return v;
    return nil;
}

/// The sidebar reaches up beside an expanded toolbar. It starts at `top` from the window's edge while the arrows are there.
static void lowerSidebar(NSWindow *w, CGFloat top) {
    __block NSView *side = nil;
    eachView(w.contentView, NSSplitView.class, ^(NSSplitView *v) {
        NSSplitViewController *c = (NSSplitViewController *)v.delegate;
        if (side || ![c isKindOfClass:NSSplitViewController.class]) return;
        for (NSSplitViewItem *i in c.splitViewItems) if (i.behavior == NSSplitViewItemBehaviorSidebar && !side) side = i.viewController.view;
    });
    if (!side) return;
    NSEdgeInsets add = side.additionalSafeAreaInsets;
    CGFloat own = side.safeAreaInsets.top - add.top, want = top > 0 ? MAX(top - own, 0) : 0;
    if (fabs(want - add.top) < 0.5) return;
    add.top = want;
    side.additionalSafeAreaInsets = add;
}

/// Puts Back and Forward at the left end of the toolbar and hides Finder's own item, or undoes that.
static char kNavs;
static void dress(NSWindow *w, BOOL own) {
    NSArray<FKNav *> *navs = objc_getAssociatedObject(w, &kNavs);
    NSView *row = own ? toolbarView(w) : nil, *bar = row.superview;
    own = row && !row.hidden && NSHeight(row.frame) > 0;
    if (!own && !navs) return;
    if (own && navs.firstObject.superview != bar) {
        for (FKNav *n in navs) [n removeFromSuperview];
        navs = @[[[FKNav alloc] initBack:YES], [[FKNav alloc] initBack:NO]];
        for (FKNav *n in navs) [bar addSubview:n];
        objc_setAssociatedObject(w, &kNavs, navs, OBJC_ASSOCIATION_RETAIN);
    }
    for (FKNav *n in navs) if (own) [n refresh:(bar.flipped ? NSMinY(row.frame) + kItems : NSMaxY(row.frame) - kItems)]; else [n removeFromSuperview];
    if (!own) objc_setAssociatedObject(w, &kNavs, nil, OBJC_ASSOCIATION_RETAIN);
    NSToolbarItem *i = navItem(w);
    if (i && i.hidden != own) i.hidden = own;
    lowerSidebar(w, own ? NSHeight(bar.frame) : 0);
}

/// Without a sidebar the toolbar starts at the window's edge, so it leaves room for Back and Forward.
static IMP oLeading;
static CGFloat hLeading(NSView *self, SEL _cmd) {
    CGFloat x = ((CGFloat (*)(id, SEL))oLeading)(self, _cmd);
    return self.window && objc_getAssociatedObject(self.window, &kNavs) ? MAX(x, kNav + kNavStep + 19) : x;
}

/// The bar behind the tabs. An empty part of it moves the window; a double click there opens a tab.
@interface FKBar : NSView @property (weak) FKTab *waiting; @end
@implementation FKBar
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (NSArray *)accessibilityChildren {        // left to right; the subviews are in drawing order
    NSMutableArray *a = [NSMutableArray array];
    [a addObjectsFromArray:((FKStrip *)self.superview).tabs];
    for (NSView *v in self.subviews) if ([v isKindOfClass:NSButton.class] && ![a containsObject:v] && !v.hidden) [a addObject:v];
    return NSAccessibilityUnignoredChildren(a);
}
- (void)drawRect:(NSRect)r {
    [[NSColor colorWithWhite:isDark(self) ? 0.065 : 0.76 alpha:1] set];
    NSRectFill(self.bounds);
}
// AppKit would move the window on every drag in a title bar, a dragged tab included.
- (NSRect)_opaqueRectForWindowMoveWhenInTitlebar { return self.bounds; }
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; [(FKStrip *)self.superview recolour]; }
- (void)mouseDown:(NSEvent *)e {
    NSWindow *w = ((FKStrip *)self.superview).owner;
    if (e.clickCount == 2) { newTab(w); [FKTabs.shared soon]; return; }
    [w performWindowDragWithEvent:e];
}
// Files held over a tab bring that tab to the front, so they can be dropped into its folder.
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)i { return [self draggingUpdated:i]; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)i {
    NSView *v = [self hitTest:[self.superview convertPoint:i.draggingLocation fromView:nil]];
    FKTab *t = [v isKindOfClass:FKTab.class] ? (FKTab *)v : nil;
    if (t != self.waiting) {
        self.waiting = t;
        __weak FKBar *me = self; __weak FKTab *tab = t;
        if (t && !t.active) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            if (tab && me.waiting == tab) { tab.target.tabGroup.selectedWindow = tab.target; [FKTabs.shared sync]; }
        });
    }
    return NSDragOperationNone;
}
- (void)draggingExited:(id<NSDraggingInfo>)i { self.waiting = nil; }
- (void)draggingEnded:(id<NSDraggingInfo>)i { self.waiting = nil; }
@end

static const CFTimeInterval kSlide = 0.18;       // how long tabs take to open and to move along

/// Moves a view to its place from `by` points away. The window server draws this, even while Finder is busy.
static void slide(NSView *v, CGFloat by) {
    if (fabs(by) < 1) return;
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    a.fromValue = @(by); a.toValue = @0;
    a.duration = kSlide;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [v.layer addAnimation:a forKey:@"FKSlide"];
}

@implementation FKStrip { FKBar *_bar; NSButton *_plus; CADisplayLink *_link; CFTimeInterval _shown, _time; NSRect _plusFrom, _plusGoal; BOOL _laidOut; CGFloat _width; FKTab *_coming; NSImageView *_ghost; }
- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0, 0, 400, kStrip)];
    self.wantsLayer = YES;
    _tabs = [NSMutableArray array];
    _bar = [FKBar new];
    [_bar registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    _bar.frame = self.bounds;
    _bar.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self addSubview:_bar];
    _plus = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"New Tab"] target:self action:@selector(plus:)];
    _plus.bordered = NO;
    _plus.toolTip = @"New Tab";
    [_bar addSubview:_plus];
    return self;
}
- (NSRect)screenFrame { return self.window ? [self.window convertRectToScreen:[self convertRect:self.bounds toView:nil]] : NSZeroRect; }
- (void)plus:(id)s { newTab(self.owner); [FKTabs.shared soon]; }

/// Moves the strip to another window. A picture of it stays behind, so neither window is ever seen without tabs.
- (void)moveTo:(NSWindow *)w {
    if (self.window && self.window != w) {
        NSBitmapImageRep *r = [self bitmapImageRepForCachingDisplayInRect:self.bounds];
        if (r) {
            [self cacheDisplayInRect:self.bounds toBitmapImageRep:r];
            NSImage *i = [[NSImage alloc] initWithSize:self.bounds.size];
            [i addRepresentation:r];
            [_ghost removeFromSuperview];
            _ghost = [[NSImageView alloc] initWithFrame:self.frame];
            _ghost.image = i; _ghost.imageScaling = NSImageScaleNone; _ghost.imageAlignment = NSImageAlignTopLeft;
            [self.superview addSubview:_ghost positioned:NSWindowBelow relativeTo:self];
        }
    }
    self.owner = w;
    [self place];
    if (_ghost.superview == self.superview) { [_ghost removeFromSuperview]; _ghost = nil; }
}
- (void)attachTo:(NSWindow *)w {
    [self moveTo:w];
    [self reload];
}
- (void)leave {
    [self settle];
    [_ghost removeFromSuperview]; _ghost = nil;
    [self removeFromSuperview];
}

/// The row of the window buttons, below those buttons and above the window's title.
- (void)place {
    NSView *bar = titlebar(self.owner), *close = [self.owner standardWindowButton:NSWindowCloseButton];
    if (!bar) return;
    NSUInteger mine = [bar.subviews indexOfObjectIdenticalTo:self], first = [bar.subviews indexOfObjectIdenticalTo:close];
    for (NSWindowButton b = NSWindowMiniaturizeButton; b <= NSWindowZoomButton; b++) {
        NSView *v = [self.owner standardWindowButton:b];
        NSUInteger at = [bar.subviews indexOfObjectIdenticalTo:v];
        if (v.superview == bar && at < first) { first = at; close = v; }
    }
    if (mine == NSNotFound || mine > first) [bar addSubview:self positioned:NSWindowBelow relativeTo:close];
    NSRect want = NSMakeRect(0, bar.flipped ? 0 : NSHeight(bar.bounds) - kStrip, NSWidth(bar.bounds), kStrip);
    self.autoresizingMask = NSViewWidthSizable | (bar.flipped ? NSViewMaxYMargin : NSViewMinYMargin);
    if (NSEqualRects(want, self.frame)) return;
    BOOL wide = NSWidth(want) != _width;
    self.frame = want;
    if (wide) { _width = NSWidth(want); [self layoutTabs]; [self settle]; }
}

/// Distance from one tab to the next. Each tab is wider than this by the slant it shares with its neighbour.
- (CGFloat)tabWidth { return MAX(MIN((NSWidth(self.frame) - kLead - kInset - 30 - kSlant) / MAX(self.tabs.count, 1), 190), 44); }
- (NSUInteger)indexAt:(CGFloat)x { return (NSUInteger)MAX(0, MIN(floor((x - kLead) / self.tabWidth), (CGFloat)self.tabs.count - 1)); }

/// Gives every tab its place. Tabs that are on screen slide there; a new one grows out of its left edge.
- (void)layoutTabs {
    CGFloat w = floor(self.tabWidth);
    __block BOOL moved = NO;
    [self.tabs enumerateObjectsUsingBlock:^(FKTab *t, NSUInteger i, BOOL *stop) {
        NSRect goal = NSMakeRect(kLead + i * w, 0, w + kSlant, kStrip - 5);
        if (NSIsEmptyRect(t.frame)) {
            NSRect small = goal;
            if (i) small.origin.x = NSMaxX(self.tabs[i - 1].frame) - kSlant;       // right behind its neighbour, wherever that is now
            small.size.width = 2 * kSlant;
            t.frame = small;
        }
        if (!NSEqualRects(goal, t.goal) || (!self->_link && !NSEqualRects(goal, t.frame))) moved = YES;
        t.goal = goal;
        t.needsDisplay = YES;
    }];
    for (FKTab *t in self.tabs.reverseObjectEnumerator) if (!t.active) [_bar addSubview:t];     // left tabs lie over right ones,
    for (FKTab *t in self.tabs) if (t.active) [_bar addSubview:t];                               // and the active one over both
    _plusGoal = NSMakeRect(MIN(kLead + self.tabs.count * w + kSlant + 5, NSWidth(self.frame) - 28), 4, 20, 20);
    if (!_laidOut || NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) { _laidOut = self.tabs.count > 0; [self settle]; return; }
    if (!moved) return;                         // a move that is under way goes on
    for (FKTab *t in self.tabs) t.from = t.frame;
    _plusFrom = _plus.frame;
    _shown = _time = 0;
    if (_link) return;
    _link = [_bar displayLinkWithTarget:self selector:@selector(step:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)step:(CADisplayLink *)link {
    // Finder is busy loading the folder while a tab opens. A late frame counts as a normal one, so tabs never jump.
    _time += _shown ? MIN(link.timestamp - _shown, 1 / 60.) : 0;
    _shown = link.timestamp;
    CGFloat t = MIN(_time / kSlide, 1), k = 1 - pow(1 - t, 3);
    if (t >= 1) { [self settle]; return; }
    NSRect (^between)(NSRect, NSRect) = ^(NSRect a, NSRect b) {
        return NSMakeRect(a.origin.x + (b.origin.x - a.origin.x) * k, b.origin.y, a.size.width + (b.size.width - a.size.width) * k, b.size.height);
    };
    for (FKTab *tab in self.tabs) if (!tab.dragged) { tab.frame = between(tab.from, tab.goal); tab.needsDisplay = YES; }
    _plus.frame = between(_plusFrom, _plusGoal);
}

/// Runs `open`, which makes Finder open a tab. Finder is blocked for half a second and more while it builds the
/// window, so the tab is shown first and slides in by Core Animation, which goes on without Finder.
/// The new window then takes that tab over in `reload`.
- (void)expect:(void (^)(void))open {
    if (_coming || !self.window.visible || !self.tabs.count) { open(); return; }
    [self settle];
    NSMutableArray<NSNumber *> *was = [NSMutableArray array];
    NSArray<FKTab *> *before = self.tabs.copy;
    for (FKTab *t in before) [was addObject:@(NSMinX(t.frame))];
    CGFloat plus = NSMinX(_plus.frame);
    FKTab *t = [FKTab new];
    t.strip = self; t.active = YES;
    for (FKTab *o in before) { o.active = NO; o.needsDisplay = YES; }
    [self.tabs addObject:t];
    _coming = t;
    [self layoutTabs];
    [self settle];
    [_bar addSubview:t positioned:NSWindowBelow relativeTo:before.lastObject];     // comes out from behind its neighbour
    [_bar layoutSubtreeIfNeeded];
    [self displayIfNeeded];
    if (!NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        [before enumerateObjectsUsingBlock:^(FKTab *o, NSUInteger i, BOOL *stop) { slide(o, was[i].doubleValue - NSMinX(o.frame)); }];
        slide(t, NSMinX(before.lastObject.frame) - NSMinX(t.frame));
        slide(_plus, plus - NSMinX(_plus.frame));
    }
    [CATransaction flush];
    open();
    _coming = nil;
    [FKTabs.shared sync];
    if ([self.tabs containsObject:t] && !t.target) [self reload];       // no tab came after all
}

/// Ends a move at once.
- (void)settle {
    [_link invalidate]; _link = nil;
    for (FKTab *t in self.tabs) if (!t.dragged) { t.frame = t.goal; t.needsDisplay = YES; }
    _plus.frame = _plusGoal;
}

/// Also runs while the strip moves to another window, when the tabs themselves must not change.
- (void)recolour {
    _plus.contentTintColor = [NSColor colorWithWhite:isDark(_bar) ? 1 : 0 alpha:0.65];
    _bar.needsDisplay = YES;
    for (FKTab *t in self.tabs) t.needsDisplay = YES;
}

- (void)reload {
    NSArray<NSWindow *> *windows = tabsOf(self.owner);
    NSMutableArray<FKTab *> *old = self.tabs.mutableCopy;
    [self.tabs removeAllObjects];
    FKTab *coming = [old containsObject:_coming] && !_coming.target ? _coming : nil;
    if (coming) [old removeObject:coming]; else for (FKTab *o in old) if (!o.target && !coming) coming = o;
    for (NSWindow *w in windows) {              // a window keeps its tab, so the tab can slide to a new place
        FKTab *t = nil;
        for (FKTab *o in old) if (o.target == w) { t = o; break; }
        if (t) [old removeObject:t];
        else if (coming) { t = coming; t.target = w; [old removeObject:t]; coming = nil; }
        else { t = [FKTab new]; t.strip = self; t.target = w; }
        t.active = w == self.owner && !(coming && _coming);
        t.toolTip = folderOf(w) ?: w.title;
        [self.tabs addObject:t];
    }
    if (coming && coming == _coming) { [self.tabs addObject:coming]; for (FKTab *t in self.tabs) t.active = t == coming; }     // its window is not there yet
    else if (coming) [coming removeFromSuperview];
    for (FKTab *t in old) [t removeFromSuperview];
    [self recolour];
    [self layoutTabs];
    _bar.needsDisplay = YES;
}
@end

@interface FKTabs ()
- (BOOL)wants:(NSWindow *)w;
@end
static void styleToolbar(NSWindow *w);
static BOOL isKindOfBrowser(NSWindow *w) { return [w isKindOfClass:NSClassFromString(@"TBrowserWindow")]; }

@implementation FKTabs { NSMutableArray<FKStrip *> *_strips; NSMapTable<FKStrip *, NSString *> *_seen; BOOL _queued, _syncing; }
+ (instancetype)shared { static FKTabs *s; static dispatch_once_t t; dispatch_once(&t, ^{ s = [self new]; }); return s; }

- (instancetype)init {
    self = [super init];
    _strips = [NSMutableArray array];
    _seen = [NSMapTable weakToStrongObjectsMapTable];
    NSNotificationCenter *n = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[NSWindowDidUpdateNotification, NSWindowDidBecomeKeyNotification, NSWindowDidMoveNotification, NSWindowWillCloseNotification, NSWindowDidMiniaturizeNotification,
        NSWindowDidDeminiaturizeNotification, NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification, NSWindowDidChangeScreenNotification, NSWindowDidEndLiveResizeNotification, NSWindowDidBecomeMainNotification, NSWindowDidResignMainNotification])
        [n addObserver:self selector:@selector(changed:) name:name object:nil];
    [n addObserver:self selector:@selector(resized:) name:NSWindowDidResizeNotification object:nil];
    [n addObserver:self selector:@selector(activity:) name:NSApplicationDidBecomeActiveNotification object:nil];
    [n addObserver:self selector:@selector(activity:) name:NSApplicationDidResignActiveNotification object:nil];
    return self;
}

- (void)changed:(NSNotification *)n {
    NSWindow *w = n.object;
    if (![w isKindOfClass:NSClassFromString(@"TBrowserWindow")]) return;
    // Another tab came to the front: the strip follows before the next screen update, or it would blink.
    if (n.name == NSWindowDidBecomeKeyNotification && !_syncing)
        for (FKStrip *s in _strips) if (s.owner != w && s.owner && [tabsOf(w) containsObject:s.owner]) { [self sync]; return; }
    [self soon];
}
- (void)resized:(NSNotification *)n {
    for (FKStrip *s in _strips) if (s.owner == n.object) [s place];
    [self changed:n];
}
- (void)activity:(NSNotification *)n { [self soon]; for (FKStrip *s in _strips) [s reload]; }

- (void)soon {
    if (_queued) return;
    _queued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ self->_queued = NO; [self sync]; });
}

- (void)opening:(NSWindow *)w by:(void (^)(void))open {
    for (FKStrip *s in _strips) if (s.owner == w && w) { [s expect:open]; return; }
    open();
}

/// Puts the strip of a tab group on `w`, the tab that has just taken the others' place on the screen.
- (void)follow:(NSWindow *)w {
    if (_syncing || !isBrowser(w) || ![self wants:w]) return;
    for (FKStrip *s in _strips) if (s.owner && [tabsOf(w) containsObject:s.owner]) {
        [s attachTo:w];
        [_seen removeObjectForKey:s];
        [s displayIfNeeded];
        [CATransaction flush];                // Finder may now be busy for a while
        break;
    }
    [self soon];
}
/// `w` is about to take the place of `old` on the screen and gets the strip before anyone can see it.
- (void)prepare:(NSWindow *)w from:(NSWindow *)old {
    if (!isKindOfBrowser(w) || w == old || ![self wants:w]) return;
    for (FKStrip *s in _strips) if (s.owner == old && old) {
        styleToolbar(w);
        [w layoutIfNeeded];                   // the sidebar's inset is measured from the finished layout
        dress(w, on(@"topControls"));
        [s moveTo:w];
        [s displayIfNeeded];
        [CATransaction flush];
        return;
    }
}

- (BOOL)wants:(NSWindow *)w {
    return on(@"tabs") && !(w.styleMask & NSWindowStyleMaskFullScreen) && (on(@"tabsAlways") || tabsOf(w).count > 1);
}

/// Shows or hides Apple's own tab bar in one window.
static void appleBar(NSWindow *w, BOOL hidden) {
    for (NSTitlebarAccessoryViewController *c in w.titlebarAccessoryViewControllers) {
        __block BOOL bar = NO;
        if (c.isViewLoaded) eachView(c.view, NSClassFromString(@"NSTabBar"), ^(id v) { bar = YES; });
        if (bar && c.hidden != hidden) c.hidden = hidden;
    }
}

- (void)sync {
    if (_syncing) { [self soon]; return; }
    _syncing = YES;
    [self update];
    _syncing = NO;
}

- (void)update {
    sessionChanged();
    NSMutableArray<FKStrip *> *free = [NSMutableArray array];
    NSMutableArray<NSWindow *> *need = [NSMutableArray array];
    for (NSWindow *w in browsers()) {
        BOOL wants = [self wants:w];
        appleBar(w, wants);
        NSWindowToolbarStyle was = w.toolbarStyle;
        for (NSWindow *t in tabsOf(w)) styleToolbar(t);
        if (w.toolbarStyle != was || !objc_getAssociatedObject(w, &kNavs)) [w layoutIfNeeded];
        dress(w, wants && on(@"topControls"));
        NSWindow *front = w.tabGroup.selectedWindow;            // while tabs change, the one before can still be visible
        if (wants && (!front || front == w)) [need addObject:w];
    }
    NSMutableArray<NSWindow *> *left = need.mutableCopy;
    for (FKStrip *s in _strips) if (s.owner && [left containsObject:s.owner]) [left removeObject:s.owner]; else [free addObject:s];
    for (NSWindow *w in left) {
        FKStrip *s = nil;                                   // the strip moves along when another tab of its window is selected
        for (FKStrip *f in free) if (f.owner && [tabsOf(w) containsObject:f.owner]) { s = f; break; }
        if (s) [free removeObject:s]; else { s = [FKStrip new]; [_strips addObject:s]; }
        [s attachTo:w];
        [_seen removeObjectForKey:s];
    }
    for (FKStrip *s in free) { [s leave]; [_strips removeObject:s]; }
    for (FKStrip *s in _strips) {
        NSWindow *w = s.owner;
        [s place];
        NSMutableString *state = [NSMutableString stringWithFormat:@"%d%d\n", on(@"topControls"), w.isMainWindow];  // redraw only when something visible changed
        for (NSWindow *t in tabsOf(w)) [state appendFormat:@"%p|%@|%@\n", t, t.title, folderOf(t)];
        if (![[_seen objectForKey:s] isEqual:state]) { [_seen setObject:state forKey:s]; [s reload]; }
    }
}

- (FKStrip *)stripAt:(NSPoint)p {
    for (FKStrip *s in _strips) if (NSPointInRect(p, s.screenFrame)) return s;
    return nil;
}
@end

/// Apple's bar never shows below the strip, not even while a tab opens, and its own opening animation is off.
static IMP oSetTabBar, oAnimates;
static void hSetTabBar(NSWindow *self, SEL _cmd, NSTitlebarAccessoryViewController *c) {
    if (c && on(@"tabs") && !(self.styleMask & NSWindowStyleMaskFullScreen)) c.hidden = YES;
    ((void (*)(id, SEL, id))oSetTabBar)(self, _cmd, c);
}
static BOOL hAnimates(NSWindowTabGroup *self, SEL _cmd) {
    NSWindow *w = self.windows.firstObject;
    if (on(@"tabs") && [w isKindOfClass:NSClassFromString(@"TBrowserWindow")] && !(w.styleMask & NSWindowStyleMaskFullScreen)) return NO;
    return ((BOOL (*)(id, SEL))oAnimates)(self, _cmd);
}

/// AppKit swaps the windows of two tabs in these methods. Finder then loads the folder before the new window
/// becomes key, so the strip has to move along at once.
static IMP oSwap, oSelect;
static void hSwap(id self, SEL _cmd, NSWindow *old, NSWindow *new) {
    [FKTabs.shared prepare:new from:old];
    ((void (*)(id, SEL, id, id))oSwap)(self, _cmd, old, new);
    [FKTabs.shared follow:new];
}
static void hSelect(NSWindowTabGroup *self, SEL _cmd, NSWindow *w) {
    ((void (*)(id, SEL, id))oSelect)(self, _cmd, w);
    if (w && self.selectedWindow == w) [FKTabs.shared follow:w];
}

#pragma mark - Compact toolbar

/// With tabs a window has AppKit's expanded style: the tabs' row, and a toolbar of 36 pt below it. Without tabs the
/// compact style makes one row of 40 pt instead of 66. The compact setting also takes the labels away. Finder saves
/// that, so the earlier choice is kept in `toolbarLabels` for when the feature is switched off.
static IMP oSetToolbar, oSetToolbarStyle;
static char kToolbarStyle;                    // the style Finder itself asked for
static void styleToolbar(NSWindow *w) {
    if (!w.toolbar) return;
    BOOL compact = on(@"compactToolbar"), tabs = on(@"tabs") && (on(@"tabsAlways") || tabsOf(w).count > 1);
    NSNumber *was = objc_getAssociatedObject(w, &kToolbarStyle);
    NSWindowToolbarStyle style = tabs ? NSWindowToolbarStyleExpanded : compact ? NSWindowToolbarStyleUnifiedCompact : was.integerValue;
    NSToolbarDisplayMode m = w.toolbar.displayMode;
    if (compact && m != NSToolbarDisplayModeIconOnly) [gPrefs setInteger:m forKey:@"toolbarLabels"];
    NSWindowTitleVisibility title = tabs ? NSWindowTitleHidden : NSWindowTitleVisible;     // the tab shows it
    if (w.titleVisibility != title) w.titleVisibility = title;
    if (w.toolbarStyle != style) ((void (*)(id, SEL, NSWindowToolbarStyle))oSetToolbarStyle)(w, @selector(setToolbarStyle:), style);
    if (compact && w.toolbar.displayMode != NSToolbarDisplayModeIconOnly) w.toolbar.displayMode = NSToolbarDisplayModeIconOnly;
}
static void hSetToolbarStyle(NSWindow *self, SEL _cmd, NSWindowToolbarStyle style) {
    objc_setAssociatedObject(self, &kToolbarStyle, @(style), OBJC_ASSOCIATION_RETAIN);
    if (self.toolbar) styleToolbar(self); else ((void (*)(id, SEL, NSWindowToolbarStyle))oSetToolbarStyle)(self, _cmd, style);
}
static void hSetToolbar(NSWindow *self, SEL _cmd, NSToolbar *t) {
    ((void (*)(id, SEL, id))oSetToolbar)(self, _cmd, t);
    styleToolbar(self);
    if (on(@"topControls") && [FKTabs.shared wants:self]) dress(self, YES);       // or Finder's own item would show for a moment
}
/// Applies the setting to the windows that are open, tabs in the background included.
static void refreshToolbars(void) {
    NSInteger labels = [gPrefs integerForKey:@"toolbarLabels"];
    for (NSWindow *w in NSApp.windows) {
        if (!isKindOfBrowser(w) || !w.toolbar) continue;
        styleToolbar(w);
        if (!on(@"compactToolbar") && labels) w.toolbar.displayMode = labels;
    }
    if (!on(@"compactToolbar")) [gPrefs removeObjectForKey:@"toolbarLabels"];
}

/// The glass behind toolbar buttons. AppKit asks every item for its behaviour; 3 is "none" and keeps the spacing.
/// Item groups answer for themselves, so every class with an answer of its own is replaced.
static BOOL flattenItems(void) {
    SEL sel = NSSelectorFromString(@"glassBehavior");
    Class toolbar = NSClassFromString(@"TToolbar");
    if (!toolbar || !class_getInstanceMethod(NSToolbarItem.class, sel)) return NO;
    unsigned count = 0;
    Class *all = objc_copyClassList(&count);
    for (unsigned i = 0; i < count; i++) {
        Class c = all[i];
        while (c && c != NSToolbarItem.class) c = class_getSuperclass(c);
        if (!c) continue;
        unsigned n = 0;
        Method *own = class_copyMethodList(all[i], &n);
        for (unsigned k = 0; k < n; k++) if (method_getName(own[k]) == sel) {
            NSUInteger (*was)(id, SEL) = (NSUInteger (*)(id, SEL))method_getImplementation(own[k]);
            method_setImplementation(own[k], imp_implementationWithBlock(^NSUInteger(NSToolbarItem *item) {
                return on(@"flatToolbar") && [item.toolbar isKindOfClass:toolbar] ? 3 : was(item, sel);
            }));
        }
        free(own);
    }
    free(all);
    return YES;
}
/// AppKit only asks again when the row of items changes, so the items of a toolbar are away for a moment.
static void refreshGlass(void) {
    for (NSWindow *w in NSApp.windows) {
        if (![w isKindOfClass:NSClassFromString(@"TBrowserWindow")] || !w.toolbar) continue;
        NSMutableArray<NSToolbarItem *> *shown = [NSMutableArray array];
        for (NSToolbarItem *i in w.toolbar.items) if (!i.hidden) [shown addObject:i];
        for (NSToolbarItem *i in shown) i.hidden = YES;
        [w.contentView.superview layoutSubtreeIfNeeded];
        for (NSToolbarItem *i in shown) i.hidden = NO;
    }
}

/// Finder's commands that open a tab: ⌘T, the + button and "Open in New Tab".
static IMP oNewTab, oWindowForTab, oOpenInTab;
/// The window a command belongs to. There is no main window while Finder is in the background.
static NSWindow *windowOf(id c) {
    NSWindow *w = [c isKindOfClass:NSWindowController.class] ? [c window] : [c isKindOfClass:NSViewController.class] && [c isViewLoaded] ? [c view].window : nil;
    return isBrowser(w) ? w : isBrowser(NSApp.mainWindow) ? NSApp.mainWindow : browsers().firstObject;
}
static void hNewTab(id self, SEL _cmd, id sender) { [FKTabs.shared opening:windowOf(self) by:^{ ((void (*)(id, SEL, id))oNewTab)(self, _cmd, sender); }]; }
static void hWindowForTab(id self, SEL _cmd, id sender) { [FKTabs.shared opening:windowOf(self) by:^{ ((void (*)(id, SEL, id))oWindowForTab)(self, _cmd, sender); }]; }
static void hOpenInTab(id self, SEL _cmd, id sender) { [FKTabs.shared opening:windowOf(self) by:^{ ((void (*)(id, SEL, id))oOpenInTab)(self, _cmd, sender); }]; }

#pragma mark - Tab session: closed tabs come back with ⇧⌘T, open tabs come back after Finder restarts

@interface FKClosed : NSObject
@property NSMutableArray<NSString *> *paths;
@property NSMutableArray<NSNumber *> *places; // where each path was in the group
@property NSRect frame;
@property NSPointerArray *group;              // weak: all tabs of the window in their order, the closed ones included
@end
@implementation FKClosed @end

static char kGroup;

/// Opens a folder in a window of its own.
static NSWindow *openPath(NSString *path) {
    NSString *q = [[path stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"] stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    NSMutableSet *before = [NSMutableSet set];
    for (NSWindow *w in browsers()) [before addObjectsFromArray:tabsOf(w)];
    NSDictionary *err = nil;
    [[[NSAppleScript alloc] initWithSource:[NSString stringWithFormat:@"tell application \"Finder\" to make new Finder window to (POSIX file \"%@\" as alias)", q]] executeAndReturnError:&err];
    if (err) { os_log_error(gLog, "reopen failed: %{public}@", err[NSAppleScriptErrorNumber]); return nil; }
    for (NSWindow *w in browsers()) if (![before containsObject:w]) return w;
    return nil;
}

static void insertTab(NSWindow *w, NSWindow *host, NSUInteger index) {
    if ([tabsOf(host) containsObject:w]) return;
    if (host.tabGroup) [host.tabGroup insertWindow:w atIndex:MIN(index, host.tabGroup.windows.count)];
    else [host addTabbedWindow:w ordered:index ? NSWindowAbove : NSWindowBelow];
}

@interface FKSession : NSObject
+ (instancetype)shared;
- (void)start;
- (void)note;
- (void)reopen;
- (void)installFileMenu;
@property (readonly) BOOL canReopen;
@property (weak) NSWindow *ignored;          // a window this module closes by itself
@end

@implementation FKSession { NSMutableArray<FKClosed *> *_closed; FKClosed *_batch; NSArray *_last; BOOL _ready, _ending, _queued; NSMenuItem *_item; }
+ (instancetype)shared { static FKSession *s; static dispatch_once_t t; dispatch_once(&t, ^{ s = [self new]; }); return s; }

- (instancetype)init {
    self = [super init];
    _closed = [NSMutableArray array];
    NSNotificationCenter *n = NSNotificationCenter.defaultCenter;
    [n addObserver:self selector:@selector(closing:) name:NSWindowWillCloseNotification object:nil];
    [n addObserver:self selector:@selector(ending:) name:NSApplicationWillTerminateNotification object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(ending:) name:NSWorkspaceWillPowerOffNotification object:nil];
    return self;
}

static BOOL isFolder(NSString *p) { BOOL d = NO; return [NSFileManager.defaultManager fileExistsAtPath:p isDirectory:&d] && d; }

#pragma mark Closed tabs

- (void)closing:(NSNotification *)n {
    NSWindow *w = n.object;
    if (_ending || ![w isKindOfClass:NSClassFromString(@"TBrowserWindow")] || w == FKVisor.shared.window || w == self.ignored) return;
    NSString *path = folderOf(w);
    if (!path) return;                       // Recents, AirDrop and searches have no folder to go back to
    NSPointerArray *group = objc_getAssociatedObject(w, &kGroup);
    NSUInteger place = 0;
    for (NSUInteger i = 0; i < group.count; i++) if ([group pointerAtIndex:i] == (__bridge void *)w) place = i;
    FKClosed *c = _batch;
    if (c && c.group == group) {             // the whole window is closing, so its tabs come back together
        NSUInteger at = 0;
        while (at < c.places.count && c.places[at].unsignedIntegerValue < place) at++;
        [c.paths insertObject:path atIndex:at]; [c.places insertObject:@(place) atIndex:at];
        return;
    }
    c = [FKClosed new];
    c.paths = [NSMutableArray arrayWithObject:path]; c.places = [NSMutableArray arrayWithObject:@(place)];
    c.frame = w.frame; c.group = group;
    [_closed addObject:c];
    if (_closed.count > 50) [_closed removeObjectAtIndex:0];
    _batch = c;
    dispatch_async(dispatch_get_main_queue(), ^{ if (self->_batch == c) self->_batch = nil; });
}

/// Finder takes a tab out of its group before it announces the closing, so the group is remembered beforehand.
- (void)rememberGroups {
    for (NSWindow *w in browsers()) {
        NSArray<NSWindow *> *tabs = tabsOf(w);
        NSPointerArray *old = objc_getAssociatedObject(w, &kGroup);
        BOOL same = old.count == tabs.count;
        for (NSUInteger i = 0; same && i < tabs.count; i++) same = [old pointerAtIndex:i] == (__bridge void *)tabs[i];
        if (same) continue;
        NSPointerArray *group = [NSPointerArray weakObjectsPointerArray];
        for (NSWindow *t in tabs) [group addPointer:(__bridge void *)t];
        for (NSWindow *t in tabs) objc_setAssociatedObject(t, &kGroup, group, OBJC_ASSOCIATION_RETAIN);
    }
}

/// The place in `host` right after the nearest tab that stood to the left of `place`.
static NSUInteger placeIn(NSWindow *host, NSPointerArray *group, NSUInteger place) {
    NSArray *tabs = tabsOf(host);
    for (NSUInteger i = MIN(place, group.count); i-- > 0;) {
        NSUInteger at = [tabs indexOfObject:(__bridge id)[group pointerAtIndex:i]];
        if (at != NSNotFound) return at + 1;
    }
    return 0;
}

- (BOOL)canReopen { return _closed.count > 0; }

- (void)reopen {
    while (_closed.count) {
        FKClosed *c = _closed.lastObject;
        [_closed removeLastObject];
        NSWindow *host = nil;
        for (NSWindow *b in browsers()) for (NSWindow *s in c.group.allObjects) if (!host && [tabsOf(b) containsObject:s]) host = b;
        BOOL own = !host;
        NSUInteger i = host ? placeIn(host, c.group, c.places[0].unsignedIntegerValue) : 0;
        NSWindow *first = nil;
        for (NSString *p in c.paths) {
            NSWindow *w = isFolder(p) ? openPath(p) : nil;
            if (!w) continue;
            if (host) insertTab(w, host, i++); else { [w setFrame:c.frame display:YES]; host = w; i = 1; }
            if (!first) first = w;
        }
        if (!first) continue;                // the folder is gone: go on to the tab closed before it
        NSWindow *front = own ? host : first;
        front.tabGroup.selectedWindow = front;
        [front makeKeyAndOrderFront:nil];
        [FKTabs.shared soon];
        return;
    }
    NSBeep();
}

- (void)installFileMenu {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) for (NSMenuItem *i in top.submenu.itemArray) {
        if (![i.keyEquivalent isEqual:@"t"] || i.keyEquivalentModifierMask != NSEventModifierFlagCommand) continue;
        if (!_item) {
            _item = [[NSMenuItem alloc] initWithTitle:@"Reopen Closed Tab" action:@selector(reopen) keyEquivalent:@"t"];
            _item.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
            _item.target = self;
        }
        if (!on(@"reopenTab")) { [_item.menu removeItem:_item]; return; }
        if (_item.menu != top.submenu) { [_item.menu removeItem:_item]; [top.submenu insertItem:_item atIndex:[top.submenu indexOfItem:i] + 1]; }
        return;
    }
}
- (BOOL)validateMenuItem:(NSMenuItem *)i { return self.canReopen; }

#pragma mark Open tabs

- (NSArray *)snapshot {
    NSMutableArray *all = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSWindow *w in NSApp.orderedWindows.reverseObjectEnumerator) [self add:w to:all seen:seen];
    for (NSWindow *w in NSApp.windows) if (w.isMiniaturized) [self add:w to:all seen:seen];
    return all;
}

- (void)add:(NSWindow *)w to:(NSMutableArray *)all seen:(NSMutableSet *)seen {
    if (![w isKindOfClass:NSClassFromString(@"TBrowserWindow")] || !(w.isVisible || w.isMiniaturized) || w == FKVisor.shared.window || [seen containsObject:w]) return;
    NSWindow *front = w.tabGroup.selectedWindow ?: w;
    NSMutableArray *paths = [NSMutableArray array];
    NSUInteger selected = 0;
    for (NSWindow *t in tabsOf(w)) {
        [seen addObject:t];
        NSString *p = folderOf(t);
        if (!p) continue;
        if (t == front) selected = paths.count;
        [paths addObject:p];
    }
    if (paths.count) [all addObject:@{@"tabs": paths, @"selected": @(selected), @"frame": NSStringFromRect(w.frame)}];
}

/// Called whenever windows may have changed. Writes at most once a second, and only when something differs.
- (void)note {
    [self rememberGroups];
    if (!_ready || _ending || _queued || !on(@"restoreTabs")) return;
    _queued = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ self->_queued = NO; [self save]; });
}

- (void)save {
    if (!_ready || _ending || NSApp.isHidden || !on(@"restoreTabs")) return;     // hidden windows would look closed
    NSArray *now = [self snapshot];
    if ([now isEqual:_last]) return;
    _last = now;
    [gPrefs setObject:now forKey:@"session"];
}

/// Logging out closes the windows one by one, so the session is written before that and then left alone.
- (void)ending:(NSNotification *)n {
    [self save];
    _ending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ self->_ending = NO; });   // the log-out was cancelled
}

- (void)start {
    NSArray *saved = on(@"restoreTabs") ? [gPrefs arrayForKey:@"session"] : nil;
    // Finder first reopens windows of its own; only what is still missing after that is added.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *found = [NSMutableArray array];          // a folder can be on a slow server
        for (NSDictionary *d in saved) {
            NSArray *tabs = [d isKindOfClass:NSDictionary.class] ? d[@"tabs"] : nil;
            if (![tabs isKindOfClass:NSArray.class]) continue;
            NSMutableArray *keep = [NSMutableArray array];
            NSUInteger sel = [d[@"selected"] unsignedIntegerValue], newSel = 0;
            for (NSUInteger i = 0; i < tabs.count; i++) if ([tabs[i] isKindOfClass:NSString.class] && isFolder(tabs[i])) { if (i == sel) newSel = keep.count; [keep addObject:tabs[i]]; }
            if (keep.count) [found addObject:@{@"tabs": keep, @"selected": @(newSel), @"frame": d[@"frame"] ?: @""}];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self restore:found]; self->_ready = YES; [self note]; });
    });
}

- (void)restore:(NSArray<NSDictionary *> *)saved {
    NSMutableArray<NSWindow *> *open = [NSMutableArray array];   // tabs that are not matched to a saved one yet
    for (NSWindow *w in NSApp.windows) if ([w isKindOfClass:NSClassFromString(@"TBrowserWindow")] && folderOf(w)) {
        BOOL real = w.isVisible || w.isMiniaturized;
        for (NSWindow *t in tabsOf(w)) real |= t.isVisible || t.isMiniaturized;
        if (real) [open addObject:w];
    }
    NSUInteger added = 0;
    for (NSDictionary *d in saved) {
        NSArray<NSString *> *paths = d[@"tabs"];
        NSMutableArray *slots = [NSMutableArray array];
        NSWindow *host = nil;
        for (NSString *p in paths) {
            NSWindow *hit = nil;
            for (NSWindow *w in open) if ([folderOf(w) isEqual:p] && (!host || [tabsOf(host) containsObject:w])) { hit = w; break; }
            if (hit) { [open removeObject:hit]; if (!host) host = hit; }
            [slots addObject:hit ?: NSNull.null];
        }
        BOOL changed = NO;
        for (NSUInteger i = 0; i < paths.count; i++) {
            if (slots[i] != NSNull.null) continue;
            NSWindow *w = openPath(paths[i]);
            if (!w) continue;
            if (host) insertTab(w, host, i);
            else { NSRect f = NSRectFromString(d[@"frame"]); if (NSWidth(f) > 200 && NSHeight(f) > 100) [w setFrame:f display:YES]; host = w; }
            slots[i] = w; changed = YES; added++;
        }
        id front = slots[MIN([d[@"selected"] unsignedIntegerValue], slots.count - 1)];
        if (front == NSNull.null) continue;                     // Finder brings its tabs back but not always the selected one
        NSWindowTabGroup *g = ((NSWindow *)front).tabGroup;
        if (g && g.selectedWindow != front) g.selectedWindow = front;
        if (changed) [front orderFront:nil];
    }
    os_log(gLog, "session restored, tabs added: %lu", added);
    [FKTabs.shared soon];
}
@end

static void sessionChanged(void) { [FKSession.shared note]; }
static void sessionReopen(void) { [FKSession.shared reopen]; }
static void sessionIgnore(NSWindow *w) { FKSession.shared.ignored = w; }
static BOOL sessionCanReopen(void) { return FKSession.shared.canReopen; }

#pragma mark - Copy Path and Cut/Paste in the context menu

@interface FKMenus : NSObject
+ (instancetype)shared;
- (void)installViewMenu;
- (void)extend:(NSMenu *)menu;
@end

/// `p` as one word of a shell command. Whatever the file is called, pasting it neither ends the line nor starts a command.
static NSString *shellWord(NSString *p) {
    NSMutableString *coded = [NSMutableString string];
    BOOL control = NO;
    for (const unsigned char *c = (const unsigned char *)p.fileSystemRepresentation; *c; c++) {
        if (*c < 32 || *c == 127) control = YES;
        if (*c < 32 || *c > 126 || *c == '\'' || *c == '\\') [coded appendFormat:@"\\%03o", *c]; else [coded appendFormat:@"%c", *c];
    }
    if (control) return [NSString stringWithFormat:@"$'%@'", coded];
    NSRegularExpression *r = [NSRegularExpression regularExpressionWithPattern:@"([^\\p{L}\\p{N}_./,:@%+=-])" options:0 error:nil];
    return [r stringByReplacingMatchesInString:p options:0 range:NSMakeRange(0, p.length) withTemplate:@"\\\\$1"];
}

@implementation FKMenus { NSMenuItem *_dual; }
+ (instancetype)shared { static FKMenus *s; static dispatch_once_t t; dispatch_once(&t, ^{ s = [self new]; }); return s; }

- (instancetype)init {
    self = [super init];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(opening:) name:NSMenuDidBeginTrackingNotification object:nil];
    return self;
}

- (void)opening:(NSNotification *)n { if (n.object == NSApp.mainMenu) { [self installViewMenu]; [FKSession.shared installFileMenu]; } }

/// Adds this module's commands to a context menu that Finder has just filled.
- (void)extend:(NSMenu *)menu {
    for (NSMenuItem *i in menu.itemArray) if (i.target == self) return;
    NSInteger copy = [self indexOf:@"copy:" in:menu], paste = [self indexOf:@"paste:" in:menu];
    if (on(@"cutMenu") && on(@"cutPaste")) {
        if (cutPending()) [self add:@"Move Items Here" action:@selector(move:) to:menu at:(paste >= 0 ? paste + 1 : menu.numberOfItems)];
        if (copy >= 0) { [self add:@"Cut" action:@selector(cut:) to:menu at:copy]; copy++; }
    }
    if (on(@"copyPath") && copy >= 0) {
        NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Copy Path"];
        NSArray *names = @[@"Path", @"File URL", @"Terminal Path", @"HFS Path", @"Windows Path"];
        [names enumerateObjectsUsingBlock:^(NSString *t, NSUInteger i, BOOL *stop) {
            [self add:t action:@selector(copyPath:) to:sub at:i].tag = i;
        }];
        // "Copy as Pathname" is the Option variant of Copy and has to stay right behind it.
        NSInteger variant = [self indexOf:@"cmdCopyAsPathname:" in:menu];
        [self add:@"Copy Path" action:NULL to:menu at:MAX(copy, variant) + 1].submenu = sub;
    }
}

- (NSInteger)indexOf:(NSString *)action in:(NSMenu *)m {
    SEL a = NSSelectorFromString(action);
    for (NSMenuItem *i in m.itemArray) if (i.action == a) return [m indexOfItem:i];
    return -1;
}

- (NSMenuItem *)add:(NSString *)title action:(SEL)a to:(NSMenu *)m at:(NSInteger)i {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:a keyEquivalent:@""];
    item.target = self;
    [m insertItem:item atIndex:i];
    return item;
}

- (void)cut:(id)s { cutFiles(); }
- (void)move:(id)s { perform(@"cmdMoveItemsHere:"); }

- (void)copyPath:(NSMenuItem *)item {
    // The files are read from an ordinary Copy. Finder's own "Copy as Pathname" puts quotes around some paths.
    NSPasteboard *b = NSPasteboard.generalPasteboard;
    NSInteger before = b.changeCount;
    perform(@"copy:");
    if (b.changeCount == before) return NSBeep();
    NSMutableArray *out = [NSMutableArray array];
    for (NSURL *u in [b readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}])
        if (u.path) [out addObject:item.tag ? [self path:u.path as:item.tag] : u.path];
    if (!out.count) return NSBeep();
    [b clearContents];
    [b setString:[out componentsJoinedByString:item.tag == 2 ? @" " : @"\n"] forType:NSPasteboardTypeString];     // a line break would run a command in Terminal
}

- (NSString *)path:(NSString *)p as:(NSInteger)kind {
    NSURL *u = [NSURL fileURLWithPath:p];
    if (kind == 1) return u.absoluteString;
    if (kind == 2) return shellWord(p);
    if (kind == 3) return CFBridgingRelease(CFURLCopyFileSystemPath((__bridge CFURLRef)u, kCFURLHFSPathStyle)) ?: p;
    NSURL *remote = nil, *volume = nil;      // \\server\share\folder for files on a file server
    [u getResourceValue:&remote forKey:NSURLVolumeURLForRemountingKey error:nil];
    [u getResourceValue:&volume forKey:NSURLVolumeURLKey error:nil];
    if (remote.host && volume && [p hasPrefix:volume.path]) p = [NSString stringWithFormat:@"//%@%@%@", remote.host, remote.path, [p substringFromIndex:volume.path.length]];
    return [p stringByReplacingOccurrencesOfString:@"/" withString:@"\\"];
}

- (void)installViewMenu {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        NSInteger i = [self indexOf:@"cmdViewAsIcons:" in:top.submenu];
        if (i < 0) continue;
        if (!_dual) {
            _dual = [[NSMenuItem alloc] initWithTitle:@"Dual Mode" action:@selector(toggle:) keyEquivalent:@"u"];
            _dual.target = FKDual.shared;
        }
        if (!on(@"dual")) { [_dual.menu removeItem:_dual]; return; }
        if (_dual.menu != top.submenu) { [_dual.menu removeItem:_dual]; [top.submenu addItem:_dual]; }
        return;
    }
}
@end

static IMP oFillMenu;
static void hFillMenu(NSMenu *self, SEL _cmd, id menu, id view, BOOL container, id event, void *nodes) {
    ((void (*)(id, SEL, id, id, BOOL, id, void *))oFillMenu)(self, _cmd, menu, view, container, event, nodes);
    [FKMenus.shared extend:self];
}

#pragma mark - Colourful sidebar

static IMP oSetImage;

/// Finder sets these icons again on every selection, resize and appearance change,
/// so the replacement happens where the image view receives its image.
static void hSetImage(NSImageView *self, SEL _cmd, NSImage *image) {
    NSView *cell = self.superview;
    if (image && on(@"colourSidebar") && [cell isKindOfClass:NSClassFromString(@"TSidebarItemCell")]) {
        NSURL *u = urlOfNodeIn(cell);
        if (u && ![u.pathExtension isEqual:@"cannedSearch"]) {     // Recents and Shared have no icon of their own
            NSImage *icon = [[NSWorkspace.sharedWorkspace iconForFile:u.path] copy];
            icon.size = NSMakeSize(20, 20);
            image = icon;
        } else if (!u && folderLikeness(image) > 0.9) {            // a folder on a server that is not connected has no path
            NSImage *icon = [[NSWorkspace.sharedWorkspace iconForContentType:UTTypeFolder] copy];
            icon.size = NSMakeSize(20, 20);
            image = icon;
        }
    }
    ((void (*)(id, SEL, id))oSetImage)(self, _cmd, image);
}

static void refreshSidebars(void) {
    for (NSWindow *w in NSApp.windows)
        eachView(w.contentView, NSClassFromString(@"TSidebarItemCell"), ^(id cell) { ((void (*)(id, SEL))objc_msgSend)(cell, NSSelectorFromString(@"updateNameAndIcon")); });
}

#pragma mark - Coloured rows for tagged files

@interface FKTint : NSView @end
@implementation FKTint
- (NSView *)hitTest:(NSPoint)p { return nil; }
- (BOOL)isAccessibilityElement { return NO; }
@end

static IMP oSetNode, oRowLayout, oRowSelected, oSetTags;
static char kTint, kTintURL;

static void showTint(NSTableRowView *row, NSColor *colour) {
    FKTint *t = objc_getAssociatedObject(row, &kTint);
    if (!colour) { t.hidden = YES; return; }
    if (!t) {
        t = [FKTint new];
        t.wantsLayer = YES;
        t.layer.cornerRadius = 5;
        t.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        objc_setAssociatedObject(row, &kTint, t, OBJC_ASSOCIATION_RETAIN);
    }
    if (t.superview != row) [row addSubview:t positioned:NSWindowBelow relativeTo:nil];
    t.frame = NSInsetRect(row.bounds, 10, 0);
    t.layer.backgroundColor = [colour colorWithAlphaComponent:0.35].CGColor;
    t.hidden = row.isSelected;
}

/// Reads the tag colour off the main thread, because the file can be on a slow server.
static void refreshRow(NSTableRowView *row) {
    NSURL *u = on(@"colourLabels") ? urlOfNodeIn(row) : nil;
    objc_setAssociatedObject(row, &kTintURL, u, OBJC_ASSOCIATION_RETAIN);
    if (!u) return showTint(row, nil);
    __weak NSTableRowView *weak = row;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *fresh = [NSURL fileURLWithPath:u.path];
        NSColor *c = nil; NSNumber *label = nil;
        [fresh getResourceValue:&label forKey:NSURLLabelNumberKey error:nil];
        if (label.integerValue) [fresh getResourceValue:&c forKey:NSURLLabelColorKey error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSTableRowView *r = weak;
            if (r && objc_getAssociatedObject(r, &kTintURL) == u) showTint(r, c);
        });
    });
}

// The node argument is a C++ object passed by address, so it is handed on untouched.
static void hSetNode(id self, SEL _cmd, void *node) { ((void (*)(id, SEL, void *))oSetNode)(self, _cmd, node); refreshRow(self); }
static void hRowLayout(NSTableRowView *self, SEL _cmd) {
    ((void (*)(id, SEL))oRowLayout)(self, _cmd);
    FKTint *t = objc_getAssociatedObject(self, &kTint);
    if (t && !t.hidden) t.frame = NSInsetRect(self.bounds, 10, 0);
}
static void hRowSelected(NSTableRowView *self, SEL _cmd, BOOL sel) {
    ((void (*)(id, SEL, BOOL))oRowSelected)(self, _cmd, sel);
    if (objc_getAssociatedObject(self, &kTint)) refreshRow(self);
}
static void hSetTags(NSView *self, SEL _cmd, void *tags) {
    ((void (*)(id, SEL, void *))oSetTags)(self, _cmd, tags);
    for (NSView *v = self; v; v = v.superview) if ([v isKindOfClass:NSClassFromString(@"TListRowView")]) { refreshRow((id)v); break; }
}
static void refreshRows(void) {
    for (NSWindow *w in NSApp.windows) eachView(w.contentView, NSClassFromString(@"TListRowView"), ^(id r) { refreshRow(r); });
}

#pragma mark - Copy progress on the Dock icon

@interface FKDockView : NSView @property double value; @end
@implementation FKDockView
- (void)drawRect:(NSRect)r {
    [NSApp.applicationIconImage drawInRect:self.bounds];
    NSRect bar = NSMakeRect(NSWidth(self.bounds) * 0.1, NSHeight(self.bounds) * 0.08, NSWidth(self.bounds) * 0.8, NSHeight(self.bounds) * 0.11);
    CGFloat q = NSHeight(bar) / 2;
    [[NSColor colorWithWhite:0 alpha:0.6] set];
    [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:q yRadius:q] fill];
    NSRect f = NSInsetRect(bar, 2, 2);
    f.size.width = MAX(NSWidth(f) * MIN(self.value, 1), NSHeight(f));
    [NSColor.whiteColor set];
    [[NSBezierPath bezierPathWithRoundedRect:f xRadius:NSHeight(f) / 2 yRadius:NSHeight(f) / 2] fill];
}
@end

static void updateDock(void) {
    static FKDockView *view;
    __block double sum = 0; __block NSInteger n = 0;
    if (on(@"dockProgress")) for (NSWindow *w in NSApp.windows) {
        if (!w.isVisible || ![w.windowController isKindOfClass:NSClassFromString(@"TProgressWindowController")]) continue;
        eachView(w.contentView, NSProgressIndicator.class, ^(NSProgressIndicator *p) {
            if (p.isIndeterminate || p.isHiddenOrHasHiddenAncestor || p.maxValue <= p.minValue) return;
            sum += (p.doubleValue - p.minValue) / (p.maxValue - p.minValue); n++;
        });
    }
    if (!n) { if (view) { view = nil; NSApp.dockTile.contentView = nil; [NSApp.dockTile display]; } return; }
    if (!view) { view = [[FKDockView alloc] initWithFrame:(NSRect){NSZeroPoint, NSApp.dockTile.size}]; NSApp.dockTile.contentView = view; }
    view.value = sum / n;
    [NSApp.dockTile display];
}

#pragma mark - Shortcut field

@interface FKRecorder : NSButton @end
@implementation FKRecorder { id _monitor; }
+ (NSString *)label {
    NSUInteger m = [gPrefs integerForKey:@"visorModifiers"];
    return [NSString stringWithFormat:@"%@%@%@%@%@", m & NSEventModifierFlagControl ? @"⌃" : @"", m & NSEventModifierFlagOption ? @"⌥" : @"",
            m & NSEventModifierFlagShift ? @"⇧" : @"", m & NSEventModifierFlagCommand ? @"⌘" : @"", [gPrefs stringForKey:@"visorKeyName"]];
}
- (void)record:(id)s {
    if (_monitor) return [self stop];
    self.title = @"Type shortcut…";
    _monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        NSUInteger m = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift);
        if (e.keyCode == kVK_Escape && !m) { [self stop]; return nil; }
        if (!(m & ~NSEventModifierFlagShift)) { NSBeep(); return nil; }   // a bare letter would be taken from every app
        NSString *name = e.keyCode == kVK_Space ? @"Space" : [e charactersByApplyingModifiers:0].uppercaseString;
        [gPrefs setInteger:e.keyCode forKey:@"visorKeyCode"];
        [gPrefs setInteger:m forKey:@"visorModifiers"];
        [gPrefs setObject:name ?: @"?" forKey:@"visorKeyName"];
        [self stop];
        [FKVisor.shared updateHotKey];
        return nil;
    }];
}
- (void)stop { if (_monitor) [NSEvent removeMonitor:_monitor]; _monitor = nil; self.title = FKRecorder.label; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; if (!self.window) [self stop]; }
@end

#pragma mark - The FinderKeys tab in Finder Settings

static NSString *const kTab = @"local.finderkeys.settings";
static NSMutableSet *gUnavailable;

@interface FKPane : NSObject
+ (instancetype)shared;
- (void)open:(id)sender;
- (void)attach:(NSWindowController *)c;
- (void)leave;
@end

@implementation FKPane { NSWindow *_window; NSView *_view; NSArray<NSView *> *_hidden; NSSize _size; NSString *_tab; }
+ (instancetype)shared { static FKPane *s; static dispatch_once_t t; dispatch_once(&t, ^{ s = [self new]; }); return s; }

- (NSToolbarItem *)item {
    NSToolbarItem *i = [[NSToolbarItem alloc] initWithItemIdentifier:kTab];
    i.label = @"FinderKeys";
    i.image = [NSImage imageWithSystemSymbolName:@"command" accessibilityDescription:@"FinderKeys"];
    i.target = self; i.action = @selector(open:);
    return i;
}

- (void)attach:(NSWindowController *)c {
    _window = c.window;
    NSToolbar *t = _window.toolbar;
    for (NSToolbarItem *i in t.items) if ([i.itemIdentifier isEqual:kTab]) return;
    id d = t.delegate; t.delegate = nil; t.delegate = d;     // NSToolbar caches which methods its delegate has
    [t insertItemWithItemIdentifier:kTab atIndex:t.items.count];
}

- (void)open:(id)sender {
    if (_view.window) return;
    _tab = _window.toolbar.selectedItemIdentifier;
    if ([_tab isEqual:kTab]) _tab = _window.toolbar.items.firstObject.itemIdentifier;
    NSMutableArray *h = [NSMutableArray array];
    for (NSView *v in _window.contentView.subviews) if (!v.hidden) { v.hidden = YES; [h addObject:v]; }
    _hidden = h; _size = _window.contentView.frame.size;
    _view = [self build];
    [self resize:_view.frame.size];
    _view.frame = _window.contentView.bounds;
    [_window.contentView addSubview:_view];
    _window.toolbar.selectedItemIdentifier = kTab;
}

- (void)leave {
    if (!_view) return;
    [_view removeFromSuperview]; _view = nil;
    for (NSView *v in _hidden) v.hidden = NO;
    _hidden = nil;
    [self resize:_size];
    if ([_window.toolbar.selectedItemIdentifier isEqual:kTab]) _window.toolbar.selectedItemIdentifier = _tab;
}

- (void)resize:(NSSize)s {
    NSRect f = _window.frame, c = _window.contentView.frame;
    CGFloat dh = s.height - c.size.height;
    f.size.width += s.width - c.size.width; f.size.height += dh; f.origin.y -= dh;
    [_window setFrame:f display:YES];
}

- (NSView *)build {
    NSStackView *s = [NSStackView new];
    s.orientation = NSUserInterfaceLayoutOrientationVertical;
    s.alignment = NSLayoutAttributeLeading;
    s.spacing = 7;
    s.edgeInsets = NSEdgeInsetsMake(18, 22, 20, 22);
    [self title:@"Files" to:s];
    [self check:@"Cut and paste files with ⌘X and ⌘V" key:@"cutPaste" to:s];
    [self check:@"Show Cut and Move in the context menu" key:@"cutMenu" to:s];
    [self check:@"Show Copy Path in the context menu" key:@"copyPath" to:s];
    [self title:@"Tabs" to:s];
    [self check:@"Tabs on top of the window" key:@"tabs" to:s];
    [self check:@"Show the tab bar for a single tab too" key:@"tabsAlways" to:s];
    [self check:@"Back and Forward above the sidebar" key:@"topControls" to:s];
    [self check:@"Reopen closed tabs with ⇧⌘T" key:@"reopenTab" to:s];
    [self check:@"Reopen tabs after Finder restarts" key:@"restoreTabs" to:s];
    [self title:@"Windows" to:s];
    [self check:@"Dual Mode with ⌘U" key:@"dual" to:s];
    [self check:@"Dual Mode fills the screen" key:@"dualFillsScreen" to:s];
    [self check:@"Resize columns to fit file names" key:@"autoWidth" to:s];
    [self title:@"Appearance" to:s];
    [self check:@"Compact toolbar without labels" key:@"compactToolbar" to:s];
    [self check:@"No glass behind the toolbar buttons" key:@"flatToolbar" to:s];
    [self check:@"Colourful sidebar icons" key:@"colourSidebar" to:s];
    [self check:@"Colour the rows of tagged files" key:@"colourLabels" to:s];
    [self check:@"Show copy progress on the Dock icon" key:@"dockProgress" to:s];
    [self title:@"Visor" to:s];
    [self check:@"Slide a Finder window in from the bottom" key:@"visor" to:s];
    [self check:@"Keep it open when another app is used" key:@"visorPinned" to:s];
    [self check:@"Hide it with Esc" key:@"visorEsc" to:s];
    FKRecorder *r = [FKRecorder buttonWithTitle:FKRecorder.label target:nil action:@selector(record:)];
    r.target = r;
    r.accessibilityLabel = @"Visor shortcut";
    NSSlider *h = [NSSlider sliderWithValue:[gPrefs doubleForKey:@"visorHeight"] minValue:0.2 maxValue:1 target:self action:@selector(height:)];
    h.accessibilityLabel = @"Visor height";
    [h.widthAnchor constraintEqualToConstant:110].active = YES;
    NSStackView *row = [NSStackView stackViewWithViews:@[[NSTextField labelWithString:@"Shortcut:"], r, [NSTextField labelWithString:@"Height:"], h]];
    [s addArrangedSubview:row];
    [s setFrameSize:NSMakeSize(MAX(s.fittingSize.width, 400), s.fittingSize.height)];
    s.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    return s;
}

- (void)title:(NSString *)t to:(NSStackView *)s {
    NSTextField *l = [NSTextField labelWithString:t];
    l.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    if (s.arrangedSubviews.count) [s setCustomSpacing:16 afterView:s.arrangedSubviews.lastObject];
    [s addArrangedSubview:l];
}

- (void)check:(NSString *)t key:(NSString *)k to:(NSStackView *)s {
    BOOL missing = [gUnavailable containsObject:k];
    NSButton *b = [NSButton checkboxWithTitle:missing ? [t stringByAppendingString:@" (not available in this macOS)"] : t target:self action:@selector(toggled:)];
    b.identifier = k;
    b.enabled = !missing;
    b.state = !missing && on(k);
    [s addArrangedSubview:b];
}

- (void)toggled:(NSButton *)b { [gPrefs setBool:b.state == NSControlStateValueOn forKey:b.identifier]; [self apply:b.identifier]; }
- (void)height:(NSSlider *)s { [gPrefs setDouble:s.doubleValue forKey:@"visorHeight"]; }

- (void)apply:(NSString *)k {
    if ([k isEqual:@"dual"]) [FKMenus.shared installViewMenu];
    else if ([k isEqual:@"reopenTab"]) [FKSession.shared installFileMenu];
    else if ([k isEqual:@"restoreTabs"]) [FKSession.shared note];
    else if ([k hasPrefix:@"tabs"]) [FKTabs.shared sync];
    else if ([k isEqual:@"visor"]) [FKVisor.shared updateHotKey];
    else if ([k isEqual:@"colourSidebar"]) refreshSidebars();
    else if ([k isEqual:@"colourLabels"]) refreshRows();
    else if ([k isEqual:@"compactToolbar"]) refreshToolbars();
    else if ([k isEqual:@"flatToolbar"]) refreshGlass();
    else if ([k isEqual:@"topControls"]) [FKTabs.shared sync];
    else if ([k isEqual:@"dockProgress"]) updateDock();
    else if ([k isEqual:@"autoWidth"]) [NSUserDefaults.standardUserDefaults setBool:on(k) forKey:@"_FXEnableColumnAutoSizing"];   // Finder's own setting
}
@end

static IMP oDidLoad, oSetPane, oSelectable, oPrefsClose;
static void hDidLoad(id self, SEL _cmd) { ((void (*)(id, SEL))oDidLoad)(self, _cmd); [FKPane.shared attach:self]; }
static void hSetPane(id self, SEL _cmd, int pane) { [FKPane.shared leave]; ((void (*)(id, SEL, int))oSetPane)(self, _cmd, pane); }
static NSArray *hSelectable(id self, SEL _cmd, id t) { return [((NSArray *(*)(id, SEL, id))oSelectable)(self, _cmd, t) ?: @[] arrayByAddingObject:kTab]; }
static void hPrefsClose(id self, SEL _cmd, id n) { [FKPane.shared leave]; ((void (*)(id, SEL, id))oPrefsClose)(self, _cmd, n); }
static NSToolbarItem *itemForID(id self, SEL _cmd, NSToolbar *t, NSString *ident, BOOL inserted) { return [ident isEqual:kTab] ? [FKPane.shared item] : nil; }

#pragma mark - Start

static void start(void) {
    gPrefs = [[NSUserDefaults alloc] initWithSuiteName:@"local.finderkeys"];
    // Defaults repeat what was switched on in TotalFinder.
    [gPrefs registerDefaults:@{@"compactToolbar": @YES, @"flatToolbar": @YES, @"topControls": @YES, @"cutPaste": @YES, @"tabs": @YES, @"tabsAlways": @YES, @"reopenTab": @YES, @"restoreTabs": @YES, @"dual": @YES, @"dualFillsScreen": @YES, @"visorEsc": @YES, @"visorHeight": @0.5,
        @"visorKeyCode": @(kVK_ANSI_Grave), @"visorModifiers": @(NSEventModifierFlagOption), @"visorKeyName": @"`"}];
    gUnavailable = [NSMutableSet set];

    Class prefs = NSClassFromString(@"TPreferencesWindowController");
    if (prefs) {
        class_addMethod(prefs, @selector(toolbar:itemForItemIdentifier:willBeInsertedIntoToolbar:), (IMP)itemForID, "@@:@@B");
        hook(prefs, @"toolbarSelectableItemIdentifiers:", (IMP)hSelectable, &oSelectable);
        hook(prefs, @"setCurrentPane:", (IMP)hSetPane, &oSetPane);
        hook(prefs, @"windowWillClose:", (IMP)hPrefsClose, &oPrefsClose);
        hook(prefs, @"windowDidLoad", (IMP)hDidLoad, &oDidLoad);
        for (NSWindow *w in NSApp.windows) if ([w.windowController isKindOfClass:prefs]) [FKPane.shared attach:w.windowController];
    }
    if (![NSClassFromString(@"TSidebarItemCell") instancesRespondToSelector:NSSelectorFromString(@"updateNameAndIcon")]
        || !hook(NSClassFromString(@"TImageView"), @"setImage:", (IMP)hSetImage, &oSetImage)) [gUnavailable addObject:@"colourSidebar"];
    Class row = NSClassFromString(@"TListRowView");
    if (hook(row, @"setNode:", (IMP)hSetNode, &oSetNode)) {
        hook(row, @"layout", (IMP)hRowLayout, &oRowLayout);
        hook(row, @"setSelected:", (IMP)hRowSelected, &oRowSelected);
        hook(NSClassFromString(@"TListNameCellView"), @"setTags:", (IMP)hSetTags, &oSetTags);
    } else [gUnavailable addObject:@"colourLabels"];
    if (!NSClassFromString(@"TProgressWindowController")) [gUnavailable addObject:@"dockProgress"];
    if (!NSClassFromString(@"TBrowserWindow")) [gUnavailable addObjectsFromArray:@[@"compactToolbar", @"topControls", @"dual", @"visor", @"cutPaste", @"tabs", @"tabsAlways", @"reopenTab", @"restoreTabs"]];
    else {
        hook(NSClassFromString(@"NSThemeFrame"), @"_toolbarLeadingSpace", (IMP)hLeading, &oLeading);
        hook(NSClassFromString(@"TGlobalWindowController"), @"cmdNewTab:", (IMP)hNewTab, &oNewTab);
        hook(NSClassFromString(@"TBrowserWindowController"), @"newWindowForTab:", (IMP)hWindowForTab, &oWindowForTab);
        hook(NSClassFromString(@"TBaseBrowserViewController"), @"cmdOpenInNewTab:", (IMP)hOpenInTab, &oOpenInTab);
        hook(NSClassFromString(@"TBrowserWindow"), @"setToolbarStyle:", (IMP)hSetToolbarStyle, &oSetToolbarStyle);
        hook(NSClassFromString(@"TBrowserWindow"), @"setToolbar:", (IMP)hSetToolbar, &oSetToolbar);
        hook(NSClassFromString(@"TBrowserWindow"), @"_setTabBarAccessoryViewController:", (IMP)hSetTabBar, &oSetTabBar);
        hook(NSClassFromString(@"NSWindowStackController"), @"_shouldAnimateTabChanges", (IMP)hAnimates, &oAnimates);
        hook(NSClassFromString(@"NSWindowStackController"), @"_doWindowOrderingToSwapPriorWindow:withNewWindow:", (IMP)hSwap, &oSwap);
        hook(NSClassFromString(@"NSWindowStackController"), @"setSelectedWindow:", (IMP)hSelect, &oSelect);
    }
    if (!hook(NSClassFromString(@"TContextMenu"), @"configureFromMenuNeedsUpdate:clickedView:container:rightMouseEvent:selectedNodes:", (IMP)hFillMenu, &oFillMenu)) [gUnavailable addObjectsFromArray:@[@"cutMenu", @"copyPath"]];

    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        NSUInteger m = e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift);
        FKVisor *visor = FKVisor.shared;
        if (e.keyCode == kVK_Escape && !m && visor.shown && e.window == visor.window && on(@"visorEsc") && ![e.window.firstResponder isKindOfClass:NSText.class]) { [visor hide]; return nil; }
        if (m == (NSEventModifierFlagCommand | NSEventModifierFlagShift) && e.keyCode == kVK_ANSI_T && on(@"reopenTab")) { if (!e.isARepeat) [FKSession.shared reopen]; return nil; }
        if (m != NSEventModifierFlagCommand || !on(@"cutPaste") || !filesHaveFocus()) return e;
        if (e.keyCode == kVK_ANSI_X) { if (!e.isARepeat) cutFiles(); return nil; }
        if (e.keyCode == kVK_ANSI_V && cutPending()) { if (!e.isARepeat) perform(@"cmdMoveItemsHere:"); return nil; }
        return e;
    }];
    [FKDual shared];
    [FKSession.shared start];
    if (!flattenItems()) [gUnavailable addObject:@"flatToolbar"];
    else if (on(@"flatToolbar")) refreshGlass();
    if (on(@"compactToolbar") && ![gUnavailable containsObject:@"compactToolbar"]) refreshToolbars();
    [FKTabs.shared sync];
    [FKMenus.shared installViewMenu];
    [FKSession.shared installFileMenu];
    [FKVisor.shared updateHotKey];
    if (on(@"colourSidebar")) refreshSidebars();
    if (on(@"colourLabels")) refreshRows();
    NSTimer *dock = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { updateDock(); }];
    dock.tolerance = 0.3;
    [NSRunLoop.mainRunLoop addTimer:dock forMode:NSRunLoopCommonModes];
    os_log(gLog, "module ready, unavailable: %{public}@", [gUnavailable.allObjects componentsJoinedByString:@","]);
}

__attribute__((visibility("default"))) OSErr FKLoad(const AppleEvent *e, AppleEvent *r, SRefCon c) {
    static dispatch_once_t once;
    if (![NSBundle.mainBundle.bundleIdentifier isEqual:@"com.apple.finder"]) return errAEEventNotHandled;
    dispatch_once(&once, ^{ gLog = os_log_create("local.finderkeys", "module"); start(); });
    return noErr;
}
