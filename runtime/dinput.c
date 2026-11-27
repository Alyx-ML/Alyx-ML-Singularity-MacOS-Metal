/* dinput8.dll: DirectInput 8 system keyboard and mouse, fed by the AppKit events that cocoa.m and
 * window.c translate. Game controllers are XInput devices (xinput.c); DirectInput lists none.
 *   keyboard: 256 DIK states (DIK codes are set-1 scan codes, extended keys | 0x80) and buffered events
 *   mouse:    X/Y/Z axes (relative or absolute) and 8 buttons, and buffered events; while an exclusive
 *             mouse is acquired, the cursor is hidden and detached from the mouse (mouse look)
 * The application's data format (SetDataFormat) decides where each object goes in GetDeviceState and
 * which offset its buffered events carry, as in DirectInput. Ported from Recomp-Framework/runtime/dinput.c. */
#include "rt.h"
#include "handles.h"
#include "cocoa.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <CoreGraphics/CoreGraphics.h>

extern bool rt_headless;

#define DI_OK 0u
#define DI_BUFFEROVERFLOW 1u
#define DI_NOEFFECT 1u
#define DI_PROPNOEFFECT 1u
#define DIERR_NOTACQUIRED 0x8007000Cu
#define DIERR_INPUTLOST 0x8007001Eu
#define DIERR_INVALIDPARAM 0x80070057u
#define DIERR_DEVICENOTREG 0x80040154u
#define DIERR_UNSUPPORTED 0x80004001u
#define DIERR_OBJECTNOTFOUND 0x80070002u
#define DIERR_NOTINITIALIZED 0x80070015u
#define DIERR_ACQUIRED 0x800700AAu
#define DIERR_OTHERAPPHASPRIO 0x80070005u
#define E_NOINTERFACE 0x80004002u
#define DISCL_EXCLUSIVE 1u
#define DISCL_FOREGROUND 4u
#define DIGDD_PEEK 1u
enum { DEV_KEYBOARD, DEV_MOUSE };

#define METHOD(name, nargs) \
    static uint32_t name##_impl(CPU *c); \
    static void name(CPU *restrict c) { uint32_t r_ = name##_impl(c); c->eax = r_; c->esp += 4u + 4u * (nargs); } \
    static uint32_t name##_impl(CPU *c)

typedef struct { uint32_t ofs, data, time, seq; } Ev;
#define NOBJ 264   /* mouse: 3 axes + 8 buttons; keyboard: 256 keys */
typedef struct Dev {
    uint32_t guest;                      /* guest object: +0 vtable pointer */
    int kind, refs, acquired, lost, exclusive, foreground, absolute;
    int have_format; uint32_t data_size;
    int32_t ofs[NOBJ];                   /* object -> offset in the application's data format (-1 = not in it) */
    uint32_t buf_cap;                    /* DIPROP_BUFFERSIZE (0 = unbuffered) */
    Ev q[1024]; int qh, qn, overflow;
    int32_t ax[3];                       /* relative motion since the last GetDeviceState, or the absolute position */
} Dev;

static pthread_mutex_t dmu = PTHREAD_MUTEX_INITIALIZER;
static uint8_t keys[256];
static uint8_t mbuttons[8];
static uint32_t seq;
static Dev *devs[16]; static int ndevs;
static uint32_t vt_di, vt_dev, di_guest;
static int di_refs;
static int app_active = 1;

static uint32_t now_ms(void) { return (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000); }
static void push(int kind, int obj, uint32_t data) {   /* dmu held */
    for (int i = 0; i < ndevs; i++) {
        Dev *d = devs[i];
        if (d->kind != kind || !d->acquired || !d->buf_cap || d->ofs[obj] < 0) continue;
        if (d->qn >= (int)d->buf_cap || d->qn >= 1024) { d->overflow = 1; continue; }
        d->q[(d->qh + d->qn++) % 1024] = (Ev){ (uint32_t)d->ofs[obj], data, now_ms(), seq };
    }
    seq++;
}

/* ---------------- feeds (main thread) ---------------- */
void di_key(uint32_t scan, int ext, int down) {
    uint32_t dik = (scan & 0x7F) | (ext ? 0x80 : 0);
    if (!dik) return;
    pthread_mutex_lock(&dmu);
    if (!!(keys[dik] & 0x80) != !!down) { keys[dik] = down ? 0x80 : 0; push(DEV_KEYBOARD, (int)dik, down ? 0x80 : 0); }
    pthread_mutex_unlock(&dmu);
}
static void mouse_axis(int a, int v) {   /* dmu held */
    for (int i = 0; i < ndevs; i++) if (devs[i]->kind == DEV_MOUSE && devs[i]->acquired) devs[i]->ax[a] += v;
    push(DEV_MOUSE, a, (uint32_t)v);
}
void di_mouse_move(int dx, int dy) {
    if (!dx && !dy) return;
    pthread_mutex_lock(&dmu);
    if (dx) mouse_axis(0, dx);
    if (dy) mouse_axis(1, dy);
    pthread_mutex_unlock(&dmu);
}
void di_mouse_wheel(int dz) { pthread_mutex_lock(&dmu); mouse_axis(2, dz); pthread_mutex_unlock(&dmu); }
void di_mouse_button(int b, int down) {
    if (b < 0 || b > 7) return;
    pthread_mutex_lock(&dmu);
    mbuttons[b] = down ? 0x80 : 0; push(DEV_MOUSE, 3 + b, down ? 0x80 : 0);
    pthread_mutex_unlock(&dmu);
}
static void set_mouse_capture(int on) {
    static int captured;
    if (on == captured || rt_headless) { captured = on; return; }
    captured = on;
    CGAssociateMouseAndMouseCursorPosition(!on);
    cocoa_cursor_visible(!on);
}
/* the app became active or inactive: foreground devices lose their acquisition */
void di_app_active(int active) {
    int release = 0;
    pthread_mutex_lock(&dmu);
    app_active = active;
    if (!active)
        for (int i = 0; i < ndevs; i++) {
            Dev *d = devs[i];
            if (d->acquired && d->foreground) { d->acquired = 0; d->lost = 1; d->qn = 0; if (d->kind == DEV_MOUSE && d->exclusive) release = 1; }
        }
    pthread_mutex_unlock(&dmu);
    if (release) set_mouse_capture(0);
}

/* ---------------- data formats ---------------- */
static const uint32_t guid_axis[3] = { 0xA36D02E0u, 0xA36D02E1u, 0xA36D02E2u };   /* GUID_XAxis, YAxis, ZAxis (Data1) */
#define GUID_BUTTON 0xA36D02F0u
#define GUID_KEY 0x55728220u
/* SetDataFormat(DIDATAFORMAT*): dwSize +0, dwObjSize +4, dwFlags +8, dwDataSize +12, dwNumObjs +16, rgodf +20;
 * DIOBJECTDATAFORMAT: pguid +0, dwOfs +4, dwType +8, dwFlags +12 */
static uint32_t set_format(Dev *d, uint32_t f) {
    if (!f || rd32(f) != 24 || rd32(f + 4) != 16) return DIERR_INVALIDPARAM;
    uint32_t size = rd32(f + 12), n = rd32(f + 16), objs = rd32(f + 20);
    if (size > 4096 || n > 512 || (n && !objs)) return DIERR_INVALIDPARAM;
    int32_t ofs[NOBJ]; for (int i = 0; i < NOBJ; i++) ofs[i] = -1;
    int next_axis = 0, next_button = 0;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t o = objs + 16 * i, pg = rd32(o), off = rd32(o + 4), type = rd32(o + 8);
        uint32_t g = pg ? rd32(pg) : 0, inst = (type >> 8) & 0xFFFF;
        int any = inst == 0xFFFF, obj = -1;
        if (off + ((type & 0xC) ? 1 : 4) > size) return DIERR_INVALIDPARAM;
        if (d->kind == DEV_MOUSE) {
            if ((type & 3) || (pg && (g == guid_axis[0] || g == guid_axis[1] || g == guid_axis[2]))) {
                int a = -1;
                if (pg) { for (int k = 0; k < 3; k++) if (g == guid_axis[k]) a = k; }
                else a = any ? next_axis : (int)inst;
                if (a >= 0 && a < 3 && ofs[a] < 0) { obj = a; next_axis = a + 1; }
            } else if ((type & 0xC) || (pg && g == GUID_BUTTON)) {
                int b = any ? next_button : (int)inst;
                if (b >= 0 && b < 8 && ofs[3 + b] < 0) { obj = 3 + b; next_button = b + 1; }
            }
        } else {
            if ((type & 0xC) || (pg && g == GUID_KEY)) {
                int k = any ? -1 : (int)inst;
                if (k >= 0 && k < 256 && ofs[k] < 0) obj = k;
            }
        }
        if (obj < 0) {
            if (type & 0x80000000u) continue;   /* DIDFT_OPTIONAL */
            rt_log("[dinput] data format object %u (type 0x%x) has no match on the %s", i, type, d->kind == DEV_MOUSE ? "mouse" : "keyboard");
            return DIERR_INVALIDPARAM;
        }
        ofs[obj] = (int32_t)off;
    }
    pthread_mutex_lock(&dmu);
    memcpy(d->ofs, ofs, sizeof ofs);
    d->data_size = size; d->have_format = 1;
    d->absolute = (rd32(f + 8) & 1) != 0;   /* DIDF_ABSAXIS */
    pthread_mutex_unlock(&dmu);
    return DI_OK;
}

/* ---------------- IDirectInputDevice8W ---------------- */
static Dev *dev_of(uint32_t self) {
    pthread_mutex_lock(&dmu);
    Dev *r = NULL;
    for (int i = 0; i < ndevs; i++) if (devs[i]->guest == self) r = devs[i];
    pthread_mutex_unlock(&dmu);
    return r;
}
#define THIS_DEV Dev *d = dev_of(ARG(0)); if (!d) return DIERR_INVALIDPARAM
METHOD(d_QueryInterface, 3) { THIS_DEV; d->refs++; wr32(ARG(2), ARG(0)); return DI_OK; }
METHOD(d_AddRef, 1) { THIS_DEV; return (uint32_t)++d->refs; }
METHOD(d_Release, 1) {
    THIS_DEV;
    if (--d->refs > 0) return (uint32_t)d->refs;
    pthread_mutex_lock(&dmu);
    for (int i = 0; i < ndevs; i++) if (devs[i] == d) { devs[i] = devs[--ndevs]; break; }
    pthread_mutex_unlock(&dmu);
    if (d->acquired && d->kind == DEV_MOUSE && d->exclusive) set_mouse_capture(0);
    gfree(d->guest); free(d);
    return 0;
}
/* GetCapabilities(DIDEVCAPS*): dwSize +0, dwFlags +4, dwDevType +8, dwAxes +12, dwButtons +16, dwPOVs +20 */
METHOD(d_GetCapabilities, 2) {
    THIS_DEV;
    uint32_t p = ARG(1), sz = p ? rd32(p) : 0;
    if (sz != 24 && sz != 44) return DIERR_INVALIDPARAM;
    memset(G(p + 4), 0, sz - 4);
    wr32(p + 4, 1);   /* DIDC_ATTACHED */
    if (d->kind == DEV_MOUSE) { wr32(p + 8, 0x12 | (2u << 8)); wr32(p + 12, 3); wr32(p + 16, 5); }   /* DI8DEVTYPE_MOUSE, DI8DEVTYPEMOUSE_UNKNOWN */
    else { wr32(p + 8, 0x13 | (4u << 8)); wr32(p + 16, 128); }                                      /* DI8DEVTYPE_KEYBOARD, PCENH */
    return DI_OK;
}
/* DIDEVICEOBJECTINSTANCEW: dwSize +0, guidType +4, dwOfs +20, dwType +24, dwFlags +28, tszName[260] +32 (576 bytes) */
static void put_object(Dev *d, int obj, uint32_t p) {
    memset(G(p + 4), 0, 572);
    char name[32];
    uint32_t type, guid;
    if (d->kind == DEV_MOUSE && obj < 3) { type = 1 | (uint32_t)obj << 8; guid = guid_axis[obj]; snprintf(name, sizeof name, "%c-axis", "XYZ"[obj]); }
    else if (d->kind == DEV_MOUSE) { type = 4 | (uint32_t)(obj - 3) << 8; guid = GUID_BUTTON; snprintf(name, sizeof name, "Button %d", obj - 3); }
    else { type = 4 | (uint32_t)obj << 8; guid = GUID_KEY; snprintf(name, sizeof name, "Key 0x%02X", obj); }
    wr32(p + 4, guid);
    if (guid == GUID_KEY) { wr16(p + 8, 0xD33C); wr16(p + 10, 0x11CF); } else { wr16(p + 8, 0xC9F3); wr16(p + 10, 0x11CF); }
    static const uint8_t tail[8] = { 0xBF, 0xC7, 0x44, 0x45, 0x53, 0x54, 0x00, 0x00 };
    memcpy(G(p + 12), tail, 8);
    wr32(p + 20, d->have_format && d->ofs[obj] >= 0 ? (uint32_t)d->ofs[obj] : (d->kind == DEV_MOUSE ? (obj < 3 ? 4u * (uint32_t)obj : 12u + (uint32_t)(obj - 3)) : (uint32_t)obj));
    wr32(p + 24, type);
    utf8_to_gwcs(name, p + 32, 260);
}
static int obj_valid(Dev *d, int obj) {
    if (d->kind == DEV_MOUSE) return obj >= 0 && obj < 3 + 5;
    return obj > 0 && obj < 256;
}
/* EnumObjects(callback(DIDEVICEOBJECTINSTANCEW*, ref), ref, flags: DIDFT_AXIS 3, DIDFT_BUTTON 0xC, DIDFT_ALL 0) */
METHOD(d_EnumObjects, 4) {
    THIS_DEV;
    uint32_t cb = ARG(1), ref = ARG(2), fl = ARG(3);
    uint32_t sp = c->esp; c->esp -= 576; uint32_t p = c->esp & ~3u; c->esp = p;
    for (int obj = 0; obj < NOBJ; obj++) {
        if (!obj_valid(d, obj)) continue;
        int is_axis = d->kind == DEV_MOUSE && obj < 3;
        if (fl && !((is_axis && (fl & 3)) || (!is_axis && (fl & 0xC)))) continue;
        wr32(p, 576); put_object(d, obj, p);
        uint32_t a[2] = { p, ref };
        if (!rt_invoke(c, cb, 2, a)) break;   /* DIENUM_STOP */
    }
    c->esp = sp;
    return DI_OK;
}
/* DIPROPHEADER: dwSize +0, dwHeaderSize +4, dwObj +8, dwHow +12; DIPROPDWORD dwData +16 */
METHOD(d_GetProperty, 3) {
    THIS_DEV;
    uint32_t prop = ARG(1), p = ARG(2);
    if (!p || rd32(p + 4) != 16) return DIERR_INVALIDPARAM;
    switch (prop) {
    case 1: wr32(p + 16, d->buf_cap); return DI_OK;                       /* DIPROP_BUFFERSIZE */
    case 2: if (d->kind != DEV_MOUSE) return DIERR_UNSUPPORTED; wr32(p + 16, d->absolute ? 0 : 1); return DI_OK;   /* DIPROP_AXISMODE */
    case 3: wr32(p + 16, 1); return DI_OK;                                /* DIPROP_GRANULARITY */
    default: rt_log("[dinput] GetProperty(%u) is not supported", prop); return DIERR_UNSUPPORTED;
    }
}
METHOD(d_SetProperty, 3) {
    THIS_DEV;
    uint32_t prop = ARG(1), p = ARG(2);
    if (!p || rd32(p + 4) != 16) return DIERR_INVALIDPARAM;
    if (d->acquired) return DIERR_ACQUIRED;
    switch (prop) {
    case 1: {
        uint32_t n = rd32(p + 16);
        pthread_mutex_lock(&dmu); d->buf_cap = n > 1024 ? 1024 : n; d->qn = 0; pthread_mutex_unlock(&dmu);
        return n > 1024 ? DI_PROPNOEFFECT : DI_OK;
    }
    case 2:
        if (d->kind != DEV_MOUSE) return DIERR_UNSUPPORTED;
        d->absolute = rd32(p + 16) == 0;   /* DIPROPAXISMODE_ABS 0, REL 1 */
        return DI_OK;
    default: rt_log("[dinput] SetProperty(%u) is not supported", prop); return DIERR_UNSUPPORTED;
    }
}
METHOD(d_Acquire, 1) {
    THIS_DEV;
    if (!d->have_format) return DIERR_INVALIDPARAM;
    pthread_mutex_lock(&dmu);
    if (d->foreground && !app_active) { pthread_mutex_unlock(&dmu); return DIERR_OTHERAPPHASPRIO; }
    int was = d->acquired; d->acquired = 1; d->lost = 0;
    if (!was && d->kind == DEV_MOUSE && !d->absolute) memset(d->ax, 0, sizeof d->ax);
    pthread_mutex_unlock(&dmu);
    if (!was && d->kind == DEV_MOUSE && d->exclusive) set_mouse_capture(1);
    return was ? DI_NOEFFECT : DI_OK;
}
METHOD(d_Unacquire, 1) {
    THIS_DEV;
    pthread_mutex_lock(&dmu); int was = d->acquired; d->acquired = 0; d->qn = 0; pthread_mutex_unlock(&dmu);
    if (was && d->kind == DEV_MOUSE && d->exclusive) set_mouse_capture(0);
    return was ? DI_OK : DI_NOEFFECT;
}
static uint32_t not_acquired(Dev *d) {   /* dmu held */
    if (d->lost) { d->lost = 0; return DIERR_INPUTLOST; }
    return DIERR_NOTACQUIRED;
}
/* GetDeviceState(cbData, data): the application's data format */
METHOD(d_GetDeviceState, 3) {
    THIS_DEV;
    uint32_t n = ARG(1), out = ARG(2);
    pthread_mutex_lock(&dmu);
    if (!d->acquired) { uint32_t e = not_acquired(d); pthread_mutex_unlock(&dmu); return e; }
    if (n != d->data_size || !out) { pthread_mutex_unlock(&dmu); return DIERR_INVALIDPARAM; }
    memset(G(out), 0, n);
    for (int obj = 0; obj < NOBJ; obj++) {
        int32_t o = d->ofs[obj];
        if (o < 0) continue;
        if (d->kind == DEV_KEYBOARD) wr8(out + (uint32_t)o, keys[obj]);
        else if (obj < 3) wr32(out + (uint32_t)o, (uint32_t)d->ax[obj]);
        else wr8(out + (uint32_t)o, mbuttons[obj - 3]);
    }
    if (d->kind == DEV_MOUSE && !d->absolute) memset(d->ax, 0, sizeof d->ax);
    pthread_mutex_unlock(&dmu);
    return DI_OK;
}
/* GetDeviceData(cbObjectData, DIDEVICEOBJECTDATA*, DWORD *inout, flags)
 * DIDEVICEOBJECTDATA: dwOfs +0, dwData +4, dwTimeStamp +8, dwSequence +12, uAppData +16 (20 bytes) */
METHOD(d_GetDeviceData, 5) {
    THIS_DEV;
    uint32_t sz = ARG(1), out = ARG(2), pn = ARG(3), fl = ARG(4);
    if (sz != 20 && sz != 16) return DIERR_INVALIDPARAM;
    if (!pn) return DIERR_INVALIDPARAM;
    pthread_mutex_lock(&dmu);
    if (!d->acquired) { uint32_t e = not_acquired(d); pthread_mutex_unlock(&dmu); return e; }
    if (!d->buf_cap) { pthread_mutex_unlock(&dmu); return DIERR_NOTINITIALIZED; }   /* DIERR_NOTBUFFERED */
    uint32_t want = rd32(pn), got = 0;
    for (; got < want && (int)got < d->qn; got++) {
        if (!out) continue;
        Ev *e = &d->q[(d->qh + (int)got) % 1024]; uint32_t p = out + got * sz;
        wr32(p, e->ofs); wr32(p + 4, e->data); wr32(p + 8, e->time); wr32(p + 12, e->seq);
        if (sz == 20) wr32(p + 16, 0);
    }
    if (!(fl & DIGDD_PEEK)) { d->qh = (d->qh + (int)got) % 1024; d->qn -= (int)got; }
    int ov = d->overflow; d->overflow = 0;
    pthread_mutex_unlock(&dmu);
    wr32(pn, got);
    return ov ? DI_BUFFEROVERFLOW : DI_OK;
}
METHOD(d_SetDataFormat, 2) { THIS_DEV; if (d->acquired) return DIERR_ACQUIRED; return set_format(d, ARG(1)); }
METHOD(d_SetEventNotification, 2) {
    THIS_DEV;
    if (ARG(1)) { rt_log("[dinput] SetEventNotification with an event is not supported"); return DIERR_UNSUPPORTED; }
    return DI_OK;
}
/* SetCooperativeLevel(hwnd, flags): DISCL_EXCLUSIVE 1, NONEXCLUSIVE 2, FOREGROUND 4, BACKGROUND 8, NOWINKEY 0x10 */
METHOD(d_SetCooperativeLevel, 3) {
    THIS_DEV;
    uint32_t fl = ARG(2);
    if (!(fl & 3) || (fl & 3) == 3 || !(fl & 0xC) || (fl & 0xC) == 0xC) return DIERR_INVALIDPARAM;
    if (d->kind == DEV_KEYBOARD && (fl & DISCL_EXCLUSIVE) && (fl & 8)) return DIERR_UNSUPPORTED;   /* as DirectInput */
    d->exclusive = (fl & DISCL_EXCLUSIVE) != 0; d->foreground = (fl & DISCL_FOREGROUND) != 0;
    return DI_OK;
}
/* GetObjectInfo(DIDEVICEOBJECTINSTANCEW*, obj, how: DIPH_BYOFFSET 1, DIPH_BYID 2) */
METHOD(d_GetObjectInfo, 4) {
    THIS_DEV;
    uint32_t p = ARG(1), key = ARG(2), how = ARG(3);
    if (!p || rd32(p) != 576) return DIERR_INVALIDPARAM;
    int found = -1;
    for (int obj = 0; obj < NOBJ && found < 0; obj++) {
        if (!obj_valid(d, obj)) continue;
        if (how == 1 && d->have_format && d->ofs[obj] == (int32_t)key) found = obj;
        if (how == 2) {
            uint32_t type = (d->kind == DEV_MOUSE && obj < 3) ? (1u | (uint32_t)obj << 8) : (4u | (uint32_t)(d->kind == DEV_MOUSE ? obj - 3 : obj) << 8);
            if ((type & 0xFFFF0F) == (key & 0xFFFF0F)) found = obj;
        }
    }
    if (found < 0) return DIERR_OBJECTNOTFOUND;
    put_object(d, found, p);
    return DI_OK;
}
/* GetDeviceInfo(DIDEVICEINSTANCEW*): dwSize +0, guidInstance +4, guidProduct +20, dwDevType +36, tszInstanceName[260] +40, tszProductName[260] +560 */
METHOD(d_GetDeviceInfo, 2) {
    THIS_DEV;
    uint32_t p = ARG(1), sz = p ? rd32(p) : 0;
    if (sz != 1080 && sz != 1112) return DIERR_INVALIDPARAM;
    memset(G(p + 4), 0, sz - 4);
    uint32_t g = d->kind == DEV_MOUSE ? 0x6F1D2B60u : 0x6F1D2B61u;
    wr32(p + 4, g); wr32(p + 20, g);
    wr32(p + 36, d->kind == DEV_MOUSE ? (0x12u | 2u << 8) : (0x13u | 4u << 8));
    const char *n = d->kind == DEV_MOUSE ? "Mouse" : "Keyboard";
    utf8_to_gwcs(n, p + 40, 260); utf8_to_gwcs(n, p + 560, 260);
    return DI_OK;
}
METHOD(d_Poll, 1) { THIS_DEV; pthread_mutex_lock(&dmu); uint32_t r = d->acquired ? DI_NOEFFECT : not_acquired(d); pthread_mutex_unlock(&dmu); return r; }
/* force feedback, action maps, control panel: the keyboard and the mouse have none of them */
METHOD(d_RunControlPanel, 3) { return DIERR_UNSUPPORTED; }
METHOD(d_Initialize, 4) { return DI_OK; }
METHOD(d_CreateEffect, 5) { return DIERR_UNSUPPORTED; }
METHOD(d_EnumEffects, 4) { return DI_OK; }   /* no effects to enumerate */
METHOD(d_GetEffectInfo, 3) { return DIERR_UNSUPPORTED; }
METHOD(d_GetForceFeedbackState, 2) { return DIERR_UNSUPPORTED; }
METHOD(d_SendForceFeedbackCommand, 2) { return DIERR_UNSUPPORTED; }
METHOD(d_EnumCreatedEffectObjects, 4) { return DI_OK; }
METHOD(d_Escape, 2) { return DIERR_UNSUPPORTED; }
METHOD(d_SendDeviceData, 5) { return DIERR_UNSUPPORTED; }
METHOD(d_EnumEffectsInFile, 5) { return DIERR_UNSUPPORTED; }
METHOD(d_WriteEffectToFile, 5) { return DIERR_UNSUPPORTED; }
METHOD(d_BuildActionMap, 4) { return DIERR_UNSUPPORTED; }
METHOD(d_SetActionMap, 4) { return DIERR_UNSUPPORTED; }
METHOD(d_GetImageInfo, 2) { return DIERR_UNSUPPORTED; }

/* ---------------- IDirectInput8W ---------------- */
/* CreateDevice(this, REFGUID, **device, outer): GUID_SysMouse {6F1D2B60-...}, GUID_SysKeyboard {6F1D2B61-...} */
METHOD(di_CreateDevice, 4) {
    uint32_t g = ARG(1), out = ARG(2);
    if (!g || !out) return DIERR_INVALIDPARAM;
    wr32(out, 0);
    uint32_t d1 = rd32(g);
    int kind = d1 == 0x6F1D2B60u ? DEV_MOUSE : d1 == 0x6F1D2B61u ? DEV_KEYBOARD : -1;
    if (kind < 0) { rt_log("[dinput] CreateDevice({%08X-...}): no such device", d1); return DIERR_DEVICENOTREG; }
    Dev *d = calloc(1, sizeof *d);
    uint32_t go = gcalloc(16);
    if (!d || !go) { free(d); gfree(go); return 0x8007000Eu; }   /* E_OUTOFMEMORY */
    d->guest = go; wr32(go, vt_dev); d->kind = kind; d->refs = 1;
    for (int i = 0; i < NOBJ; i++) d->ofs[i] = -1;
    pthread_mutex_lock(&dmu);
    if (ndevs == 16) { pthread_mutex_unlock(&dmu); free(d); gfree(go); return 0x8007000Eu; }
    devs[ndevs++] = d;
    pthread_mutex_unlock(&dmu);
    wr32(out, go);
    rt_log("[dinput] %s created", kind == DEV_MOUSE ? "mouse" : "keyboard");
    return DI_OK;
}
/* EnumDevices(this, type, callback(DIDEVICEINSTANCEW*, ref), ref, flags); DI8DEVCLASS_ALL 0, DEVICE 1, POINTER 2, KEYBOARD 3, GAMECTRL 4 */
METHOD(di_EnumDevices, 5) {
    uint32_t type = ARG(1), cb = ARG(2), ref = ARG(3);
    if (!cb) return DIERR_INVALIDPARAM;
    uint32_t sp = c->esp; c->esp = (c->esp - 1112) & ~3u; uint32_t p = c->esp;
    for (int k = 0; k < 2; k++) {
        uint32_t devclass = k == 0 ? 3 : 2;   /* keyboard, then mouse */
        uint32_t devtype = k == 0 ? 0x13 : 0x12;
        if (type && type != devclass && type != 1 && type != devtype) continue;
        memset(G(p), 0, 1112); wr32(p, 1112);
        uint32_t g = k ? 0x6F1D2B60u : 0x6F1D2B61u;
        wr32(p + 4, g); wr32(p + 20, g); wr32(p + 36, devtype | (k ? 2u : 4u) << 8);
        const char *n = k ? "Mouse" : "Keyboard";
        utf8_to_gwcs(n, p + 40, 260); utf8_to_gwcs(n, p + 560, 260);
        uint32_t a[2] = { p, ref };
        if (!rt_invoke(c, cb, 2, a)) break;   /* DIENUM_STOP */
    }
    c->esp = sp;
    return DI_OK;
}
METHOD(di_QueryInterface, 3) { di_refs++; wr32(ARG(2), ARG(0)); return DI_OK; }
METHOD(di_AddRef, 1) { return (uint32_t)++di_refs; }
METHOD(di_Release, 1) { return (uint32_t)(di_refs > 1 ? --di_refs : (di_refs = 0)); }
METHOD(di_GetDeviceStatus, 2) { uint32_t d1 = ARG(1) ? rd32(ARG(1)) : 0; return d1 == 0x6F1D2B60u || d1 == 0x6F1D2B61u ? DI_OK : DIERR_DEVICENOTREG; }
METHOD(di_RunControlPanel, 3) { return DIERR_UNSUPPORTED; }
METHOD(di_Initialize, 3) { return DI_OK; }
METHOD(di_FindDevice, 4) { return DIERR_DEVICENOTREG; }
METHOD(di_EnumDevicesBySemantics, 6) { return DIERR_UNSUPPORTED; }
METHOD(di_ConfigureDevices, 5) { return DIERR_UNSUPPORTED; }

static pthread_once_t di_once = PTHREAD_ONCE_INIT;
static uint32_t vtable(const GFn *fns, int n, const char *iface) {
    uint32_t v = gcalloc(4u * (uint32_t)n);
    if (!v) rt_fatal("out of guest memory for the %s vtable", iface);
    for (int i = 0; i < n; i++) wr32(v + 4u * (uint32_t)i, rt_thunk_address(fns[i], "dinput8.dll", iface));
    return v;
}
static void build(void) {
    static const GFn di[11] = { di_QueryInterface, di_AddRef, di_Release, di_CreateDevice, di_EnumDevices, di_GetDeviceStatus,
                                di_RunControlPanel, di_Initialize, di_FindDevice, di_EnumDevicesBySemantics, di_ConfigureDevices };
    static const GFn dv[32] = { d_QueryInterface, d_AddRef, d_Release, d_GetCapabilities, d_EnumObjects, d_GetProperty, d_SetProperty,
                                d_Acquire, d_Unacquire, d_GetDeviceState, d_GetDeviceData, d_SetDataFormat, d_SetEventNotification,
                                d_SetCooperativeLevel, d_GetObjectInfo, d_GetDeviceInfo, d_RunControlPanel, d_Initialize, d_CreateEffect,
                                d_EnumEffects, d_GetEffectInfo, d_GetForceFeedbackState, d_SendForceFeedbackCommand,
                                d_EnumCreatedEffectObjects, d_Escape, d_Poll, d_SendDeviceData, d_EnumEffectsInFile,
                                d_WriteEffectToFile, d_BuildActionMap, d_SetActionMap, d_GetImageInfo };
    vt_di = vtable(di, 11, "IDirectInput8W");
    vt_dev = vtable(dv, 32, "IDirectInputDevice8W");
    di_guest = gcalloc(8);
    if (!di_guest) rt_fatal("out of guest memory for IDirectInput8");
    wr32(di_guest, vt_di);
}
/* DirectInput8Create(hinst, version, riid, **out, outer): IID_IDirectInput8W {BF798031-483A-4DA2-AA99-5D64ED369700} */
STDCALL(dinput8, DirectInput8Create, 5) {
    uint32_t riid = ARG(2), out = ARG(3);
    if (!out) return DIERR_INVALIDPARAM;
    wr32(out, 0);
    if (ARG(1) < 0x800) return 0x8878000Au;   /* DIERR_OLDDIRECTINPUTVERSION */
    if (!riid || rd32(riid) != 0xBF798031u) { rt_log("[dinput] DirectInput8Create: only IDirectInput8W is available"); return E_NOINTERFACE; }
    if (ARG(4)) return 0x80040110u;           /* CLASS_E_NOAGGREGATION */
    pthread_once(&di_once, build);
    di_refs++;
    wr32(out, di_guest);
    rt_log("[dinput] DirectInput8Create(version 0x%x)", ARG(1));
    return DI_OK;
}
