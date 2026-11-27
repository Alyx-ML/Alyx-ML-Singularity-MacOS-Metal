/* user32: system metrics and parameters, the display (one monitor: the Mac's main display), display
 * modes, cursors, icons and images, the clipboard, message boxes, window stations and hot keys.
 *
 * Display modes: ChangeDisplaySettings does not switch the Mac display. The requested mode is emulated:
 * afterwards the game sees that size everywhere (metrics, monitor rect), and cocoa.m scales it onto the
 * real screen with its aspect ratio kept. A NULL mode returns to the native size. */
#include "user32.h"
#include "cocoa.h"
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <IOKit/pwr_mgt/IOPMLib.h>

extern bool rt_headless;
#define HMONITOR_PRIMARY 0x4D4F0001u

/* ---------------- display ---------------- */
static int32_t emu_w, emu_h;   /* emulated primary mode, 0 = native */
static void native_px(int *w, int *h) {
    if (rt_headless) { *w = 1920; *h = 1080; return; }   /* a headless run has no display: a fixed 1920x1080 desktop */
    cocoa_primary_px(w, h);
}
void display_primary_rect(int32_t r[4]) {
    int w, h;
    if (emu_w) { w = emu_w; h = emu_h; } else native_px(&w, &h);
    r[0] = 0; r[1] = 0; r[2] = w; r[3] = h;
}
void display_virtual_rect(int32_t r[4]) { display_primary_rect(r); }
void display_native_size(int *w, int *h) { native_px(w, h); }
/* emulate the primary display mode w x h; 0 x 0 (or the native size) returns to the native mode */
void display_set_mode(int32_t w, int32_t h) {
    int nw, nh; native_px(&nw, &nh);
    if (w == nw && h == nh) { w = 0; h = 0; }
    if (w == emu_w && h == emu_h) return;
    emu_w = w; emu_h = h;
    rt_log("[user32] display mode %s", w ? "emulated" : "native");
    if (w) rt_log("[user32] display mode %dx%d", w, h);
    if (!rt_headless) { cocoa_set_virtual_screen(w, h); win_relayout(); }
}

/* GetSystemMetrics(index) */
STDCALL(user32, GetSystemMetrics, 1) {
    int32_t r[4]; display_primary_rect(r);
    int l = 0, t = 0, rr = 0, b = 0;
    if (!rt_headless) cocoa_frame_insets(1, 1, &l, &t, &rr, &b);
    switch (ARG(0)) {
    case 0: case 16: case 61: case 78: return (uint32_t)(r[2] - r[0]);   /* SM_CXSCREEN, CXFULLSCREEN, CXMAXIMIZED, CXVIRTUALSCREEN */
    case 1: case 17: case 62: case 79: return (uint32_t)(r[3] - r[1]);   /* SM_CYSCREEN, CYFULLSCREEN, CYMAXIMIZED, CYVIRTUALSCREEN */
    case 59: return (uint32_t)(r[2] - r[0] + l + rr);   /* SM_CXMAXTRACK */
    case 60: return (uint32_t)(r[3] - r[1] + t + b);    /* SM_CYMAXTRACK */
    case 2: case 3: return 17;                  /* SM_CXVSCROLL, SM_CYHSCROLL */
    case 4: return (uint32_t)t;                  /* SM_CYCAPTION */
    case 5: case 6: return 1;                   /* SM_CXBORDER, SM_CYBORDER */
    case 7: case 8: return 3;                   /* SM_CXDLGFRAME, SM_CYDLGFRAME */
    case 32: case 33: return (uint32_t)(l > 0 ? l : 4);   /* SM_CXFRAME, SM_CYFRAME */
    case 11: case 12: return 32;                /* SM_CXICON, SM_CYICON */
    case 13: case 14: return 32;                /* SM_CXCURSOR, SM_CYCURSOR */
    case 49: case 50: return 16;                /* SM_CXSMICON, SM_CYSMICON */
    case 15: return 20;                         /* SM_CYMENU */
    case 19: return 1;                          /* SM_MOUSEPRESENT */
    case 23: return 0;                          /* SM_SWAPBUTTON */
    case 28: return 136; case 29: return 39;    /* SM_CXMIN, SM_CYMIN */
    case 36: case 37: return 4;                 /* SM_CXDOUBLECLK, SM_CYDOUBLECLK */
    case 42: return 0;                          /* SM_DBCSENABLED */
    case 43: return 5;                          /* SM_CMOUSEBUTTONS */
    case 63: return 1;                          /* SM_NETWORK */
    case 67: return 0;                          /* SM_CLEANBOOT */
    case 73: return 0;                          /* SM_SLOWMACHINE */
    case 75: return 1;                          /* SM_MOUSEWHEELPRESENT */
    case 76: case 77: return 0;                 /* SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN */
    case 80: return 1;                          /* SM_CMONITORS */
    case 81: return 1;                          /* SM_SAMEDISPLAYFORMAT */
    case 22: case 86: case 87: case 94: return 0;   /* SM_DEBUG, SM_TABLETPC, SM_MEDIACENTER, SM_DIGITIZER */
    case 92: return 0;                          /* SM_CXPADDEDBORDER */
    case 0x1000: case 0x2000: return 0;         /* SM_REMOTESESSION, SM_SHUTTINGDOWN */
    default:
        rt_log("[user32] GetSystemMetrics(%u) is not known; 0", ARG(0));
        return 0;
    }
}

/* SystemParametersInfoW(action, uiParam, pv, winIni) */
static IOPMAssertionID idle_assertion;
static int idle_blocked;
static void put_logfontw(uint32_t p, int32_t height, const char *face) {
    memset(G(p), 0, 92);
    wr32(p, (uint32_t)height); wr32(p + 16, 400);
    for (int i = 0; face[i] && i < 31; i++) wr16(p + 28 + 2u * (uint32_t)i, (uint16_t)face[i]);
}
STDCALL(user32, SystemParametersInfoW, 4) {
    uint32_t a = ARG(0), pv = ARG(2);
    switch (a) {
    case 0x30: { int32_t r[4]; display_primary_rect(r); for (int i = 0; i < 4; i++) wr32(pv + 4u * (uint32_t)i, (uint32_t)r[i]); return 1; }   /* SPI_GETWORKAREA */
    case 0x29: {   /* SPI_GETNONCLIENTMETRICS (NONCLIENTMETRICSW: 500 or 504 bytes) */
        uint32_t cb = rd32(pv);
        if (cb != 500 && cb != 504) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
        memset(G(pv + 4), 0, cb - 4);
        wr32(pv + 4, 1); wr32(pv + 8, 17); wr32(pv + 12, 17); wr32(pv + 16, 22); wr32(pv + 20, 22);
        put_logfontw(pv + 24, -12, "Tahoma"); wr32(pv + 116, 22); wr32(pv + 120, 22); put_logfontw(pv + 124, -12, "Tahoma");
        wr32(pv + 216, 19); wr32(pv + 220, 19); put_logfontw(pv + 224, -12, "Tahoma"); put_logfontw(pv + 316, -12, "Tahoma"); put_logfontw(pv + 408, -12, "Tahoma");
        return 1;
    }
    /* accessibility shortcut keys (Windows' Shift x5, NumLock 5 s, right Shift 8 s): the Mac has none of them,
     * so the GET calls report the features as unavailable and the SET calls that leave them off succeed */
    case 0x32: case 0x34: case 0x3A: {   /* SPI_GETFILTERKEYS, SPI_GETTOGGLEKEYS, SPI_GETSTICKYKEYS */
        uint32_t cb = rd32(pv);
        if (cb < 8 || cb > 24) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
        memset(G(pv + 4), 0, cb - 4);
        return 1;
    }
    case 0x33: case 0x35: case 0x3B: {   /* SPI_SETFILTERKEYS, SPI_SETTOGGLEKEYS, SPI_SETSTICKYKEYS */
        if (rd32(pv + 4) & 1) { rt_log("[user32] SystemParametersInfoW(0x%x): turning the feature on is not possible on macOS", a); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
        return 1;
    }
    case 0x10: wr32(pv, idle_blocked ? 0 : 1); return 1;   /* SPI_GETSCREENSAVEACTIVE */
    case 0x11: {   /* SPI_SETSCREENSAVEACTIVE: off = keep the display awake while the game runs */
        int want_block = ARG(1) == 0;
        if (want_block && !idle_blocked) {
            if (IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
                                            CFSTR("Singularity is running"), &idle_assertion) != kIOReturnSuccess) {
                rt_log("[user32] cannot keep the display awake (IOPMAssertionCreateWithName failed)");
                rt_set_last_error(ERROR_ACCESS_DENIED); return 0;
            }
            idle_blocked = 1;
        } else if (!want_block && idle_blocked) { IOPMAssertionRelease(idle_assertion); idle_blocked = 0; }
        return 1;
    }
    case 0x68: wr32(pv, 3); return 1;          /* SPI_GETWHEELSCROLLLINES */
    case 0x03: wr32(pv, 6); wr32(pv + 4, 10); wr32(pv + 8, 1); return 1;   /* SPI_GETMOUSE */
    case 0x70: wr32(pv, 10); return 1;         /* SPI_GETMOUSESPEED */
    case 0x0A: wr32(pv, 31); return 1;         /* SPI_GETKEYBOARDSPEED */
    case 0x16: wr32(pv, 1); return 1;          /* SPI_GETKEYBOARDDELAY */
    case 0x4A: wr32(pv, 1); return 1;          /* SPI_GETFONTSMOOTHING */
    default:
        rt_log("[user32] SystemParametersInfoW(0x%x) is not supported", a);
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
}

/* ---------------- monitors ---------------- */
/* MonitorFromWindow(hwnd, flags): every window is on the one monitor */
STDCALL(user32, MonitorFromWindow, 2) {
    if (ARG(1) == 0 && !win_exists(ARG(0))) return 0;   /* MONITOR_DEFAULTTONULL */
    return HMONITOR_PRIMARY;
}
/* GetMonitorInfoW(hmon, MONITORINFOEXW*): cbSize +0, rcMonitor +4, rcWork +20, dwFlags +36, szDevice +40 */
STDCALL(user32, GetMonitorInfoW, 2) {
    uint32_t p = ARG(1);
    if (ARG(0) != HMONITOR_PRIMARY || !p) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t cb = rd32(p);
    if (cb != 40 && cb != 104) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    int32_t r[4]; display_primary_rect(r);
    for (int i = 0; i < 4; i++) { wr32(p + 4 + 4u * (uint32_t)i, (uint32_t)r[i]); wr32(p + 20 + 4u * (uint32_t)i, (uint32_t)r[i]); }
    wr32(p + 36, 1);   /* MONITORINFOF_PRIMARY */
    if (cb == 104) utf8_to_gwcs("\\\\.\\DISPLAY1", p + 40, 32);
    return 1;
}
/* EnumDisplayDevicesA(device, index, DISPLAY_DEVICEA*, flags)
 * DISPLAY_DEVICEA: cb +0, DeviceName[32] +4, DeviceString[128] +36, StateFlags +164, DeviceID[128] +168, DeviceKey[128] +296 */
const char *metal_device_name(void);
STDCALL(user32, EnumDisplayDevicesA, 4) {
    char *dev = gstrdup_host(ARG(0));
    uint32_t idx = ARG(1), p = ARG(2);
    int ok = 0;
    if (p && rd32(p) >= 424 && idx == 0) {
        memset(G(p + 4), 0, 420);
        if (!dev) {   /* the adapter */
            gstrcpy_n(p + 4, "\\\\.\\DISPLAY1", 32);
            gstrcpy_n(p + 36, rt_headless ? "Apple GPU" : metal_device_name(), 128);
            wr32(p + 164, 1 | 4);   /* DISPLAY_DEVICE_ATTACHED_TO_DESKTOP | PRIMARY_DEVICE */
            gstrcpy_n(p + 168, "PCI\\VEN_106B&DEV_0000", 128);
            ok = 1;
        } else if (!strcasecmp(dev, "\\\\.\\DISPLAY1")) {   /* its monitor */
            gstrcpy_n(p + 4, "\\\\.\\DISPLAY1\\Monitor0", 32);
            gstrcpy_n(p + 36, "Built-in Display", 128);
            wr32(p + 164, 1 | 2);   /* DISPLAY_DEVICE_ACTIVE | ATTACHED */
            gstrcpy_n(p + 168, "MONITOR\\APP0000", 128);
            ok = 1;
        }
    }
    free(dev);
    return (uint32_t)ok;
}
/* ChangeDisplaySettingsA(DEVMODEA*, flags): dmBitsPerPel +104, dmPelsWidth +108, dmPelsHeight +112, dmFields +40 */
STDCALL(user32, ChangeDisplaySettingsA, 2) {
    uint32_t dm = ARG(0), fl = ARG(1);
    int32_t w = 0, h = 0;
    if (dm) {
        uint32_t fields = rd32(dm + 40);
        uint32_t bpp = (fields & 0x40000) ? rd32(dm + 104) : 32;
        w = (fields & 0x80000) ? (int32_t)rd32(dm + 108) : 0;
        h = (fields & 0x100000) ? (int32_t)rd32(dm + 112) : 0;
        if (!w || !h) { int32_t r[4]; display_primary_rect(r); if (!w) w = r[2]; if (!h) h = r[3]; }
        if (bpp != 32 || w < 320 || h < 200 || w > 16384 || h > 16384) {
            rt_log("[user32] ChangeDisplaySettingsA(%dx%d, %u bpp): mode not available", w, h, bpp);
            return 0xFFFFFFFEu;   /* DISP_CHANGE_BADMODE */
        }
    }
    if (fl & 2) return 0;   /* CDS_TEST: the mode is available */
    display_set_mode(dm ? w : 0, dm ? h : 0);
    return 0;   /* DISP_CHANGE_SUCCESSFUL */
}

/* ---------------- cursors, icons, images ----------------
 * Handles: system cursors and icons are CURSOR_BASE | resource id; icons from a module are icon objects. */
#define CURSOR_BASE 0x00C50000u
#define ICON_BASE 0x00C60000u
typedef struct { uint32_t hmod, name; } IconRes;
static IconRes icons[64]; static int nicons;
static pthread_mutex_t imu = PTHREAD_MUTEX_INITIALIZER;
static void *sys_cursors[32];
typedef struct { uint32_t hmod, name; void *ns; } CurRes;
static CurRes curres[32]; static int ncurres;
void *user32_cursor_native(uint32_t h) {
    if ((h & 0xFFFF0000u) != CURSOR_BASE) return NULL;
    uint32_t id = h & 0xFFFF;
    if (id & 0x8000) {
        uint32_t i = id & 0x7FFF;
        pthread_mutex_lock(&imu);
        void *r = (int)i < ncurres ? curres[i].ns : NULL;
        pthread_mutex_unlock(&imu);
        return r;
    }
    int slot = -1;
    static const uint16_t ids[] = { 32512, 32513, 32514, 32515, 32516, 32642, 32643, 32644, 32645, 32646, 32648, 32649, 32650 };
    for (int i = 0; i < (int)(sizeof ids / sizeof *ids); i++) if (ids[i] == id) slot = i;
    if (slot < 0) return NULL;
    pthread_mutex_lock(&imu);
    if (!sys_cursors[slot] && !rt_headless) sys_cursors[slot] = cocoa_cursor_system((int)id);
    void *r = sys_cursors[slot];
    pthread_mutex_unlock(&imu);
    return r;
}
static int sys_cursor_id(uint32_t id) {
    switch (id) { case 32512: case 32513: case 32514: case 32515: case 32516: case 32642: case 32643: case 32644: case 32645:
                  case 32646: case 32648: case 32649: case 32650: return 1; default: return 0; }
}
/* A cursor resource: RT_GROUP_CURSOR lists the images (14-byte entries, nId at +12); an RT_CURSOR image is
 * the hot spot (two WORDs) and a DIB whose height covers the XOR mask and then the AND mask.
 * Pixels: AND 1 / XOR 0 transparent, AND 0 the XOR colour; AND 1 / XOR 1 (screen inversion, which macOS
 * cursors cannot do) is drawn black. */
static void *cursor_from_resource(uint32_t hinst, uint32_t name) {
    uint32_t gsize, grp = rt_resource(hinst, name, 12, &gsize);
    if (!grp || gsize < 6 + 14 || rd16(grp + 4) == 0) return NULL;
    uint32_t img_id = rd16(grp + 6 + 12), isize, img = rt_resource(hinst, img_id, 1, &isize);
    if (!img || isize < 4 + 40) return NULL;
    int hx = rd16(img), hy = rd16(img + 2);
    uint32_t bi = img + 4;
    int32_t w = (int32_t)rd32(bi + 4), h2 = (int32_t)rd32(bi + 8); uint16_t bpp = rd16(bi + 14); uint32_t hs = rd32(bi);
    int32_t h = h2 / 2;
    if (w <= 0 || w > 256 || h <= 0 || h > 256 || (bpp != 1 && bpp != 32)) { rt_log("[user32] cursor resource %u: %dx%d %u bpp is not supported", name, w, h, bpp); return NULL; }
    uint32_t ncol = bpp == 1 ? 2 : 0, pal = bi + hs, xor_bits = pal + 4 * ncol;
    uint32_t xs = (((uint32_t)w * bpp + 31) / 32) * 4, as = (((uint32_t)w + 31) / 32) * 4;
    uint32_t and_bits = xor_bits + xs * (uint32_t)h;
    if ((uint64_t)and_bits + (uint64_t)as * (uint64_t)h > (uint64_t)img + isize) return NULL;
    uint8_t *bgra = calloc((size_t)w * (size_t)h, 4);
    if (!bgra) return NULL;
    for (int32_t y = 0; y < h; y++) {
        uint32_t row = (uint32_t)(h - 1 - y);   /* bottom-up */
        for (int32_t x = 0; x < w; x++) {
            int andb = (rd8(and_bits + row * as + (uint32_t)x / 8) >> (7 - (x & 7))) & 1;
            uint8_t *o = bgra + 4 * ((size_t)y * (size_t)w + (size_t)x);
            if (bpp == 32) { uint32_t v = rd32(xor_bits + row * xs + 4u * (uint32_t)x); memcpy(o, &v, 4); if (!andb && !o[3]) o[3] = 255; continue; }   /* alpha cursor; AND 0 with zero alpha = opaque */
            int xorb = (rd8(xor_bits + row * xs + (uint32_t)x / 8) >> (7 - (x & 7))) & 1;
            if (andb && !xorb) continue;
            uint32_t c = andb ? 0 : rd32(pal + 4u * (uint32_t)xorb);
            o[0] = (uint8_t)c; o[1] = (uint8_t)(c >> 8); o[2] = (uint8_t)(c >> 16); o[3] = 255;
        }
    }
    void *ns = rt_headless ? NULL : cocoa_cursor_new(bgra, w, h, hx, hy);
    free(bgra);
    return rt_headless ? (void *)1 : ns;
}
static uint32_t load_cursor(uint32_t hinst, uint32_t name) {
    if (!hinst && name < 0x10000 && sys_cursor_id(name)) return CURSOR_BASE | name;
    uint32_t key = name < 0x10000 ? name : 0;
    if (!key) { rt_log("[user32] named cursor resources are not supported"); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    pthread_mutex_lock(&imu);
    for (int i = 0; i < ncurres; i++) if (curres[i].hmod == hinst && curres[i].name == key) { pthread_mutex_unlock(&imu); return CURSOR_BASE | 0x8000u | (uint32_t)i; }
    pthread_mutex_unlock(&imu);
    void *ns = cursor_from_resource(hinst, key);
    if (!ns) { if (!rt_get_last_error()) rt_set_last_error(ERROR_RESOURCE_NAME_NOT_FOUND); return 0; }
    pthread_mutex_lock(&imu);
    uint32_t h = 0;
    if (ncurres < 32) { curres[ncurres] = (CurRes){ hinst, key, rt_headless ? NULL : ns }; h = CURSOR_BASE | 0x8000u | (uint32_t)ncurres++; }
    pthread_mutex_unlock(&imu);
    if (!h) rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return h;
}
static uint32_t load_icon(uint32_t hinst, uint32_t name) {
    if (!hinst && name >= 32512 && name <= 32518) return ICON_BASE | name;   /* IDI_APPLICATION .. IDI_SHIELD */
    uint32_t size;
    if (!rt_resource(hinst, name, 14 /* RT_GROUP_ICON */, &size)) return 0;
    pthread_mutex_lock(&imu);
    uint32_t h = 0;
    for (int i = 0; i < nicons; i++) if (icons[i].hmod == hinst && icons[i].name == name) h = ICON_BASE | 0x8000u | (uint32_t)i;
    if (!h && nicons < 64) { icons[nicons] = (IconRes){ hinst, name }; h = ICON_BASE | 0x8000u | (uint32_t)nicons++; }
    pthread_mutex_unlock(&imu);
    if (!h) rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return h;
}
STDCALL(user32, LoadCursorW, 2) { return load_cursor(ARG(0), ARG(1)); }
STDCALL(user32, LoadIconW, 2) { return load_icon(ARG(0), ARG(1)); }
/* LoadImageW(hinst, name, type, cx, cy, flags): IMAGE_BITMAP from a file (LR_LOADFROMFILE) or a resource */
static uint8_t *read_host_file(const char *path, size_t *n) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0 || st.st_size > (64 << 20)) { close(fd); return NULL; }
    uint8_t *buf = malloc((size_t)st.st_size);
    size_t got = 0;
    while (buf && got < (size_t)st.st_size) {
        ssize_t k = read(fd, buf + got, (size_t)st.st_size - got);
        if (k <= 0) { free(buf); buf = NULL; break; }
        got += (size_t)k;
    }
    close(fd);
    if (buf) *n = got;
    return buf;
}
STDCALL(user32, LoadImageW, 6) {
    uint32_t hinst = ARG(0), name = ARG(1), type = ARG(2), fl = ARG(5);
    int32_t cx = (int32_t)ARG(3), cy = (int32_t)ARG(4);
    if (type == 1) return load_icon(hinst, name);   /* IMAGE_ICON */
    if (type == 2) return load_cursor(hinst, name); /* IMAGE_CURSOR */
    if (type != 0) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    if ((cx || cy) && !(fl & 0x40)) {   /* sizes other than the image's own need LR_DEFAULTSIZE semantics */
        rt_log("[user32] LoadImageW with a requested size %dx%d is not supported", cx, cy);
        rt_set_last_error(ERROR_NOT_SUPPORTED); return 0;
    }
    int dib = (fl & 0x2000) != 0;   /* LR_CREATEDIBSECTION */
    uint32_t h = 0;
    if (fl & 0x10) {   /* LR_LOADFROMFILE */
        char *w = gwcs_to_utf8(name), host[1024];
        if (!w || !win_to_host(w, host, sizeof host)) { free(w); rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
        size_t n = 0; uint8_t *d = read_host_file(host, &n);
        if (!d) { rt_log("[user32] LoadImageW: cannot read %s", w); free(w); rt_set_last_error(ERROR_FILE_NOT_FOUND); return 0; }
        h = gdi_bitmap_from_bmp(d, n, dib);
        if (!h) rt_log("[user32] LoadImageW: %s is not a bitmap this runtime reads", w);
        else rt_log("[user32] LoadImageW(%s) -> 0x%x", w, h);
        free(d); free(w);
    } else {
        uint32_t size, data = rt_resource(hinst, name, 2 /* RT_BITMAP */, &size);
        if (!data) return 0;
        uint8_t *d = malloc((size_t)size + 14);   /* a resource bitmap has no BITMAPFILEHEADER: add one */
        if (!d) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        memcpy(d + 14, G(data), size);
        uint32_t hs = rd32(data), clr = size >= 36 ? rd32(data + 32) : 0; uint16_t bpp = size >= 16 ? rd16(data + 14) : 0;
        uint32_t ncol = bpp <= 8 ? (clr ? clr : 1u << bpp) : (rd32(data + 16) == 3 && hs == 40 ? 3 : 0);
        uint32_t off = 14 + hs + 4 * ncol, total = size + 14;
        d[0] = 'B'; d[1] = 'M'; memcpy(d + 2, &total, 4); memset(d + 6, 0, 4); memcpy(d + 10, &off, 4);
        h = gdi_bitmap_from_bmp(d, total, dib);
        free(d);
    }
    if (!h) rt_set_last_error(ERROR_INVALID_PARAMETER);
    return h;
}

/* ---------------- clipboard: text on the Mac pasteboard ----------------
 * CF_TEXT (1) is Windows-1252 text, CF_UNICODETEXT (13) UTF-16. Memory handles are GlobalAlloc blocks. */
static uint32_t clip_owner_tid; static int clip_open;
static uint32_t clip_mem;   /* the block GetClipboardData returned (owned by the clipboard) */
uint16_t rt_cp_to_ucs(int cp, uint8_t b);
int rt_ucs_to_cp(int cp, uint32_t u);
STDCALL(user32, OpenClipboard, 1) {
    if (clip_open && clip_owner_tid != rt_current()->tid) { rt_set_last_error(ERROR_ACCESS_DENIED); return 0; }
    clip_open = 1; clip_owner_tid = rt_current()->tid;
    return 1;
}
STDCALL(user32, CloseClipboard, 0) {
    if (!clip_open) { rt_set_last_error(1418); return 0; }   /* ERROR_CLIPBOARD_NOT_OPEN */
    clip_open = 0;
    return 1;
}
STDCALL(user32, EmptyClipboard, 0) {
    if (!clip_open) { rt_set_last_error(1418); return 0; }
    if (!rt_headless) cocoa_clipboard_clear();
    return 1;
}
STDCALL(user32, SetClipboardData, 2) {
    uint32_t fmt = ARG(0), mem = ARG(1);
    if (!clip_open) { rt_set_last_error(1418); return 0; }
    if (fmt != 1 && fmt != 13) { rt_log("[user32] SetClipboardData(format %u): only text formats are supported", fmt); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    if (!mem) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    char *s = fmt == 13 ? gwcs_to_utf8(mem) : NULL;
    if (fmt == 1) {   /* Windows-1252 -> UTF-8 */
        size_t n = gstrlen(mem);
        uint16_t *u = malloc((n + 1) * 2);
        if (u) { for (size_t i = 0; i < n; i++) u[i] = (uint16_t)rt_cp_to_ucs(1252, rd8(mem + (uint32_t)i)); s = utf16_to_utf8(u, n); free(u); }
    }
    if (!s) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (!rt_headless) cocoa_clipboard_set_text(s);
    free(s);
    gfree(mem);   /* the clipboard owns the block now */
    return mem;
}
STDCALL(user32, GetClipboardData, 1) {
    uint32_t fmt = ARG(0);
    if (!clip_open) { rt_set_last_error(1418); return 0; }
    if (fmt != 1 && fmt != 13) { rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    char *s = rt_headless ? NULL : cocoa_clipboard_text();
    if (!s) { rt_set_last_error(0); return 0; }   /* no text on the pasteboard */
    size_t n = strlen(s);
    uint32_t cap = (uint32_t)n + 1, m = gmalloc(fmt == 13 ? cap * 2 : cap);
    if (m) {
        if (fmt == 13) utf8_to_gwcs(s, m, cap);
        else {
            uint16_t *u = malloc(cap * 2); size_t k = u ? utf8_to_utf16(s, u, cap) : 0;
            for (size_t i = 0; i < k; i++) wr8(m + (uint32_t)i, (uint8_t)rt_ucs_to_cp(1252, u[i]));
            wr8(m + (uint32_t)k, 0);
            free(u);
        }
        if (clip_mem) gfree(clip_mem);
        clip_mem = m;
    } else rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    free(s);
    return m;
}

/* ---------------- message boxes ----------------
 * A native alert. A headless run cannot show one: the message is logged and the run stops. */
static uint32_t message_box(uint32_t text, uint32_t caption, uint32_t type, int wide) {
    char *t = text ? (wide ? gwcs_to_utf8(text) : gstrdup_host(text)) : strdup("");
    char *cap = caption ? (wide ? gwcs_to_utf8(caption) : gstrdup_host(caption)) : strdup("Error");
    rt_log("[user32] MessageBox \"%s\": %s", cap ? cap : "", t ? t : "");
    if (rt_headless) rt_fatal("the game shows a message box, which a headless run cannot answer: \"%s\": %s", cap ? cap : "", t ? t : "");
    static const char *const names[] = { "OK", "Cancel", "Abort", "Retry", "Ignore", "Yes", "No", "Try Again", "Continue" };
    static const uint32_t ids[] = { 1, 2, 3, 4, 5, 6, 7, 10, 11 };
    int sets[7][3] = { { 0, -1, -1 }, { 0, 1, -1 }, { 2, 3, 4 }, { 5, 6, 1 }, { 5, 6, -1 }, { 3, 1, -1 }, { 1, 7, 8 } };
    uint32_t kind = type & 0xF; if (kind > 6) kind = 0;
    int n = 0, order[3];
    for (int i = 0; i < 3; i++) if (sets[kind][i] >= 0) order[n++] = sets[kind][i];
    int def = (int)((type >> 8) & 0xF); if (def >= n) def = 0;
    /* the default button is the first NSAlert button */
    const char *labels[3]; int map[3], k = 0;
    labels[k] = names[order[def]]; map[k++] = order[def];
    for (int i = 0; i < n; i++) if (i != def) { labels[k] = names[order[i]]; map[k++] = order[i]; }
    uint32_t icon = type & 0xF0;
    int pressed = cocoa_alert(cap ? cap : "", t ? t : "", icon == 0x10 || icon == 0x30, n, labels);
    free(t); free(cap);
    return ids[map[pressed]];
}
STDCALL(user32, MessageBoxA, 4) { return message_box(ARG(1), ARG(2), ARG(3), 0); }
STDCALL(user32, MessageBoxW, 4) { return message_box(ARG(1), ARG(2), ARG(3), 1); }

/* ---------------- window stations ----------------
 * The CRT asks whether the process may show message boxes (WSF_VISIBLE): yes with a window, no headless. */
#define WINSTA_HANDLE 0x00C70001u
STDCALL(user32, GetProcessWindowStation, 0) { return WINSTA_HANDLE; }
/* GetUserObjectInformationW(h, index, buf, size, needed): UOI_FLAGS 1 -> USEROBJECTFLAGS { fInherit, fReserved, dwFlags } */
STDCALL(user32, GetUserObjectInformationW, 5) {
    if (ARG(0) != WINSTA_HANDLE) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (ARG(1) != 1) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    if (ARG(4)) wr32(ARG(4), 12);
    if (ARG(3) < 12 || !ARG(2)) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    wr32(ARG(2), 0); wr32(ARG(2) + 4, 0); wr32(ARG(2) + 8, rt_headless ? 0 : 1);
    return 1;
}

/* ---------------- hot keys ----------------
 * RegisterHotKey reserves a system-wide key combination on Windows. macOS gives an app no such keys
 * without the accessibility permission, so a hot key is delivered while the game has the keyboard:
 * window.c posts WM_HOTKEY when the combination is pressed in a game window. */
typedef struct { uint32_t hwnd; int32_t id; uint32_t mods, vk; } HotKey;
static HotKey hotkeys[16];
STDCALL(user32, RegisterHotKey, 4) {
    for (int i = 0; i < 16; i++) if (hotkeys[i].vk && hotkeys[i].mods == (ARG(2) & 0xF) && hotkeys[i].vk == ARG(3)) { rt_set_last_error(1409); return 0; }   /* ERROR_HOTKEY_ALREADY_REGISTERED */
    for (int i = 0; i < 16; i++) if (!hotkeys[i].vk) { hotkeys[i] = (HotKey){ ARG(0), (int32_t)ARG(1), ARG(2) & 0xF, ARG(3) }; return 1; }
    rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return 0;
}
STDCALL(user32, UnregisterHotKey, 2) {
    for (int i = 0; i < 16; i++) if (hotkeys[i].vk && hotkeys[i].hwnd == ARG(0) && hotkeys[i].id == (int32_t)ARG(1)) { hotkeys[i].vk = 0; return 1; }
    rt_set_last_error(1419);   /* ERROR_HOTKEY_NOT_REGISTERED */
    return 0;
}
/* called by window.c for each key press: 1 if it is a registered hot key (WM_HOTKEY posted instead) */
int user32_hotkey(uint32_t vk) {
    uint32_t mods = (user32_key_down(VK_MENU) ? 1u : 0u) | (user32_key_down(VK_CONTROL) ? 2u : 0u) | (user32_key_down(VK_SHIFT) ? 4u : 0u);
    for (int i = 0; i < 16; i++)
        if (hotkeys[i].vk == vk && hotkeys[i].mods == mods) {
            win_post(hotkeys[i].hwnd, WM_HOTKEY, (uint32_t)hotkeys[i].id, mods | vk << 16);
            return 1;
        }
    return 0;
}
