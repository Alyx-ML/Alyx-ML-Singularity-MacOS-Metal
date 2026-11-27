/* Host functions of the Direct3D 9 layer (d3d9_metal.m): the Metal device, the CAMetalLayer of a
 * presentation window, the window and display sizes, full-screen display modes and HDR (EDR) layer
 * settings. d3d9_metal.m declares these functions; this file implements them on window.c, gdi.c,
 * user32_misc.c and cocoa.m.
 *
 * A window with an NSWindow presents into the CAMetalLayer of its client view (cocoa.m). A headless run
 * (SING_HEADLESS=1) makes no NSWindow: each top-level presentation window then gets an offscreen
 * CAMetalLayer of its client size, so that the device renders and presents normally without a display.
 *
 * Full screen: a full-screen swap chain on Windows changes the display mode to the back-buffer size.
 * Here the mode is emulated (display_set_mode, as for ChangeDisplaySettings). A windowed swap chain
 * returns the display to the native mode if a full-screen swap chain changed it. */
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include "rt32.h"
#include "user32.h"
#include "cocoa.h"

int rt_verbose;
__attribute__((constructor)) static void verbose_init(void) {
    const char *v = getenv("SING_VERBOSE");
    rt_verbose = v && v[0] == '1';
}

id<MTLDevice> rt_metal_device(void) {
    static id<MTLDevice> dev;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dev = MTLCreateSystemDefaultDevice(); });
    return dev;
}

/* ---------------- offscreen layers (headless runs) ---------------- */
#define MAX_OFFSCREEN 16
static struct { uint32_t hwnd; void *layer; } offscreen[MAX_OFFSCREEN];   /* layer: retained CAMetalLayer */
static pthread_mutex_t off_mu = PTHREAD_MUTEX_INITIALIZER;

static void *offscreen_layer(uint32_t hwnd) {
    int cw = 0, ch = 0;
    if (!win_client_size(hwnd, &cw, &ch)) return NULL;
    pthread_mutex_lock(&off_mu);
    int k = -1, spare = -1;
    for (int i = 0; i < MAX_OFFSCREEN; i++) {
        if (offscreen[i].layer && offscreen[i].hwnd == hwnd) { k = i; break; }
        if (spare < 0 && (!offscreen[i].layer || !win_exists(offscreen[i].hwnd))) spare = i;
    }
    if (k < 0) {
        if (spare < 0) {
            pthread_mutex_unlock(&off_mu);
            rt_log("[d3d9] headless run: more than %d presentation windows", MAX_OFFSCREEN);
            return NULL;
        }
        k = spare;
        if (offscreen[k].layer) CFBridgingRelease(offscreen[k].layer);
        CAMetalLayer *l = [CAMetalLayer layer];
        l.device = rt_metal_device();
        l.pixelFormat = MTLPixelFormatBGR10A2Unorm;   /* SDR output with 10 bits per channel (reduced banding) */
        l.framebufferOnly = NO;
        l.maximumDrawableCount = 3;
        offscreen[k].hwnd = hwnd;
        offscreen[k].layer = (void *)CFBridgingRetain(l);
    }
    CAMetalLayer *l = (__bridge CAMetalLayer *)offscreen[k].layer;
    CGSize want = CGSizeMake(cw > 0 ? cw : 1, ch > 0 ? ch : 1);
    if (!CGSizeEqualToSize(l.drawableSize, want)) l.drawableSize = want;
    void *r = offscreen[k].layer;
    pthread_mutex_unlock(&off_mu);
    return r;
}

/* the CAMetalLayer that Direct3D presents hwnd into; NULL if hwnd is not a window of this process. From
 * now on Direct3D owns the window's image, so the GDI image of the window is removed. */
void *rt_window_layer(uint32_t hwnd) {
    if (!win_exists(hwnd)) return NULL;
    if (rt_headless) return offscreen_layer(hwnd);
    void *ns = win_native(hwnd);
    if (!ns) return NULL;
    void *l = cocoa_window_layer(ns);
    if (l) gdi_window_detach(hwnd);
    return l;
}
void rt_window_size(uint32_t hwnd, int *w, int *h) {
    if (!win_client_size(hwnd, w, h)) { *w = 0; *h = 0; }
}
void rt_window_cursor(uint32_t hwnd, int *x, int *y) { win_cursor_client(hwnd, x, y); }
double rt_display_refresh_hz(void) { return cocoa_refresh_hz(); }
int rt_display_vsync(double *ts, double *period) { return cocoa_vsync(ts, period); }

/* the desktop display mode (display mode enumeration, GetAdapterDisplayMode) */
void rt_cocoa_screen_size(int *w, int *h) { display_native_size(w, h); }

/* full-screen swap chains */
static int fs_mode;   /* a full-screen swap chain set the emulated display mode */
void rt_cocoa_set_size(uint32_t hwnd, int w, int h) {
    (void)hwnd;
    display_set_mode(w, h);
    fs_mode = 1;
}
void rt_cocoa_full_screen(uint32_t hwnd, int on) {
    (void)hwnd;
    if (!on && fs_mode) { display_set_mode(0, 0); fs_mode = 0; }
}

/* HDR output (rt_enh.h): on = 1 makes the layer an extended dynamic range layer (RGBA16Float, 1.0 = SDR
 * white, the extended linear form of the screen's color space); on = 0 sets the SDR layer (BGRA8, no
 * color space). The EDR layer has the tone map mode "never" (macOS 15 and later): the default mode lets
 * macOS tone map the drawables, which changes the curve to the calibrated peak and the calibration image.
 * The game itself tone maps to the peak, and macOS clips values above the EDR headroom. The dynamic range
 * "high" (macOS 26 and later) is for content that the user looks at directly, such as a full game window.
 * Each call also refreshes the EDR headroom of the window's screen. The change is made on
 * the main thread (directly in a headless run, which has no main-thread event loop and no screen). */
static float edr_headroom = 1.0f, edr_potential = 1.0f;
void rt_cocoa_layer_edr(void *layer_ref, int on, int refresh_only) {
    CAMetalLayer *l = (__bridge CAMetalLayer *)layer_ref;
    void (^apply)(void) = ^{
        id dl = l.delegate;
        NSScreen *sc = [dl isKindOfClass:[NSView class]] ? ((NSView *)dl).window.screen : nil;
        if (!refresh_only && !on) {
            l.wantsExtendedDynamicRangeContent = NO;
            l.pixelFormat = MTLPixelFormatBGR10A2Unorm;
            l.colorspace = NULL;
            if (@available(macOS 15.0, *)) l.toneMapMode = CAToneMapModeAutomatic;
            if (@available(macOS 26.0, *)) l.preferredDynamicRange = CADynamicRangeStandard;
        } else if (!refresh_only || l.wantsExtendedDynamicRangeContent) {
            NSScreen *cs_screen = sc ? sc : NSScreen.mainScreen;
            CGColorSpaceRef base = cs_screen.colorSpace.CGColorSpace;
            CGColorSpaceRef cs = base ? CGColorSpaceCreateExtendedLinearized(base) : NULL;
            if (!cs) rt_fatal("[d3d9] the screen has no color space with an extended linear form; HDR output is not possible");
            if (!refresh_only) {
                l.wantsExtendedDynamicRangeContent = YES;
                l.pixelFormat = MTLPixelFormatRGBA16Float;
                if (@available(macOS 15.0, *)) l.toneMapMode = CAToneMapModeNever;
                if (@available(macOS 26.0, *)) l.preferredDynamicRange = CADynamicRangeHigh;
                const char *tmm = "(macOS 14: no tone mapping)", *dr = "(before macOS 26: none)";
                if (@available(macOS 15.0, *)) tmm = l.toneMapMode.UTF8String;
                if (@available(macOS 26.0, *)) dr = l.preferredDynamicRange.UTF8String;
                rt_log("[d3d9] EDR layer: tone map mode %s, dynamic range %s", tmm, dr);
            }
            if (!l.colorspace || !CFEqual(l.colorspace, cs)) l.colorspace = cs;
            CGColorSpaceRelease(cs);
        }
        float hr = sc ? (float)sc.maximumExtendedDynamicRangeColorComponentValue : 1.0f;
        float hp = sc ? (float)sc.maximumPotentialExtendedDynamicRangeColorComponentValue : 1.0f;
        __atomic_store(&edr_headroom, &hr, __ATOMIC_RELAXED);
        __atomic_store(&edr_potential, &hp, __ATOMIC_RELAXED);
    };
    if (rt_headless) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}
float rt_cocoa_edr_potential(void) { float h; __atomic_load(&edr_potential, &h, __ATOMIC_RELAXED); return h < 1.0f ? 1.0f : h; }
float rt_cocoa_edr_headroom(void) { float h; __atomic_load(&edr_headroom, &h, __ATOMIC_RELAXED); return h < 1.0f ? 1.0f : h; }
