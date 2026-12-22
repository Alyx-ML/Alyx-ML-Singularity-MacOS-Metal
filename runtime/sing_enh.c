/* Singularity: the enhancement settings of rt_enh.h, the field of view and the intro videos, in the game's own
 * Video options menu.
 *
 * Settings file: <data root>/Enhancements.cfg (handles.h rt_data_root), one "key=value" line for each setting.
 * Each change in the menu writes the file again (a temporary file, then rename).
 *
 * Menu channel. The changed menu package (tools/patch_ui.py) adds rows to the Video options menu. A row sends
 * "$ENH.<op>.<key>" through the game's Translate function (URvUIGFxMovie::Translate, 0xf20600). The hook
 * sing_enh_translate_hook runs at 0xf207b8 (hooks.txt), where the reply of Translate is complete: the reply is the
 * FString at [ebp-0x60] (the string of the reply value at [ebp-0x6c]), and [ebp+0xc] is the FString* of the request.
 * For an "$ENH." request the hook replaces the reply with the selected state of the row ("0" or "1") followed by the
 * label of the row. Operations: "label" (no change), "next" and "prev" (the next or the previous value, with
 * wrap-around), "game0" and "game1" (bloom only: the game's own Bloom setting is off or on).
 * "$ENH.calib.on": the HDR calibration page of the menu is on the screen. The page sends this request at each frame
 * of the menu. The calibration test image (rt_enh hdr_test) shows until CALIB_HOLD_NS after the last request, or
 * until "$ENH.calib.off". The game closes the menu without a request from the menu (PopMenu), so the test image
 * cannot depend on a close request. The reply is "0".
 * "$ENH.<op>.menu": the state of the Enhancements item of the main menu (tools/patch_ui.py, patch_main_menu). The
 * operations "clear", "open" and "back" set the state 0 (none), 1 (the Enhancements page is requested) and 2 (the
 * Enhancements page is open). The operation "get" does not change the state. The reply is the state ("0", "1" or "2").
 *
 * Field of view. sing_enh_fov_hook runs at 0xa9f698 in ULocalPlayer::CalcSceneView (hooks.txt), after the game
 * computed FOVAngle / DefaultFOV (the factor of the mouse speed). [ebp-0x34] is the horizontal field of view in
 * degrees that the projection matrices of the view use next. The hook changes it so that the game's field of view of
 * 90 degrees becomes the setting: fov' = 2 atan(tan(fov / 2) tan(setting / 2)) (tan 45 = 1). A zoom of the game
 * (a smaller fov) keeps its factor of the tangent. fov' is at most 170 degrees.
 *
 * Intro videos: with the setting on, the command line of the game gets "-nostartupmovies" (main.m). The executable
 * contains this switch name next to the StartupMovies setting of the engine (UNCONFIRMED that the game reads it in the
 * same way as Unreal Engine 3). A change takes effect at the next start.
 *
 * Threads: the hooks run on the game thread. The Direct3D 9 layer reads rt_enh on the thread that presents, and gets
 * the settings through rt_enh_sync at the end of each Present. The settings have a mutex. */
#include "handles.h"
#include "rt_enh.h"
#include "sing_settings.h"
#include "user32.h"
#include <errno.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define FN_APPFREE 0x403b00u      /* appFree(void *): cdecl */
#define FN_FSTRING_CTOR 0x449800u /* FString::FString(const TCHAR *): thiscall, ecx = the FString */
#define FOV_MIN 70
#define FOV_MAX 120
#define FOV_STEP 5
#define FOV_GAME 90               /* the game's FOVAngle (DefaultFOV) */
#define CALIB_HOLD_NS 500000000LL /* the calibration test image stays this long after the last "$ENH.calib.on" */

typedef struct {
    int ao;       /* 0 off, 1..3 low, medium, high, 4 ray traced */
    int contact;  /* 0 off, 1 on, 2 on with ray-traced shadows of the point and spot lights */
    int bloom;    /* 0 off, 1..3 low, medium, high */
    int tonemap;  /* 0 the game's tone curve, 1 GT7 */
    int hdr;      /* 0 SDR, 1 HDR output */
    int peak;     /* index into RT_ENH_HDR_PEAK_NITS */
    int paper;    /* index into RT_ENH_HDR_PAPER_NITS */
    int fov;      /* degrees, FOV_MIN .. FOV_MAX in steps of FOV_STEP */
    int intro;    /* 0 the intro videos play, 1 skip them */
    int aa;       /* 0 off, 1 MetalFX at the native size, 2..4 MetalFX upscaling quality, balanced, performance,
                     5..8 the same with MTSR in place of MetalFX */
    int sharpen;  /* 0 off, 1..3 low, medium, high */
    int fg;       /* 0 off, 1 MetalFX frame generation */
    int gi;       /* 0 off, 1..3 screen-space global illumination low, medium, high, 4 ray traced */
    int ssr;      /* 0 off, 1..3 screen-space reflections low, medium, high, 4 ray traced */
    int fps;      /* index into RT_ENH_FPS_LIMIT */
} Settings;

/* the keys, ranges and default values: sing_settings.h (the launcher window, launcher.m, uses the same list) */
#define SING_KEY(name, lo, hi, step, def) {#name, offsetof(Settings, name), lo, hi},
static const struct { const char *key; size_t off; int min, max; } keys[] = {SING_SETTINGS(SING_KEY)};
#undef SING_KEY
#define NKEYS (sizeof keys / sizeof keys[0])
_Static_assert(NKEYS * sizeof(int) == sizeof(Settings), "each field of Settings needs one entry in SING_SETTINGS");
#define SING_RANGE(name, lo, hi, step, def) enum { name##_lo = lo, name##_hi = hi, name##_step = step, name##_def = def };
SING_SETTINGS(SING_RANGE)
#undef SING_RANGE
_Static_assert(fov_lo == FOV_MIN && fov_hi == FOV_MAX && fov_step == FOV_STEP && fov_def == FOV_GAME,
               "the fov entry of SING_SETTINGS must agree with FOV_MIN, FOV_MAX, FOV_STEP and FOV_GAME");

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
#define SING_DEF(name, lo, hi, step, def) def,
static Settings cur = {SING_SETTINGS(SING_DEF)};
#undef SING_DEF
static atomic_int fov_now = FOV_GAME;
static atomic_llong calib_ns;   /* the time of the last "$ENH.calib.on" (CLOCK_MONOTONIC), 0: no page (not saved) */
/* "$ENH.<op>.menu": the way from the Enhancements item of the main menu through the Options menu to the Enhancements
 * page of the Video options menu (not saved). The game makes the menu movie again for each menu, so the movie cannot
 * keep this state. */
enum { MENU_NONE, MENU_REQUESTED, MENU_OPEN };
static atomic_int menu_state;
static long long now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) rt_fatal("[sing] clock_gettime(CLOCK_MONOTONIC) failed: errno %d", errno);
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}
/* 1 while the calibration page sends its requests; the first frame after the hold time closes the page */
static int calib_active(void) {
    long long t = atomic_load(&calib_ns);
    if (!t) return 0;
    if (now_ns() - t < CALIB_HOLD_NS) return 1;
    if (atomic_compare_exchange_strong(&calib_ns, &t, 0)) rt_log("[sing] HDR calibration page closed (no request from the menu)");
    return 0;
}
/* rt_enh: host memory (the menu channel writes the settings through rt_enh_sync, not through guest memory). The guest
 * heap must not be used here: sing_enh_init runs before the executable is mapped. */
static RtEnh enh;
static char cfg_path[1200];

static int *field(Settings *s, size_t k) { return (int *)((char *)s + keys[k].off); }
static int valid(size_t k, int v) {
    if (v < keys[k].min || v > keys[k].max) return 0;
    if (keys[k].off == offsetof(Settings, gi) && v == 4 && !d3d9_enh_hw_raytracing()) return 0;   /* hardware ray tracing only */
    if (keys[k].off == offsetof(Settings, contact) && v == 2 && !d3d9_enh_hw_raytracing()) return 0;
    return keys[k].off != offsetof(Settings, fov) || (v - FOV_MIN) % FOV_STEP == 0;
}

static void load(void) {
    FILE *f = fopen(cfg_path, "r");
    if (!f) {
        if (errno != ENOENT) rt_log("[sing] cannot read %s: %s; the default settings apply", cfg_path, strerror(errno));
        return;
    }
    char line[256];
    int n = 0;
    while (fgets(line, sizeof line, f)) {
        n++;
        size_t L = strcspn(line, "\r\n");
        if (line[L] == 0 && !feof(f)) { rt_log("[sing] %s line %d is too long; the line is ignored", cfg_path, n); break; }
        line[L] = 0;
        if (!line[0] || line[0] == '#') continue;
        char *eq = strchr(line, '=');
        size_t k = NKEYS;
        if (eq) {
            *eq = 0;
            for (k = 0; k < NKEYS && strcmp(keys[k].key, line); k++) {}
        }
        char *end = NULL;
        long v = eq ? strtol(eq + 1, &end, 10) : 0;
        if (k != NKEYS && keys[k].off == offsetof(Settings, gi) && end && end != eq + 1 && !*end && v == 4 && !d3d9_enh_hw_raytracing()) {
            rt_log("[sing] %s line %d: ray-traced global illumination needs a GPU with hardware ray tracing (M3 or later); "
                   "the default value applies", cfg_path, n);
            continue;
        }
        if (k == NKEYS || !end || end == eq + 1 || *end || v < INT32_MIN || v > INT32_MAX || !valid(k, (int)v)) {
            rt_log("[sing] %s line %d is not a valid setting; the default value applies", cfg_path, n);
            continue;
        }
        *field(&cur, k) = (int)v;
    }
    if (ferror(f)) rt_log("[sing] read error in %s", cfg_path);
    fclose(f);
}

/* writes the settings file; called with mu held */
static void save(void) {
    char tmp[1300];
    snprintf(tmp, sizeof tmp, "%s.tmp", cfg_path);
    FILE *f = fopen(tmp, "w");
    if (!f) { rt_log("[sing] cannot write %s: %s; the change is not saved", tmp, strerror(errno)); return; }
    int ok = fprintf(f, "# Singularity for macOS: enhancement settings (the Enhancements page of the game changes them)\n") > 0;
    for (size_t k = 0; k < NKEYS && ok; k++) ok = fprintf(f, "%s=%d\n", keys[k].key, *field(&cur, k)) > 0;
    if (fflush(f) != 0) ok = 0;
    if (fclose(f) != 0) ok = 0;
    if (!ok || rename(tmp, cfg_path) != 0) {
        rt_log("[sing] cannot write %s: %s; the change is not saved", cfg_path, strerror(errno));
        unlink(tmp);
    }
}

static void fill(RtEnh *e, const Settings *s) {
    e->aniso = 4;   /* 16x on all textures */
    e->banding = 1; /* 32-bit color render targets keep 16 bits per channel; the image is dithered to the output */
    e->ao = s->ao;
    e->tonemap = s->tonemap;
    e->hdr = s->hdr;
    e->contact = s->contact;
    e->skip_intro = s->intro;
    e->bloom = s->bloom;
    e->hdr_peak = s->peak;
    e->hdr_paper = s->paper;
    e->hdr_test = calib_active();
    e->aa = s->aa;
    e->sharpen = s->sharpen;
    e->fg = s->fg;
    e->gi = s->gi;
    e->ssr = s->ssr;
    e->fps = s->fps;
}
static void settings_sync(RtEnh *e) {
    pthread_mutex_lock(&mu);
    fill(e, &cur);
    pthread_mutex_unlock(&mu);
}

void sing_enh_init(void) {
    snprintf(cfg_path, sizeof cfg_path, "%s/Enhancements.cfg", rt_data_root());
    pthread_mutex_lock(&mu);
    load();
    atomic_store(&fov_now, cur.fov);
    RtEnh *e = &enh;
    fill(e, &cur);
    rt_log("[sing] settings (%s): ambient occlusion %d, contact shadows %d, bloom %d, GT7 tone mapping %d, HDR output %d, "
           "HDR peak %d, paper white %d, field of view %d, skip intro videos %d, MetalFX anti-aliasing %d, "
           "sharpening %d, frame generation %d, global illumination %d, reflections %d, frame rate limit %d, "
           "anisotropic filtering 16x",
           cfg_path, cur.ao, cur.contact, cur.bloom, cur.tonemap, cur.hdr, cur.peak, cur.paper, cur.fov, cur.intro, cur.aa,
           cur.sharpen, cur.fg, cur.gi, cur.ssr, cur.fps);
    pthread_mutex_unlock(&mu);
    /* Unreal Engine 3: the scene goes into an A16B16G16R16F target and the UberPostProcess shader makes the image; the
     * camera is the ViewProjectionMatrix (c0) of the material vertex shaders; one unit is 2 cm (the Unreal Engine 3
     * convention, UNCONFIRMED for this game) */
    d3d9_enh_scene_target(113);
    d3d9_enh_camera_vs(0);
    d3d9_enh_world_units(50.0f);
    rt_enh_sync = settings_sync;
    rt_enh = e;
}

int sing_enh_skip_intro(void) {
    pthread_mutex_lock(&mu);
    int v = cur.intro;
    pthread_mutex_unlock(&mu);
    return v;
}

/* ---- the menu channel ---- */
static const char *const lvl4[] = {"Off", "Low", "Medium", "High"};
static const char *const ao_names[] = {"Off", "Low", "Medium", "High", "Ray Traced"};
static const char *const contact_names[] = {"Off", "On", "Ray Traced"};
static const char *const aa_names[aa_hi + 1] = {"Off", "MetalFX", "MetalFX Quality", "MetalFX Balanced", "MetalFX Performance",
                                                "MTSR", "MTSR Quality", "MTSR Balanced", "MTSR Performance"};
/* the reply for key k with the current settings: selected state, then the label */
static void reply_of(size_t k, char *out, size_t n) {
    static const int peaks[RT_ENH_HDR_PEAKS] = RT_ENH_HDR_PEAK_NITS, papers[RT_ENH_HDR_PAPERS] = RT_ENH_HDR_PAPER_NITS;
    int v = *field(&cur, k);
    const char *key = keys[k].key;
    if (!strcmp(key, "ao")) snprintf(out, n, "%dAmbient Occlusion: %s", v != 0, ao_names[v]);
    else if (!strcmp(key, "contact")) snprintf(out, n, "%dContact Shadows: %s", v != 0, contact_names[v]);
    else if (!strcmp(key, "bloom")) snprintf(out, n, "%dBloom: %s", v != 0, lvl4[v]);
    else if (!strcmp(key, "tonemap")) snprintf(out, n, "%dTone Mapping: %s", v != 0, v ? "GT7" : "Game");
    else if (!strcmp(key, "hdr")) snprintf(out, n, "%dHDR Output: %s", v != 0, v ? "On" : "Off");
    else if (!strcmp(key, "peak")) { if (peaks[v]) snprintf(out, n, "0HDR Peak: %d nits", peaks[v]); else snprintf(out, n, "0HDR Peak: Auto"); }
    else if (!strcmp(key, "paper")) snprintf(out, n, "0Paper White: %d nits", papers[v]);
    else if (!strcmp(key, "fov")) snprintf(out, n, "0Field of View: %d", v);
    else if (!strcmp(key, "aa")) snprintf(out, n, "%dAnti-Aliasing: %s", v != 0, aa_names[v]);
    else if (!strcmp(key, "sharpen")) snprintf(out, n, "%dSharpening: %s", v != 0, lvl4[v]);
    else if (!strcmp(key, "fg")) snprintf(out, n, "%dFrame Generation: %s", v != 0, v ? "On" : "Off");
    else if (!strcmp(key, "gi")) snprintf(out, n, "%dGlobal Illumination: %s", v != 0, ao_names[v]);
    else if (!strcmp(key, "ssr")) snprintf(out, n, "%dReflections: %s", v != 0, ao_names[v]);
    else if (!strcmp(key, "fps")) {
        static const int fps[RT_ENH_FPS_LIMITS] = RT_ENH_FPS_LIMIT;
        if (fps[v]) snprintf(out, n, "1Frame Rate Limit: %d", fps[v]); else snprintf(out, n, "0Frame Rate Limit: Off");
    }
    else snprintf(out, n, "%dSkip Intro Videos: %s", v != 0, v ? "On" : "Off");
}

/* replaces the FString at fs with the ASCII string s (guest calls: appFree, FString(const TCHAR *)) */
static void set_fstring(CPU *c, uint32_t fs, const char *s) {
    size_t L = strlen(s);
    uint32_t buf = gcalloc((uint32_t)(2 * (L + 1)));
    if (!buf) rt_fatal("out of guest memory for a menu label");
    for (size_t i = 0; i < L; i++) wr16(buf + 2 * (uint32_t)i, (uint16_t)(uint8_t)s[i]);
    uint32_t eax = c->eax, ecx = c->ecx, edx = c->edx;
    uint32_t old = rd32(fs);
    if (old) rt_invoke(c, FN_APPFREE, 1, &old);
    wr32(fs, 0); wr32(fs + 4, 0); wr32(fs + 8, 0);
    rt_invoke_thiscall(c, FN_FSTRING_CTOR, fs, 1, &buf);
    c->eax = eax; c->ecx = ecx; c->edx = edx;
    gfree(buf);
}

void sing_enh_translate_hook(CPU *c) {
    uint32_t req = rd32(c->ebp + 0xc);
    uint32_t data = rd32(req), num = rd32(req + 4);
    /* "$ENH." and a key; num counts the terminating 0 */
    if (!data || num < 7 || num > 64) return;
    char a[64];
    for (uint32_t i = 0; i < num; i++) {
        uint16_t ch = rd16(data + 2 * i);
        if (i == num - 1) { if (ch) return; a[i] = 0; break; }
        if (ch < 0x20 || ch > 0x7e) return;
        a[i] = (char)ch;
    }
    if (strncmp(a, "$ENH.", 5) != 0) return;
    char *op = a + 5, *key = strchr(op, '.');
    if (!key) { rt_log("[sing] menu request %s: no key", a); return; }
    *key++ = 0;
    if (!strcmp(op, "calib")) {
        int on = !strcmp(key, "on");
        if (!on && strcmp(key, "off")) { rt_log("[sing] menu request: unknown calibration state %s", key); return; }
        int was = calib_active();
        atomic_store(&calib_ns, on ? now_ns() : 0LL);
        if (was != on) rt_log("[sing] HDR calibration page %s", on ? "open" : "closed");
        set_fstring(c, c->ebp - 0x60, "0");
        return;
    }
    if (!strcmp(key, "menu")) {
        int v = -1;
        if (!strcmp(op, "clear")) v = MENU_NONE;
        else if (!strcmp(op, "open")) v = MENU_REQUESTED;
        else if (!strcmp(op, "back")) v = MENU_OPEN;
        else if (strcmp(op, "get") != 0) { rt_log("[sing] menu request: unknown operation %s for menu", op); return; }
        if (v >= 0 && atomic_exchange(&menu_state, v) != v) rt_log("[sing] Enhancements page state %d", v);
        char r[2] = {(char)('0' + atomic_load(&menu_state)), 0};
        set_fstring(c, c->ebp - 0x60, r);
        return;
    }
    size_t k;
    for (k = 0; k < NKEYS && strcmp(keys[k].key, key); k++) {}
    if (k == NKEYS) { rt_log("[sing] menu request: unknown setting %s", key); return; }
    char out[96];
    pthread_mutex_lock(&mu);
    int *v = field(&cur, k), before = *v;
    if (!strcmp(op, "next") || !strcmp(op, "prev")) {
        int step = keys[k].off == offsetof(Settings, fov) ? FOV_STEP : 1;
        if (op[0] == 'n') *v = *v + step > keys[k].max ? keys[k].min : *v + step;
        else *v = *v - step < keys[k].min ? keys[k].max : *v - step;
        /* ray-traced global illumination: only on a GPU with hardware ray tracing */
        if (keys[k].off == offsetof(Settings, gi) && *v == 4 && !d3d9_enh_hw_raytracing()) *v = op[0] == 'n' ? keys[k].min : 3;
        /* ray-traced light shadows: the same */
        if (keys[k].off == offsetof(Settings, contact) && *v == 2 && !d3d9_enh_hw_raytracing()) *v = op[0] == 'n' ? keys[k].min : 1;
    } else if (!strcmp(op, "game0") && keys[k].off == offsetof(Settings, bloom)) {
        *v = 0;
    } else if (!strcmp(op, "game1") && keys[k].off == offsetof(Settings, bloom)) {
        if (*v == 0) *v = 2;
    } else if (strcmp(op, "label") != 0) {
        pthread_mutex_unlock(&mu);
        rt_log("[sing] menu request: unknown operation %s for %s", op, key);
        return;
    }
    if (*v != before) {
        rt_log("[sing] setting %s: %d -> %d", key, before, *v);
        if (keys[k].off == offsetof(Settings, fov)) atomic_store(&fov_now, *v);
        save();
    }
    reply_of(k, out, sizeof out);
    pthread_mutex_unlock(&mu);
    set_fstring(c, c->ebp - 0x60, out);
}

/* ---- field of view ---- */
void sing_enh_fov_hook(CPU *c) {
    int s = atomic_load(&fov_now);
    if (s == FOV_GAME) return;
    uint32_t a = c->ebp - 0x34;
    float f = rdf(a);
    if (!(f > 0.0f && f < 180.0f)) return;
    double t = tan((double)f * M_PI / 360.0) * tan((double)s * M_PI / 360.0);
    double nf = 2.0 * atan(t) * 180.0 / M_PI;
    if (nf > 170.0) nf = 170.0;
    wrf(a, (float)nf);
}

/* ---- the resolution list ---- */
/* The game's list of resolutions (0xf0b0a0) drops each display mode for which 0xf0ad70 finds no shape. That function
 * compares width / height x 100 with the shapes 4:3, 5:4, 16:9, 5:3 and 16:10: the 5 entries {float shape, FString label}
 * at [ebp-0x7c]. The screens of the MacBooks and the 21:9 screens have none of these shapes, so the game did not offer
 * the full size of the screen. sing_enh_shape_hook runs at 0xf0af30 (hooks.txt), before the comparison. [ebp-0x14]
 * holds width / height x 100, [ebp+0xc] the width and [ebp+0x10] the height. For the size of the screen itself, the hook
 * changes the value to the nearest shape of the game, and the size gets the label of that shape. */
#define SHAPES 5
void sing_enh_screen_shape(uint32_t ebp, int screen_w, int screen_h) {
    if ((int32_t)rd32(ebp + 0xc) != screen_w || (int32_t)rd32(ebp + 0x10) != screen_h) return;
    float value = rdf(ebp - 0x14), best = 0.0f;
    for (uint32_t i = 0; i < SHAPES; i++) {
        float shape = rdf(ebp - 0x7c + 16 * i) * 100.0f;
        if (i == 0 || fabsf(shape - value) < fabsf(best - value)) best = shape;
    }
    wrf(ebp - 0x14, best);
}
void sing_enh_shape_hook(CPU *c) {
    int w, h;
    display_native_size(&w, &h);
    sing_enh_screen_shape(c->ebp, w, h);
}

/* ---- controller button names ---- */
int xinput_pad_style(void);   /* xinput.m */

/* The names of the game's gamepad keys Button0-Button15, in the order of the game's map from the XboxTypeS keys
 * (0xf34c63: A, B, X, Y, LeftShoulder, RightShoulder, LeftTrigger, RightTrigger, LeftThumbstick, RightThumbstick,
 * DPad_Up, DPad_Down, DPad_Left, DPad_Right, Start, Back). xinput.m reads each button of the controller by its
 * position in the Xbox layout. Rows: Xbox, DualSense, DualShock 4 (xinput_pad_style). */
static const char *const pad_names[3][16] = {
    {"A", "B", "X", "Y", "LB", "RB", "LT", "RT", "LS", "RS",
     "D-Pad Up", "D-Pad Down", "D-Pad Left", "D-Pad Right", "Menu", "View"},
    {"Cross", "Circle", "Square", "Triangle", "L1", "R1", "L2", "R2", "L3", "R3",
     "D-Pad Up", "D-Pad Down", "D-Pad Left", "D-Pad Right", "Options", "Create"},
    {"Cross", "Circle", "Square", "Triangle", "L1", "R1", "L2", "R2", "L3", "R3",
     "D-Pad Up", "D-Pad Down", "D-Pad Left", "D-Pad Right", "Options", "Share"},
};

/* sing_enh_pad_name_hook runs at 0xf17177 (hooks.txt), in the function that gives the display name of a gamepad
 * key (0xf17090), after its call Localize("Keyboard", "ButtonN", "RvGame") (0x4ae4c0). The arguments of the call are
 * still on the stack: [esp+8] is the key (TCHAR *). The result is the FString at [ebp-0x20]. The game's text is
 * "Pad N" (N = 1-16) for each language. The hook replaces it with the name of the button on the connected
 * controller. */
void sing_enh_pad_name_hook(CPU *c) {
    uint32_t key = rd32(c->esp + 8);
    if (!key) return;
    char k[12];
    uint32_t i;
    for (i = 0; i < sizeof k; i++) {
        uint16_t ch = rd16(key + 2 * i);
        if (ch > 0x7e) return;
        k[i] = (char)ch;
        if (!ch) break;
    }
    if (i == sizeof k || strncmp(k, "Button", 6) != 0) return;
    char *end;
    long n = strtol(k + 6, &end, 10);
    if (end == k + 6 || *end || n < 0 || n > 15) return;
    set_fstring(c, c->ebp - 0x20, pad_names[xinput_pad_style()][n]);
}
