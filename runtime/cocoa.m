/* AppKit windows for the guest's HWNDs: an NSWindow whose content view is backed by a CAMetalLayer
 * (the Direct3D 9 swap chain), plus a plain layer for GDI painting, and AppKit events translated into
 * Win32 messages for window.c. Ported from Recomp-Framework/runtime/cocoa.m. */
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
id<MTLDevice> rt_metal_device(void);   /* d3d9_host.m */
#include <time.h>
#include <math.h>
#include <stdatomic.h>
#include <pthread.h>
#include "cocoa.h"
#include "pointer.h"
void rt_log(const char *fmt, ...);

enum {
    WM_MOVE = 3, WM_SIZE = 5, WM_ACTIVATE = 6, WM_SETFOCUS = 7, WM_KILLFOCUS = 8, WM_CLOSE = 0x10, WM_ACTIVATEAPP = 0x1C,
    WM_SETCURSOR = 0x20,
    WM_MOUSEMOVE = 0x200, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_LBUTTONDBLCLK, WM_RBUTTONDOWN, WM_RBUTTONUP, WM_RBUTTONDBLCLK,
    WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MBUTTONDBLCLK, WM_MOUSEWHEEL, WM_XBUTTONDOWN, WM_XBUTTONUP,
};
enum { VK_LBUTTON = 1, VK_RBUTTON = 2, VK_MBUTTON = 4, VK_XBUTTON1 = 5, VK_XBUTTON2 = 6 };

static double g_scale = 1;     /* pixels per point (primary display) */
static int g_active;
static _Atomic int g_dx, g_dy;
static _Atomic int g_foreground;   /* the app is the active app (set on the main thread, read on the game thread) */
static int g_key;                  /* a game window has the keyboard: no alert or other panel is in front (main thread) */

static void scale_init(void) {
    CGDirectDisplayID d = CGMainDisplayID();
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
    double pts = CGDisplayBounds(d).size.width;
    if (m && pts > 0) g_scale = CGDisplayModeGetPixelWidth(m) / pts;
    if (m) CGDisplayModeRelease(m);
    if (g_scale <= 0) g_scale = 1;
}
static pthread_once_t scale_once = PTHREAD_ONCE_INIT;
@class RTWindow;
static void update_presentation(void);
static int close_game_windows(void);
static void on_main(dispatch_block_t b) { if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
int cocoa_is_main_thread(void) { return [NSThread isMainThread]; }
int cocoa_active(void) { return g_active; }

/* ---------------- coordinates ----------------
 * Guest pixels -> screen points: pt = offset + px * k (top-left origin). Natively k = 1 / backing scale.
 * After ChangeDisplaySettings(W x H) the primary screen is emulated at W x H: k scales that mode onto the
 * real screen keeping its aspect ratio, and the offset centres it (black bars fill the rest). */
static double primary_h(void) { double h = CGDisplayBounds(CGMainDisplayID()).size.height; return h > 0 ? h : 1080; }
static double primary_w(void) { double w = CGDisplayBounds(CGMainDisplayID()).size.width; return w > 0 ? w : 1920; }
static int g_vw, g_vh;
static NSCursor *g_cur;
static void xform(double *k, double *ox, double *oy) {
    pthread_once(&scale_once, scale_init);
    if (!g_vw || !g_vh) { *k = 1.0 / g_scale; *ox = *oy = 0; return; }
    double W = primary_w(), H = primary_h(), kx = W / g_vw, ky = H / g_vh;
    *k = kx < ky ? kx : ky; *ox = (W - g_vw * *k) / 2; *oy = (H - g_vh * *k) / 2;
}
static double px_per_pt(void) { double k, ox, oy; xform(&k, &ox, &oy); return 1.0 / k; }
static NSRect px_to_mac(int x, int y, int w, int h) {
    double k, ox, oy; xform(&k, &ox, &oy);
    return NSMakeRect(ox + x * k, primary_h() - (oy + (y + h) * k), w * k, h * k);
}
static void mac_to_px(NSRect r, int *x, int *y, int *w, int *h) {
    double k, ox, oy; xform(&k, &ox, &oy);
    *x = (int)lround((r.origin.x - ox) / k); *y = (int)lround((primary_h() - r.origin.y - r.size.height - oy) / k);
    *w = (int)lround(r.size.width / k); *h = (int)lround(r.size.height / k);
}
static NSWindowStyleMask style_mask(int titled, int resizable, int minimizable) {
    if (!titled) return NSWindowStyleMaskBorderless;
    return NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | (resizable ? NSWindowStyleMaskResizable : 0) | (minimizable ? NSWindowStyleMaskMiniaturizable : 0);
}
void cocoa_primary_px(int *w, int *h) {
    pthread_once(&scale_once, scale_init);
    *w = (int)lround(primary_w() * g_scale); *h = (int)lround(primary_h() * g_scale);
}

/* ---------------- app ---------------- */
@interface RTAppDelegate : NSObject <NSApplicationDelegate> @end
@implementation RTAppDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    /* Cmd-Q, Quit in the Dock or in Activity Monitor: WM_CLOSE to every game window; the game decides. performClose:
     * does nothing for a borderless window (the full-screen game window has no close button). With no game window,
     * the app quits. */
    return close_game_windows() ? NSTerminateCancel : NSTerminateNow;
}
- (void)applicationDidBecomeActive:(NSNotification *)n {
    atomic_store(&g_foreground, 1);
    update_presentation();
    cocoa_pointer_update();
    win_from_cocoa(0, WM_ACTIVATEAPP, 1, 0);
}
/* Another app is active: the game no longer hides, holds, clips or moves the pointer (cocoa_pointer_update,
 * cocoa_set_cursor_pos). */
- (void)applicationDidResignActive:(NSNotification *)n {
    atomic_store(&g_foreground, 0);
    cocoa_pointer_update();
    update_presentation();
    win_from_cocoa(0, WM_ACTIVATEAPP, 0, 0);
}
@end

static void app_init(void) {   /* main thread */
    static RTAppDelegate *delegate;
    if (delegate) return;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    delegate = [RTAppDelegate new];
    NSApp.delegate = delegate;
    /* the launcher window made the app active before this delegate existed: no applicationDidBecomeActive comes then */
    if (NSApp.active) atomic_store(&g_foreground, 1);
    NSMenu *bar = [NSMenu new], *app = [NSMenu new];
    NSMenuItem *item = [NSMenuItem new];
    [app addItemWithTitle:@"Quit Singularity" action:@selector(terminate:) keyEquivalent:@"q"];
    item.submenu = app; [bar addItem:item];
    NSApp.mainMenu = bar;
    [NSApp finishLaunching];
    pthread_once(&scale_once, scale_init);
}
void cocoa_app_start(void) { on_main(^{ app_init(); }); }

/* ---------------- view: Metal layer + GDI layer + input ---------------- */
@interface RTView : NSView
@property double pxPerPt;   /* guest pixels per point for this view (0 = the global mapping) */
@property uint32_t hwnd;
@property(strong) CALayer *gdi;
@property(strong) CADisplayLink *link;
@end
/* the refresh grid of the display (cocoa_vsync): the time of the last refresh and the refresh interval, in seconds of
   CACurrentMediaTime, from the display link of the game's view */
static _Atomic double g_vsync_ts, g_vsync_period;
@implementation RTView
- (BOOL)wantsUpdateLayer { return YES; }
/* the display link runs while the view is in a window, at the maximum refresh rate of its display (ProMotion: 120 Hz) */
- (void)viewDidMoveToWindow {
    [self.link invalidate];
    self.link = nil;
    if (!self.window) return;
    self.link = [self displayLinkWithTarget:self selector:@selector(refreshTick:)];
    float hz = (float)(self.window.screen ?: NSScreen.mainScreen).maximumFramesPerSecond;
    if (hz > 0) self.link.preferredFrameRateRange = CAFrameRateRangeMake(hz, hz, hz);
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)refreshTick:(CADisplayLink *)l {
    double p = l.targetTimestamp - l.timestamp;
    if (p > 0) atomic_store_explicit(&g_vsync_period, p, memory_order_relaxed);
    atomic_store_explicit(&g_vsync_ts, l.timestamp, memory_order_release);
}
/* the Direct3D 9 layer (d3d9_metal.m) presents into this layer */
- (CALayer *)makeBackingLayer {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.contentsScale = px_per_pt();
    l.device = rt_metal_device();
    l.pixelFormat = MTLPixelFormatBGR10A2Unorm;   /* SDR output with 10 bits per channel (reduced banding) */
    l.framebufferOnly = NO;
    l.maximumDrawableCount = 3;
    return l;
}
- (void)viewDidChangeBackingProperties { self.layer.contentsScale = self.pxPerPt > 0 ? self.pxPerPt : px_per_pt(); }
- (BOOL)isFlipped { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:(g_cur ?: [NSCursor arrowCursor])]; }
- (void)cursorUpdate:(NSEvent *)e { [(g_cur ?: [NSCursor arrowCursor]) set]; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

static uint32_t mk_flags(NSEvent *e) {
    NSUInteger b = [NSEvent pressedMouseButtons]; NSEventModifierFlags m = e.modifierFlags;
    return ((b & 1) ? 1 : 0) | ((b & 2) ? 2 : 0) | ((m & NSEventModifierFlagShift) ? 4 : 0) | ((m & NSEventModifierFlagControl) ? 8 : 0) |
           ((b & 4) ? 0x10 : 0) | ((b & 8) ? 0x20 : 0) | ((b & 16) ? 0x40 : 0);
}
- (uint32_t)clientPos:(NSEvent *)e {
    int px, py;
    if (pointer_held(&px, &py)) {   /* the Mac pointer stands still: the game's own pointer position */
        int ox, oy, cw, ch;
        cocoa_window_get_client((__bridge void *)self.window, &ox, &oy, &cw, &ch);
        return (uint32_t)(uint16_t)(px - ox) | (uint32_t)(uint16_t)(py - oy) << 16;
    }
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    double s = self.pxPerPt > 0 ? self.pxPerPt : px_per_pt(); int x = (int)lround(p.x * s), y = (int)lround(p.y * s);
    return (uint32_t)(uint16_t)x | (uint32_t)(uint16_t)y << 16;
}
- (void)button:(NSEvent *)e msg:(uint32_t)msg vk:(int)vk down:(int)down xbutton:(int)xb {
    win_set_key(vk, down);
    win_from_cocoa(self.hwnd, WM_SETCURSOR, self.hwnd, 1 | (uint32_t)msg << 16);
    win_from_cocoa(self.hwnd, msg, mk_flags(e) | (uint32_t)xb << 16, [self clientPos:e]);
}
- (void)mouseDown:(NSEvent *)e { [self button:e msg:(e.clickCount == 2 ? WM_LBUTTONDBLCLK : WM_LBUTTONDOWN) vk:VK_LBUTTON down:1 xbutton:0]; }
- (void)mouseUp:(NSEvent *)e { [self button:e msg:WM_LBUTTONUP vk:VK_LBUTTON down:0 xbutton:0]; }
- (void)rightMouseDown:(NSEvent *)e { [self button:e msg:WM_RBUTTONDOWN vk:VK_RBUTTON down:1 xbutton:0]; }
- (void)rightMouseUp:(NSEvent *)e { [self button:e msg:WM_RBUTTONUP vk:VK_RBUTTON down:0 xbutton:0]; }
- (void)otherMouseDown:(NSEvent *)e {
    if (e.buttonNumber == 2) [self button:e msg:WM_MBUTTONDOWN vk:VK_MBUTTON down:1 xbutton:0];
    else if (e.buttonNumber <= 4) [self button:e msg:WM_XBUTTONDOWN vk:(int)(VK_XBUTTON1 + e.buttonNumber - 3) down:1 xbutton:(int)(e.buttonNumber - 2)];
}
- (void)otherMouseUp:(NSEvent *)e {
    if (e.buttonNumber == 2) [self button:e msg:WM_MBUTTONUP vk:VK_MBUTTON down:0 xbutton:0];
    else if (e.buttonNumber <= 4) [self button:e msg:WM_XBUTTONUP vk:(int)(VK_XBUTTON1 + e.buttonNumber - 3) down:0 xbutton:(int)(e.buttonNumber - 2)];
}
/* Keep a pointer that follows the mouse inside the clip rectangle of the game. */
static void enforce_clip(void) {
    int x, y; cocoa_cursor_pos(&x, &y);
    if (pointer_clamp(&x, &y)) cocoa_set_cursor_pos(x, y);
}
- (void)moved:(NSEvent *)e {
    int dx, dy;
    pointer_moved(e.deltaX, e.deltaY, g_scale, px_per_pt(), &dx, &dy);
    atomic_fetch_add(&g_dx, dx); atomic_fetch_add(&g_dy, dy);
    di_mouse_move(dx, dy);
    enforce_clip();
    if (g_cur) [g_cur set];
    /* Windows sends WM_SETCURSOR(hwnd, HTCLIENT | WM_MOUSEMOVE << 16) before each mouse move. It is sent
     * at most every 50 ms here so that moves still coalesce in the queue. */
    static uint64_t last_sc; uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now - last_sc > 50000000ull) { last_sc = now; win_from_cocoa(self.hwnd, WM_SETCURSOR, self.hwnd, 1 | (uint32_t)WM_MOUSEMOVE << 16); }
    win_from_cocoa(self.hwnd, WM_MOUSEMOVE, mk_flags(e), [self clientPos:e]);
}
- (void)mouseMoved:(NSEvent *)e { [self moved:e]; }
- (void)mouseDragged:(NSEvent *)e { [self moved:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self moved:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self moved:e]; }
- (void)scrollWheel:(NSEvent *)e {
    double d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 4 : e.scrollingDeltaY * 120;
    if (fabs(d) < 1) return;
    di_mouse_wheel((int)lround(d));
    int x, y; cocoa_cursor_pos(&x, &y);
    win_from_cocoa(self.hwnd, WM_MOUSEWHEEL, mk_flags(e) | (uint32_t)(uint16_t)(int16_t)lround(d) << 16, (uint32_t)(uint16_t)x | (uint32_t)(uint16_t)y << 16);
}
- (void)key:(NSEvent *)e down:(int)down {
    NSString *s = (e.modifierFlags & NSEventModifierFlagOption) ? e.charactersIgnoringModifiers : e.characters;
    uint16_t buf[16]; int n = (int)MIN(s.length, (NSUInteger)16);
    [s getCharacters:buf range:NSMakeRange(0, n)];
    win_key_from_cocoa(self.hwnd, e.keyCode, down, down && e.isARepeat, buf, down ? n : 0);
}
- (void)keyDown:(NSEvent *)e { [self key:e down:1]; }
- (void)keyUp:(NSEvent *)e { [self key:e down:0]; }
- (void)flagsChanged:(NSEvent *)e {
    NSUInteger f = e.modifierFlags, mask;
    switch (e.keyCode) {   /* device-dependent left/right modifier bits */
    case 0x38: mask = 0x2; break;   case 0x3C: mask = 0x4; break;
    case 0x3B: mask = 0x1; break;   case 0x3E: mask = 0x2000; break;
    case 0x3A: mask = 0x20; break;  case 0x3D: mask = 0x40; break;
    case 0x37: mask = 0x8; break;   case 0x36: mask = 0x10; break;
    case 0x39: win_key_from_cocoa(self.hwnd, 0x39, 1, 0, NULL, 0); win_key_from_cocoa(self.hwnd, 0x39, 0, 0, NULL, 0); return;
    default: return;
    }
    win_key_from_cocoa(self.hwnd, e.keyCode, (f & mask) != 0, 0, NULL, 0);
}
@end

/* ---------------- window ---------------- */
@interface RTWindow : NSWindow <NSWindowDelegate>
@property uint32_t hwnd;
@property(strong) RTView *view;
@property BOOL fullscreen;
@property int fsx, fsy, fsw, fsh;
@end
static NSRect client_screen_rect(RTWindow *w) { return [w convertRectToScreen:[w.view convertRect:w.view.bounds toView:nil]]; }
static void guest_client(RTWindow *w, int *x, int *y, int *cw, int *ch) {
    if (w.fullscreen) { *x = w.fsx; *y = w.fsy; *cw = w.fsw; *ch = w.fsh; return; }
    mac_to_px(client_screen_rect(w), x, y, cw, ch);
}
static void layout(RTWindow *w, int x, int y, int cw, int ch);
/* The modifier keys that the player already holds when the window gets the keyboard: macOS sends flagsChanged: only for
 * the next change of a key. The window lost its other keys before (win_from_cocoa), and a held key repeats. */
static void press_held_modifiers(uint32_t hwnd) {
    static const uint16_t mods[] = { 0x38, 0x3C, 0x3B, 0x3E, 0x3A, 0x3D, 0x37, 0x36 };   /* left, right: Shift, Control, Option, Command */
    for (size_t i = 0; i < sizeof mods / sizeof *mods; i++)
        if (CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, mods[i])) win_key_from_cocoa(hwnd, mods[i], 1, 0, NULL, 0);
}
@implementation RTWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (uint32_t)clientSize { int x, y, w, h; guest_client(self, &x, &y, &w, &h); return (uint32_t)(uint16_t)w | (uint32_t)(uint16_t)h << 16; }
- (uint32_t)clientOrigin { int x, y, w, h; guest_client(self, &x, &y, &w, &h); return (uint32_t)(uint16_t)x | (uint32_t)(uint16_t)y << 16; }
- (BOOL)windowShouldClose:(NSWindow *)w { win_from_cocoa(self.hwnd, WM_CLOSE, 0, 0); return NO; }
- (void)windowDidResize:(NSNotification *)n { win_from_cocoa(self.hwnd, WM_SIZE, self.zoomed ? 2 : 0, [self clientSize]); }
- (void)windowDidMove:(NSNotification *)n { win_from_cocoa(self.hwnd, WM_MOVE, 0, [self clientOrigin]); }
- (void)windowDidMiniaturize:(NSNotification *)n { win_from_cocoa(self.hwnd, WM_SIZE, 1, 0); }
- (void)windowDidDeminiaturize:(NSNotification *)n { win_from_cocoa(self.hwnd, WM_SIZE, 0, [self clientSize]); }
- (void)windowDidBecomeKey:(NSNotification *)n { g_key = 1; cocoa_pointer_update(); update_presentation(); win_from_cocoa(self.hwnd, WM_ACTIVATE, 1, 0); win_from_cocoa(self.hwnd, WM_SETFOCUS, 0, 0); press_held_modifiers(self.hwnd); }
- (void)windowDidResignKey:(NSNotification *)n { g_key = 0; cocoa_pointer_update(); win_from_cocoa(self.hwnd, WM_ACTIVATE, 0, 0); win_from_cocoa(self.hwnd, WM_KILLFOCUS, 0, 0); }
@end
/* WM_CLOSE to every game window (main thread); returns the number of windows */
static int close_game_windows(void) {
    int n = 0;
    for (NSWindow *w in NSApp.windows)
        if ([w isKindOfClass:[RTWindow class]]) { win_from_cocoa(((RTWindow *)w).hwnd, WM_CLOSE, 0, 0); n++; }
    return n;
}

/* A borderless window that covers a whole display hides the menu bar and the Dock. macOS applies
 * presentation options only to the active app, so this runs again on activation, on deactivation and on
 * key changes. A fullscreen window is above the menu bar only while the app is active: when the user
 * switches to another app (Cmd-Tab), it goes to the normal level, so that the other app's windows can
 * come in front of it. */
static void update_presentation(void) {
    BOOL act = NSApp.active, full = NO;
    for (NSWindow *nw in NSApp.windows)
        if ([nw isKindOfClass:[RTWindow class]] && ((RTWindow *)nw).fullscreen) {
            NSWindowLevel lv = act ? NSMainMenuWindowLevel + 1 : NSNormalWindowLevel;
            if (nw.level != lv) nw.level = lv;
            if (nw.visible) full = YES;
        }
    if (!act) return;
    NSApplicationPresentationOptions want = full ? (NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar) : NSApplicationPresentationDefault;
    if (NSApp.presentationOptions != want) NSApp.presentationOptions = want;
}

static NSString *title_str(const char *s) {
    if (!s) return @"";
    NSString *t = [NSString stringWithUTF8String:s];
    if (!t) t = [[NSString alloc] initWithBytes:s length:strlen(s) encoding:NSWindowsCP1252StringEncoding];
    return t ? t : @"";
}
void *cocoa_window_new(uint32_t hwnd, int x, int y, int cw, int ch, int titled, int resizable, int minimizable, const char *title) {
    __block void *res = NULL;
    NSString *t = title_str(title);
    on_main(^{
        app_init();
        NSWindowStyleMask sm = style_mask(titled, resizable, minimizable);
        RTWindow *w = [[RTWindow alloc] initWithContentRect:px_to_mac(x, y, cw, ch) styleMask:sm backing:NSBackingStoreBuffered defer:NO];
        w.hwnd = hwnd; w.delegate = w; w.releasedWhenClosed = NO; w.acceptsMouseMovedEvents = YES; w.title = t;
        w.collectionBehavior = NSWindowCollectionBehaviorFullScreenNone;
        NSRect cr = px_to_mac(x, y, cw, ch);
        NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, cr.size.width, cr.size.height)];
        box.wantsLayer = YES; box.layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        RTView *v = [[RTView alloc] initWithFrame:box.bounds];
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        v.hwnd = hwnd; v.wantsLayer = YES; v.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        [box addSubview:v]; w.contentView = box; w.view = v; [w makeFirstResponder:v];
        layout(w, x, y, cw, ch);
        g_active = 1;
        res = (__bridge_retained void *)w;
    });
    return res;
}
void cocoa_window_free(void *p) { on_main(^{ RTWindow *w = (__bridge_transfer RTWindow *)p; if (w.keyWindow) { g_key = 0; cocoa_pointer_update(); } w.delegate = nil; [w orderOut:nil]; [w close]; update_presentation(); }); }
void cocoa_window_show(void *p, int show, int activate) {
    on_main(^{
        RTWindow *w = (__bridge RTWindow *)p;
        if (!show) [w orderOut:nil];
        else if (activate) { [NSApp activateIgnoringOtherApps:YES]; [w makeKeyAndOrderFront:nil]; }
        else [w orderFront:nil];
        update_presentation();
    });
}
void cocoa_window_minimize(void *p, int m) { on_main(^{ RTWindow *w = (__bridge RTWindow *)p; if (m) [w miniaturize:nil]; else [w deminiaturize:nil]; }); }
void cocoa_window_zoom(void *p, int z) { on_main(^{ RTWindow *w = (__bridge RTWindow *)p; if (!!w.zoomed != !!z) [w zoom:nil]; }); }
void cocoa_window_state(void *p, int *mn, int *zm, int *vis) {
    __block int a = 0, b = 0, v = 0;
    on_main(^{ RTWindow *w = (__bridge RTWindow *)p; a = w.miniaturized; b = w.zoomed; v = w.visible; });
    *mn = a; *zm = b; *vis = v;
}
void cocoa_window_set_style(void *p, int titled, int resizable, int minimizable) {
    on_main(^{
        RTWindow *w = (__bridge RTWindow *)p;
        NSRect content = [w contentRectForFrameRect:w.frame];
        w.styleMask = style_mask(titled, resizable, minimizable);
        [w setFrame:[w frameRectForContentRect:content] display:YES];
        [w makeFirstResponder:w.view];
        update_presentation();
    });
}
/* A borderless window at the screen origin that is at least as wide or as tall as the (maybe emulated)
 * screen is a fullscreen window: it covers the real screen and the game view is letterboxed inside at
 * the window's own aspect ratio, and renders at the window's own size. */
static void layout(RTWindow *w, int x, int y, int cw, int ch) {
    NSArray *scr = [NSScreen screens];
    int sw = g_vw ? g_vw : (int)lround(primary_w() * g_scale), sh = g_vh ? g_vh : (int)lround(primary_h() * g_scale);
    BOOL fs = !(w.styleMask & NSWindowStyleMaskTitled) && x <= 0 && y <= 0 && (x + cw >= sw || y + ch >= sh) && cw > 0 && ch > 0 && scr.count;
    w.fullscreen = fs;
    if (fs) {
        NSRect sf = ((NSScreen *)scr[0]).frame;
        double k = fmin(sf.size.width / cw, sf.size.height / ch);
        NSRect v = NSMakeRect((sf.size.width - cw * k) / 2, (sf.size.height - ch * k) / 2, cw * k, ch * k);
        w.fsx = x; w.fsy = y; w.fsw = cw; w.fsh = ch;
        [w setFrame:sf display:YES];
        w.view.autoresizingMask = NSViewNotSizable;
        w.view.frame = v;
        w.view.pxPerPt = 1.0 / k;
        w.view.layer.contentsScale = 1.0 / k;
        /* no shadow: macOS draws a light rim along the edges of a window with a shadow, which showed as white
         * lines on the black bars; the window background behind the bars is black */
        w.hasShadow = NO;
        w.backgroundColor = NSColor.blackColor;
    } else {
        w.hasShadow = YES;
        w.backgroundColor = NSColor.windowBackgroundColor;
        [w setFrame:[w frameRectForContentRect:px_to_mac(x, y, cw, ch)] display:YES];
        w.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        w.view.frame = w.contentView.bounds;
        w.view.pxPerPt = 0;
        w.view.layer.contentsScale = px_per_pt();
        w.level = NSNormalWindowLevel;
    }
    if (w.view.gdi) w.view.gdi.frame = w.view.layer.bounds;
    update_presentation();
    rt_log("[cocoa] hwnd 0x%x client %d,%d %dx%d -> %s", w.hwnd, x, y, cw, ch, fs ? "fullscreen" : "windowed");
}
void cocoa_window_set_client(void *p, int x, int y, int cw, int ch) { on_main(^{ layout((__bridge RTWindow *)p, x, y, cw, ch); }); }
void cocoa_window_get_client(void *p, int *x, int *y, int *cw, int *ch) {
    __block int gx, gy, gw, gh;
    on_main(^{ guest_client((__bridge RTWindow *)p, &gx, &gy, &gw, &gh); });
    *x = gx; *y = gy; *cw = gw; *ch = gh;
}
void cocoa_window_set_title(void *p, const char *title) {
    NSString *t = title_str(title);
    on_main(^{ ((__bridge RTWindow *)p).title = t; });
}
void cocoa_window_activate(void *p) { on_main(^{ [NSApp activateIgnoringOtherApps:YES]; [(__bridge RTWindow *)p makeKeyAndOrderFront:nil]; }); }
void *cocoa_window_layer(void *p) {
    __block void *l = NULL;
    on_main(^{ l = (__bridge void *)((__bridge RTWindow *)p).view.layer; });
    return l;
}
void cocoa_window_set_gdi_image(void *p, const uint8_t *bgra, int width, int height) {
    CGImageRef img = NULL;
    if (bgra && width > 0 && height > 0) {
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CFDataRef data = CFDataCreate(NULL, bgra, (CFIndex)width * height * 4);
        CGDataProviderRef dp = data ? CGDataProviderCreateWithCFData(data) : NULL;
        if (cs && dp) img = CGImageCreate((size_t)width, (size_t)height, 8, 32, (size_t)width * 4, cs,
                                          kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst, dp, NULL, false, kCGRenderingIntentDefault);
        if (dp) CGDataProviderRelease(dp);
        if (data) CFRelease(data);
        if (cs) CGColorSpaceRelease(cs);
        if (!img) { rt_log("[cocoa] cannot create a %dx%d image for GDI painting", width, height); return; }
    }
    on_main(^{
        RTView *v = ((__bridge RTWindow *)p).view;
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        if (!img) { [v.gdi removeFromSuperlayer]; v.gdi = nil; }
        else {
            if (!v.gdi) { v.gdi = [CALayer layer]; v.gdi.contentsGravity = kCAGravityTopLeft; v.gdi.geometryFlipped = NO; [v.layer addSublayer:v.gdi]; }
            v.gdi.frame = v.layer.bounds;
            v.gdi.contentsScale = v.pxPerPt > 0 ? v.pxPerPt : px_per_pt();
            v.gdi.contents = (__bridge id)img;
        }
        [CATransaction commit];
        if (img) CGImageRelease(img);
    });
}
void cocoa_frame_insets(int titled, int resizable, int *l, int *t, int *r, int *b) {
    NSRect c = NSMakeRect(0, 0, 1000, 1000);
    NSRect f = [NSWindow frameRectForContentRect:c styleMask:style_mask(titled, resizable, 1)];
    double s = px_per_pt();
    *l = (int)lround((c.origin.x - f.origin.x) * s);
    *b = (int)lround((c.origin.y - f.origin.y) * s);
    *r = (int)lround((NSMaxX(f) - NSMaxX(c)) * s);
    *t = (int)lround((NSMaxY(f) - NSMaxY(c)) * s);
}

/* ---------------- events ---------------- */
void cocoa_pump(int wait_ms) {
    if (![NSThread isMainThread]) return;
    @autoreleasepool {
        if (!g_active) {   /* no window yet: still run the main queue (calls from other threads wait on it) */
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, wait_ms > 0 ? wait_ms / 1000.0 : 0, true);
            return;
        }
        NSDate *until = wait_ms > 0 ? [NSDate dateWithTimeIntervalSinceNow:wait_ms / 1000.0] : [NSDate distantPast];
        NSEvent *e;
        while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES])) {
            [NSApp sendEvent:e];
            until = [NSDate distantPast];
        }
        [NSApp updateWindows];
    }
}

/* ---------------- cursor ---------------- */
void cocoa_cursor_pos(int *x, int *y) {
    if (pointer_held(x, y)) return;
    NSPoint p = [NSEvent mouseLocation];
    double k, ox, oy; xform(&k, &ox, &oy);
    *x = (int)lround((p.x - ox) / k); *y = (int)lround((primary_h() - p.y - oy) / k);
}
/* Move the Mac pointer to a point of the screen (top-left origin). The jump must not count as a movement of the mouse. */
static void warp(double x, double y) {
    NSPoint p = [NSEvent mouseLocation];
    if (CGWarpMouseCursorPosition(CGPointMake(x, y)) == kCGErrorSuccess) pointer_jumped(x - p.x, y - (primary_h() - p.y));
}
void cocoa_set_cursor_pos(int x, int y) {
    if (!atomic_load(&g_foreground)) return;   /* another app is active: its cursor stays where the user puts it */
    if (pointer_place(x, y)) return;
    double k, ox, oy; xform(&k, &ox, &oy);
    warp(ox + x * k, oy + y * k);
    CGAssociateMouseAndMouseCursorPosition(true);   /* macOS otherwise holds the pointer for 0.25 s after the jump */
}
/* Hold, release, hide or show the Mac pointer as the state of pointer.h needs it. Runs after each change of the game's
 * pointer and of the active window. */
void cocoa_pointer_update(void) {
    on_main(^{
        static int hidden;
        pointer_set_active(atomic_load(&g_foreground) && g_key);
        int hold = pointer_wants_hold(), hide = pointer_wants_hidden(), x = 0, y = 0;
        int held = pointer_held(&x, &y);
        if (hide && !hidden) [NSCursor hide];
        if (hold && !held) {
            cocoa_cursor_pos(&x, &y);
            /* the pointer waits in the middle of the game image, so that each click goes to the game */
            NSWindow *w = NSApp.keyWindow;
            if ([w isKindOfClass:[RTWindow class]]) {
                NSRect r = client_screen_rect((RTWindow *)w);
                warp(NSMidX(r), primary_h() - NSMidY(r));
            }
            CGAssociateMouseAndMouseCursorPosition(false);
            pointer_hold(1, x, y);
        } else if (!hold && held) {   /* the Mac pointer goes on from the position of the game's pointer */
            pointer_hold(0, 0, 0);
            CGAssociateMouseAndMouseCursorPosition(true);
            cocoa_set_cursor_pos(x, y);
        }
        if (!hide && hidden) [NSCursor unhide];
        hidden = hide;
        enforce_clip();
    });
}
/* A pointer image with only transparent pixels. An NSImage without an image representation is not a pointer image:
 * macOS then keeps the pointer that it showed before. */
static NSCursor *blank_cursor(void) {
    static NSCursor *b;
    if (!b) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:16 pixelsHigh:16 bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:16 * 4 bitsPerPixel:32];
        memset(rep.bitmapData, 0, 16 * 16 * 4);
        NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        [img addRepresentation:rep];
        b = [[NSCursor alloc] initWithImage:img hotSpot:NSZeroPoint];
    }
    return b;
}
void *cocoa_cursor_system(int id) {
    __block void *res = NULL;
    on_main(^{
        NSCursor *c = nil;
        switch (id) {
        case 32512: c = [NSCursor arrowCursor]; break;                 /* IDC_ARROW */
        case 32513: c = [NSCursor IBeamCursor]; break;                 /* IDC_IBEAM */
        case 32514: case 32650: c = [NSCursor arrowCursor]; break;     /* IDC_WAIT, IDC_APPSTARTING: AppKit shows its own busy state */
        case 32515: c = [NSCursor crosshairCursor]; break;             /* IDC_CROSS */
        case 32516: c = [NSCursor resizeUpCursor]; break;              /* IDC_UPARROW */
        case 32642: case 32643: case 32646: c = [NSCursor closedHandCursor]; break;   /* diagonal and four-way sizing */
        case 32644: c = [NSCursor resizeLeftRightCursor]; break;       /* IDC_SIZEWE */
        case 32645: c = [NSCursor resizeUpDownCursor]; break;          /* IDC_SIZENS */
        case 32648: c = [NSCursor operationNotAllowedCursor]; break;   /* IDC_NO */
        case 32649: c = [NSCursor pointingHandCursor]; break;          /* IDC_HAND */
        default: break;
        }
        if (c) res = (__bridge_retained void *)c;
    });
    return res;
}
void *cocoa_cursor_new(const uint8_t *bgra, int w, int h, int hx, int hy) {
    __block void *res = NULL;
    on_main(^{
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
            bitmapFormat:NSBitmapFormatAlphaNonpremultiplied bytesPerRow:w * 4 bitsPerPixel:32];
        if (!rep) return;
        uint8_t *d = rep.bitmapData;
        for (int i = 0; i < w * h; i++) { d[4 * i] = bgra[4 * i + 2]; d[4 * i + 1] = bgra[4 * i + 1]; d[4 * i + 2] = bgra[4 * i]; d[4 * i + 3] = bgra[4 * i + 3]; }
        double s = px_per_pt();
        NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(w / s, h / s)];
        [img addRepresentation:rep];
        res = (__bridge_retained void *)[[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(hx / s, hy / s)];
    });
    return res;
}
void cocoa_cursor_set(void *c, int blank) {
    on_main(^{
        g_cur = blank ? blank_cursor() : (__bridge NSCursor *)c;
        for (NSWindow *nw in NSApp.windows)
            if ([nw isKindOfClass:[RTWindow class]]) [nw invalidateCursorRectsForView:((RTWindow *)nw).view];
        [(g_cur ?: [NSCursor arrowCursor]) set];
    });
}
void cocoa_mouse_delta(int *dx, int *dy) { *dx = atomic_exchange(&g_dx, 0); *dy = atomic_exchange(&g_dy, 0); }

void cocoa_set_virtual_screen(int w, int h) {
    on_main(^{
        g_vw = w; g_vh = h;
        for (NSWindow *nw in NSApp.windows)
            if ([nw isKindOfClass:[RTWindow class]]) ((RTWindow *)nw).view.layer.contentsScale = px_per_pt();
    });
}

int cocoa_alert(const char *title, const char *text, int critical, int nbuttons, const char *const *buttons) {
    NSString *t = title_str(title), *x = title_str(text);
    NSMutableArray<NSString *> *b = [NSMutableArray array];
    for (int i = 0; i < nbuttons; i++) [b addObject:title_str(buttons[i])];
    __block int r = 0;
    on_main(^{
        app_init();
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *a = [NSAlert new];
        a.messageText = t.length ? t : @"Singularity"; a.informativeText = x;
        a.alertStyle = critical ? NSAlertStyleCritical : NSAlertStyleInformational;
        for (NSString *s in b) [a addButtonWithTitle:s];
        [a layout]; a.window.level = NSPopUpMenuWindowLevel;
        NSModalResponse m = [a runModal];
        r = (int)(m - NSAlertFirstButtonReturn);
        if (r < 0 || r >= (nbuttons ? nbuttons : 1)) r = 0;
    });
    return r;
}

void cocoa_notice(const char *title, const char *text) {
    NSString *t = title_str(title), *x = title_str(text);
    /* a run loop block and not a main queue block: calls of other threads to the main thread (on_main) go on while the
     * alert is open */
    [NSRunLoop.mainRunLoop performInModes:@[NSDefaultRunLoopMode] block:^{ cocoa_alert(t.UTF8String, x.UTF8String, 0, 0, NULL); }];
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

int cocoa_vsync(double *ts, double *period) {
    double t = atomic_load_explicit(&g_vsync_ts, memory_order_acquire), p = atomic_load_explicit(&g_vsync_period, memory_order_relaxed);
    if (t <= 0 || p <= 0 || CACurrentMediaTime() - t > 0.5) return 0;   /* no display link, or no refresh for 0.5 s */
    *ts = t; *period = p;
    return 1;
}

double cocoa_refresh_hz(void) {
    __block double hz = 60;
    on_main(^{ NSScreen *s = NSApp.keyWindow.screen ?: NSScreen.mainScreen; if (s.maximumFramesPerSecond > 0) hz = (double)s.maximumFramesPerSecond; });
    return hz;
}

char *cocoa_clipboard_text(void) {
    __block char *r = NULL;
    on_main(^{
        NSString *s = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (s) r = strdup(s.UTF8String ? s.UTF8String : "");
    });
    return r;
}
void cocoa_clipboard_set_text(const char *utf8) {
    NSString *s = title_str(utf8);
    on_main(^{
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:s forType:NSPasteboardTypeString];
    });
}
void cocoa_clipboard_clear(void) { on_main(^{ [[NSPasteboard generalPasteboard] clearContents]; }); }

/* the GPU's name for EnumDisplayDevices (thread-safe, cached) */
const char *metal_device_name(void) {
    static char name[128];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        snprintf(name, sizeof name, "%s", d ? d.name.UTF8String : "Apple GPU");
    });
    return name;
}
