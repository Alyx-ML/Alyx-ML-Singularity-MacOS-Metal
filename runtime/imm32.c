/* imm32.dll: input method (IME) contexts.
 * Each thread has a default input context. A window uses the default context of the thread that asks for it
 * until ImmAssociateContext gives it another context or NULL (NULL turns the input method off for the window).
 *   ImmCreateContext, ImmDestroyContext: other contexts (the default context of a thread cannot be destroyed).
 *   ImmGetContext(hwnd): the context of the window; ImmReleaseContext: TRUE.
 *   ImmAssociateContext(hwnd, himc): sets the context of the window and returns the one before.
 *   ImmGetCompositionStringA/W: this runtime posts typed text as WM_CHAR (window.c) and starts no IME
 *     composition (no WM_IME_STARTCOMPOSITION), so a context never has a composition string: each part
 *     has the length 0.
 *   ImmGetDefaultIMEWnd: the runtime creates no IME windows, so the result is NULL.
 *   ImmIsUIMessageA/W(hWndIME, msg, wParam, lParam): TRUE for an IME user-interface message (the message
 *     goes to hWndIME when hWndIME is not NULL), FALSE for other messages. */
#include "rt.h"
#include "user32.h"
#include <pthread.h>

#define MAX_CTX 256
#define MAX_ASSOC 1024
#define HIMC_BASE 0x00C10000u
#define IMM_ERROR_GENERAL 0xFFFFFFFEu

static struct { int used; uint32_t owner_tid; int is_default; } ctx[MAX_CTX];   /* HIMC = HIMC_BASE + 4 * index */
static struct { uint32_t hwnd, himc; } assoc[MAX_ASSOC];                      /* windows with an explicit context */
static int nassoc;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

static int ctx_index(uint32_t h) {
    if (h < HIMC_BASE || (h - HIMC_BASE) % 4) return -1;
    uint32_t k = (h - HIMC_BASE) / 4;
    return k < MAX_CTX && ctx[k].used ? (int)k : -1;
}
static uint32_t ctx_new_locked(uint32_t tid, int is_default) {
    for (int k = 0; k < MAX_CTX; k++)
        if (!ctx[k].used) { ctx[k].used = 1; ctx[k].owner_tid = tid; ctx[k].is_default = is_default; return HIMC_BASE + 4u * (uint32_t)k; }
    return 0;
}
static uint32_t thread_default_locked(void) {
    uint32_t tid = rt_current()->tid;
    for (int k = 0; k < MAX_CTX; k++) if (ctx[k].used && ctx[k].is_default && ctx[k].owner_tid == tid) return HIMC_BASE + 4u * (uint32_t)k;
    uint32_t h = ctx_new_locked(tid, 1);
    if (!h) rt_fatal("[imm32] more than %d input contexts", MAX_CTX);
    return h;
}
/* the association of hwnd: its index in assoc[], or -1 (the window uses the thread default) */
static int assoc_find_locked(uint32_t hwnd) {
    for (int i = 0; i < nassoc; i++) if (assoc[i].hwnd == hwnd) return i;
    return -1;
}
static void assoc_prune_locked(void) {   /* forget destroyed windows */
    int j = 0;
    for (int i = 0; i < nassoc; i++) if (win_exists(assoc[i].hwnd)) assoc[j++] = assoc[i];
    nassoc = j;
}
static uint32_t window_ctx_locked(uint32_t hwnd) {
    int i = assoc_find_locked(hwnd);
    return i >= 0 ? assoc[i].himc : thread_default_locked();
}

STDCALL(imm32, ImmCreateContext, 0) {
    pthread_mutex_lock(&mu);
    uint32_t h = ctx_new_locked(rt_current()->tid, 0);
    pthread_mutex_unlock(&mu);
    if (!h) rt_log("[imm32] ImmCreateContext: more than %d input contexts", MAX_CTX);
    return h;
}
STDCALL(imm32, ImmDestroyContext, 1) {
    uint32_t h = ARG(0);
    pthread_mutex_lock(&mu);
    int k = ctx_index(h);
    int ok = k >= 0 && !ctx[k].is_default;
    if (ok) {
        ctx[k].used = 0;
        for (int i = 0; i < nassoc; i++) if (assoc[i].himc == h) assoc[i].himc = 0;   /* those windows now have no context */
    }
    pthread_mutex_unlock(&mu);
    return ok ? 1 : 0;
}
STDCALL(imm32, ImmGetContext, 1) {
    uint32_t hwnd = ARG(0);
    if (!win_exists(hwnd)) return 0;
    pthread_mutex_lock(&mu);
    uint32_t h = window_ctx_locked(hwnd);
    pthread_mutex_unlock(&mu);
    return h;
}
STDCALL(imm32, ImmReleaseContext, 2) { return 1; }
STDCALL(imm32, ImmAssociateContext, 2) {
    uint32_t hwnd = ARG(0), himc = ARG(1);
    if (!win_exists(hwnd)) return 0;
    pthread_mutex_lock(&mu);
    if (himc && ctx_index(himc) < 0) { pthread_mutex_unlock(&mu); return 0; }
    uint32_t prev = window_ctx_locked(hwnd);
    int i = assoc_find_locked(hwnd);
    if (i < 0) {
        if (nassoc == MAX_ASSOC) assoc_prune_locked();
        if (nassoc == MAX_ASSOC) { pthread_mutex_unlock(&mu); rt_log("[imm32] ImmAssociateContext: more than %d windows with a context", MAX_ASSOC); return 0; }
        i = nassoc++;
        assoc[i].hwnd = hwnd;
    }
    assoc[i].himc = himc;
    pthread_mutex_unlock(&mu);
    return prev;
}
/* LONG ImmGetCompositionString(HIMC, DWORD index, LPVOID buf, DWORD len) */
static uint32_t composition_string(CPU *c) {
    uint32_t h = ARG(0), index = ARG(1);
    pthread_mutex_lock(&mu);
    int k = ctx_index(h);
    pthread_mutex_unlock(&mu);
    /* one GCS_ part: COMPREADSTR 0x1, COMPREADATTR 0x2, COMPREADCLAUSE 0x4, COMPSTR 0x8, COMPATTR 0x10,
     * COMPCLAUSE 0x20, CURSORPOS 0x80, DELTASTART 0x100, RESULTREADSTR 0x200, RESULTREADCLAUSE 0x400,
     * RESULTSTR 0x800, RESULTCLAUSE 0x1000 */
    if (k < 0 || !index || (index & (index - 1)) || (index & ~0x1FBFu)) return IMM_ERROR_GENERAL;
    return 0;
}
STDCALL(imm32, ImmGetCompositionStringW, 4) { return composition_string(c); }
STDCALL(imm32, ImmGetCompositionStringA, 4) { return composition_string(c); }
STDCALL(imm32, ImmGetDefaultIMEWnd, 1) { return 0; }

static uint32_t is_ui_message(CPU *c) {
    uint32_t ime = ARG(0), msg = ARG(1);
    switch (msg) {
    case 0x10D: case 0x10E: case 0x10F:                  /* WM_IME_STARTCOMPOSITION, ENDCOMPOSITION, COMPOSITION */
    case 0x281: case 0x282: case 0x284: case 0x285: case 0x287:   /* SETCONTEXT, NOTIFY, COMPOSITIONFULL, SELECT, SYSTEM */
        if (ime) win_send(c, ime, msg, ARG(2), ARG(3));
        return 1;
    }
    return 0;
}
STDCALL(imm32, ImmIsUIMessageW, 4) { return is_ui_message(c); }
STDCALL(imm32, ImmIsUIMessageA, 4) { return is_ui_message(c); }
