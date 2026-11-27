/* gdi32 and the painting parts of user32: device contexts, bitmaps (device-dependent bitmaps and DIB
 * sections), fonts, brushes, stock objects, BitBlt/StretchBlt/DrawState, pixels and text.
 *
 * Every device-dependent bitmap is 32-bit BGRX, top row first, in host memory. A DIB section keeps the
 * format its BITMAPINFO gives, in guest memory, so the guest can write its pixels. A window DC draws into
 * a 32-bit surface of the window's client size; when a paint ends (EndPaint, ReleaseDC) and something was
 * drawn, cocoa.m shows the surface over the window's client area. Text is drawn with CoreText.
 * The screen DC (GetDC(NULL), CreateDC("DISPLAY")) answers device queries; reading or drawing the Mac
 * screen through it fails with ERROR_NOT_SUPPORTED. */
#include "user32.h"
#include "cocoa.h"
#include <CoreText/CoreText.h>
#include <CoreGraphics/CoreGraphics.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

extern bool rt_headless;

enum { G_FREE, G_DC, G_BITMAP, G_FONT, G_BRUSH, G_PEN };
typedef struct Bmp {
    int32_t w, h; int bpp;          /* bpp 32 for DDBs; 1/4/8/16/24/32 for DIB sections */
    int top_down;
    uint32_t stride;                /* bytes per row */
    uint8_t *host;                  /* DDB pixels (host) */
    uint32_t gbits, gsize;          /* DIB section pixels (guest reservation) */
    uint32_t pal[256]; int npal;    /* DIB color table, 0x00RRGGBB */
    uint32_t masks[3]; int bitfields;
    int dib;
} Bmp;
typedef struct { uint16_t lf[46]; CTFontRef ct; int32_t height; double ascent, descent; } Font;   /* lf: LOGFONTW (92 bytes) */
typedef struct { uint32_t color; int null; } Brush;
typedef struct DC {
    int kind;                      /* 0 memory, 1 window, 2 screen */
    uint32_t hwnd;
    uint32_t bitmap, font, brush, pen, default_bitmap;
    uint32_t text_color, bk_color; int bk_mode, stretch_mode;
} DC;
typedef struct GObj { int type; int stock; union { Bmp *bmp; Font *font; Brush brush; DC *dc; } u; } GObj;

#define GMAX 4096
#define GBASE_H 0x0C000000u        /* handle = GBASE_H | type << 16 | index */
static GObj objs[GMAX];
static pthread_mutex_t gmu = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t ginit = PTHREAD_ONCE_INIT;
static uint32_t stock[20];

static uint32_t gnew(int type, GObj **out) {   /* gmu held */
    for (int i = 1; i < GMAX; i++)
        if (objs[i].type == G_FREE) { memset(&objs[i], 0, sizeof objs[i]); objs[i].type = type; *out = &objs[i]; return GBASE_H | (uint32_t)type << 16 | (uint32_t)i; }
    return 0;
}
static GObj *gget(uint32_t h, int type) {   /* gmu held */
    if ((h & 0xFF000000u) != GBASE_H) return NULL;
    uint32_t i = h & 0xFFFF, t = (h >> 16) & 0xFF;
    if (i == 0 || i >= GMAX || objs[i].type == G_FREE || (int)t != objs[i].type) return NULL;
    if (type && objs[i].type != type) return NULL;
    return &objs[i];
}

/* ---------------- fonts ---------------- */
static CTFontRef font_ct(const uint16_t *lf, int32_t *cell, double *asc, double *desc) {
    int32_t height = (int32_t)(lf[0] | lf[1] << 16);
    int32_t weight = (int32_t)(lf[8] | lf[9] << 16);
    int italic = ((const uint8_t *)lf)[20];
    char face[96] = {0}; int n = 0;
    for (int i = 0; i < 32 && lf[14 + i] && n < 90; i++) {   /* lfFaceName at +28 */
        uint16_t ch = lf[14 + i];
        if (ch < 0x80) face[n++] = (char)ch;
    }
    if (!face[0] || !strcasecmp(face, "MS Shell Dlg") || !strcasecmp(face, "MS Shell Dlg 2") || !strcasecmp(face, "MS Sans Serif"))
        snprintf(face, sizeof face, "%s", "Tahoma");   /* the dialog font aliases map to Tahoma on Windows */
    CFStringRef name = CFStringCreateWithCString(NULL, face, kCFStringEncodingUTF8);
    double em = height < 0 ? -height : height > 0 ? height : 16;
    CTFontRef f = CTFontCreateWithName(name, em, NULL);
    if (name) CFRelease(name);
    if (!f) return NULL;
    CFStringRef got = CTFontCopyFamilyName(f);
    char gname[96] = {0};
    if (got) { CFStringGetCString(got, gname, sizeof gname, kCFStringEncodingUTF8); CFRelease(got); }
    if (strcasecmp(gname, face)) rt_log("[gdi] font \"%s\" is not on this Mac; CoreText uses \"%s\"", face, gname);
    if (height > 0) {   /* positive lfHeight: cell height (ascent + descent) */
        double a = CTFontGetAscent(f), d = CTFontGetDescent(f);
        if (a + d > 0) { CTFontRef g = CTFontCreateCopyWithAttributes(f, em * em / (a + d), NULL, NULL); if (g) { CFRelease(f); f = g; } }
    }
    CTFontSymbolicTraits want = (weight >= 600 ? kCTFontBoldTrait : 0) | (italic ? kCTFontItalicTrait : 0);
    if (want) {
        CTFontRef g = CTFontCreateCopyWithSymbolicTraits(f, 0, NULL, want, want);
        if (g) { CFRelease(f); f = g; }
    }
    *asc = CTFontGetAscent(f); *desc = CTFontGetDescent(f);
    *cell = (int32_t)ceil(*asc + *desc);
    return f;
}
/* CreateFontIndirectW(LOGFONTW*) */
STDCALL(gdi32, CreateFontIndirectW, 1) {
    uint32_t p = ARG(0);
    if (!p) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    Font *f = calloc(1, sizeof *f);
    if (!f) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    memcpy(f->lf, G(p), 92);
    f->ct = font_ct(f->lf, &f->height, &f->ascent, &f->descent);
    if (!f->ct) { free(f); rt_log("[gdi] CreateFontIndirectW: CoreText cannot create the font"); rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    pthread_mutex_lock(&gmu);
    GObj *o; uint32_t h = gnew(G_FONT, &o);
    if (h) o->u.font = f;
    pthread_mutex_unlock(&gmu);
    if (!h) { CFRelease(f->ct); free(f); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); }
    return h;
}

/* ---------------- stock objects ---------------- */
static uint32_t stock_brush(uint32_t color, int null) {
    GObj *o; uint32_t h = gnew(G_BRUSH, &o);
    if (h) { o->stock = 1; o->u.brush.color = color; o->u.brush.null = null; }
    return h;
}
static void gdi_init(void) {
    pthread_mutex_lock(&gmu);
    stock[0] = stock_brush(0xFFFFFF, 0);   /* WHITE_BRUSH */
    stock[1] = stock_brush(0xC0C0C0, 0);   /* LTGRAY_BRUSH */
    stock[2] = stock_brush(0x808080, 0);   /* GRAY_BRUSH */
    stock[3] = stock_brush(0x404040, 0);   /* DKGRAY_BRUSH */
    stock[4] = stock_brush(0x000000, 0);   /* BLACK_BRUSH */
    stock[5] = stock_brush(0, 1);          /* NULL_BRUSH */
    GObj *o;
    for (int i = 6; i <= 8; i++) { stock[i] = gnew(G_PEN, &o); if (stock[i]) o->stock = 1; }   /* WHITE_PEN, BLACK_PEN, NULL_PEN */
    static const int fonts[] = { 10, 11, 12, 13, 14, 16, 17 };   /* OEM_FIXED .. DEFAULT_GUI_FONT */
    for (size_t i = 0; i < sizeof fonts / sizeof *fonts; i++) {
        Font *f = calloc(1, sizeof *f);
        if (!f) rt_fatal("out of host memory for the stock fonts");
        int32_t hgt = fonts[i] == 17 ? -11 : -13;
        f->lf[0] = (uint16_t)hgt; f->lf[1] = (uint16_t)((uint32_t)hgt >> 16); f->lf[8] = 400;
        const char *face = (fonts[i] == 10 || fonts[i] == 11 || fonts[i] == 16) ? "Courier" : "Tahoma";
        for (int k = 0; face[k]; k++) f->lf[14 + k] = (uint16_t)face[k];
        f->ct = font_ct(f->lf, &f->height, &f->ascent, &f->descent);
        if (!f->ct) rt_fatal("CoreText cannot create the stock font %s", face);
        uint32_t h = gnew(G_FONT, &o);
        if (!h) rt_fatal("no GDI handles left for the stock fonts");
        o->stock = 1; o->u.font = f;
        stock[fonts[i]] = h;
    }
    stock[15] = gnew(G_PEN, &o); if (stock[15]) o->stock = 1;   /* DEFAULT_PALETTE: kept as an inert stock object */
    stock[18] = stock_brush(0xFFFFFF, 0);  /* DC_BRUSH */
    stock[19] = gnew(G_PEN, &o); if (stock[19]) o->stock = 1;    /* DC_PEN */
    /* the default bitmap of a memory DC: 1x1 */
    Bmp *b = calloc(1, sizeof *b);
    if (!b) rt_fatal("out of host memory for the stock bitmap");
    b->w = b->h = 1; b->bpp = 32; b->top_down = 1; b->stride = 4; b->host = calloc(1, 4);
    uint32_t hb = gnew(G_BITMAP, &o);
    if (!hb || !b->host) rt_fatal("cannot create the stock bitmap");
    o->stock = 1; o->u.bmp = b;
    stock[9] = hb;   /* index 9 is unused by Windows stock objects; kept here for DEFAULT_BITMAP */
    pthread_mutex_unlock(&gmu);
}
#define GINIT() pthread_once(&ginit, gdi_init)
STDCALL(gdi32, GetStockObject, 1) {
    GINIT();
    uint32_t i = ARG(0);
    if (i >= 20 || i == 9 || !stock[i]) return 0;
    return stock[i];
}

/* ---------------- bitmaps ---------------- */
static uint8_t *bmp_row(Bmp *b, int32_t y) {
    uint8_t *base = b->host ? b->host : (uint8_t *)G(b->gbits);
    int32_t r = b->top_down ? y : b->h - 1 - y;
    return base + (size_t)r * b->stride;
}
static uint32_t ch5to8(uint32_t v, uint32_t mask) {
    if (!mask) return 0;
    int shift = __builtin_ctz(mask); uint32_t m = mask >> shift; uint32_t x = (v & mask) >> shift;
    return m ? x * 255u / m : 0;
}
static uint32_t bmp_get(Bmp *b, int32_t x, int32_t y) {   /* 0x00RRGGBB */
    uint8_t *r = bmp_row(b, y);
    switch (b->bpp) {
    case 32: { uint32_t v; memcpy(&v, r + 4 * x, 4);
               if (b->bitfields) return ch5to8(v, b->masks[0]) << 16 | ch5to8(v, b->masks[1]) << 8 | ch5to8(v, b->masks[2]);
               return v & 0xFFFFFF; }
    case 24: return (uint32_t)r[3 * x] | (uint32_t)r[3 * x + 1] << 8 | (uint32_t)r[3 * x + 2] << 16;
    case 16: { uint16_t v; memcpy(&v, r + 2 * x, 2);
               uint32_t m0 = b->bitfields ? b->masks[0] : 0x7C00, m1 = b->bitfields ? b->masks[1] : 0x03E0, m2 = b->bitfields ? b->masks[2] : 0x001F;
               return ch5to8(v, m0) << 16 | ch5to8(v, m1) << 8 | ch5to8(v, m2); }
    case 8: return b->pal[r[x]];
    case 4: return b->pal[(r[x / 2] >> (x & 1 ? 0 : 4)) & 15];
    case 1: return b->pal[(r[x / 8] >> (7 - (x & 7))) & 1];
    default: return 0;
    }
}
static uint32_t pal_nearest(const Bmp *b, uint32_t rgb) {
    uint32_t best = 0, bd = 0xFFFFFFFFu;
    for (int i = 0; i < b->npal; i++) {
        int dr = (int)((b->pal[i] >> 16) & 255) - (int)((rgb >> 16) & 255), dg = (int)((b->pal[i] >> 8) & 255) - (int)((rgb >> 8) & 255), db = (int)(b->pal[i] & 255) - (int)(rgb & 255);
        uint32_t d = (uint32_t)(dr * dr + dg * dg + db * db);
        if (d < bd) { bd = d; best = (uint32_t)i; }
    }
    return best;
}
static uint32_t pack_mask(uint32_t v8, uint32_t mask) {
    if (!mask) return 0;
    int shift = __builtin_ctz(mask); uint32_t m = mask >> shift;
    return ((v8 * m + 127) / 255) << shift & mask;
}
static void bmp_set(Bmp *b, int32_t x, int32_t y, uint32_t rgb) {
    uint8_t *r = bmp_row(b, y);
    uint32_t R = (rgb >> 16) & 255, Gc = (rgb >> 8) & 255, B = rgb & 255;
    switch (b->bpp) {
    case 32: { uint32_t v = b->bitfields ? pack_mask(R, b->masks[0]) | pack_mask(Gc, b->masks[1]) | pack_mask(B, b->masks[2]) : rgb & 0xFFFFFF; memcpy(r + 4 * x, &v, 4); break; }
    case 24: r[3 * x] = (uint8_t)B; r[3 * x + 1] = (uint8_t)Gc; r[3 * x + 2] = (uint8_t)R; break;
    case 16: { uint32_t m0 = b->bitfields ? b->masks[0] : 0x7C00, m1 = b->bitfields ? b->masks[1] : 0x03E0, m2 = b->bitfields ? b->masks[2] : 0x001F;
               uint16_t v = (uint16_t)(pack_mask(R, m0) | pack_mask(Gc, m1) | pack_mask(B, m2)); memcpy(r + 2 * x, &v, 2); break; }
    case 8: r[x] = (uint8_t)pal_nearest(b, rgb); break;
    case 4: { uint8_t i = (uint8_t)pal_nearest(b, rgb); r[x / 2] = (uint8_t)(x & 1 ? (r[x / 2] & 0xF0) | i : (r[x / 2] & 0x0F) | i << 4); break; }
    case 1: { uint8_t i = (uint8_t)pal_nearest(b, rgb); uint8_t m = (uint8_t)(0x80 >> (x & 7)); r[x / 8] = (uint8_t)(i ? r[x / 8] | m : r[x / 8] & ~m); break; }
    default: break;
    }
}
static void bmp_free(Bmp *b) {
    if (!b) return;
    free(b->host);
    if (b->gbits) rt_vm_release(b->gbits);
    free(b);
}
static Bmp *ddb_new(int32_t w, int32_t h) {
    if (w <= 0 || h <= 0 || w > 16384 || h > 16384) return NULL;
    Bmp *b = calloc(1, sizeof *b);
    if (!b) return NULL;
    b->w = w; b->h = h; b->bpp = 32; b->top_down = 1; b->stride = (uint32_t)w * 4;
    b->host = calloc((size_t)h, b->stride);
    if (!b->host) { free(b); return NULL; }
    return b;
}
static uint32_t bmp_handle(Bmp *b) {
    pthread_mutex_lock(&gmu);
    GObj *o; uint32_t h = gnew(G_BITMAP, &o);
    if (h) o->u.bmp = b;
    pthread_mutex_unlock(&gmu);
    if (!h) { bmp_free(b); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); }
    return h;
}
/* Parse a BITMAPINFO (header + masks + color table) into b. Returns the header size or 0. */
static uint32_t parse_info(const uint8_t *bi, size_t avail, Bmp *b) {
    if (avail < 40) return 0;
    uint32_t hs; memcpy(&hs, bi, 4);
    int32_t w, h; uint16_t bpp; uint32_t comp, clr;
    memcpy(&w, bi + 4, 4); memcpy(&h, bi + 8, 4); memcpy(&bpp, bi + 14, 2); memcpy(&comp, bi + 16, 4); memcpy(&clr, bi + 32, 4);
    if (hs < 40 || hs > avail || w <= 0 || h == 0 || w > 16384 || h > 16384 || h < -16384) return 0;
    if (bpp != 1 && bpp != 4 && bpp != 8 && bpp != 16 && bpp != 24 && bpp != 32) return 0;
    if (comp != 0 && comp != 3) return 0;   /* BI_RGB, BI_BITFIELDS */
    b->w = w; b->h = h < 0 ? -h : h; b->top_down = h < 0; b->bpp = bpp;
    b->stride = (((uint32_t)w * bpp + 31) / 32) * 4;
    size_t off = hs;
    if (comp == 3) {
        if (hs >= 52) { memcpy(b->masks, bi + 40, 12); }
        else { if (avail < off + 12) return 0; memcpy(b->masks, bi + off, 12); off += 12; }
        b->bitfields = 1;
    }
    if (bpp <= 8) {
        uint32_t n = clr ? clr : 1u << bpp;
        if (n > 256 || avail < off + 4 * n) return 0;
        for (uint32_t i = 0; i < n; i++) { const uint8_t *q = bi + off + 4 * i; b->pal[i] = (uint32_t)q[2] << 16 | (uint32_t)q[1] << 8 | q[0]; }
        b->npal = (int)n; off += 4 * n;
    }
    return (uint32_t)off;
}
static Bmp *dib_alloc(Bmp *proto) {
    Bmp *b = malloc(sizeof *b);
    if (!b) return NULL;
    *b = *proto; b->dib = 1; b->host = NULL;
    uint64_t sz = (uint64_t)b->stride * (uint64_t)b->h;
    if (sz == 0 || sz > 0x10000000u) { free(b); return NULL; }
    b->gsize = (uint32_t)sz;
    b->gbits = rt_vm_reserve(0, b->gsize, 0);
    if (!b->gbits || !rt_vm_commit(b->gbits, b->gsize, 0x04)) { if (b->gbits) rt_vm_release(b->gbits); free(b); return NULL; }
    memset(G(b->gbits), 0, b->gsize);
    return b;
}
/* CreateDIBSection(hdc, BITMAPINFO*, usage, void **bits, section, offset) */
STDCALL(gdi32, CreateDIBSection, 6) {
    GINIT();
    uint32_t bi = ARG(1), usage = ARG(2), pbits = ARG(3), section = ARG(4);
    if (pbits) wr32(pbits, 0);
    if (section) { rt_log("[gdi] CreateDIBSection over a file mapping is not supported"); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    if (usage != 0) { rt_log("[gdi] CreateDIBSection with DIB_PAL_COLORS is not supported"); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    Bmp proto = {0};
    if (!bi || !parse_info(G(bi), 40 + 12 + 1024, &proto)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    Bmp *b = dib_alloc(&proto);
    if (!b) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    uint32_t h = bmp_handle(b);
    if (h && pbits) wr32(pbits, b->gbits);
    return h;
}
/* CreateCompatibleBitmap(hdc, w, h) */
STDCALL(gdi32, CreateCompatibleBitmap, 3) {
    GINIT();
    int32_t w = (int32_t)ARG(1), h = (int32_t)ARG(2);
    if (w == 0 || h == 0) { pthread_mutex_lock(&gmu); uint32_t s = stock[9]; pthread_mutex_unlock(&gmu); return s; }
    Bmp *b = ddb_new(w, h);
    if (!b) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    return bmp_handle(b);
}
/* a BMP file in memory -> a bitmap; dib_section keeps the file's format */
uint32_t gdi_bitmap_from_bmp(const uint8_t *d, size_t n, int dib_section) {
    GINIT();
    if (n < 14 + 40 || d[0] != 'B' || d[1] != 'M') return 0;
    uint32_t bits_off; memcpy(&bits_off, d + 10, 4);
    Bmp src = {0};
    if (!parse_info(d + 14, n - 14, &src)) return 0;
    if ((uint64_t)bits_off + (uint64_t)src.stride * (uint64_t)src.h > n) return 0;
    src.host = (uint8_t *)(d + bits_off);   /* read-only view for the conversion below */
    Bmp *b;
    if (dib_section) {
        b = dib_alloc(&src);
        if (!b) return 0;
        memcpy(G(b->gbits), d + bits_off, (size_t)src.stride * (size_t)src.h);
    } else {
        b = ddb_new(src.w, src.h);
        if (!b) return 0;
        for (int32_t y = 0; y < src.h; y++) for (int32_t x = 0; x < src.w; x++) bmp_set(b, x, y, bmp_get(&src, x, y));
    }
    return bmp_handle(b);
}

/* ---------------- device contexts ---------------- */
typedef struct { uint32_t hwnd; Bmp *surf; int dirty, invalid, shown, painting; } WinSurf;
static WinSurf wsurf[256];
static WinSurf *wsurf_for(uint32_t hwnd, int create) {   /* gmu held */
    WinSurf *free_slot = NULL;
    for (int i = 0; i < 256; i++) { if (wsurf[i].hwnd == hwnd) return &wsurf[i]; if (!wsurf[i].hwnd && !free_slot) free_slot = &wsurf[i]; }
    if (!create || !free_slot) return NULL;
    memset(free_slot, 0, sizeof *free_slot); free_slot->hwnd = hwnd;
    return free_slot;
}
/* the window's surface at its current client size (contents kept at the top-left) */
static Bmp *window_surface(uint32_t hwnd) {   /* gmu held */
    uint32_t top = hwnd; int32_t ox = 0, oy = 0;
    while (win_parent(top)) { int32_t x, y, cw, ch; win_child_rect(top, &x, &y, &cw, &ch); ox += x; oy += y; top = win_parent(top); }
    (void)ox; (void)oy;
    WinSurf *s = wsurf_for(top, 1);
    if (!s) return NULL;
    int cw, ch;
    if (!win_client_size(top, &cw, &ch)) return NULL;
    if (!s->surf || s->surf->w != cw || s->surf->h != ch) {
        Bmp *n = ddb_new(cw, ch);
        if (!n) return NULL;
        if (s->surf) {
            for (int32_t y = 0; y < ch && y < s->surf->h; y++) memcpy(bmp_row(n, y), bmp_row(s->surf, y), 4u * (uint32_t)(cw < s->surf->w ? cw : s->surf->w));
            bmp_free(s->surf);
        }
        s->surf = n;
    }
    return s->surf;
}
/* origin of window h's client area inside its top-level window's client area */
static void window_offset(uint32_t h, int32_t *ox, int32_t *oy) {
    *ox = *oy = 0;
    for (int d = 0; d < 32 && win_parent(h); d++) { int32_t x, y, cw, ch; win_child_rect(h, &x, &y, &cw, &ch); *ox += x; *oy += y; h = win_parent(h); }
}
static uint32_t top_window(uint32_t h) { for (int d = 0; d < 32 && win_parent(h); d++) h = win_parent(h); return h; }
static void present_window(uint32_t hwnd) {   /* gmu held */
    WinSurf *s = wsurf_for(top_window(hwnd), 0);
    if (!s || !s->surf || !s->dirty) return;
    s->dirty = 0; s->shown = 1;
    void *ns = win_native(hwnd);
    if (ns) cocoa_window_set_gdi_image(ns, s->surf->host, s->surf->w, s->surf->h);
}
static uint32_t dc_new(int kind, uint32_t hwnd) {
    GINIT();
    DC *d = calloc(1, sizeof *d);
    if (!d) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    d->kind = kind; d->hwnd = hwnd;
    pthread_mutex_lock(&gmu);
    d->bitmap = d->default_bitmap = stock[9]; d->font = stock[13]; d->brush = stock[0]; d->pen = stock[7];   /* SYSTEM_FONT, WHITE_BRUSH, BLACK_PEN */
    d->text_color = 0; d->bk_color = 0xFFFFFF; d->bk_mode = 2; d->stretch_mode = 1;   /* OPAQUE, BLACKONWHITE */
    GObj *o; uint32_t h = gnew(G_DC, &o);
    if (h) o->u.dc = d;
    pthread_mutex_unlock(&gmu);
    if (!h) { free(d); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); }
    return h;
}
/* the drawing target of a DC and its origin offset; NULL for the screen DC */
static Bmp *dc_target(DC *d, int32_t *ox, int32_t *oy) {   /* gmu held */
    *ox = *oy = 0;
    if (d->kind == 0) { GObj *b = gget(d->bitmap, G_BITMAP); return b ? b->u.bmp : NULL; }
    if (d->kind == 1) { window_offset(d->hwnd, ox, oy); return window_surface(d->hwnd); }
    return NULL;
}
static void dc_drawn(DC *d) {   /* gmu held */
    if (d->kind != 1) return;
    WinSurf *s = wsurf_for(top_window(d->hwnd), 0);
    if (s) s->dirty = 1;
}
STDCALL(gdi32, CreateCompatibleDC, 1) { return dc_new(0, 0); }
/* CreateDCA(driver, device, output, devmode): the display */
STDCALL(gdi32, CreateDCA, 4) {
    char *drv = gstrdup_host(ARG(0));
    int ok = drv && !strcasecmp(drv, "DISPLAY");
    if (!ok) rt_log("[gdi] CreateDCA(\"%s\"): only the DISPLAY driver exists", drv ? drv : "(null)");
    free(drv);
    if (!ok) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    return dc_new(2, 0);
}
static int dc_free(uint32_t h) {
    pthread_mutex_lock(&gmu);
    GObj *o = gget(h, G_DC);
    if (!o) { pthread_mutex_unlock(&gmu); return 0; }
    free(o->u.dc); o->type = G_FREE;
    pthread_mutex_unlock(&gmu);
    return 1;
}
STDCALL(gdi32, DeleteDC, 1) { if (!dc_free(ARG(0))) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; } return 1; }
/* GetDC(hwnd): NULL = the screen */
STDCALL(user32, GetDC, 1) {
    uint32_t h = ARG(0);
    if (h && !win_exists(h)) { rt_set_last_error(1400); return 0; }
    return dc_new(h ? 1 : 2, h);
}
STDCALL(user32, ReleaseDC, 2) {
    uint32_t hdc = ARG(1);
    pthread_mutex_lock(&gmu);
    GObj *o = gget(hdc, G_DC);
    if (o && o->u.dc->kind == 1) present_window(o->u.dc->hwnd);
    pthread_mutex_unlock(&gmu);
    return (uint32_t)dc_free(hdc);
}
/* PAINTSTRUCT: hdc +0, fErase +4, rcPaint +8, fRestore +24, fIncUpdate +28, rgbReserved +32 (64 bytes) */
uint32_t user32_begin_paint(CPU *c, uint32_t hwnd, uint32_t ps) {
    if (!win_exists(hwnd)) { rt_set_last_error(1400); return 0; }
    uint32_t hdc = dc_new(1, hwnd);
    if (!hdc) return 0;
    int cw = 0, ch = 0; win_client_size(hwnd, &cw, &ch);
    pthread_mutex_lock(&gmu);
    WinSurf *s = wsurf_for(top_window(hwnd), 1);
    int erase = s ? s->invalid : 1;
    if (s) { s->invalid = 0; s->painting++; }
    pthread_mutex_unlock(&gmu);
    memset(G(ps), 0, 64);
    wr32(ps, hdc);
    wr32(ps + 16, (uint32_t)cw); wr32(ps + 20, (uint32_t)ch);
    if (erase) wr32(ps + 4, win_send(c, hwnd, WM_ERASEBKGND, hdc, 0) ? 0 : 1);
    return hdc;
}
void user32_end_paint(uint32_t hwnd) {
    pthread_mutex_lock(&gmu);
    WinSurf *s = wsurf_for(top_window(hwnd), 0);
    if (s && s->painting) s->painting--;
    present_window(hwnd);
    pthread_mutex_unlock(&gmu);
}
STDCALL(user32, BeginPaint, 2) { return user32_begin_paint(c, ARG(0), ARG(1)); }
STDCALL(user32, EndPaint, 2) {
    user32_end_paint(ARG(0));
    dc_free(rd32(ARG(1)));
    return 1;
}
void gdi_window_destroyed(uint32_t hwnd) {
    pthread_mutex_lock(&gmu);
    WinSurf *s = wsurf_for(hwnd, 0);
    if (s) { bmp_free(s->surf); memset(s, 0, sizeof *s); }
    pthread_mutex_unlock(&gmu);
}
int gdi_window_needs_paint(uint32_t hwnd) {
    pthread_mutex_lock(&gmu);
    WinSurf *s = wsurf_for(top_window(hwnd), 0);
    int r = s ? s->invalid : 0;
    pthread_mutex_unlock(&gmu);
    return r;
}
void gdi_window_invalidate(uint32_t hwnd) {
    pthread_mutex_lock(&gmu);
    WinSurf *s = wsurf_for(top_window(hwnd), 1);
    if (s) s->invalid = 1;
    pthread_mutex_unlock(&gmu);
}
void gdi_window_detach(uint32_t hwnd) {
    pthread_mutex_lock(&gmu);
    WinSurf *s = wsurf_for(top_window(hwnd), 0);
    int shown = s && s->shown;
    if (s) s->shown = 0;
    pthread_mutex_unlock(&gmu);
    void *ns = shown ? win_native(hwnd) : NULL;
    if (ns) cocoa_window_set_gdi_image(ns, NULL, 0, 0);
}

/* SelectObject(hdc, obj) -> previous object of that type */
STDCALL(gdi32, SelectObject, 2) {
    GINIT();
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC), *o = gget(ARG(1), 0);
    uint32_t prev = 0;
    if (d && o) {
        DC *dc = d->u.dc;
        switch (o->type) {
        case G_BITMAP:
            if (dc->kind != 0) break;   /* only memory DCs select bitmaps */
            prev = dc->bitmap; dc->bitmap = ARG(1); break;
        case G_FONT: prev = dc->font; dc->font = ARG(1); break;
        case G_BRUSH: prev = dc->brush; dc->brush = ARG(1); break;
        case G_PEN: prev = dc->pen; dc->pen = ARG(1); break;
        default: break;
        }
    }
    pthread_mutex_unlock(&gmu);
    if (!prev) rt_set_last_error(ERROR_INVALID_HANDLE);
    return prev;
}
/* DeleteObject(obj): stock objects stay */
STDCALL(gdi32, DeleteObject, 1) {
    pthread_mutex_lock(&gmu);
    GObj *o = gget(ARG(0), 0);
    if (!o || o->type == G_DC) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (o->stock) { pthread_mutex_unlock(&gmu); return 1; }
    if (o->type == G_BITMAP) bmp_free(o->u.bmp);
    if (o->type == G_FONT) { if (o->u.font->ct) CFRelease(o->u.font->ct); free(o->u.font); }
    o->type = G_FREE;
    pthread_mutex_unlock(&gmu);
    return 1;
}
#define COLORREF_RGB(cr) (((cr) & 0xFF) << 16 | ((cr) & 0xFF00) | (((cr) >> 16) & 0xFF))   /* 0x00BBGGRR -> 0x00RRGGBB */
static uint32_t dc_set(uint32_t hdc, int what, uint32_t v) {
    pthread_mutex_lock(&gmu);
    GObj *d = gget(hdc, G_DC);
    uint32_t prev = 0xFFFFFFFFu;
    if (d) {
        DC *dc = d->u.dc;
        switch (what) {
        case 0: prev = dc->text_color; dc->text_color = v; break;
        case 1: prev = dc->bk_color; dc->bk_color = v; break;
        case 2: prev = (uint32_t)dc->bk_mode; dc->bk_mode = (int)v; break;
        default: prev = (uint32_t)dc->stretch_mode; dc->stretch_mode = (int)v; break;
        }
    }
    pthread_mutex_unlock(&gmu);
    return prev;
}
STDCALL(gdi32, SetTextColor, 2) { uint32_t r = dc_set(ARG(0), 0, ARG(1)); if (r == 0xFFFFFFFFu) rt_set_last_error(ERROR_INVALID_HANDLE); return r; }
STDCALL(gdi32, SetBkColor, 2) { uint32_t r = dc_set(ARG(0), 1, ARG(1)); if (r == 0xFFFFFFFFu) rt_set_last_error(ERROR_INVALID_HANDLE); return r; }
STDCALL(gdi32, SetBkMode, 2) {
    if (ARG(1) != 1 && ARG(1) != 2) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t r = dc_set(ARG(0), 2, ARG(1));
    if (r == 0xFFFFFFFFu) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return r;
}
STDCALL(gdi32, SetStretchBltMode, 2) {
    if (ARG(1) < 1 || ARG(1) > 4) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t r = dc_set(ARG(0), 3, ARG(1));
    if (r == 0xFFFFFFFFu) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return r;
}

/* GetDeviceCaps(hdc, index) */
STDCALL(gdi32, GetDeviceCaps, 2) {
    int32_t r[4]; display_primary_rect(r);
    uint32_t bpp = 32;
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC);
    if (d && d->u.dc->kind == 0) { GObj *b = gget(d->u.dc->bitmap, G_BITMAP); if (b) bpp = (uint32_t)b->u.bmp->bpp; }
    pthread_mutex_unlock(&gmu);
    if (!d) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    switch (ARG(1)) {
    case 0: return 0x400;                         /* DRIVERVERSION */
    case 2: return 1;                             /* TECHNOLOGY: DT_RASDISPLAY */
    case 4: return (uint32_t)((r[2] - r[0]) * 254 / 960);   /* HORZSIZE mm at 96 dpi */
    case 6: return (uint32_t)((r[3] - r[1]) * 254 / 960);   /* VERTSIZE */
    case 8: case 118: return (uint32_t)(r[2] - r[0]);       /* HORZRES, DESKTOPHORZRES */
    case 10: case 117: return (uint32_t)(r[3] - r[1]);      /* VERTRES, DESKTOPVERTRES */
    case 12: return bpp;                          /* BITSPIXEL */
    case 14: return 1;                            /* PLANES */
    case 24: return 0xFFFFFFFFu;                  /* NUMCOLORS: more than 256 */
    case 38: return 0x7E99;                       /* RASTERCAPS: BITBLT, BITMAP64, DI_BITMAP, DIBTODEV, STRETCHBLT ... */
    case 88: case 90: return 96;                  /* LOGPIXELSX/Y */
    case 104: return 0;                           /* SIZEPALETTE */
    case 116: return (uint32_t)lround(rt_headless ? 60 : cocoa_refresh_hz());   /* VREFRESH */
    default: return 0;
    }
}

/* ---------------- blits ---------------- */
static int blit(DC *dd, int32_t dx, int32_t dy, int32_t dw, int32_t dh, DC *sd, uint32_t sbmp, int32_t sx, int32_t sy, int32_t sw, int32_t sh, uint32_t rop) {   /* gmu held */
    int32_t dox, doy, sox = 0, soy = 0;
    Bmp *dst = dc_target(dd, &dox, &doy);
    Bmp *src = NULL;
    if (sbmp) { GObj *o = gget(sbmp, G_BITMAP); src = o ? o->u.bmp : NULL; }
    else if (sd) src = dc_target(sd, &sox, &soy);
    if (!dst || (rop != 0x00000042u && rop != 0x00FF0062u && !src)) {   /* BLACKNESS, WHITENESS need no source */
        rt_log("[gdi] blit to or from the screen DC is not supported");
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
    if (rop != 0x00CC0020u && rop != 0x00000042u && rop != 0x00FF0062u) {   /* SRCCOPY, BLACKNESS, WHITENESS */
        rt_log("[gdi] raster operation 0x%08x is not supported", rop);
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
    if (dw == 0 || dh == 0) return 1;
    int flipx = (dw < 0) != (sw < 0), flipy = (dh < 0) != (sh < 0);
    if (dw < 0) { dx += dw; dw = -dw; }
    if (dh < 0) { dy += dh; dh = -dh; }
    if (sw < 0) { sx += sw; sw = -sw; }
    if (sh < 0) { sy += sh; sh = -sh; }
    for (int32_t y = 0; y < dh; y++) {
        int32_t ty = dy + doy + y;
        if (ty < 0 || ty >= dst->h) continue;
        int32_t fy = flipy ? dh - 1 - y : y;
        int32_t syy = sy + soy + (int32_t)((int64_t)fy * sh / dh);
        for (int32_t x = 0; x < dw; x++) {
            int32_t tx = dx + dox + x;
            if (tx < 0 || tx >= dst->w) continue;
            uint32_t v;
            if (rop == 0x00000042u) v = 0;
            else if (rop == 0x00FF0062u) v = 0xFFFFFF;
            else {
                int32_t fx = flipx ? dw - 1 - x : x;
                int32_t sxx = sx + sox + (int32_t)((int64_t)fx * sw / dw);
                if (sxx < 0 || sxx >= src->w || syy < 0 || syy >= src->h) continue;
                v = bmp_get(src, sxx, syy);
            }
            bmp_set(dst, tx, ty, v);
        }
    }
    dc_drawn(dd);
    return 1;
}
/* BitBlt(dst, x, y, w, h, src, sx, sy, rop) */
STDCALL(gdi32, BitBlt, 9) {
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC), *s = ARG(5) ? gget(ARG(5), G_DC) : NULL;
    int r = 0;
    if (!d || (ARG(5) && !s)) rt_set_last_error(ERROR_INVALID_HANDLE);
    else r = blit(d->u.dc, (int32_t)ARG(1), (int32_t)ARG(2), (int32_t)ARG(3), (int32_t)ARG(4), s ? s->u.dc : NULL, 0,
                  (int32_t)ARG(6), (int32_t)ARG(7), (int32_t)ARG(3), (int32_t)ARG(4), ARG(8));
    pthread_mutex_unlock(&gmu);
    return (uint32_t)r;
}
/* StretchBlt(dst, x, y, w, h, src, sx, sy, sw, sh, rop): nearest-neighbour sampling (every stretch mode) */
STDCALL(gdi32, StretchBlt, 11) {
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC), *s = ARG(5) ? gget(ARG(5), G_DC) : NULL;
    int r = 0;
    if (!d || (ARG(5) && !s)) rt_set_last_error(ERROR_INVALID_HANDLE);
    else r = blit(d->u.dc, (int32_t)ARG(1), (int32_t)ARG(2), (int32_t)ARG(3), (int32_t)ARG(4), s ? s->u.dc : NULL, 0,
                  (int32_t)ARG(6), (int32_t)ARG(7), (int32_t)ARG(8), (int32_t)ARG(9), ARG(10));
    pthread_mutex_unlock(&gmu);
    return (uint32_t)r;
}
/* DrawStateW(hdc, brush, callback, lData, wData, x, y, cx, cy, flags): DST_BITMAP with DSS_NORMAL */
STDCALL(user32, DrawStateW, 10) {
    uint32_t fl = ARG(9);
    if ((fl & 0xF) != 4 || (fl & 0x7FF0) != 0) {
        rt_log("[user32] DrawStateW(flags 0x%x): only DST_BITMAP with DSS_NORMAL is supported", fl);
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC), *b = gget(ARG(3), G_BITMAP);
    int r = 0;
    if (!d || !b) rt_set_last_error(ERROR_INVALID_HANDLE);
    else {
        int32_t cx = (int32_t)ARG(7), cy = (int32_t)ARG(8);
        if (!cx) cx = b->u.bmp->w;
        if (!cy) cy = b->u.bmp->h;
        r = blit(d->u.dc, (int32_t)ARG(5), (int32_t)ARG(6), cx, cy, NULL, ARG(3), 0, 0, cx, cy, 0x00CC0020u);
    }
    pthread_mutex_unlock(&gmu);
    return (uint32_t)r;
}
STDCALL(gdi32, GetPixel, 3) {
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC);
    uint32_t r = 0xFFFFFFFFu;   /* CLR_INVALID */
    if (d) {
        int32_t ox, oy; Bmp *t = dc_target(d->u.dc, &ox, &oy);
        int32_t x = (int32_t)ARG(1) + ox, y = (int32_t)ARG(2) + oy;
        if (t && x >= 0 && y >= 0 && x < t->w && y < t->h) { uint32_t v = bmp_get(t, x, y); r = COLORREF_RGB(v); }
        else if (!t) rt_set_last_error(ERROR_NOT_SUPPORTED);
    }
    pthread_mutex_unlock(&gmu);
    return r;
}
STDCALL(gdi32, SetPixel, 4) {
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC);
    uint32_t r = 0xFFFFFFFFu;
    if (d) {
        int32_t ox, oy; Bmp *t = dc_target(d->u.dc, &ox, &oy);
        int32_t x = (int32_t)ARG(1) + ox, y = (int32_t)ARG(2) + oy;
        if (t && x >= 0 && y >= 0 && x < t->w && y < t->h) {
            bmp_set(t, x, y, COLORREF_RGB(ARG(3)));
            uint32_t v = bmp_get(t, x, y); r = COLORREF_RGB(v);
            dc_drawn(d->u.dc);
        } else if (!t) rt_set_last_error(ERROR_NOT_SUPPORTED);
    }
    pthread_mutex_unlock(&gmu);
    return r;
}

/* ---------------- object queries ---------------- */
/* GetObject(h, size, buf): BITMAP (24 bytes) or DIBSECTION (84), LOGFONT, LOGBRUSH; without a buffer, the size */
static uint32_t get_object(uint32_t h, uint32_t size, uint32_t buf, int wide) {
    pthread_mutex_lock(&gmu);
    GObj *o = gget(h, 0);
    uint32_t r = 0;
    if (!o) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (o->type == G_BITMAP) {
        Bmp *b = o->u.bmp;
        uint32_t need = b->dib && size >= 84 ? 84 : 24;
        if (!buf) r = b->dib ? 84 : 24;
        else if (size >= 24) {
            uint8_t t[84] = {0};
            int32_t v;
            v = b->w; memcpy(t + 4, &v, 4); v = b->h; memcpy(t + 8, &v, 4);
            uint32_t wb = b->dib ? b->stride : (uint32_t)b->w * 4; memcpy(t + 12, &wb, 4);
            uint16_t planes = 1, bpp = (uint16_t)b->bpp; memcpy(t + 16, &planes, 2); memcpy(t + 18, &bpp, 2);
            uint32_t bits = b->dib ? b->gbits : 0; memcpy(t + 20, &bits, 4);
            if (need == 84) {   /* DIBSECTION: dsBmih at +24, dsBitfields +64, dshSection +76, dsOffset +80 */
                uint32_t hs = 40; memcpy(t + 24, &hs, 4); v = b->w; memcpy(t + 28, &v, 4);
                v = b->top_down ? -b->h : b->h; memcpy(t + 32, &v, 4);
                memcpy(t + 36, &planes, 2); memcpy(t + 38, &bpp, 2);
                uint32_t comp = b->bitfields ? 3 : 0; memcpy(t + 40, &comp, 4);
                uint32_t img = b->gsize; memcpy(t + 44, &img, 4);
                uint32_t clr = (uint32_t)b->npal; memcpy(t + 56, &clr, 4);
                memcpy(t + 64, b->masks, 12);
            }
            memcpy(G(buf), t, need);
            r = need;
        }
    } else if (o->type == G_FONT) {
        uint32_t need = wide ? 92 : 60;
        if (!buf) r = need;
        else if (size >= need) {
            if (wide) memcpy(G(buf), o->u.font->lf, 92);
            else {
                memcpy(G(buf), o->u.font->lf, 28);
                for (int i = 0; i < 32; i++) { uint16_t ch = o->u.font->lf[14 + i]; wr8(buf + 28 + (uint32_t)i, (uint8_t)(ch < 0x100 ? ch : '?')); }
            }
            r = need;
        }
    } else if (o->type == G_BRUSH) {
        if (!buf) r = 12;
        else if (size >= 12) {
            wr32(buf, o->u.brush.null ? 1 : 0);   /* BS_SOLID 0, BS_NULL 1 */
            wr32(buf + 4, COLORREF_RGB(o->u.brush.color)); wr32(buf + 8, 0); r = 12;
        }
    }
    pthread_mutex_unlock(&gmu);
    if (!r) rt_set_last_error(ERROR_INVALID_PARAMETER);
    return r;
}
STDCALL(gdi32, GetObjectA, 3) { return get_object(ARG(0), ARG(1), ARG(2), 0); }
STDCALL(gdi32, GetObjectW, 3) { return get_object(ARG(0), ARG(1), ARG(2), 1); }
/* GetBitmapBits(hbm, cb, bits): rows WORD-aligned, top row first */
STDCALL(gdi32, GetBitmapBits, 3) {
    pthread_mutex_lock(&gmu);
    GObj *o = gget(ARG(0), G_BITMAP);
    uint32_t r = 0;
    if (o) {
        Bmp *b = o->u.bmp;
        uint32_t wb = (((uint32_t)b->w * (uint32_t)b->bpp + 15) / 16) * 2;
        uint64_t total = (uint64_t)wb * (uint64_t)b->h, want = ARG(1) < total ? ARG(1) : total;
        if (ARG(2)) {
            for (uint64_t off = 0; off < want; off += wb) {
                int32_t y = (int32_t)(off / wb);
                uint32_t n = (uint32_t)(want - off < wb ? want - off : wb);
                memcpy(G(ARG(2) + (uint32_t)off), bmp_row(b, y), n < b->stride ? n : b->stride);
            }
        }
        r = (uint32_t)want;
    } else rt_set_last_error(ERROR_INVALID_HANDLE);
    pthread_mutex_unlock(&gmu);
    return r;
}
/* GetDIBits(hdc, hbm, start, lines, bits, BITMAPINFO*, usage): rows in the requested 24/32-bit format,
 * or the bitmap's header when bits is NULL */
STDCALL(gdi32, GetDIBits, 7) {
    uint32_t start = ARG(2), lines = ARG(3), bits = ARG(4), bi = ARG(5);
    pthread_mutex_lock(&gmu);
    GObj *o = gget(ARG(1), G_BITMAP);
    if (!o || !bi) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    Bmp *b = o->u.bmp;
    if (!bits) {
        wr32(bi + 4, (uint32_t)b->w); wr32(bi + 8, (uint32_t)(b->top_down ? -b->h : b->h));
        wr16(bi + 12, 1); wr16(bi + 14, (uint16_t)b->bpp); wr32(bi + 16, 0);
        wr32(bi + 20, (((uint32_t)b->w * (uint32_t)b->bpp + 31) / 32) * 4 * (uint32_t)b->h);
        pthread_mutex_unlock(&gmu);
        return 1;
    }
    int32_t oh = (int32_t)rd32(bi + 8); uint16_t obpp = rd16(bi + 14);
    if (obpp != 24 && obpp != 32) { pthread_mutex_unlock(&gmu); rt_log("[gdi] GetDIBits to %u bpp is not supported", obpp); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    int td = oh < 0; uint32_t ostride = (((uint32_t)b->w * obpp + 31) / 32) * 4;
    uint32_t n = 0;
    for (uint32_t i = 0; i < lines && start + i < (uint32_t)b->h; i++, n++) {
        int32_t y = td ? (int32_t)(start + i) : b->h - 1 - (int32_t)(start + i);
        uint32_t row = bits + i * ostride;
        for (int32_t x = 0; x < b->w; x++) {
            uint32_t v = bmp_get(b, x, y);
            if (obpp == 32) wr32(row + 4u * (uint32_t)x, v);
            else { wr8(row + 3u * (uint32_t)x, (uint8_t)v); wr8(row + 3u * (uint32_t)x + 1, (uint8_t)(v >> 8)); wr8(row + 3u * (uint32_t)x + 2, (uint8_t)(v >> 16)); }
        }
    }
    pthread_mutex_unlock(&gmu);
    return n;
}

/* ---------------- text ---------------- */
static CTLineRef make_line(Font *f, const uint16_t *s, int n, uint32_t rgb) {
    CFStringRef str = CFStringCreateWithCharacters(NULL, s, n);
    if (!str) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat comp[4] = { ((rgb >> 16) & 255) / 255.0, ((rgb >> 8) & 255) / 255.0, (rgb & 255) / 255.0, 1 };
    CGColorRef col = cs ? CGColorCreate(cs, comp) : NULL;
    const void *k[] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
    const void *v[] = { f->ct, col };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, col ? 2 : 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef as = attrs ? CFAttributedStringCreate(NULL, str, attrs) : NULL;
    CTLineRef line = as ? CTLineCreateWithAttributedString(as) : NULL;
    if (as) CFRelease(as);
    if (attrs) CFRelease(attrs);
    if (col) CGColorRelease(col);
    if (cs) CGColorSpaceRelease(cs);
    CFRelease(str);
    return line;
}
/* GetTextExtentPoint32W(hdc, str, n, SIZE*) */
STDCALL(gdi32, GetTextExtentPoint32W, 4) {
    int32_t n = (int32_t)ARG(2);
    if (n < 0 || !ARG(3)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC);
    GObj *fo = d ? gget(d->u.dc->font, G_FONT) : NULL;
    if (!fo) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    Font *f = fo->u.font;
    double w = 0;
    if (n) {
        CTLineRef line = make_line(f, (const uint16_t *)G(ARG(1)), n, 0);
        if (!line) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        CFRelease(line);
    }
    wr32(ARG(3), (uint32_t)lround(ceil(w))); wr32(ARG(3) + 4, (uint32_t)f->height);
    pthread_mutex_unlock(&gmu);
    return 1;
}
/* TextOutW(hdc, x, y, str, n): TA_TOP | TA_LEFT; OPAQUE mode fills the text box with the background colour */
STDCALL(gdi32, TextOutW, 5) {
    int32_t x = (int32_t)ARG(1), y = (int32_t)ARG(2), n = (int32_t)ARG(4);
    if (n < 0) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    pthread_mutex_lock(&gmu);
    GObj *d = gget(ARG(0), G_DC);
    GObj *fo = d ? gget(d->u.dc->font, G_FONT) : NULL;
    if (!fo) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    DC *dc = d->u.dc; Font *f = fo->u.font;
    int32_t ox, oy; Bmp *t = dc_target(dc, &ox, &oy);
    if (!t) { pthread_mutex_unlock(&gmu); rt_log("[gdi] TextOutW to the screen DC is not supported"); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    if (!n) { pthread_mutex_unlock(&gmu); return 1; }
    CTLineRef line = make_line(f, (const uint16_t *)G(ARG(3)), n, COLORREF_RGB(dc->text_color));
    if (!line) { pthread_mutex_unlock(&gmu); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    int32_t tw = (int32_t)ceil(CTLineGetTypographicBounds(line, NULL, NULL, NULL)), th = f->height;
    if (tw <= 0 || th <= 0) { CFRelease(line); pthread_mutex_unlock(&gmu); return 1; }
    /* render the line into a 32-bit buffer that holds the destination pixels, then write it back */
    uint8_t *buf = calloc((size_t)tw * (size_t)th, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef cg = buf && cs ? CGBitmapContextCreate(buf, (size_t)tw, (size_t)th, 8, (size_t)tw * 4, cs,
                                                        kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst) : NULL;
    if (!cg) {
        if (cs) CGColorSpaceRelease(cs);
        free(buf); CFRelease(line); pthread_mutex_unlock(&gmu);
        rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0;
    }
    uint32_t bk = COLORREF_RGB(dc->bk_color);
    for (int32_t yy = 0; yy < th; yy++) for (int32_t xx = 0; xx < tw; xx++) {   /* CG rows are bottom-up in memory here: row 0 = top */
        int32_t px = x + ox + xx, py = y + oy + yy;
        uint32_t v = dc->bk_mode == 2 ? bk : (px >= 0 && py >= 0 && px < t->w && py < t->h ? bmp_get(t, px, py) : 0);
        memcpy(buf + ((size_t)yy * (size_t)tw + (size_t)xx) * 4, &v, 4);
    }
    CGContextSetShouldSmoothFonts(cg, false);
    CGContextSetTextPosition(cg, 0, f->descent);
    CTLineDraw(line, cg);
    CGContextFlush(cg);
    for (int32_t yy = 0; yy < th; yy++) for (int32_t xx = 0; xx < tw; xx++) {
        int32_t px = x + ox + xx, py = y + oy + yy;
        if (px < 0 || py < 0 || px >= t->w || py >= t->h) continue;
        uint32_t v; memcpy(&v, buf + ((size_t)yy * (size_t)tw + (size_t)xx) * 4, 4);
        bmp_set(t, px, py, v & 0xFFFFFF);
    }
    CGContextRelease(cg); CGColorSpaceRelease(cs); free(buf); CFRelease(line);
    dc_drawn(dc);
    pthread_mutex_unlock(&gmu);
    return 1;
}

/* brushes for WM_ERASEBKGND: a class brush is a brush handle or a system colour index + 1 */
static uint32_t sys_color(uint32_t i) {
    static const uint32_t cols[31] = { 0xC8C8C8, 0x000000, 0x99B4D1, 0xBFCDDB, 0xF0F0F0, 0xFFFFFF, 0x646464, 0x000000, 0x000000, 0x000000,
                                       0xB4B4B4, 0xF4F7FC, 0xABABAB, 0x3399FF, 0xFFFFFF, 0xF0F0F0, 0xA0A0A0, 0x6D6D6D, 0x000000, 0x000000,
                                       0xFFFFFF, 0x696969, 0xE3E3E3, 0x000000, 0xFFFFE1, 0x000000, 0x0066CC, 0xB9D1EA, 0xD7E4F2, 0x3399FF, 0xF0F0F0 };
    return i < 31 ? cols[i] : 0;
}
int gdi_fill_with_brush(uint32_t hwnd, uint32_t brush) {
    uint32_t rgb; int ok = 1;
    pthread_mutex_lock(&gmu);
    if (brush >= 1 && brush <= 31) rgb = sys_color(brush - 1);
    else { GObj *o = gget(brush, G_BRUSH); if (!o || o->u.brush.null) ok = 0; rgb = o ? o->u.brush.color : 0; }
    if (ok) {
        Bmp *t = window_surface(top_window(hwnd));
        int32_t ox, oy; window_offset(hwnd, &ox, &oy);
        int cw = 0, ch = 0; win_client_size(hwnd, &cw, &ch);
        if (t) {
            for (int32_t y = 0; y < ch; y++) for (int32_t x = 0; x < cw; x++)
                if (x + ox < t->w && y + oy < t->h) bmp_set(t, x + ox, y + oy, rgb);
            WinSurf *s = wsurf_for(top_window(hwnd), 0);
            if (s) s->dirty = 1;
        } else ok = 0;
    }
    pthread_mutex_unlock(&gmu);
    return ok;
}
