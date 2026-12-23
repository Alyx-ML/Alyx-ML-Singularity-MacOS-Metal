/* user32 windowing: window classes, HWNDs, per-thread message queues, window procedures, geometry,
 * focus, capture, cursor, keyboard state and low-level keyboard hooks.
 * Top-level windows are NSWindows (cocoa.m); child windows exist only here. Coordinates are pixels,
 * Windows-style (top-left of the primary display). In a headless run no NSWindow is made and the
 * window state exists only here.
 *
 * AppKit events become posted messages; a guest thread receives them in PeekMessage/GetMessage.
 * Messages that Windows sends synchronously from an API call (WM_CREATE, WM_SIZE in SetWindowPos ...)
 * are sent here too, on the calling thread. Messages from AppKit (moves, keys, activation) are posted.
 * TranslateMessage posts nothing: WM_CHAR/WM_SYSCHAR are posted right after their WM_KEYDOWN.
 * Ported from Recomp-Framework/runtime/window.c to the 32-bit guest. */
#include "rt.h"
#include "cocoa.h"
#include "pointer.h"
#include "user32.h"
#include <pthread.h>
#include <strings.h>
#include <time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern bool rt_headless;

/* ---------------- classes ---------------- */
typedef struct WClass {
    char *name; uint16_t atom; uint32_t style, proc, inst, icon, cursor, brush, menu, iconsm;
    int32_t cls_extra, wnd_extra; uint8_t *extra; int unicode;
} WClass;
static WClass *classes[512];
static int nclasses;
static pthread_mutex_t wmu = PTHREAD_MUTEX_INITIALIZER;

static char *str_arg(uint32_t p, int wide) { return wide ? gwcs_to_utf8(p) : gstrdup_host(p); }
static WClass *class_find(uint32_t name, int wide) {
    WClass *r = NULL;
    pthread_mutex_lock(&wmu);
    if (name && name < 0x10000) { for (int i = 0; i < nclasses; i++) if (classes[i]->atom == (uint16_t)name) r = classes[i]; }
    else if (name) {
        char *s = str_arg(name, wide);
        for (int i = 0; s && i < nclasses; i++) if (!strcasecmp(classes[i]->name, s)) r = classes[i];
        free(s);
    }
    pthread_mutex_unlock(&wmu);
    return r;
}
/* WNDCLASS: style +0, proc +4, cls_extra +8, wnd_extra +12, inst +16, icon +20, cursor +24, brush +28, menu +32, name +36
 * WNDCLASSEX: cbSize +0, then WNDCLASS from +4, iconsm +44 */
static uint16_t register_class(uint32_t wc, int ex, int wide) {
    uint32_t b = wc + (ex ? 4 : 0);
    uint32_t name = rd32(b + 36);
    if (class_find(name, wide)) { rt_set_last_error(1410); return 0; }   /* ERROR_CLASS_ALREADY_EXISTS */
    WClass *k = calloc(1, sizeof *k);
    if (!k) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    k->style = rd32(b); k->proc = rd32(b + 4);
    k->cls_extra = (int32_t)rd32(b + 8); k->wnd_extra = (int32_t)rd32(b + 12);
    k->inst = rd32(b + 16); k->icon = rd32(b + 20); k->cursor = rd32(b + 24); k->brush = rd32(b + 28); k->menu = rd32(b + 32);
    k->iconsm = ex ? rd32(wc + 44) : 0; k->unicode = wide;
    if (k->cls_extra < 0 || k->cls_extra > 40 || k->wnd_extra < 0 || k->wnd_extra > 40) {   /* Windows limits both to 40 bytes */
        free(k); rt_set_last_error(ERROR_INVALID_PARAMETER); return 0;
    }
    if (k->cls_extra > 0) k->extra = calloc(1, (size_t)k->cls_extra);
    char buf[16];
    if (name < 0x10000) { snprintf(buf, sizeof buf, "#%u", (unsigned)name); k->name = strdup(buf); }
    else k->name = str_arg(name, wide);
    if (!k->name) k->name = strdup("");
    pthread_mutex_lock(&wmu);
    if (nclasses == 512) { pthread_mutex_unlock(&wmu); free(k->extra); free(k->name); free(k); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    k->atom = (uint16_t)(0xC000 + nclasses);
    classes[nclasses++] = k;
    pthread_mutex_unlock(&wmu);
    rt_log("[user32] RegisterClass(\"%s\") -> atom 0x%x, proc 0x%08x", k->name, k->atom, k->proc);
    return k->atom;
}
STDCALL(user32, RegisterClassA, 1) { return register_class(ARG(0), 0, 0); }
STDCALL(user32, RegisterClassW, 1) { return register_class(ARG(0), 0, 1); }
STDCALL(user32, RegisterClassExW, 1) { return register_class(ARG(0), 1, 1); }

typedef struct Win Win;
static Win *win_by_class(WClass *k);
/* UnregisterClass(name, inst): fails while a window of the class exists */
static uint32_t unregister_class(uint32_t name, int wide) {
    WClass *k = class_find(name, wide);
    if (!k) { rt_set_last_error(1411); return 0; }   /* ERROR_CLASS_DOES_NOT_EXIST */
    if (win_by_class(k)) { rt_set_last_error(1412); return 0; }   /* ERROR_CLASS_HAS_WINDOWS */
    pthread_mutex_lock(&wmu);
    for (int i = 0; i < nclasses; i++) if (classes[i] == k) { classes[i] = classes[--nclasses]; break; }
    pthread_mutex_unlock(&wmu);
    free(k->name); free(k->extra); free(k);
    return 1;
}
STDCALL(user32, UnregisterClassA, 2) { return unregister_class(ARG(0), 0); }
STDCALL(user32, UnregisterClassW, 2) { return unregister_class(ARG(0), 1); }

/* ---------------- windows ---------------- */
struct Win {
    uint32_t hwnd; WClass *cls; uint32_t proc, parent, owner, id, inst, userdata;
    uint32_t style, exstyle, tid; int unicode, enabled;
    int32_t x, y, cw, ch;                 /* client rect: screen pixels (top-level), parent client (child) */
    uint8_t *extra; char *title; void *ns;
    uint32_t ns_style;                    /* the frame bits of the style (FRAME_BITS) that the native window has */
    int dialog; uint32_t dlg_result; int dlg_done;   /* dialog boxes (dialog.m) */
};
static Win *wins[MAXW];
static uint32_t g_active, g_focus, g_capture, g_cursor;

static Win *win_get(uint32_t h) {
    if (h < HWND_BASE || (h - HWND_BASE) % 16) return NULL;
    uint32_t i = (h - HWND_BASE) / 16;
    return i < MAXW ? wins[i] : NULL;
}
static Win *win_by_class(WClass *k) { for (int i = 0; i < MAXW; i++) if (wins[i] && wins[i]->cls == k) return wins[i]; return NULL; }
static int titled(uint32_t style) { return (style & WS_CAPTION) == WS_CAPTION; }
static int toplevel(const Win *w) { return !(w->style & WS_CHILD); }
/* The style bits that decide the frame of a native window. Windows calculates the frame again when a window moves or
 * changes size (WM_NCCALCSIZE), so a style that SetWindowLong changed takes effect at the next move or size change. */
#define FRAME_BITS (WS_CAPTION | WS_THICKFRAME | WS_MINIMIZEBOX)
static void apply_frame(Win *w) {
    if (!w->ns || !toplevel(w) || (w->style & FRAME_BITS) == w->ns_style) return;
    cocoa_window_set_style(w->ns, titled(w->style), !!(w->style & WS_THICKFRAME), !!(w->style & WS_MINIMIZEBOX));
    w->ns_style = w->style & FRAME_BITS;
}
static void insets(const Win *w, int *l, int *t, int *r, int *b) {
    if (w && !toplevel(w)) { *l = *t = *r = *b = 0; return; }
    uint32_t st = w ? w->style : WS_CAPTION;
    if (!titled(st) && !(st & WS_THICKFRAME)) { *l = *t = *r = *b = 0; return; }
    cocoa_frame_insets(titled(st), !!(st & WS_THICKFRAME), l, t, r, b);
}
static void sync_rect(Win *w) { if (w && w->ns) cocoa_window_get_client(w->ns, &w->x, &w->y, &w->cw, &w->ch); }
static void client_origin(Win *w, int32_t *x, int32_t *y) {
    *x = 0; *y = 0;
    for (int depth = 0; w && depth < 32; depth++) {
        if (toplevel(w)) { sync_rect(w); *x += w->x; *y += w->y; return; }
        *x += w->x; *y += w->y;
        w = win_get(w->parent);
    }
}
static uint32_t cur_tid(void) { return rt_current()->tid; }

uint32_t win_call_proc(CPU *c, uint32_t proc, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!proc) return 0;
    uint32_t a[4] = { h, msg, wp, lp };
    return rt_invoke(c, proc, 4, a);
}
uint32_t win_send(CPU *c, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp) {
    Win *w = win_get(h);
    return w ? win_call_proc(c, w->proc, h, msg, wp, lp) : 0;
}
static uint32_t pack(int32_t lo, int32_t hi) { return (uint32_t)(uint16_t)lo | (uint32_t)(uint16_t)hi << 16; }

/* ---------------- message queues ---------------- */
/* key 1: a key message of a key from AppKit (deliver_key); key_lr: its left or right virtual key (0: none) */
typedef struct { uint32_t hwnd, msg, wp, lp, time; int32_t x, y; uint8_t key, key_lr; } QMsg;
typedef struct { uint16_t mac; int down, repeat, nchars; uint16_t chars[16]; uint32_t hwnd, time; } RawKey;
typedef struct Queue { uint32_t tid; QMsg *q; int n, cap; int quit; uint32_t quit_code; RawKey *raw; int nraw, rawcap; } Queue;
static Queue *queues[512];
static int nqueues;
static pthread_mutex_t qmu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t qcv = PTHREAD_COND_INITIALIZER;
static uint32_t last_time; static int32_t last_x, last_y;

static uint32_t now_ms(void) { return (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000); }
static Queue *queue_for(uint32_t tid) {   /* qmu held */
    for (int i = 0; i < nqueues; i++) if (queues[i]->tid == tid) return queues[i];
    if (nqueues == 512) rt_fatal("more than 512 guest threads use window message queues");
    Queue *q = calloc(1, sizeof *q);
    if (!q) rt_fatal("out of host memory for a message queue");
    q->tid = tid;
    queues[nqueues++] = q;
    return q;
}
#define QUEUE_LIMIT 10000   /* Windows' default per-thread posted-message limit */
static int post_msg(uint32_t tid, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp, uint8_t key, uint8_t key_lr) {
    int x = 0, y = 0;
    if (!rt_headless) cocoa_cursor_pos(&x, &y);
    pthread_mutex_lock(&qmu);
    Queue *q = queue_for(tid);
    if (msg == WM_MOUSEMOVE && q->n && q->q[q->n - 1].msg == WM_MOUSEMOVE && q->q[q->n - 1].hwnd == h) q->n--;   /* coalesce */
    if (q->n >= QUEUE_LIMIT) { pthread_mutex_unlock(&qmu); rt_set_last_error(1816); return 0; }   /* ERROR_NOT_ENOUGH_QUOTA */
    if (q->n == q->cap) {
        int nc = q->cap ? q->cap * 2 : 64;
        QMsg *nq = realloc(q->q, sizeof(QMsg) * (size_t)nc);
        if (!nq) { pthread_mutex_unlock(&qmu); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        q->q = nq; q->cap = nc;
    }
    q->q[q->n++] = (QMsg){ h, msg, wp, lp, now_ms(), x, y, key, key_lr };
    pthread_cond_broadcast(&qcv);
    pthread_mutex_unlock(&qmu);
    return 1;
}
static int post(uint32_t tid, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp) { return post_msg(tid, h, msg, wp, lp, 0, 0); }
/* GetKeyState: the keyboard as of the key messages the game has retrieved (as on Windows, where the state changes as
 * a thread reads key messages from its queue). The game's key handler reads GetKeyState for the key of each
 * WM_KEYDOWN and WM_KEYUP and sends a press only when it differs from the state it remembers: with the live state
 * (keystate), the down and the up of a short press that reach the queue before the game handles the WM_KEYDOWN
 * read as "up" and the press is lost. */
static _Atomic uint8_t sync_state[256];   /* 0x80 down, 0x01 toggled */
static void sync_set(uint32_t vk, int down) {
    if (vk && vk < 256) sync_state[vk] = (uint8_t)((sync_state[vk] & 1) | (down ? 0x80 : 0));
}
/* a retrieved key message from deliver_key: the same changes as deliver_key made to keystate */
static void sync_key(const QMsg *m) {
    int down = m->msg == WM_KEYDOWN || m->msg == WM_SYSKEYDOWN;
    uint32_t vk = m->wp & 0xFF;
    if (vk == VK_CAPITAL && down) sync_state[VK_CAPITAL] ^= 1;
    sync_set(vk, down);
    if (m->key_lr) { sync_set(m->key_lr, down); sync_set(vk, (sync_state[m->key_lr ^ 1] & 0x80) || down); }
}
static uint32_t owner_tid(uint32_t h) { Win *w = win_get(h); return w ? w->tid : 0; }
static int is_descendant(uint32_t h, uint32_t ancestor) {
    for (int d = 0; d < 32; d++) { Win *w = win_get(h); if (!w || !(w->style & WS_CHILD)) return 0; h = w->parent; if (h == ancestor) return 1; }
    return 0;
}

/* ---------------- low-level keyboard hooks ----------------
 * WH_KEYBOARD_LL procedures run on the thread that installed them, while that thread retrieves messages.
 * AppKit key events wait as raw keys in that thread's queue; the hooks see each one first, and a key a
 * hook swallows (nonzero result) reaches neither window messages nor DirectInput. */
typedef struct { uint32_t handle, proc, tid; int type; } Hook;
static Hook hooks[16];
static uint32_t next_hook = 0x00A70001;
static uint32_t ll_hook_tid(void) {   /* qmu held */
    for (int i = 0; i < 16; i++) if (hooks[i].handle && hooks[i].type == 13) return hooks[i].tid;
    return 0;
}
STDCALL(user32, SetWindowsHookExW, 4) {
    int type = (int32_t)ARG(0); uint32_t proc = ARG(1), tid = ARG(3);
    if (type != 13) {   /* WH_KEYBOARD_LL is the only hook type the game installs */
        rt_log("[user32] SetWindowsHookExW(type %d) is not supported", type);
        rt_set_last_error(ERROR_CALL_NOT_IMPLEMENTED);
        return 0;
    }
    if (tid) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }   /* low-level hooks are global */
    pthread_mutex_lock(&qmu);
    int slot = -1;
    for (int i = 0; i < 16; i++) if (!hooks[i].handle) { slot = i; break; }
    uint32_t h = 0;
    if (slot >= 0) { h = next_hook++; hooks[slot] = (Hook){ h, proc, cur_tid(), type }; }
    pthread_mutex_unlock(&qmu);
    if (!h) { rt_set_last_error(1428); return 0; }   /* ERROR_HOOK_NEEDS_HMOD: no free hook slot */
    rt_log("[user32] SetWindowsHookExW(WH_KEYBOARD_LL, proc 0x%08x) -> 0x%x", proc, h);
    return h;
}
STDCALL(user32, UnhookWindowsHookEx, 1) {
    int ok = 0;
    pthread_mutex_lock(&qmu);
    for (int i = 0; i < 16; i++) if (hooks[i].handle && hooks[i].handle == ARG(0)) { hooks[i].handle = 0; ok = 1; }
    pthread_mutex_unlock(&qmu);
    if (!ok) rt_set_last_error(1404);   /* ERROR_INVALID_HOOK_HANDLE */
    return ok;
}
/* CallNextHookEx(hhk, code, wp, lp): the next low-level hook after hhk, or 0 at the end of the chain */
static uint32_t call_hooks_from(CPU *c, int start, uint32_t code, uint32_t wp, uint32_t lp) {
    for (int i = start; i < 16; i++) {
        Hook hk;
        pthread_mutex_lock(&qmu); hk = hooks[i]; pthread_mutex_unlock(&qmu);
        if (!hk.handle || hk.type != 13) continue;
        uint32_t a[3] = { code, wp, lp };
        return rt_invoke(c, hk.proc, 3, a);
    }
    return 0;
}
STDCALL(user32, CallNextHookEx, 4) {
    int start = 16;
    pthread_mutex_lock(&qmu);
    for (int i = 0; i < 16; i++) if (hooks[i].handle == ARG(0)) start = i + 1;
    pthread_mutex_unlock(&qmu);
    return call_hooks_from(c, start, ARG(1), ARG(2), ARG(3));
}

/* ---------------- timers (WM_TIMER for SetTimer windows; none of the game's imports) ---------------- */

/* MSG: hwnd +0, message +4, wParam +8, lParam +12, time +16, pt +20 */
static void put_msg(uint32_t m, const QMsg *q) {
    wr32(m, q->hwnd); wr32(m + 4, q->msg); wr32(m + 8, q->wp); wr32(m + 12, q->lp);
    wr32(m + 16, q->time); wr32(m + 20, (uint32_t)q->x); wr32(m + 24, (uint32_t)q->y);
    last_time = q->time; last_x = q->x; last_y = q->y;
}
static void deliver_key(uint32_t h, const RawKey *k);
/* run the low-level hooks of this thread over its waiting raw keys, then turn them into messages */
static void process_raw_keys(CPU *c, Queue *q) {   /* qmu held on entry and exit */
    while (q->nraw) {
        RawKey k = q->raw[0];
        memmove(q->raw, q->raw + 1, sizeof(RawKey) * (size_t)(q->nraw - 1));
        q->nraw--;
        pthread_mutex_unlock(&qmu);
        uint32_t vk, scan; int ext;
        user32_key_info(k.mac, &vk, &scan, &ext);
        int swallow = 0;
        if (vk) {
            /* KBDLLHOOKSTRUCT on the guest stack: vkCode, scanCode, flags (LLKHF_EXTENDED 1, LLKHF_UP 0x80), time, extra */
            uint32_t sp = c->esp; c->esp -= 32; uint32_t p = c->esp;
            wr32(p, vk); wr32(p + 4, scan); wr32(p + 8, (ext ? 1u : 0u) | (k.down ? 0u : 0x80u)); wr32(p + 12, k.time); wr32(p + 16, 0);
            int alt = user32_key_down(VK_MENU) || (vk == VK_MENU && k.down);
            uint32_t wm = (alt || vk == VK_F10) ? (k.down ? WM_SYSKEYDOWN : WM_SYSKEYUP) : (k.down ? WM_KEYDOWN : WM_KEYUP);
            swallow = call_hooks_from(c, 0, 0 /* HC_ACTION */, wm, p) != 0;
            c->esp = sp;
        }
        if (!swallow) deliver_key(k.hwnd, &k);
        pthread_mutex_lock(&qmu);
    }
}
static int peek(CPU *c, uint32_t m, uint32_t hf, uint32_t mn, uint32_t mx, int remove) {
    uint32_t tid = cur_tid();
    pthread_mutex_lock(&qmu);
    Queue *q = queue_for(tid);
    process_raw_keys(c, q);
    for (int i = 0; i < q->n; i++) {
        QMsg *e = &q->q[i];
        if (hf == 0xFFFFFFFFu ? e->hwnd != 0 : hf && e->hwnd != hf && !is_descendant(e->hwnd, hf)) continue;
        if ((mn || mx) && (e->msg < mn || e->msg > mx)) continue;
        QMsg got = *e;
        if (remove) {
            memmove(e, e + 1, sizeof(QMsg) * (size_t)(q->n - i - 1)); q->n--;
            if (got.key) sync_key(&got);
        }
        pthread_mutex_unlock(&qmu);
        put_msg(m, &got);
        return 1;
    }
    if (q->quit && (!(mn || mx) || (WM_QUIT >= mn && WM_QUIT <= mx))) {
        QMsg qm = { 0, WM_QUIT, q->quit_code, 0, now_ms(), 0, 0 };
        if (remove) q->quit = 0;
        pthread_mutex_unlock(&qmu);
        put_msg(m, &qm);
        return 1;
    }
    pthread_mutex_unlock(&qmu);
    return 0;
}
/* block until this thread's queue gets a message or a raw key */
static void wait_input(void) {
    uint32_t tid = cur_tid();
    pthread_mutex_lock(&qmu);
    Queue *q = queue_for(tid);
    while (!q->n && !q->quit && !q->nraw) pthread_cond_wait(&qcv, &qmu);
    pthread_mutex_unlock(&qmu);
}
/* PeekMessage(msg, hwnd, min, max, flags: PM_REMOVE 1) */
STDCALL(user32, PeekMessageA, 5) { return peek(c, ARG(0), ARG(1), ARG(2), ARG(3), ARG(4) & 1); }
STDCALL(user32, PeekMessageW, 5) { return peek(c, ARG(0), ARG(1), ARG(2), ARG(3), ARG(4) & 1); }
/* GetMessage(msg, hwnd, min, max): 0 on WM_QUIT */
uint32_t win_get_message(CPU *c, uint32_t m, uint32_t h, uint32_t mn, uint32_t mx) {
    while (!peek(c, m, h, mn, mx, 1)) wait_input();
    return rd32(m + 4) != WM_QUIT;
}
STDCALL(user32, GetMessageW, 4) { return win_get_message(c, ARG(0), ARG(1), ARG(2), ARG(3)); }
STDCALL(user32, TranslateMessage, 1) { uint32_t m = rd32(ARG(0) + 4); return m == WM_KEYDOWN || m == WM_SYSKEYDOWN; }
uint32_t win_dispatch(CPU *c, uint32_t m) {
    uint32_t h = rd32(m), msg = rd32(m + 4), wp = rd32(m + 8), lp = rd32(m + 12);
    if (msg == WM_TIMER && lp) { uint32_t a[4] = { h, WM_TIMER, wp, now_ms() }; return rt_invoke(c, lp, 4, a); }
    return win_send(c, h, msg, wp, lp);
}
STDCALL(user32, DispatchMessageW, 1) { return win_dispatch(c, ARG(0)); }
void win_post_quit(uint32_t code) {
    pthread_mutex_lock(&qmu); Queue *q = queue_for(cur_tid()); q->quit = 1; q->quit_code = code;
    pthread_cond_broadcast(&qcv); pthread_mutex_unlock(&qmu);
}
STDCALL(user32, PostQuitMessage, 1) { win_post_quit(ARG(0)); return 0; }
STDCALL(user32, PostMessageW, 4) {
    uint32_t h = ARG(0);
    if (h == HWND_BROADCAST) { for (int i = 0; i < MAXW; i++) if (wins[i] && toplevel(wins[i])) post(wins[i]->tid, wins[i]->hwnd, ARG(1), ARG(2), ARG(3)); return 1; }
    if (h && !win_get(h)) { rt_set_last_error(1400); return 0; }   /* ERROR_INVALID_WINDOW_HANDLE */
    return post(h ? owner_tid(h) : cur_tid(), h, ARG(1), ARG(2), ARG(3));
}
STDCALL(user32, PostThreadMessageW, 4) {
    uint32_t tid = ARG(0);
    if (!rt_thread_exists(tid)) { rt_set_last_error(1444); return 0; }   /* ERROR_INVALID_THREAD_ID */
    return post(tid, 0, ARG(1), ARG(2), ARG(3));
}

int win_post_thread(uint32_t tid, uint32_t msg, uint32_t wp, uint32_t lp) { return rt_thread_exists(tid) ? post(tid, 0, msg, wp, lp) : 0; }

/* messages from AppKit (main thread) */
/* ClipCursor. The clip stays set while another app is active: pointer.c does not use it then (pointer_set_active). On
 * Windows the clip ends at an app switch, and the game sets it again when it handles its focus messages. A game that is
 * busy (it loads a level) handles these messages after the player is back. It then reads its own focus as unchanged and
 * the whole screen as the clip, which is the clip that it wants in full screen, and does not call ClipCursor. */
static int32_t clip_rect[4]; static int clip_on;
static void release_held_keys(uint32_t h);
void win_from_cocoa(uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp) {
    if (!h) {   /* application-wide: every top-level window */
        for (int i = 0; i < MAXW; i++) if (wins[i] && toplevel(wins[i])) post(wins[i]->tid, wins[i]->hwnd, msg, wp, lp);
        return;
    }
    Win *w = win_get(h);
    if (!w) return;
    if (msg == WM_ACTIVATE && !wp) release_held_keys(h);   /* the game gets the key messages before this message */
    if (msg == WM_ACTIVATE) { if (wp) g_active = g_focus = h; else if (g_active == h) g_active = g_focus = 0; }
    post(w->tid, h, msg, wp, lp);
}

/* ---------------- DefWindowProc ---------------- */
static void destroy_window(CPU *c, uint32_t h);
static void apply_show(CPU *c, Win *w, int cmd);
static void apply_cursor(uint32_t h);
static uint32_t def_proc(CPU *c, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp, int wide) {
    Win *w = win_get(h);
    switch (msg) {
    case WM_NCCREATE: return 1;
    case WM_CLOSE: destroy_window(c, h); return 0;
    case WM_SYSCOMMAND:
        switch (wp & 0xFFF0) {
        case 0xF060: win_send(c, h, WM_CLOSE, 0, 0); return 0;                   /* SC_CLOSE */
        case 0xF020: if (w && w->ns) cocoa_window_minimize(w->ns, 1); return 0;  /* SC_MINIMIZE */
        case 0xF030: if (w && w->ns) cocoa_window_zoom(w->ns, 1); return 0;      /* SC_MAXIMIZE */
        case 0xF120: if (w && w->ns) { cocoa_window_minimize(w->ns, 0); cocoa_window_zoom(w->ns, 0); } return 0;   /* SC_RESTORE */
        default: return 0;
        }
    case WM_SYSKEYDOWN: if (wp == VK_F4 && (lp & (1u << 29))) win_send(c, h, WM_SYSCOMMAND, 0xF060, 0); return 0;   /* Alt+F4 */
    case WM_NCHITTEST: return 1;           /* HTCLIENT */
    case WM_SETCURSOR:   /* over the client area the class cursor comes back */
        if ((lp & 0xFFFF) == 1 && w && w->cls && w->cls->cursor) apply_cursor(w->cls->cursor);
        return 0;
    case WM_NCACTIVATE: return 1;
    case WM_MOUSEACTIVATE: return 1;       /* MA_ACTIVATE */
    case WM_ERASEBKGND: return w && w->cls && w->cls->brush ? (uint32_t)gdi_fill_with_brush(h, w->cls->brush) : 0;
    case WM_PAINT: { uint32_t sp = c->esp; c->esp -= 64; user32_begin_paint(c, h, c->esp); user32_end_paint(h); c->esp = sp; return 0; }
    case WM_WINDOWPOSCHANGED: return 0;
    case WM_GETMINMAXINFO: return 0;
    case WM_GETTEXTLENGTH: return w && w->title ? (uint32_t)strlen(w->title) : 0;
    case WM_GETTEXT: {
        if (!w || !wp) return 0;
        const char *t = w->title ? w->title : "";
        if (wide) return utf8_to_gwcs(t, lp, wp);
        return gstrcpy_n(lp, t, wp);
    }
    case WM_SETTEXT:
        if (w) {
            char *nt = lp ? str_arg(lp, wide) : strdup("");
            if (!nt) return 0;
            free(w->title); w->title = nt;
            if (w->ns) cocoa_window_set_title(w->ns, w->title);
            if (w->dialog || (w->parent && win_get(w->parent) && win_get(w->parent)->dialog)) user32_dialog_text_changed(h);
        }
        return 1;
    default: return 0;
    }
}
STDCALL(user32, DefWindowProcA, 4) { return def_proc(c, ARG(0), ARG(1), ARG(2), ARG(3), 0); }
STDCALL(user32, DefWindowProcW, 4) { return def_proc(c, ARG(0), ARG(1), ARG(2), ARG(3), 1); }
uint32_t win_def_proc(CPU *c, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp) { return def_proc(c, h, msg, wp, lp, 1); }

/* ---------------- create / destroy ---------------- */
uint32_t win_create(CPU *c, uint32_t ex, uint32_t clsname, uint32_t title, uint32_t style, int32_t x, int32_t y,
                    int32_t ww, int32_t hh, uint32_t parent, uint32_t menu, uint32_t inst, uint32_t param, int wide,
                    uint32_t proc_override, int dialog) {
    WClass *k = proc_override ? NULL : class_find(clsname, wide);
    if (!k && !proc_override) {
        char *n = clsname >= 0x10000 ? str_arg(clsname, wide) : strdup("#atom");
        rt_log("[user32] CreateWindowEx: unknown class \"%s\"", n ? n : "?"); free(n);
        rt_set_last_error(1407); return 0;   /* ERROR_CANNOT_FIND_WND_CLASS */
    }
    if (parent == HWND_MESSAGE) { parent = 0; style |= WS_CHILD; style &= ~WS_VISIBLE; }
    Win *w = calloc(1, sizeof *w);
    if (!w) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    w->cls = k; w->proc = proc_override ? proc_override : k->proc; w->style = style; w->exstyle = ex; w->inst = inst;
    w->unicode = wide; w->enabled = !(style & WS_DISABLED); w->dialog = dialog;
    w->tid = cur_tid();
    if (style & WS_CHILD) { w->parent = parent; w->id = menu; } else w->owner = parent;
    w->title = title ? (title < 0x10000 ? strdup("") : str_arg(title, wide)) : strdup("");
    if (!w->title) w->title = strdup("");
    if (k && k->wnd_extra > 0) w->extra = calloc(1, (size_t)k->wnd_extra);
    pthread_mutex_lock(&wmu);
    int slot = -1;
    for (int i = 0; i < MAXW; i++) if (!wins[i]) { slot = i; break; }
    if (slot >= 0) { w->hwnd = HWND_BASE + 16u * (uint32_t)slot; wins[slot] = w; }
    pthread_mutex_unlock(&wmu);
    if (slot < 0) { free(w->title); free(w->extra); free(w); rt_set_last_error(1158); return 0; }   /* ERROR_NO_MORE_USER_HANDLES */
    uint32_t h = w->hwnd;

    /* geometry: the caller gives the outer window rect; the client is that minus the frame */
    int32_t sr[4]; display_primary_rect(sr);
    int l, t, r, b; insets(w, &l, &t, &r, &b);
    if (ww == CW_USEDEFAULT || ww <= 0) { ww = 1280 + l + r; hh = 720 + t + b; }
    if (x == CW_USEDEFAULT) { x = sr[0] + (sr[2] - sr[0] - ww) / 2; y = sr[1] + (sr[3] - sr[1] - hh) / 2; }
    w->x = x + l; w->y = y + t; w->cw = ww - l - r; w->ch = hh - t - b;
    if (w->cw < 1) w->cw = 1;
    if (w->ch < 1) w->ch = 1;
    if (toplevel(w) && !rt_headless && !dialog)   /* a dialog box is shown by dialog.m's own panel */
        w->ns = cocoa_window_new(h, w->x, w->y, w->cw, w->ch, titled(style), !!(style & WS_THICKFRAME), !!(style & WS_MINIMIZEBOX), w->title);
    w->ns_style = style & FRAME_BITS;
    rt_log("[user32] CreateWindowEx(\"%s\", \"%s\", style 0x%x, ex 0x%x) -> 0x%x, client %dx%d at (%d,%d)%s",
           k ? k->name : "#dialog", w->title, style, ex, h, w->cw, w->ch, w->x, w->y,
           toplevel(w) ? (w->ns ? "" : " (headless: no NSWindow)") : " (child)");

    if (!dialog) {
        /* CREATESTRUCT: params +0, inst +4, menu +8, parent +12, cy +16, cx +20, y +24, x +28, style +32, name +36, class +40, ex +44 */
        uint32_t sp = c->esp; c->esp -= 64; uint32_t p = c->esp;
        wr32(p, param); wr32(p + 4, inst); wr32(p + 8, menu); wr32(p + 12, parent);
        wr32(p + 16, (uint32_t)hh); wr32(p + 20, (uint32_t)ww); wr32(p + 24, (uint32_t)y); wr32(p + 28, (uint32_t)x);
        wr32(p + 32, style); wr32(p + 36, title); wr32(p + 40, clsname); wr32(p + 44, ex);
        uint32_t ok = win_send(c, h, WM_NCCREATE, 0, p);
        if (ok && win_get(h) && (int32_t)win_send(c, h, WM_CREATE, 0, p) == -1) ok = 0;
        c->esp = sp;
        if (!ok) { rt_log("[user32] window 0x%x refused creation", h); destroy_window(c, h); return 0; }
        if (!win_get(h)) return 0;
        win_send(c, h, WM_SIZE, 0, pack(w->cw, w->ch));
        win_send(c, h, WM_MOVE, 0, pack(w->x, w->y));
        if (style & WS_VISIBLE) { w->style &= ~WS_VISIBLE; apply_show(c, w, (style & WS_MAXIMIZE) ? 3 : (style & WS_MINIMIZE) ? 2 : 1); }
    }
    return h;
}
/* CreateWindowEx(exstyle, class, title, style, x, y, w, h, parent, menu, inst, param) */
STDCALL(user32, CreateWindowExA, 12) {
    return win_create(c, ARG(0), ARG(1), ARG(2), ARG(3), (int32_t)ARG(4), (int32_t)ARG(5), (int32_t)ARG(6), (int32_t)ARG(7),
                      ARG(8), ARG(9), ARG(10), ARG(11), 0, 0, 0);
}
STDCALL(user32, CreateWindowExW, 12) {
    return win_create(c, ARG(0), ARG(1), ARG(2), ARG(3), (int32_t)ARG(4), (int32_t)ARG(5), (int32_t)ARG(6), (int32_t)ARG(7),
                      ARG(8), ARG(9), ARG(10), ARG(11), 1, 0, 0);
}

static void destroy_window(CPU *c, uint32_t h) {
    Win *w = win_get(h);
    if (!w) return;
    for (int i = 0; i < MAXW; i++)   /* children and owned windows first */
        if (wins[i] && (wins[i]->parent == h || wins[i]->owner == h)) destroy_window(c, wins[i]->hwnd);
    win_send(c, h, WM_DESTROY, 0, 0);
    win_send(c, h, WM_NCDESTROY, 0, 0);
    pthread_mutex_lock(&wmu);
    wins[(h - HWND_BASE) / 16] = NULL;
    pthread_mutex_unlock(&wmu);
    if (g_active == h) g_active = 0;
    if (g_focus == h) g_focus = 0;
    if (g_capture == h) g_capture = 0;
    gdi_window_destroyed(h);
    if (w->ns) cocoa_window_free(w->ns);
    free(w->title); free(w->extra); free(w);
}
void win_destroy(CPU *c, uint32_t h) { destroy_window(c, h); }
STDCALL(user32, DestroyWindow, 1) { if (!win_get(ARG(0))) { rt_set_last_error(1400); return 0; } destroy_window(c, ARG(0)); return 1; }

void win_relayout(void) {
    for (int i = 0; i < MAXW; i++) {
        Win *w = wins[i];
        if (w && w->ns && toplevel(w)) cocoa_window_set_client(w->ns, w->x, w->y, w->cw, w->ch);
    }
}
void *win_native(uint32_t h) {
    Win *w = win_get(h);
    while (w && !toplevel(w)) w = win_get(w->parent);
    return w ? w->ns : NULL;
}
int win_client_size(uint32_t h, int *cw, int *ch) {
    Win *w = win_get(h);
    if (!w) return 0;
    sync_rect(w);
    *cw = w->cw; *ch = w->ch;
    return 1;
}
int win_exists(uint32_t h) { return win_get(h) != NULL; }
uint32_t win_parent(uint32_t h) { Win *w = win_get(h); return w && (w->style & WS_CHILD) ? w->parent : 0; }
uint32_t win_id(uint32_t h) { Win *w = win_get(h); return w ? w->id : 0; }
const char *win_title(uint32_t h) { Win *w = win_get(h); return w ? w->title : NULL; }
uint32_t win_style(uint32_t h) { Win *w = win_get(h); return w ? w->style : 0; }
void win_child_rect(uint32_t h, int32_t *x, int32_t *y, int32_t *cw, int32_t *ch) {
    Win *w = win_get(h);
    if (!w) { *x = *y = *cw = *ch = 0; return; }
    *x = w->x; *y = w->y; *cw = w->cw; *ch = w->ch;
}
void win_dialog_end(uint32_t h, uint32_t result) { Win *w = win_get(h); if (w) { w->dlg_result = result; w->dlg_done = 1; } }
int win_dialog_done(uint32_t h, uint32_t *result) { Win *w = win_get(h); if (!w) return -1; *result = w->dlg_result; return w->dlg_done; }
int win_is_dialog(uint32_t h) { Win *w = win_get(h); return w && w->dialog; }
uint32_t win_find_child_id(uint32_t parent, uint32_t id) {
    for (int i = 0; i < MAXW; i++) if (wins[i] && (wins[i]->style & WS_CHILD) && wins[i]->parent == parent && wins[i]->id == id) return wins[i]->hwnd;
    return 0;
}
/* post a WM_COMMAND-style message from the dialog UI to the dialog's thread */
void win_post(uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp) { Win *w = win_get(h); if (w) post(w->tid, h, msg, wp, lp); }

/* ---------------- show / position ---------------- */
static void apply_show(CPU *c, Win *w, int cmd) {
    if (toplevel(w)) rt_log("[user32] ShowWindow(0x%x \"%s\", %d)", w->hwnd, w->title, cmd);
    int show = cmd != 0, activate = cmd != 4 && cmd != 7 && cmd != 8 && cmd != 0;
    int was = !!(w->style & WS_VISIBLE);
    if (show != was) win_send(c, w->hwnd, WM_SHOWWINDOW, (uint32_t)show, 0);
    if (show) w->style |= WS_VISIBLE; else w->style &= ~WS_VISIBLE;
    if (show && activate && toplevel(w)) g_active = g_focus = w->hwnd;
    if (!w->ns) return;
    if (cmd == 2 || cmd == 6 || cmd == 7) { cocoa_window_show(w->ns, 1, 0); cocoa_window_minimize(w->ns, 1); return; }
    cocoa_window_show(w->ns, show, activate);
    if (cmd == 3) cocoa_window_zoom(w->ns, 1);
    if (cmd == 9 || cmd == 1) cocoa_window_minimize(w->ns, 0);
}
/* ShowWindow(hwnd, cmd) -> was visible */
STDCALL(user32, ShowWindow, 2) {
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    int was = !!(w->style & WS_VISIBLE);
    apply_show(c, w, (int)ARG(1));
    return (uint32_t)was;
}
/* UpdateWindow: a window with an invalid region gets WM_PAINT now */
STDCALL(user32, UpdateWindow, 1) {
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    if (gdi_window_needs_paint(w->hwnd)) win_send(c, w->hwnd, WM_PAINT, 0, 0);
    return 1;
}
/* InvalidateRect(hwnd, rect, erase): the window gets WM_PAINT (posted; delivered before input like Windows' paint priority is not modelled) */
STDCALL(user32, InvalidateRect, 3) {
    uint32_t h = ARG(0);
    if (!h) {   /* NULL: every window */
        for (int i = 0; i < MAXW; i++) if (wins[i] && !gdi_window_needs_paint(wins[i]->hwnd)) { gdi_window_invalidate(wins[i]->hwnd); post(wins[i]->tid, wins[i]->hwnd, WM_PAINT, 0, 0); }
        return 1;
    }
    Win *w = win_get(h);
    if (!w) { rt_set_last_error(1400); return 0; }
    if (!gdi_window_needs_paint(h)) { gdi_window_invalidate(h); post(w->tid, h, WM_PAINT, 0, 0); }
    return 1;
}
/* SetWindowPos(hwnd, after, x, y, cx, cy, flags): outer window rect */
static int set_window_pos(CPU *c, uint32_t h, uint32_t after, int32_t x, int32_t y, int32_t cx, int32_t cy, uint32_t fl) {
    Win *w = win_get(h);
    if (!w) { rt_set_last_error(1400); return 0; }
    if (toplevel(w)) rt_log("[user32] SetWindowPos(0x%x, after %d, %d,%d %dx%d, flags 0x%x)", h, (int32_t)after, x, y, cx, cy, fl);
    if ((fl & SWP_FRAMECHANGED) || !(fl & SWP_NOSIZE) || !(fl & SWP_NOMOVE)) apply_frame(w);
    int l, t, r, b; insets(w, &l, &t, &r, &b);
    sync_rect(w);
    int32_t ox = w->x, oy = w->y, ow = w->cw, oh = w->ch;
    int32_t nx = (fl & SWP_NOMOVE) ? w->x : x + l, ny = (fl & SWP_NOMOVE) ? w->y : y + t;
    int32_t ncw = (fl & SWP_NOSIZE) ? w->cw : cx - l - r, nch = (fl & SWP_NOSIZE) ? w->ch : cy - t - b;
    if (ncw < 1) ncw = 1;
    if (nch < 1) nch = 1;
    if (w->ns) {
        if (!(fl & SWP_NOSIZE) || !(fl & SWP_NOMOVE) || (fl & SWP_FRAMECHANGED)) cocoa_window_set_client(w->ns, nx, ny, ncw, nch);
        sync_rect(w);
    } else { w->x = nx; w->y = ny; w->cw = ncw; w->ch = nch; }
    if (w->cw != ow || w->ch != oh) win_send(c, w->hwnd, WM_SIZE, 0, pack(w->cw, w->ch));
    if (w->x != ox || w->y != oy) win_send(c, w->hwnd, WM_MOVE, 0, pack(w->x, w->y));
    if (fl & SWP_SHOWWINDOW) apply_show(c, w, (fl & SWP_NOACTIVATE) ? 8 : 5);
    else if (fl & SWP_HIDEWINDOW) apply_show(c, w, 0);
    else if (!(fl & SWP_NOZORDER) && w->ns && (after == 0 || after == 0xFFFFFFFFu) && (w->style & WS_VISIBLE) && !(fl & SWP_NOACTIVATE)) cocoa_window_activate(w->ns);
    return 1;
}
STDCALL(user32, SetWindowPos, 7) { return (uint32_t)set_window_pos(c, ARG(0), ARG(1), (int32_t)ARG(2), (int32_t)ARG(3), (int32_t)ARG(4), (int32_t)ARG(5), ARG(6)); }
static void put_rect(uint32_t p, int32_t l, int32_t t, int32_t r, int32_t b) { wr32(p, (uint32_t)l); wr32(p + 4, (uint32_t)t); wr32(p + 8, (uint32_t)r); wr32(p + 12, (uint32_t)b); }
STDCALL(user32, GetClientRect, 2) {
    if (ARG(0) == DESKTOP_HWND) { int32_t r[4]; display_primary_rect(r); put_rect(ARG(1), 0, 0, r[2] - r[0], r[3] - r[1]); return 1; }
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    sync_rect(w);
    put_rect(ARG(1), 0, 0, w->cw, w->ch);
    return 1;
}
STDCALL(user32, GetWindowRect, 2) {
    if (ARG(0) == DESKTOP_HWND) { int32_t r[4]; display_primary_rect(r); put_rect(ARG(1), r[0], r[1], r[2], r[3]); return 1; }
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    int32_t x, y; client_origin(w, &x, &y);
    int l, t, r, b; insets(w, &l, &t, &r, &b);
    put_rect(ARG(1), x - l, y - t, x + w->cw + r, y + w->ch + b);
    return 1;
}
/* AdjustWindowRect(rect, style, menu) */
STDCALL(user32, AdjustWindowRect, 3) {
    uint32_t rc = ARG(0), style = ARG(1);
    if (style & WS_CHILD) return 1;
    if (!titled(style) && !(style & WS_THICKFRAME)) return 1;
    int l, t, r, b; cocoa_frame_insets(titled(style), !!(style & WS_THICKFRAME), &l, &t, &r, &b);
    put_rect(rc, (int32_t)rd32(rc) - l, (int32_t)rd32(rc + 4) - t, (int32_t)rd32(rc + 8) + r, (int32_t)rd32(rc + 12) + b);
    return 1;
}
STDCALL(user32, ClientToScreen, 2) {
    Win *w = win_get(ARG(0)); int32_t x = 0, y = 0;
    if (!w && ARG(0) != DESKTOP_HWND) { rt_set_last_error(1400); return 0; }
    if (w) client_origin(w, &x, &y);
    wr32(ARG(1), rd32(ARG(1)) + (uint32_t)x); wr32(ARG(1) + 4, rd32(ARG(1) + 4) + (uint32_t)y);
    return 1;
}
STDCALL(user32, ScreenToClient, 2) {
    Win *w = win_get(ARG(0)); int32_t x = 0, y = 0;
    if (!w && ARG(0) != DESKTOP_HWND) { rt_set_last_error(1400); return 0; }
    if (w) client_origin(w, &x, &y);
    wr32(ARG(1), rd32(ARG(1)) - (uint32_t)x); wr32(ARG(1) + 4, rd32(ARG(1) + 4) - (uint32_t)y);
    return 1;
}
/* MapWindowPoints(from, to, points, n) -> packed (dx, dy) */
STDCALL(user32, MapWindowPoints, 4) {
    int32_t fx = 0, fy = 0, tx = 0, ty = 0;
    Win *f = win_get(ARG(0)), *t = win_get(ARG(1));
    if (f) client_origin(f, &fx, &fy);
    if (t) client_origin(t, &tx, &ty);
    int32_t dx = fx - tx, dy = fy - ty;
    for (uint32_t i = 0; i < ARG(3); i++) { uint32_t p = ARG(2) + 8u * i; wr32(p, rd32(p) + (uint32_t)dx); wr32(p + 4, rd32(p + 4) + (uint32_t)dy); }
    rt_set_last_error(0);
    return pack(dx, dy);
}
/* WINDOWPLACEMENT: length +0, flags +4, showCmd +8, ptMin +12, ptMax +20, rcNormal +28 */
STDCALL(user32, GetWindowPlacement, 2) {
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    int mn = 0, zm = 0, vis = !!(w->style & WS_VISIBLE);
    if (w->ns) cocoa_window_state(w->ns, &mn, &zm, &vis);
    uint32_t p = ARG(1); memset(G(p + 4), 0, 40);
    wr32(p + 8, mn ? 2 : zm ? 3 : 1);
    wr32(p + 12, 0xFFFFFFFFu); wr32(p + 16, 0xFFFFFFFFu); wr32(p + 20, 0xFFFFFFFFu); wr32(p + 24, 0xFFFFFFFFu);
    int32_t x, y; client_origin(w, &x, &y); int l, t, r, b; insets(w, &l, &t, &r, &b);
    put_rect(p + 28, x - l, y - t, x + w->cw + r, y + w->ch + b);
    return 1;
}
STDCALL(user32, SetWindowPlacement, 2) {
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    uint32_t p = ARG(1); int l, t, r, b; insets(w, &l, &t, &r, &b);
    int32_t rl = (int32_t)rd32(p + 28), rt = (int32_t)rd32(p + 32), rr = (int32_t)rd32(p + 36), rb = (int32_t)rd32(p + 40);
    int32_t ncw = rr - rl - l - r, nch = rb - rt - t - b;
    if (ncw < 1) ncw = 1;
    if (nch < 1) nch = 1;
    apply_frame(w);
    if (w->ns) { cocoa_window_set_client(w->ns, rl + l, rt + t, ncw, nch); sync_rect(w); }
    else { w->x = rl + l; w->y = rt + t; w->cw = ncw; w->ch = nch; }
    apply_show(c, w, (int)rd32(p + 8));
    return 1;
}
STDCALL(user32, IsIconic, 1) { Win *w = win_get(ARG(0)); int mn = 0, zm = 0, v = 0; if (w && w->ns) cocoa_window_state(w->ns, &mn, &zm, &v); return (uint32_t)mn; }

/* ---------------- window data ----------------
 * Window extra bytes live in host memory (they are not visible to the guest on Windows either). */
static uint32_t extra_get(Win *w, int32_t idx) { uint32_t v; memcpy(&v, w->extra + idx, 4); return v; }
static uint32_t get_long(Win *w, int32_t idx) {
    switch (idx) {
    case GWL_WNDPROC: return w->proc;
    case GWL_HINSTANCE: return w->inst;
    case GWL_HWNDPARENT: return w->style & WS_CHILD ? w->parent : w->owner;
    case GWL_ID: return w->id;
    case GWL_STYLE: return w->style;
    case GWL_EXSTYLE: return w->exstyle;
    case GWL_USERDATA: return w->userdata;
    default:
        if (idx >= 0 && w->extra && w->cls && idx + 4 <= w->cls->wnd_extra) return extra_get(w, idx);
        rt_set_last_error(1413); return 0;   /* ERROR_INVALID_INDEX */
    }
}
static uint32_t set_long(Win *w, int32_t idx, uint32_t v) {
    if (idx >= 0 && !(w->extra && w->cls && idx + 4 <= w->cls->wnd_extra)) { rt_set_last_error(1413); return 0; }
    uint32_t old = get_long(w, idx);
    switch (idx) {
    case GWL_WNDPROC: w->proc = v; break;
    case GWL_HINSTANCE: w->inst = v; break;
    case GWL_HWNDPARENT: if (w->style & WS_CHILD) w->parent = v; else w->owner = v; break;
    case GWL_ID: w->id = v; break;
    case GWL_STYLE: {
        uint32_t vis = w->style & WS_VISIBLE;
        w->style = (v & ~WS_VISIBLE) | vis;   /* visibility changes only through ShowWindow */
        rt_log("[user32] SetWindowLong(0x%x, GWL_STYLE, 0x%x)", w->hwnd, v);
        break;
    }
    case GWL_EXSTYLE: w->exstyle = v; break;
    case GWL_USERDATA: w->userdata = v; break;
    default: memcpy(w->extra + idx, &v, 4); break;
    }
    rt_set_last_error(0);
    return old;
}
STDCALL(user32, GetWindowLongA, 2) { Win *w = win_get(ARG(0)); if (!w) { rt_set_last_error(1400); return 0; } return get_long(w, (int32_t)ARG(1)); }
STDCALL(user32, GetWindowLongW, 2) { Win *w = win_get(ARG(0)); if (!w) { rt_set_last_error(1400); return 0; } return get_long(w, (int32_t)ARG(1)); }
STDCALL(user32, SetWindowLongW, 3) { Win *w = win_get(ARG(0)); if (!w) { rt_set_last_error(1400); return 0; } return set_long(w, (int32_t)ARG(1), ARG(2)); }
/* GetClassLong(hwnd, index): GCL_MENUNAME -8, HBRBACKGROUND -10, HCURSOR -12, HICON -14, HMODULE -16,
 * CBWNDEXTRA -18, CBCLSEXTRA -20, WNDPROC -24, STYLE -26, ATOM -32, HICONSM -34 */
STDCALL(user32, GetClassLongA, 2) {
    Win *w = win_get(ARG(0)); int32_t idx = (int32_t)ARG(1);
    if (!w) { rt_set_last_error(1400); return 0; }
    WClass *k = w->cls;
    if (!k) { rt_set_last_error(1413); return 0; }
    switch (idx) {
    case -8: return k->menu; case -10: return k->brush; case -12: return k->cursor; case -14: return k->icon;
    case -16: return k->inst; case -18: return (uint32_t)k->wnd_extra; case -20: return (uint32_t)k->cls_extra;
    case -24: return k->proc; case -26: return k->style; case -32: return k->atom; case -34: return k->iconsm;
    default:
        if (idx >= 0 && k->extra && idx + 4 <= k->cls_extra) { uint32_t v; memcpy(&v, k->extra + idx, 4); return v; }
        rt_set_last_error(1413); return 0;
    }
}
STDCALL(user32, SetWindowTextW, 2) {
    if (!win_get(ARG(0))) { rt_set_last_error(1400); return 0; }
    return win_send(c, ARG(0), WM_SETTEXT, 0, ARG(1));
}

/* ---------------- hierarchy / state ---------------- */
STDCALL(user32, GetDesktopWindow, 0) { return DESKTOP_HWND; }
STDCALL(user32, IsWindowVisible, 1) {
    Win *w = win_get(ARG(0)); int v = 1;
    Win *q = w;
    for (int d = 0; q && d < 32; d++) { if (!(q->style & WS_VISIBLE)) { v = 0; break; } if (toplevel(q)) break; q = win_get(q->parent); }
    return w && v;
}
/* GetWindow(hwnd, cmd): GW_HWNDFIRST 0, GW_HWNDLAST 1, GW_HWNDNEXT 2, GW_HWNDPREV 3, GW_OWNER 4, GW_CHILD 5 */
STDCALL(user32, GetWindow, 2) {
    uint32_t h = ARG(0);
    Win *w = win_get(h);
    if (!w) { rt_set_last_error(1400); return 0; }
    int i0 = (int)((h - HWND_BASE) / 16);
    switch (ARG(1)) {
    case 4: return toplevel(w) ? w->owner : 0;
    case 5: for (int i = 0; i < MAXW; i++) if (wins[i] && (wins[i]->style & WS_CHILD) && wins[i]->parent == h) return wins[i]->hwnd; return 0;
    case 0: case 1: case 2: case 3: {
        int same = 0;
        for (int k = 0; k < MAXW; k++) {
            int i = ARG(1) == 0 ? k : ARG(1) == 1 ? MAXW - 1 - k : ARG(1) == 2 ? i0 + 1 + k : i0 - 1 - k;
            if (i < 0 || i >= MAXW) break;
            Win *o = wins[i];
            if (o && toplevel(o) == toplevel(w) && (toplevel(w) || o->parent == w->parent)) { same = (int)o->hwnd; break; }
        }
        return (uint32_t)same;
    }
    default: rt_set_last_error(ERROR_INVALID_PARAMETER); return 0;
    }
}
/* GetTopWindow(hwnd): the first child (or, for NULL, the first top-level window) */
STDCALL(user32, GetTopWindow, 1) {
    uint32_t p = ARG(0);
    for (int i = 0; i < MAXW; i++)
        if (wins[i] && (p && p != DESKTOP_HWND ? (wins[i]->style & WS_CHILD) && wins[i]->parent == p : toplevel(wins[i]))) return wins[i]->hwnd;
    return 0;
}
STDCALL(user32, GetDlgItem, 2) {
    uint32_t h = win_find_child_id(ARG(0), ARG(1));
    if (!h) rt_set_last_error(1421);   /* ERROR_CONTROL_ID_NOT_FOUND */
    return h;
}
/* GetWindowThreadProcessId(hwnd, *pid) -> tid */
STDCALL(user32, GetWindowThreadProcessId, 2) {
    Win *w = win_get(ARG(0));
    if (!w) { rt_set_last_error(1400); return 0; }
    if (ARG(1)) wr32(ARG(1), rd32(rt_current()->teb + 0x20));
    return w->tid;
}

/* ---------------- activation / focus / capture ---------------- */
STDCALL(user32, GetActiveWindow, 0) { Win *w = win_get(g_active); return w && w->tid == cur_tid() ? g_active : 0; }
STDCALL(user32, GetForegroundWindow, 0) { return g_active; }
STDCALL(user32, GetFocus, 0) { Win *w = win_get(g_focus); return w && w->tid == cur_tid() ? g_focus : 0; }
static uint32_t activate(CPU *c, uint32_t h) {
    uint32_t prev = g_active; Win *w = win_get(h);
    while (w && !toplevel(w)) w = win_get(w->parent);
    if (!w) return 0;
    if (w->ns) cocoa_window_activate(w->ns);
    if (prev != w->hwnd) {
        if (prev && win_get(prev)) { win_send(c, prev, WM_ACTIVATE, 0, w->hwnd); }
        g_active = w->hwnd; g_focus = h;
        win_send(c, w->hwnd, WM_ACTIVATE, 1, prev);
    }
    return prev;
}
STDCALL(user32, SetActiveWindow, 1) { if (!win_get(ARG(0))) { rt_set_last_error(1400); return 0; } return activate(c, ARG(0)); }
STDCALL(user32, SetForegroundWindow, 1) { if (!win_get(ARG(0))) return 0; activate(c, ARG(0)); return 1; }
STDCALL(user32, SetFocus, 1) {
    uint32_t prev = g_focus, h = ARG(0);
    if (h && !win_get(h)) { rt_set_last_error(1400); return 0; }
    if (h == prev) return prev;
    if (prev && win_get(prev)) win_send(c, prev, WM_KILLFOCUS, h, 0);
    g_focus = h;
    if (h) win_send(c, h, WM_SETFOCUS, prev, 0);
    return prev;
}
STDCALL(user32, GetCapture, 0) { return g_capture; }
STDCALL(user32, SetCapture, 1) { uint32_t prev = g_capture; g_capture = ARG(0); return prev; }
STDCALL(user32, ReleaseCapture, 0) {
    uint32_t prev = g_capture; g_capture = 0;
    if (prev) win_send(c, prev, WM_CAPTURECHANGED, 0, 0);
    return 1;
}

/* ---------------- cursor ---------------- */
static int cursor_count;
static void apply_cursor(uint32_t h) {
    static int set;   /* the first SetCursor(NULL) is a change too: macOS shows its arrow until then */
    if (h == g_cursor && set) return;
    set = 1;
    g_cursor = h;
    pointer_set_image(h == 0);
    if (!rt_headless) { cocoa_cursor_set(user32_cursor_native(h), h == 0); cocoa_pointer_update(); }
}
STDCALL(user32, SetCursor, 1) { uint32_t prev = g_cursor; apply_cursor(ARG(0)); return prev; }
/* ShowCursor(show) -> new display counter; the cursor is hidden while it is negative */
STDCALL(user32, ShowCursor, 1) {
    int before = cursor_count;
    cursor_count += ARG(0) ? 1 : -1;
    if ((before < 0) != (cursor_count < 0)) {
        pointer_set_shown(cursor_count >= 0);
        if (!rt_headless) cocoa_pointer_update();
    }
    return (uint32_t)cursor_count;
}
static int32_t virt_cursor[2];   /* headless: the cursor position SetCursorPos last set */
STDCALL(user32, GetCursorPos, 1) {
    if (!ARG(0)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    int x = virt_cursor[0], y = virt_cursor[1];
    if (!rt_headless) cocoa_cursor_pos(&x, &y);
    wr32(ARG(0), (uint32_t)x); wr32(ARG(0) + 4, (uint32_t)y);
    return 1;
}
void win_cursor_client(uint32_t h, int *x, int *y) {
    int sx = virt_cursor[0], sy = virt_cursor[1];
    if (!rt_headless) cocoa_cursor_pos(&sx, &sy);
    int32_t ox = 0, oy = 0;
    Win *w = win_get(h);
    if (w) client_origin(w, &ox, &oy);
    *x = sx - ox; *y = sy - oy;
}
STDCALL(user32, SetCursorPos, 2) {
    virt_cursor[0] = (int32_t)ARG(0); virt_cursor[1] = (int32_t)ARG(1);
    if (!rt_headless) cocoa_set_cursor_pos((int32_t)ARG(0), (int32_t)ARG(1));
    return 1;
}
/* CURSORINFO: cbSize +0, flags +4 (CURSOR_SHOWING 1), hCursor +8, ptScreenPos +12 */
STDCALL(user32, GetCursorInfo, 1) {
    uint32_t p = ARG(0);
    if (!p || rd32(p) < 20) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    int x = virt_cursor[0], y = virt_cursor[1];
    if (!rt_headless) cocoa_cursor_pos(&x, &y);
    wr32(p + 4, cursor_count >= 0 ? 1 : 0); wr32(p + 8, g_cursor); wr32(p + 12, (uint32_t)x); wr32(p + 16, (uint32_t)y);
    return 1;
}
STDCALL(user32, ClipCursor, 1) {
    clip_on = ARG(0) != 0;
    if (clip_on) for (int i = 0; i < 4; i++) clip_rect[i] = (int32_t)rd32(ARG(0) + 4u * (uint32_t)i);
    pointer_set_clip(clip_on, clip_rect[0], clip_rect[1], clip_rect[2], clip_rect[3]);
    if (!rt_headless) cocoa_pointer_update();
    return 1;
}
STDCALL(user32, GetClipCursor, 1) {
    int32_t r[4];
    if (clip_on) memcpy(r, clip_rect, 16); else display_virtual_rect(r);
    for (int i = 0; i < 4; i++) wr32(ARG(0) + 4u * (uint32_t)i, (uint32_t)r[i]);
    return 1;
}

/* ---------------- keyboard ---------------- */
typedef struct { uint8_t mac, vk, scan, ext; uint8_t lr; } Key;
static const Key keys[] = {
    {0x00,'A',0x1E,0,0},{0x01,'S',0x1F,0,0},{0x02,'D',0x20,0,0},{0x03,'F',0x21,0,0},{0x04,'H',0x23,0,0},
    {0x05,'G',0x22,0,0},{0x06,'Z',0x2C,0,0},{0x07,'X',0x2D,0,0},{0x08,'C',0x2E,0,0},{0x09,'V',0x2F,0,0},
    {0x0B,'B',0x30,0,0},{0x0C,'Q',0x10,0,0},{0x0D,'W',0x11,0,0},{0x0E,'E',0x12,0,0},{0x0F,'R',0x13,0,0},
    {0x10,'Y',0x15,0,0},{0x11,'T',0x14,0,0},{0x12,'1',0x02,0,0},{0x13,'2',0x03,0,0},{0x14,'3',0x04,0,0},
    {0x15,'4',0x05,0,0},{0x16,'6',0x07,0,0},{0x17,'5',0x06,0,0},{0x18,0xBB,0x0D,0,0},{0x19,'9',0x0A,0,0},
    {0x1A,'7',0x08,0,0},{0x1B,0xBD,0x0C,0,0},{0x1C,'8',0x09,0,0},{0x1D,'0',0x0B,0,0},{0x1E,0xDD,0x1B,0,0},
    {0x1F,'O',0x18,0,0},{0x20,'U',0x16,0,0},{0x21,0xDB,0x1A,0,0},{0x22,'I',0x17,0,0},{0x23,'P',0x19,0,0},
    {0x24,0x0D,0x1C,0,0},{0x25,'L',0x26,0,0},{0x26,'J',0x24,0,0},{0x27,0xDE,0x28,0,0},{0x28,'K',0x25,0,0},
    {0x29,0xBA,0x27,0,0},{0x2A,0xDC,0x2B,0,0},{0x2B,0xBC,0x33,0,0},{0x2C,0xBF,0x35,0,0},{0x2D,'N',0x31,0,0},
    {0x2E,'M',0x32,0,0},{0x2F,0xBE,0x34,0,0},{0x30,0x09,0x0F,0,0},{0x31,0x20,0x39,0,0},{0x32,0xC0,0x29,0,0},
    {0x33,0x08,0x0E,0,0},{0x35,0x1B,0x01,0,0},
    {0x37,0x5B,0x5B,1,0},{0x36,0x5C,0x5C,1,0},
    {0x38,VK_SHIFT,0x2A,0,VK_LSHIFT},{0x3C,VK_SHIFT,0x36,0,VK_RSHIFT},
    {0x3B,VK_CONTROL,0x1D,0,VK_LCONTROL},{0x3E,VK_CONTROL,0x1D,1,VK_RCONTROL},
    {0x3A,VK_MENU,0x38,0,VK_LMENU},{0x3D,VK_MENU,0x38,1,VK_RMENU},
    {0x39,VK_CAPITAL,0x3A,0,0},
    {0x41,0x6E,0x53,0,0},{0x43,0x6A,0x37,0,0},{0x45,0x6B,0x4E,0,0},{0x47,0x90,0x45,0,0},
    {0x4B,0x6F,0x35,1,0},{0x4C,0x0D,0x1C,1,0},{0x4E,0x6D,0x4A,0,0},
    {0x52,0x60,0x52,0,0},{0x53,0x61,0x4F,0,0},{0x54,0x62,0x50,0,0},{0x55,0x63,0x51,0,0},
    {0x56,0x64,0x4B,0,0},{0x57,0x65,0x4C,0,0},{0x58,0x66,0x4D,0,0},{0x59,0x67,0x47,0,0},
    {0x5B,0x68,0x48,0,0},{0x5C,0x69,0x49,0,0},
    {0x7A,0x70,0x3B,0,0},{0x78,0x71,0x3C,0,0},{0x63,0x72,0x3D,0,0},{0x76,0x73,0x3E,0,0},{0x60,0x74,0x3F,0,0},
    {0x61,0x75,0x40,0,0},{0x62,0x76,0x41,0,0},{0x64,0x77,0x42,0,0},{0x65,0x78,0x43,0,0},{0x6D,0x79,0x44,0,0},
    {0x67,0x7A,0x57,0,0},{0x6F,0x7B,0x58,0,0},{0x69,0x7C,0x64,0,0},{0x6B,0x7D,0x65,0,0},{0x71,0x7E,0x66,0,0},
    {0x72,0x2D,0x52,1,0},{0x73,0x24,0x47,1,0},{0x74,0x21,0x49,1,0},{0x75,0x2E,0x53,1,0},
    {0x77,0x23,0x4F,1,0},{0x79,0x22,0x51,1,0},
    {0x7B,0x25,0x4B,1,0},{0x7C,0x27,0x4D,1,0},{0x7D,0x28,0x50,1,0},{0x7E,0x26,0x48,1,0},
};
#define NKEYS (sizeof keys / sizeof *keys)
static _Atomic uint8_t keystate[256];   /* 0x80 down, 0x01 toggled */
static const Key *key_mac(uint16_t m) { for (size_t i = 0; i < NKEYS; i++) if (keys[i].mac == m) return &keys[i]; return NULL; }
void user32_key_info(uint16_t mac, uint32_t *vk, uint32_t *scan, int *ext) {
    const Key *k = key_mac(mac);
    *vk = k ? (k->lr ? k->lr : k->vk) : 0; *scan = k ? k->scan : 0; *ext = k ? k->ext : 0;
}
int user32_key_down(int vk) { return vk > 0 && vk < 256 && (keystate[vk] & 0x80); }
void win_set_key(int vk, int down) {
    if (vk > 0 && vk < 256) keystate[vk] = (uint8_t)((keystate[vk] & 1) | (down ? 0x80 : 0));
    static const int mouse_button[7] = { -1, 0, 1, -1, 2, 3, 4 };   /* VK_LBUTTON, RBUTTON, MBUTTON, XBUTTON1/2 */
    if (vk > 0 && vk < 7 && mouse_button[vk] >= 0) di_mouse_button(mouse_button[vk], down);
}
static uint8_t held[128];   /* the Mac key codes that AppKit reported as down (main thread) */
/* a key from AppKit: it waits in the queue of the thread with a low-level hook, or is delivered now */
void win_key_from_cocoa(uint32_t h, uint16_t mac, int down, int repeat, const uint16_t *chars, int nchars) {
    if (!win_get(h)) return;
    if (mac < sizeof held) held[mac] = down != 0;
    RawKey k = { mac, down, repeat, nchars > 16 ? 16 : nchars, {0}, h, now_ms() };
    if (k.nchars) memcpy(k.chars, chars, sizeof(uint16_t) * (size_t)k.nchars);
    pthread_mutex_lock(&qmu);
    uint32_t ht = ll_hook_tid();
    if (ht) {
        Queue *q = queue_for(ht);
        if (q->nraw < 256) {
            if (q->nraw == q->rawcap) {
                int nc = q->rawcap ? q->rawcap * 2 : 32;
                RawKey *nr = realloc(q->raw, sizeof(RawKey) * (size_t)nc);
                if (nr) { q->raw = nr; q->rawcap = nc; }
            }
            if (q->nraw < q->rawcap) { q->raw[q->nraw++] = k; pthread_cond_broadcast(&qcv); }
            else rt_log("[user32] key dropped: out of host memory for the raw key queue");
        } else rt_log("[user32] key dropped: the hook thread has 256 keys waiting");
        pthread_mutex_unlock(&qmu);
        return;
    }
    pthread_mutex_unlock(&qmu);
    deliver_key(h, &k);
}
/* The keyboard goes to another window or app, and the key-up events of the held keys go there too. Windows brings the
 * key state up to date when the game is active again. The game relies on that: its own function for the lost focus does
 * nothing, and it sends "released" for a key only when GetKeyState reports the key as up. So each held key is released
 * here, in the order of the other key messages. */
static void release_held_keys(uint32_t h) {
    for (uint16_t mac = 0; mac < sizeof held; mac++) if (held[mac]) win_key_from_cocoa(h, mac, 0, 0, NULL, 0);
}
static void deliver_key(uint32_t h, const RawKey *rk) {
    Win *w = win_get(h);
    if (!w) return;
    const Key *k = key_mac(rk->mac);
    int down = rk->down;
    if (k) {
        if (k->vk == VK_CAPITAL && down) keystate[VK_CAPITAL] ^= 1;
        win_set_key(k->vk, down);
        if (k->lr) { win_set_key(k->lr, down); win_set_key(k->vk, (keystate[k->lr ^ 1] & 0x80) || down); }
        di_key(k->scan, k->ext, down);
    }
    int alt = (keystate[VK_MENU] & 0x80) != 0;
    uint32_t scan = k ? k->scan : 0, ext = k ? k->ext : 0;
    uint32_t lp = 1 | scan << 16 | ext << 24 | (alt ? 1u << 29 : 0) | ((rk->repeat || !down) ? 1u << 30 : 0) | (!down ? 1u << 31 : 0);
    if (k && down && user32_hotkey(k->vk)) return;
    if (k) {
        int sys = alt || k->vk == VK_MENU || k->vk == VK_F10;
        post_msg(w->tid, h, down ? (sys ? WM_SYSKEYDOWN : WM_KEYDOWN) : (sys ? WM_SYSKEYUP : WM_KEYUP), k->vk, lp, 1, k->lr);
    }
    for (int i = 0; i < rk->nchars; i++) {
        uint16_t ch = rk->chars[i];
        if (ch >= 0xF700 && ch <= 0xF8FF) continue;   /* AppKit function-key placeholders */
        if (ch == 0x7F) ch = 0x08;                    /* Mac backspace */
        post(w->tid, h, alt ? WM_SYSCHAR : WM_CHAR, ch, lp);
    }
}
STDCALL(user32, GetKeyState, 1) {
    uint32_t vk = ARG(0) & 0xFF;
    /* mouse buttons (VK_LBUTTON .. VK_XBUTTON2): the live state; keys: the state of the retrieved key messages */
    uint8_t s = vk < 7 ? keystate[vk] : sync_state[vk];
    return (uint32_t)(int32_t)(int16_t)(((s & 0x80) ? 0xFF80 : 0) | (s & 1));
}
/* GetKeyboardLayout(tid): US English */
STDCALL(user32, GetKeyboardLayout, 1) { return 0x04090409; }
