/* Native Microsoft C runtime: startup and exit, memory, strings, conversions, math, time, misc.
 * Behavior follows msvcr90 in the "C" locale. */
#include "crt.h"
#include "handles.h"
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <utime.h>
#include <wctype.h>
#include <xlocale.h>

uint32_t rt_encode_pointer(uint32_t p);
uint32_t rt_decode_pointer(uint32_t p);
const char *rt_command_line(void);
const char *rt_getenv(const char *name);
void rt_process_exit(uint32_t code) __attribute__((noreturn));
uint32_t rt_create_thread(uint32_t start, uint32_t param, uint32_t stack, uint32_t flags, uint32_t tid_out);
void crt_flush_all(void);

/* ================================================================ per-thread data and errno */
static pthread_key_t td_key;
static pthread_once_t td_once = PTHREAD_ONCE_INIT;
static void td_make(void) { pthread_key_create(&td_key, NULL); }

CrtThread *crt_thread(void) {
    pthread_once(&td_once, td_make);
    CrtThread *t = pthread_getspecific(td_key);
    if (!t) {
        t = calloc(1, sizeof *t);
        if (!t) rt_fatal("out of memory");
        t->errno_p = gcalloc(8);
        t->tm_p = gcalloc(36);
        t->strerr_p = gcalloc(128);
        t->holdrand = 1;
        if (!t->errno_p || !t->tm_p || !t->strerr_p) rt_fatal("out of guest memory for CRT thread data");
        pthread_setspecific(td_key, t);
    }
    return t;
}
void crt_set_errno(int e) { wr32(crt_thread()->errno_p, (uint32_t)e); }

int crt_errno_from_host(int e) {
    switch (e) {
    case ENOTEMPTY: return 41;
    case EILSEQ: return 42;
    case EDEADLK: return 36;
    case ENAMETOOLONG: return 38;
    case ENOLCK: return 39;
    case ENOSYS: return 40;
    default: return e <= 34 ? e : MS_EINVAL;
    }
}

CRT(_errno) { return crt_thread()->errno_p; }

/* ================================================================ startup */
static uint32_t app_type, fmode_p, commode_p, acmdln_p, adjust_fdiv_p, sys_nerr_p;
static uint32_t usermatherr, invalid_param_handler, purecall_handler, thread_locale_mode = 2;

static uint32_t gvar(uint32_t *slot, uint32_t init) {
    if (!*slot) {
        *slot = gcalloc(4);
        if (!*slot) rt_fatal("out of guest memory");
        wr32(*slot, init);
    }
    return *slot;
}
CRT(__set_app_type) { app_type = ARG(0); return 0; }
CRT(__p__fmode) { return gvar(&fmode_p, 0x4000); }     /* _O_TEXT */
uint32_t crt_fmode(void) { return fmode_p ? rd32(fmode_p) : 0x4000; }
CRT(__p__commode) { return gvar(&commode_p, 0); }
CRT(__setusermatherr) { usermatherr = ARG(0); return 0; }
CRT(__sys_nerr) { return gvar(&sys_nerr_p, 43); }
CRT_DATA(_adjust_fdiv, "_adjust_fdiv") { return gvar(&adjust_fdiv_p, 0); }
CRT_DATA(_acmdln, "_acmdln") {
    if (!acmdln_p) {
        const char *s = rt_command_line();
        uint32_t L = (uint32_t)strlen(s) + 1;
        uint32_t p = gcalloc(L);
        gstrcpy_n(p, s, L);
        gvar(&acmdln_p, p);
    }
    return acmdln_p;
}

/* Microsoft argument parsing (parse_cmdline in stdargv.c) */
static int parse_cmdline(const char *cmd, char **argv, char *args, size_t *nchars) {
    const char *p = cmd;
    int argc = 0;
    size_t nc = 0;
    bool inquote = false;
    /* program name: up to the next space, quotes delimit but are removed */
    if (argv) argv[argc] = args;
    argc++;
    do {
        if (*p == '"') { inquote = !inquote; p++; continue; }
        if (args) args[nc] = *p;
        nc++;
        if (!*p) break;
        p++;
    } while (inquote || (*p != ' ' && *p != '\t'));
    if (*p == 0) p--;
    else if (args) args[nc - 1] = 0;
    if (*p) p++;
    inquote = false;
    for (;;) {
        while (*p == ' ' || *p == '\t') p++;
        if (!*p) break;
        if (argv) argv[argc] = args + nc;
        argc++;
        for (;;) {
            bool copy = true;
            unsigned bs = 0;
            while (*p == '\\') { p++; bs++; }
            if (*p == '"') {
                if (bs % 2 == 0) {
                    if (inquote && p[1] == '"') p++;
                    else { copy = false; inquote = !inquote; }
                }
                bs /= 2;
            }
            while (bs--) { if (args) args[nc] = '\\'; nc++; }
            if (!*p || (!inquote && (*p == ' ' || *p == '\t'))) break;
            if (copy) { if (args) args[nc] = *p; nc++; }
            p++;
        }
        if (args) args[nc] = 0;
        nc++;
    }
    if (nchars) *nchars = nc;
    return argc;
}

CRT(__getmainargs) {
    uint32_t pargc = ARG(0), pargv = ARG(1), penv = ARG(2);
    const char *cmd = rt_command_line();
    size_t nc;
    int argc = parse_cmdline(cmd, NULL, NULL, &nc);
    char **hargv = calloc((size_t)argc + 1, sizeof *hargv);
    char *hargs = calloc(nc + 1, 1);
    if (!hargv || !hargs) rt_fatal("out of memory");
    parse_cmdline(cmd, hargv, hargs, NULL);
    uint32_t gargv = gcalloc(4u * ((uint32_t)argc + 1));
    for (int k = 0; k < argc; k++) {
        uint32_t L = (uint32_t)strlen(hargv[k]) + 1;
        uint32_t s = gmalloc(L);
        gstrcpy_n(s, hargv[k], L);
        wr32(gargv + 4u * (uint32_t)k, s);
    }
    free(hargv);
    free(hargs);
    wr32(pargc, (uint32_t)argc);
    wr32(pargv, gargv);
    /* environment: the Windows block as an array */
    static const char *names[] = {"ALLUSERSPROFILE", "APPDATA", "COMPUTERNAME", "HOMEDRIVE", "HOMEPATH", "LOCALAPPDATA",
                                  "NUMBER_OF_PROCESSORS", "OS", "PATH", "PROCESSOR_ARCHITECTURE", "ProgramData", "ProgramFiles",
                                  "SystemDrive", "SystemRoot", "TEMP", "TMP", "USERNAME", "USERPROFILE", "windir"};
    uint32_t n = sizeof names / sizeof *names;
    uint32_t genv = gcalloc(4 * (n + 1));
    for (uint32_t k = 0; k < n; k++) {
        const char *v = rt_getenv(names[k]);
        char tmp[512];
        snprintf(tmp, sizeof tmp, "%s=%s", names[k], v ? v : "");
        uint32_t L = (uint32_t)strlen(tmp) + 1;
        uint32_t s = gmalloc(L);
        gstrcpy_n(s, tmp, L);
        wr32(genv + 4 * k, s);
    }
    wr32(penv, genv);
    return 0;
}

CRT(_initterm) {
    for (uint32_t p = ARG(0); p < ARG(1); p += 4) {
        uint32_t f = rd32(p);
        if (f) rt_invoke(c, f, 0, NULL);
    }
    return 0;
}
CRT(_initterm_e) {
    for (uint32_t p = ARG(0); p < ARG(1); p += 4) {
        uint32_t f = rd32(p);
        if (f) {
            uint32_t r = rt_invoke(c, f, 0, NULL);
            if (r) return r;
        }
    }
    return 0;
}

CRT(_configthreadlocale) {
    int32_t v = (int32_t)ARG(0);
    uint32_t old = thread_locale_mode;
    if (v == 1 || v == 2) thread_locale_mode = (uint32_t)v;
    else if (v != 0 && v != -1) { crt_set_errno(MS_EINVAL); return 0xFFFFFFFFu; }
    return old;
}

/* ================================================================ floating-point control */
static uint32_t abstract_from_x87(uint16_t cw, uint32_t mx) {
    uint32_t a = 0;
    if (cw & 0x01) a |= 0x10;       /* _EM_INVALID */
    if (cw & 0x02) a |= 0x80000;    /* _EM_DENORMAL */
    if (cw & 0x04) a |= 0x08;       /* _EM_ZERODIVIDE */
    if (cw & 0x08) a |= 0x04;       /* _EM_OVERFLOW */
    if (cw & 0x10) a |= 0x02;       /* _EM_UNDERFLOW */
    if (cw & 0x20) a |= 0x01;       /* _EM_INEXACT */
    switch ((cw >> 10) & 3) { case 1: a |= 0x100; break; case 2: a |= 0x200; break; case 3: a |= 0x300; break; }
    switch ((cw >> 8) & 3) { case 0: a |= 0x20000; break; case 2: a |= 0x10000; break; default: break; }
    if (mx & 0x8040) a |= 0x01000000;   /* _DN_FLUSH */
    return a;
}
static void x87_from_abstract(CPU *c, uint32_t a) {
    uint16_t cw = c->fcw & ~0x0F3Fu;
    if (a & 0x10) cw |= 0x01;
    if (a & 0x80000) cw |= 0x02;
    if (a & 0x08) cw |= 0x04;
    if (a & 0x04) cw |= 0x08;
    if (a & 0x02) cw |= 0x10;
    if (a & 0x01) cw |= 0x20;
    cw |= (uint16_t)(((a >> 8) & 3) == 1 ? 1u << 10 : ((a >> 8) & 3) == 2 ? 2u << 10 : ((a >> 8) & 3) == 3 ? 3u << 10 : 0);
    uint32_t pc = (a >> 16) & 3;
    cw |= (uint16_t)(pc == 2 ? 0 : pc == 1 ? 2u << 8 : 3u << 8);
    c->fcw = cw;
    uint32_t mx = c->mxcsr & ~0xFFC0u;
    mx |= (uint32_t)(cw & 0x3F) << 7;
    mx |= (uint32_t)((cw >> 10) & 3) << 13;
    if (a & 0x01000000) mx |= 0x8040;
    c->mxcsr = mx;
}
static uint32_t controlfp(CPU *c, uint32_t newv, uint32_t mask) {
    uint32_t cur = abstract_from_x87(c->fcw, c->mxcsr);
    mask &= 0x030B031Fu;   /* _MCW_EM | _MCW_RC | _MCW_PC | _MCW_DN */
    uint32_t v = (cur & ~mask) | (newv & mask);
    x87_from_abstract(c, v);
    return v;
}
CRT(_controlfp_s) {
    uint32_t mask = ARG(2);
    if (mask & ~0x030B031Fu) { if (ARG(0)) wr32(ARG(0), abstract_from_x87(c->fcw, c->mxcsr)); return MS_EINVAL; }
    uint32_t cur = abstract_from_x87(c->fcw, c->mxcsr);
    uint32_t v = (cur & ~mask) | (ARG(1) & mask);
    x87_from_abstract(c, v);
    if (ARG(0)) wr32(ARG(0), v);
    return 0;
}
CRT(_controlfp) { return controlfp(c, ARG(0), ARG(1) | (ARG(1) & 0x30000u)); }

/* ================================================================ exit */
static uint32_t onexit_tab[1024];
static int onexit_n;
static pthread_mutex_t exit_lock = PTHREAD_MUTEX_INITIALIZER;
static bool exiting;

CRT(_onexit) {
    pthread_mutex_lock(&exit_lock);
    if (onexit_n >= 1024) { pthread_mutex_unlock(&exit_lock); return 0; }
    onexit_tab[onexit_n++] = rt_encode_pointer(ARG(0));
    pthread_mutex_unlock(&exit_lock);
    return ARG(0);
}
CRT(atexit) {
    pthread_mutex_lock(&exit_lock);
    if (onexit_n >= 1024) { pthread_mutex_unlock(&exit_lock); return 0xFFFFFFFFu; }
    onexit_tab[onexit_n++] = rt_encode_pointer(ARG(0));
    pthread_mutex_unlock(&exit_lock);
    return 0;
}
/* __dllonexit(func, &begin, &end): append to a module's own table (pointers already decoded) */
CRT(__dllonexit) {
    uint32_t func = ARG(0), pbeg = ARG(1), pend = ARG(2);
    uint32_t beg = rd32(pbeg), end = rd32(pend);
    uint32_t heap = rt_process_heap();
    uint32_t cap = rt_heap_size(heap, beg);
    if (cap == 0xFFFFFFFFu || end < beg) return 0;
    uint32_t used = end - beg;
    if (used + 4 > cap) {
        uint32_t ncap = cap < 2048 ? cap * 2 + 64 : cap + 2048;
        uint32_t nb = rt_heap_realloc(heap, beg, ncap, false);
        if (!nb) return 0;
        beg = nb;
        end = nb + used;
    }
    wr32(end, func);
    end += 4;
    wr32(pbeg, beg);
    wr32(pend, end);
    return func;
}

static void run_onexit(CPU *c) {
    pthread_mutex_lock(&exit_lock);
    if (exiting) { pthread_mutex_unlock(&exit_lock); return; }
    exiting = true;
    pthread_mutex_unlock(&exit_lock);
    while (onexit_n > 0) {
        uint32_t f = rt_decode_pointer(onexit_tab[--onexit_n]);
        if (f) rt_invoke(c, f, 0, NULL);
    }
}
CRT(exit) { run_onexit(c); crt_flush_all(); rt_process_exit(ARG(0)); }
CRT(_exit) { crt_flush_all(); rt_process_exit(ARG(0)); }
CRT(_cexit) { run_onexit(c); crt_flush_all(); return 0; }
CRT(_c_exit) { crt_flush_all(); return 0; }

static const char *amsg(uint32_t n) {
    switch (n) {
    case 2: return "R6002 - floating point support not loaded";
    case 8: return "R6008 - not enough space for arguments";
    case 9: return "R6009 - not enough space for environment";
    case 10: return "R6010 - abort() has been called";
    case 16: return "R6016 - not enough space for thread data";
    case 17: return "R6017 - unexpected multithread lock error";
    case 18: return "R6018 - unexpected heap error";
    case 19: return "R6019 - unable to open console device";
    case 24: return "R6024 - not enough space for _onexit/atexit table";
    case 25: return "R6025 - pure virtual function call";
    case 26: return "R6026 - not enough space for stdio initialization";
    case 27: return "R6027 - not enough space for lowio initialization";
    case 28: return "R6028 - unable to initialize heap";
    default: return "unknown runtime error";
    }
}
CRT(_amsg_exit) { rt_fatal("C runtime error: %s", amsg(ARG(0))); }

CRT(_purecall) {
    if (purecall_handler) rt_invoke(c, rt_decode_pointer(purecall_handler), 0, NULL);
    rt_fatal("C runtime error: R6025 - pure virtual function call");
}
CRT(_set_purecall_handler) {
    uint32_t old = purecall_handler ? rt_decode_pointer(purecall_handler) : 0;
    purecall_handler = ARG(0) ? rt_encode_pointer(ARG(0)) : 0;
    return old;
}
CRT(_set_invalid_parameter_handler) {
    uint32_t old = invalid_param_handler ? rt_decode_pointer(invalid_param_handler) : 0;
    invalid_param_handler = ARG(0) ? rt_encode_pointer(ARG(0)) : 0;
    return old;
}
void crt_invalid_parameter(CPU *c) {
    if (invalid_param_handler) {
        uint32_t a[5] = {0, 0, 0, 0, 0};
        rt_invoke(c, rt_decode_pointer(invalid_param_handler), 5, a);
        return;
    }
    rt_fatal("C runtime: invalid parameter passed to a CRT function (_invoke_watson)");
}
CRT(_invalid_parameter_noinfo) { crt_invalid_parameter(c); return 0; }
CRT(_invoke_watson) { rt_fatal("C runtime: _invoke_watson (fatal invalid parameter)"); }
CRT(_crt_debugger_hook) { return 0; }   /* a hook for attached debuggers; nothing to notify */

CRT(_encode_pointer) { return rt_encode_pointer(ARG(0)); }
CRT(_decode_pointer) { return rt_decode_pointer(ARG(0)); }
CRT(_encoded_null) { return rt_encode_pointer(0); }

static pthread_mutex_t crt_locks[64];
static pthread_once_t locks_once = PTHREAD_ONCE_INIT;
static void locks_init(void) {
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    for (int k = 0; k < 64; k++) pthread_mutex_init(&crt_locks[k], &a);
    pthread_mutexattr_destroy(&a);
}
CRT(_lock) {
    pthread_once(&locks_once, locks_init);
    if (ARG(0) >= 64) rt_fatal("_lock(%u): lock number out of range", ARG(0));
    pthread_mutex_lock(&crt_locks[ARG(0)]);
    return 0;
}
CRT(_unlock) {
    pthread_once(&locks_once, locks_init);
    if (ARG(0) >= 64) rt_fatal("_unlock(%u): lock number out of range", ARG(0));
    pthread_mutex_unlock(&crt_locks[ARG(0)]);
    return 0;
}

static uint32_t sig_handlers[32];
CRT(signal) {
    uint32_t s = ARG(0);
    /* SIGINT 2, SIGILL 4, SIGFPE 8, SIGSEGV 11, SIGTERM 15, SIGBREAK 21, SIGABRT 22 */
    if (s >= 32 || !(s == 2 || s == 4 || s == 8 || s == 11 || s == 15 || s == 21 || s == 22 || s == 6)) {
        crt_set_errno(MS_EINVAL);
        return 0xFFFFFFFFu;   /* SIG_ERR */
    }
    uint32_t old = sig_handlers[s];
    sig_handlers[s] = ARG(1);
    return old;
}
CRT(abort) {
    uint32_t h = sig_handlers[22];
    if (h > 1) { uint32_t a = 22; rt_invoke(c, h, 1, &a); }
    rt_fatal("the game called abort(): R6010 - abort() has been called");
}

CRT(_beginthreadex) {
    uint32_t h = rt_create_thread(ARG(2), ARG(3), ARG(1), ARG(4), ARG(5));
    if (!h) crt_set_errno(11);   /* EAGAIN */
    return h;
}
void I_kernel32_ExitThread(CPU *restrict c);
CRT(_endthreadex) {
    /* ExitThread reads its argument at esp+4, exactly where _endthreadex's argument is */
    I_kernel32_ExitThread(c);
    return 0;
}

/* ================================================================ memory */
CRT(malloc) {
    uint32_t p = gmalloc(ARG(0) ? ARG(0) : 1);
    if (!p) crt_set_errno(MS_ENOMEM);
    return p;
}
CRT(_malloc_crt) {
    uint32_t p = gmalloc(ARG(0) ? ARG(0) : 1);
    if (!p) crt_set_errno(MS_ENOMEM);
    return p;
}
CRT(calloc) {
    uint64_t n = (uint64_t)ARG(0) * ARG(1);
    if (n > 0xFFFFFFE0ull) { crt_set_errno(MS_ENOMEM); return 0; }
    uint32_t p = gcalloc(n ? (uint32_t)n : 1);
    if (!p) crt_set_errno(MS_ENOMEM);
    return p;
}
CRT(realloc) {
    uint32_t p = ARG(0), n = ARG(1);
    if (!p) { uint32_t r = gmalloc(n ? n : 1); if (!r) crt_set_errno(MS_ENOMEM); return r; }
    if (!n) { gfree(p); return 0; }
    uint32_t r = rt_heap_realloc(rt_process_heap(), p, n, false);
    if (!r) crt_set_errno(MS_ENOMEM);
    return r;
}
CRT(free) { gfree(ARG(0)); return 0; }
CRT(_msize) { return rt_heap_size(rt_process_heap(), ARG(0)); }

/* _aligned_malloc stores the original block pointer just below the aligned pointer */
static uint32_t aligned_alloc_g(uint32_t size, uint32_t align) {
    if (!align || (align & (align - 1))) { crt_set_errno(MS_EINVAL); return 0; }
    if (align < 4) align = 4;
    uint64_t total = (uint64_t)size + align + 4;
    if (total > 0xFFFFFFE0ull) { crt_set_errno(MS_ENOMEM); return 0; }
    uint32_t raw = gmalloc((uint32_t)total);
    if (!raw) { crt_set_errno(MS_ENOMEM); return 0; }
    uint32_t a = (raw + 4 + align - 1) & ~(align - 1);
    wr32(a - 4, raw);
    return a;
}
CRT(_aligned_malloc) { return aligned_alloc_g(ARG(0), ARG(1)); }
CRT(_aligned_free) { if (ARG(0)) gfree(rd32(ARG(0) - 4)); return 0; }
CRT(_aligned_realloc) {
    uint32_t p = ARG(0), n = ARG(1), al = ARG(2);
    if (!p) return aligned_alloc_g(n, al);
    if (!n) { gfree(rd32(p - 4)); return 0; }
    uint32_t raw = rd32(p - 4);
    uint32_t old = rt_heap_size(rt_process_heap(), raw);
    if (old == 0xFFFFFFFFu) { crt_set_errno(MS_EINVAL); return 0; }
    uint32_t avail = old - (p - raw);
    uint32_t q = aligned_alloc_g(n, al);
    if (!q) return 0;
    memcpy(G(q), G(p), n < avail ? n : avail);
    gfree(raw);
    return q;
}

/* ================================================================ memory and string primitives */
CRT(memcpy) { if (ARG(2)) memmove(G(ARG(0)), G(ARG(1)), ARG(2)); return ARG(0); }
CRT(memmove) { if (ARG(2)) memmove(G(ARG(0)), G(ARG(1)), ARG(2)); return ARG(0); }
CRT(memset) { if (ARG(2)) memset(G(ARG(0)), (int)(uint8_t)ARG(1), ARG(2)); return ARG(0); }
CRT(memcmp) { return ARG(2) ? (uint32_t)memcmp(G(ARG(0)), G(ARG(1)), ARG(2)) : 0; }
CRT(memchr) {
    if (!ARG(2)) return 0;
    const uint8_t *p = memchr(G(ARG(0)), (int)(uint8_t)ARG(1), ARG(2));
    return p ? H2G(p) : 0;
}
CRT(memmove_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2), n = ARG(3);
    if (!n) return 0;
    if (!d || !s) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    if (dn < n) { crt_set_errno(MS_ERANGE); crt_invalid_parameter(c); return MS_ERANGE; }
    memmove(G(d), G(s), n);
    return 0;
}
CRT(strlen) { return (uint32_t)gstrlen(ARG(0)); }
CRT(strcmp) {
    int r = strcmp((const char *)G(ARG(0)), (const char *)G(ARG(1)));
    return (uint32_t)(r < 0 ? -1 : r > 0);
}
CRT(strncmp) {
    if (!ARG(2)) return 0;
    int r = strncmp((const char *)G(ARG(0)), (const char *)G(ARG(1)), ARG(2));
    return (uint32_t)(r < 0 ? -1 : r > 0);
}
CRT(strchr) { const char *p = strchr((const char *)G(ARG(0)), (int)(char)ARG(1)); return p ? H2G(p) : 0; }
CRT(strrchr) { const char *p = strrchr((const char *)G(ARG(0)), (int)(char)ARG(1)); return p ? H2G(p) : 0; }
CRT(strstr) { const char *p = strstr((const char *)G(ARG(0)), (const char *)G(ARG(1))); return p ? H2G(p) : 0; }
CRT(strcspn) { return (uint32_t)strcspn((const char *)G(ARG(0)), (const char *)G(ARG(1))); }
CRT(strspn) { return (uint32_t)strspn((const char *)G(ARG(0)), (const char *)G(ARG(1))); }
static int lower_c(int ch) { return ch >= 'A' && ch <= 'Z' ? ch + 32 : ch; }
CRT(_stricmp) {
    uint32_t a = ARG(0), b = ARG(1);
    if (!a || !b) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0x7FFFFFFFu; }
    for (;; a++, b++) {
        int x = lower_c(rd8(a)), y = lower_c(rd8(b));
        if (x != y || !x) return (uint32_t)(x - y);
    }
}
CRT(_strnicmp) {
    uint32_t a = ARG(0), b = ARG(1), n = ARG(2);
    if (!n) return 0;
    if (!a || !b) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0x7FFFFFFFu; }
    for (; n; n--, a++, b++) {
        int x = lower_c(rd8(a)), y = lower_c(rd8(b));
        if (x != y || !x) return (uint32_t)(x - y);
    }
    return 0;
}
CRT(_strdup) {
    if (!ARG(0)) return 0;
    uint32_t L = (uint32_t)gstrlen(ARG(0)) + 1;
    uint32_t p = gmalloc(L);
    if (p) memcpy(G(p), G(ARG(0)), L);
    else crt_set_errno(MS_ENOMEM);
    return p;
}
CRT(strncpy) {
    uint32_t d = ARG(0), s = ARG(1), n = ARG(2);
    uint32_t k = 0;
    for (; k < n && rd8(s + k); k++) wr8(d + k, rd8(s + k));
    for (; k < n; k++) wr8(d + k, 0);
    return d;
}
/* secure string functions: on failure the destination becomes an empty string */
static uint32_t secure_fail(CPU *c, uint32_t d, uint32_t dn, int e, bool wide) {
    if (d && dn) { if (wide) wr16(d, 0); else wr8(d, 0); }
    crt_set_errno(e);
    crt_invalid_parameter(c);
    return (uint32_t)e;
}
CRT(strcpy_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2);
    if (!d || !dn) return secure_fail(c, 0, 0, MS_EINVAL, false);
    if (!s) return secure_fail(c, d, dn, MS_EINVAL, false);
    uint32_t L = (uint32_t)gstrlen(s);
    if (L >= dn) return secure_fail(c, d, dn, MS_ERANGE, false);
    memmove(G(d), G(s), L + 1);
    return 0;
}
CRT(strcat_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2);
    if (!d || !dn) return secure_fail(c, 0, 0, MS_EINVAL, false);
    if (!s) return secure_fail(c, d, dn, MS_EINVAL, false);
    uint32_t dl = 0;
    while (dl < dn && rd8(d + dl)) dl++;
    if (dl == dn) return secure_fail(c, d, dn, MS_EINVAL, false);
    uint32_t L = (uint32_t)gstrlen(s);
    if (dl + L >= dn) return secure_fail(c, d, dn, MS_ERANGE, false);
    memmove(G(d + dl), G(s), L + 1);
    return 0;
}
CRT(strncpy_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2), n = ARG(3);
    if (!n && !d && !dn) return 0;
    if (!d || !dn) return secure_fail(c, 0, 0, MS_EINVAL, false);
    if (!n) { wr8(d, 0); return 0; }
    if (!s) return secure_fail(c, d, dn, MS_EINVAL, false);
    uint32_t L = 0;
    while ((n == 0xFFFFFFFFu || L < n) && rd8(s + L)) L++;   /* _TRUNCATE = (size_t)-1 */
    if (n == 0xFFFFFFFFu && L >= dn) {
        memmove(G(d), G(s), dn - 1);
        wr8(d + dn - 1, 0);
        return MS_STRUNCATE;
    }
    if (L >= dn) return secure_fail(c, d, dn, MS_ERANGE, false);
    memmove(G(d), G(s), L);
    wr8(d + L, 0);
    return 0;
}

static uint32_t wlen(uint32_t s) { return (uint32_t)gwcslen(s); }
CRT(wcschr) {
    uint16_t ch = (uint16_t)ARG(1);
    for (uint32_t p = ARG(0);; p += 2) {
        uint16_t v = rd16(p);
        if (v == ch) return p;
        if (!v) return 0;
    }
}
CRT(wcsrchr) {
    uint16_t ch = (uint16_t)ARG(1);
    uint32_t last = 0;
    for (uint32_t p = ARG(0);; p += 2) {
        uint16_t v = rd16(p);
        if (v == ch) last = p;
        if (!v) return last;
    }
}
CRT(wcsstr) {
    uint32_t h = ARG(0), n = ARG(1);
    uint32_t nl = wlen(n);
    if (!nl) return h;
    for (; rd16(h); h += 2) {
        uint32_t k = 0;
        while (k < nl && rd16(h + 2 * k) == rd16(n + 2 * k)) k++;
        if (k == nl) return h;
    }
    return 0;
}
static int wcmp_n(uint32_t a, uint32_t b, uint32_t n, bool fold) {
    for (uint32_t k = 0; k < n; k++, a += 2, b += 2) {
        int x = rd16(a), y = rd16(b);
        if (fold) { if (x >= 'A' && x <= 'Z') x += 32; if (y >= 'A' && y <= 'Z') y += 32; }
        if (x != y || !x) return x - y;
    }
    return 0;
}
CRT(wcsncmp) { int r = wcmp_n(ARG(0), ARG(1), ARG(2), false); return (uint32_t)r; }
CRT(wcscoll) { int r = wcmp_n(ARG(0), ARG(1), 0xFFFFFFFFu, false); return (uint32_t)(r < 0 ? -1 : r > 0); }
CRT(_wcsicmp) { return (uint32_t)wcmp_n(ARG(0), ARG(1), 0xFFFFFFFFu, true); }
CRT(_wcsicoll) { int r = wcmp_n(ARG(0), ARG(1), 0xFFFFFFFFu, true); return (uint32_t)(r < 0 ? -1 : r > 0); }
CRT(_wcsnicmp) { return (uint32_t)wcmp_n(ARG(0), ARG(1), ARG(2), true); }
CRT(wcscpy_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2);
    if (!d || !dn) return secure_fail(c, 0, 0, MS_EINVAL, true);
    if (!s) return secure_fail(c, d, dn, MS_EINVAL, true);
    uint32_t L = wlen(s);
    if (L >= dn) return secure_fail(c, d, dn, MS_ERANGE, true);
    memmove(G(d), G(s), 2 * (L + 1));
    return 0;
}
CRT(wcscat_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2);
    if (!d || !dn) return secure_fail(c, 0, 0, MS_EINVAL, true);
    if (!s) return secure_fail(c, d, dn, MS_EINVAL, true);
    uint32_t dl = 0;
    while (dl < dn && rd16(d + 2 * dl)) dl++;
    if (dl == dn) return secure_fail(c, d, dn, MS_EINVAL, true);
    uint32_t L = wlen(s);
    if (dl + L >= dn) return secure_fail(c, d, dn, MS_ERANGE, true);
    memmove(G(d + 2 * dl), G(s), 2 * (L + 1));
    return 0;
}
CRT(wcsncpy_s) {
    uint32_t d = ARG(0), dn = ARG(1), s = ARG(2), n = ARG(3);
    if (!n && !d && !dn) return 0;
    if (!d || !dn) return secure_fail(c, 0, 0, MS_EINVAL, true);
    if (!n) { wr16(d, 0); return 0; }
    if (!s) return secure_fail(c, d, dn, MS_EINVAL, true);
    uint32_t L = 0;
    while ((n == 0xFFFFFFFFu || L < n) && rd16(s + 2 * L)) L++;
    if (n == 0xFFFFFFFFu && L >= dn) {
        memmove(G(d), G(s), 2 * (dn - 1));
        wr16(d + 2 * (dn - 1), 0);
        return MS_STRUNCATE;
    }
    if (L >= dn) return secure_fail(c, d, dn, MS_ERANGE, true);
    memmove(G(d), G(s), 2 * L);
    wr16(d + 2 * L, 0);
    return 0;
}

/* character classes in the "C" locale: ASCII only */
static bool in_c(int32_t ch) { return ch >= 0 && ch < 128; }
CRT(isalnum) { int32_t ch = (int32_t)ARG(0); return !in_c(ch) ? 0 : isdigit(ch) ? 4 : isupper(ch) ? 0x101 : islower(ch) ? 0x102 : 0; }
CRT(isalpha) { int32_t ch = (int32_t)ARG(0); return in_c(ch) && isalpha(ch) ? (isupper(ch) ? 0x101 : 0x102) : 0; }
CRT(isdigit) { int32_t ch = (int32_t)ARG(0); return in_c(ch) && isdigit(ch) ? 4 : 0; }
CRT(isspace) { int32_t ch = (int32_t)ARG(0); return in_c(ch) && isspace(ch) ? 8 : 0; }
CRT(isupper) { int32_t ch = (int32_t)ARG(0); return in_c(ch) && isupper(ch) ? 1 : 0; }
CRT(isxdigit) { int32_t ch = (int32_t)ARG(0); return in_c(ch) && isxdigit(ch) ? 0x80 : 0; }
CRT(tolower) { int32_t ch = (int32_t)ARG(0); return (uint32_t)(ch >= 'A' && ch <= 'Z' ? ch + 32 : ch); }
CRT(toupper) { int32_t ch = (int32_t)ARG(0); return (uint32_t)(ch >= 'a' && ch <= 'z' ? ch - 32 : ch); }
CRT(iswpunct) { uint16_t ch = (uint16_t)ARG(0); return iswpunct(ch) ? 0x10 : 0; }
CRT(iswspace) { uint16_t ch = (uint16_t)ARG(0); return iswspace(ch) ? 8 : 0; }
CRT(wctob) { uint16_t ch = (uint16_t)ARG(0); return ch < 128 ? ch : 0xFFFFFFFFu; }   /* "C" locale: ASCII round-trips */
CRT(_ismbblead) { return 0; }   /* code page 1252 has no lead bytes */

static const char *ms_strerror(int e) {
    static const char *t[] = {
        "No error", "Operation not permitted", "No such file or directory", "No such process", "Interrupted function call",
        "Input/output error", "No such device or address", "Arg list too long", "Exec format error", "Bad file descriptor",
        "No child processes", "Resource temporarily unavailable", "Not enough space", "Permission denied", "Bad address",
        "Unknown error", "Resource device", "File exists", "Improper link", "No such device", "Not a directory",
        "Is a directory", "Invalid argument", "Too many open files in system", "Too many open files",
        "Inappropriate I/O control operation", "Unknown error", "File too large", "No space left on device", "Invalid seek",
        "Read-only file system", "Too many links", "Broken pipe", "Domain error", "Result too large", "Unknown error",
        "Resource deadlock avoided", "Unknown error", "Filename too long", "No locks available", "Function not implemented",
        "Directory not empty", "Illegal byte sequence"};
    return e >= 0 && e < (int)(sizeof t / sizeof *t) ? t[e] : "Unknown error";
}
CRT(strerror) {
    uint32_t b = crt_thread()->strerr_p;
    gstrcpy_n(b, ms_strerror((int32_t)ARG(0)), 128);
    return b;
}

/* ================================================================ number conversions */
static locale_t c_loc(void) {
    static locale_t l;
    if (!l) l = newlocale(LC_ALL_MASK, "C", NULL);
    return l;
}
/* Microsoft strtod: [ws][sign]digits[.digits][(e|E|d|D)[sign]digits]; no hex, inf or nan */
static double ms_strtod(const char *s, const char **end) {
    const char *p = s;
    while (*p == ' ' || (*p >= '\t' && *p <= '\r')) p++;
    char buf[512];
    size_t o = 0;
    const char *q = p;
    if (*q == '+' || *q == '-') buf[o++] = *q++;
    bool digits = false;
    while (*q >= '0' && *q <= '9') { if (o < 500) buf[o++] = *q; q++; digits = true; }
    if (*q == '.') {
        if (o < 500) buf[o++] = '.';
        q++;
        while (*q >= '0' && *q <= '9') { if (o < 500) buf[o++] = *q; q++; digits = true; }
    }
    if (!digits) { *end = s; return 0.0; }
    if (*q == 'e' || *q == 'E' || *q == 'd' || *q == 'D') {
        const char *r = q + 1;
        char eb[16];
        size_t eo = 0;
        if (*r == '+' || *r == '-') eb[eo++] = *r++;
        if (*r >= '0' && *r <= '9') {
            buf[o++] = 'e';
            memcpy(buf + o, eb, eo);
            o += eo;
            while (*r >= '0' && *r <= '9') { if (o < 508) buf[o++] = *r; r++; }
            q = r;
        }
    }
    buf[o] = 0;
    *end = q;
    errno = 0;
    double v = strtod_l(buf, NULL, c_loc());
    if (errno == ERANGE) crt_set_errno(MS_ERANGE);
    return v;
}
static uint32_t to_guest_end(uint32_t base, const char *hbase, const char *e) { return base + (uint32_t)(e - hbase); }

CRT_RAW(atof) { const char *e; FPUSH(ms_strtod((const char *)G(ARG(0)), &e)); }
CRT_RAW(strtod) {
    const char *s = (const char *)G(ARG(0)), *e;
    double v = ms_strtod(s, &e);
    if (ARG(1)) wr32(ARG(1), to_guest_end(ARG(0), s, e));
    FPUSH(v);
}
static char *wide_to_ascii(uint32_t w, uint32_t *n) {
    uint32_t L = wlen(w);
    char *s = malloc(L + 1);
    if (!s) rt_fatal("out of memory");
    for (uint32_t k = 0; k < L; k++) { uint16_t ch = rd16(w + 2 * k); s[k] = ch < 128 ? (char)ch : 0x7F; }
    s[L] = 0;
    if (n) *n = L;
    return s;
}
CRT_RAW(wcstod) {
    char *s = wide_to_ascii(ARG(0), NULL);
    const char *e;
    double v = ms_strtod(s, &e);
    if (ARG(1)) wr32(ARG(1), ARG(0) + 2 * (uint32_t)(e - s));
    free(s);
    FPUSH(v);
}
CRT_RAW(_wtof) {
    char *s = wide_to_ascii(ARG(0), NULL);
    const char *e;
    double v = ms_strtod(s, &e);
    free(s);
    FPUSH(v);
}

/* integer parsing with Microsoft range rules (long is 32 bits) */
static uint64_t parse_int(const char *s, const char **end, int base, bool *neg, bool *ovf, uint64_t limit) {
    const char *p = s;
    *neg = false;
    *ovf = false;
    while (*p == ' ' || (*p >= '\t' && *p <= '\r')) p++;
    if (*p == '-') { *neg = true; p++; } else if (*p == '+') p++;
    if (base < 0 || base == 1 || base > 36) { *end = s; return 0; }
    if ((base == 0 || base == 16) && p[0] == '0' && (p[1] | 32) == 'x' && isxdigit((unsigned char)p[2])) { p += 2; base = 16; }
    else if (base == 0) base = p[0] == '0' ? 8 : 10;
    uint64_t v = 0;
    const char *start = p;
    for (;; p++) {
        int d;
        char ch = *p;
        if (ch >= '0' && ch <= '9') d = ch - '0';
        else if ((ch | 32) >= 'a' && (ch | 32) <= 'z') d = (ch | 32) - 'a' + 10;
        else break;
        if (d >= base) break;
        if (v > (limit - (uint64_t)d) / (uint64_t)base) *ovf = true;
        else v = v * (uint64_t)base + (uint64_t)d;
    }
    if (p == start) { *end = s; return 0; }
    *end = p;
    return v;
}
static uint32_t strtol32(uint32_t gs, uint32_t gend, int base, bool is_unsigned) {
    const char *s = (const char *)G(gs), *e;
    bool neg, ovf;
    uint64_t v = parse_int(s, &e, base, &neg, &ovf, 0xFFFFFFFFull);
    if (gend) wr32(gend, to_guest_end(gs, s, e));
    if (is_unsigned) {
        if (ovf) { crt_set_errno(MS_ERANGE); return 0xFFFFFFFFu; }
        return neg ? (uint32_t)-(uint32_t)v : (uint32_t)v;
    }
    if (ovf || (!neg && v > 0x7FFFFFFFull) || (neg && v > 0x80000000ull)) { crt_set_errno(MS_ERANGE); return neg ? 0x80000000u : 0x7FFFFFFFu; }
    return neg ? (uint32_t)-(int64_t)v : (uint32_t)v;
}
CRT(strtol) { return strtol32(ARG(0), ARG(1), (int)ARG(2), false); }
CRT(strtoul) { return strtol32(ARG(0), ARG(1), (int)ARG(2), true); }
CRT(atoi) { return strtol32(ARG(0), 0, 10, false); }
CRT_RAW(_strtoi64) {
    const char *s = (const char *)G(ARG(0)), *e;
    bool neg, ovf;
    uint64_t v = parse_int(s, &e, (int)ARG(2), &neg, &ovf, 0xFFFFFFFFFFFFFFFFull);
    if (ARG(1)) wr32(ARG(1), to_guest_end(ARG(0), s, e));
    int64_t r;
    if (ovf || (!neg && v > (uint64_t)INT64_MAX) || (neg && v > (uint64_t)INT64_MAX + 1)) { crt_set_errno(MS_ERANGE); r = neg ? INT64_MIN : INT64_MAX; }
    else r = neg ? (int64_t)(0 - v) : (int64_t)v;
    RET64(r);
}
CRT_RAW(_strtoui64) {
    const char *s = (const char *)G(ARG(0)), *e;
    bool neg, ovf;
    uint64_t v = parse_int(s, &e, (int)ARG(2), &neg, &ovf, 0xFFFFFFFFFFFFFFFFull);
    if (ARG(1)) wr32(ARG(1), to_guest_end(ARG(0), s, e));
    if (ovf) { crt_set_errno(MS_ERANGE); v = UINT64_MAX; }
    else if (neg) v = 0 - v;
    RET64(v);
}
CRT(wcstoul) {
    uint32_t n;
    char *s = wide_to_ascii(ARG(0), &n);
    const char *e;
    bool neg, ovf;
    uint64_t v = parse_int(s, &e, (int)ARG(2), &neg, &ovf, 0xFFFFFFFFull);
    if (ARG(1)) wr32(ARG(1), ARG(0) + 2 * (uint32_t)(e - s));
    free(s);
    if (ovf) { crt_set_errno(MS_ERANGE); return 0xFFFFFFFFu; }
    return neg ? (uint32_t)-(uint32_t)v : (uint32_t)v;
}
CRT_RAW(_wcstoui64) {
    char *s = wide_to_ascii(ARG(0), NULL);
    const char *e;
    bool neg, ovf;
    uint64_t v = parse_int(s, &e, (int)ARG(2), &neg, &ovf, 0xFFFFFFFFFFFFFFFFull);
    if (ARG(1)) wr32(ARG(1), ARG(0) + 2 * (uint32_t)(e - s));
    free(s);
    if (ovf) { crt_set_errno(MS_ERANGE); v = UINT64_MAX; }
    else if (neg) v = 0 - v;
    RET64(v);
}
CRT(_wtoi) {
    char *s = wide_to_ascii(ARG(0), NULL);
    const char *e;
    bool neg, ovf;
    uint64_t v = parse_int(s, &e, 10, &neg, &ovf, 0xFFFFFFFFull);
    free(s);
    if (ovf || (!neg && v > 0x7FFFFFFFull) || (neg && v > 0x80000000ull)) { crt_set_errno(MS_ERANGE); return neg ? 0x80000000u : 0x7FFFFFFFu; }
    return neg ? (uint32_t)-(int64_t)v : (uint32_t)v;
}

/* ================================================================ math */
static double math_check(double r, double a, double b) {
    if (isnan(r) && !isnan(a) && !isnan(b)) crt_set_errno(MS_EDOM);
    else if (isinf(r) && isfinite(a) && isfinite(b)) crt_set_errno(MS_ERANGE);
    return r;
}
/* _CI* intrinsics: arguments and result on the x87 stack */
#define CI1(Name, fn) CRT_RAW(Name) { double x = ST(0); ST(0) = math_check(fn(x), x, 0); }
#define CI2(Name, fn) CRT_RAW(Name) { double y = ST(0), x = ST(1); FPOP(); ST(0) = math_check(fn(x, y), x, y); }
CI1(_CIacos, acos)
CI1(_CIasin, asin)
CI1(_CIatan, atan)
CI1(_CIcos, cos)
CI1(_CIexp, exp)
CI1(_CIlog, log)
CI1(_CIlog10, log10)
CI1(_CIsin, sin)
CI1(_CIsqrt, sqrt)
CI1(_CItan, tan)
CI2(_CIatan2, atan2)
CI2(_CIfmod, fmod)
CI2(_CIpow, pow)
CRT_RAW(ceil) { FPUSH(ceil(ARGD(0))); }
CRT_RAW(floor) { FPUSH(floor(ARGD(0))); }
CRT_RAW(ldexp) { double x = ARGD(0); FPUSH(math_check(ldexp(x, (int32_t)ARG(2)), x, 0)); }
CRT_RAW(frexp) { int e; double r = frexp(ARGD(0), &e); wr32(ARG(2), (uint32_t)e); FPUSH(r); }
CRT_RAW(_copysign) { FPUSH(copysign(ARGD(0), ARGD(2))); }
CRT(_finite) { return isfinite(ARGD(0)) ? 1 : 0; }
CRT(_isnan) { return isnan(ARGD(0)) ? 1 : 0; }
CRT(_fpclass) {
    double v = ARGD(0);
    bool neg = signbit(v);
    switch (fpclassify(v)) {
    case FP_NAN: { uint64_t b; memcpy(&b, &v, 8); return (b & 0x0008000000000000ull) ? 2 : 1; }   /* _FPCLASS_QNAN / SNAN */
    case FP_INFINITE: return neg ? 4 : 0x200;
    case FP_ZERO: return neg ? 0x20 : 0x40;
    case FP_SUBNORMAL: return neg ? 0x10 : 0x80;
    default: return neg ? 8 : 0x100;
    }
}

/* ================================================================ time */
static void put_tm(uint32_t a, const struct tm *t) {
    wr32(a + 0, (uint32_t)t->tm_sec);
    wr32(a + 4, (uint32_t)t->tm_min);
    wr32(a + 8, (uint32_t)t->tm_hour);
    wr32(a + 12, (uint32_t)t->tm_mday);
    wr32(a + 16, (uint32_t)t->tm_mon);
    wr32(a + 20, (uint32_t)t->tm_year);
    wr32(a + 24, (uint32_t)t->tm_wday);
    wr32(a + 28, (uint32_t)t->tm_yday);
    wr32(a + 32, (uint32_t)(t->tm_isdst > 0));
}
CRT_RAW(_time64) {
    int64_t t = (int64_t)time(NULL);
    if (ARG(0)) wr64(ARG(0), (uint64_t)t);
    RET64(t);
}
static bool time_ok(int64_t t) { return t >= 0 && t <= 32535215999ll; }   /* 3000-12-31 23:59:59 */
CRT(_localtime64) {
    int64_t t = (int64_t)rd64(ARG(0));
    if (!time_ok(t)) { crt_set_errno(MS_EINVAL); return 0; }
    time_t tt = (time_t)t;
    struct tm r;
    localtime_r(&tt, &r);
    uint32_t p = crt_thread()->tm_p;
    put_tm(p, &r);
    return p;
}
CRT(_gmtime64) {
    int64_t t = (int64_t)rd64(ARG(0));
    if (!time_ok(t)) { crt_set_errno(MS_EINVAL); return 0; }
    time_t tt = (time_t)t;
    struct tm r;
    gmtime_r(&tt, &r);
    uint32_t p = crt_thread()->tm_p;
    put_tm(p, &r);
    return p;
}
CRT(_gmtime32) {
    int32_t t = (int32_t)rd32(ARG(0));
    if (t < 0) { crt_set_errno(MS_EINVAL); return 0; }
    time_t tt = (time_t)t;
    struct tm r;
    gmtime_r(&tt, &r);
    uint32_t p = crt_thread()->tm_p;
    put_tm(p, &r);
    return p;
}
CRT(_gmtime64_s) {
    uint32_t out = ARG(0), tp = ARG(1);
    if (!out) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    memset(G(out), 0xFF, 36);
    if (!tp) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    int64_t t = (int64_t)rd64(tp);
    if (!time_ok(t)) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    time_t tt = (time_t)t;
    struct tm r;
    gmtime_r(&tt, &r);
    put_tm(out, &r);
    return 0;
}
CRT(_ftime64) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    time_t now = tv.tv_sec;
    struct tm lt;
    localtime_r(&now, &lt);
    uint32_t b = ARG(0);
    wr64(b, (uint64_t)tv.tv_sec);
    wr16(b + 8, (uint16_t)(tv.tv_usec / 1000));
    struct tm jan = lt;
    jan.tm_mon = 0; jan.tm_mday = 1; jan.tm_isdst = -1;
    time_t tj = mktime(&jan);
    struct tm a;
    localtime_r(&tj, &a);
    wr16(b + 10, (uint16_t)(int16_t)(-(a.tm_isdst ? a.tm_gmtoff - 3600 : a.tm_gmtoff) / 60));
    wr16(b + 12, (uint16_t)(lt.tm_isdst > 0));
    return 0;
}
CRT_RAW(_difftime64) {
    int64_t a = (int64_t)rd64(c->esp + 4), b = (int64_t)rd64(c->esp + 12);
    if (!time_ok(a) || !time_ok(b)) { crt_set_errno(MS_EINVAL); FPUSH(0.0); return; }
    FPUSH((double)(a - b));
}
CRT(_wstrdate_s) {
    uint32_t b = ARG(0), n = ARG(1);
    if (!b || n < 9) { if (b && n) wr16(b, 0); crt_set_errno(b ? MS_ERANGE : MS_EINVAL); crt_invalid_parameter(c); return b ? MS_ERANGE : MS_EINVAL; }
    time_t now = time(NULL);
    struct tm t;
    localtime_r(&now, &t);
    char s[16];
    snprintf(s, sizeof s, "%02d/%02d/%02d", t.tm_mon + 1, t.tm_mday, t.tm_year % 100);
    utf8_to_gwcs(s, b, n);
    return 0;
}
CRT(_wstrtime_s) {
    uint32_t b = ARG(0), n = ARG(1);
    if (!b || n < 9) { if (b && n) wr16(b, 0); crt_set_errno(b ? MS_ERANGE : MS_EINVAL); crt_invalid_parameter(c); return b ? MS_ERANGE : MS_EINVAL; }
    time_t now = time(NULL);
    struct tm t;
    localtime_r(&now, &t);
    char s[16];
    snprintf(s, sizeof s, "%02d:%02d:%02d", t.tm_hour, t.tm_min, t.tm_sec);
    utf8_to_gwcs(s, b, n);
    return 0;
}

/* ================================================================ random numbers, sorting */
CRT(srand) { crt_thread()->holdrand = ARG(0); return 0; }
CRT(rand) {
    CrtThread *t = crt_thread();
    t->holdrand = t->holdrand * 214013u + 2531011u;
    return (t->holdrand >> 16) & 0x7FFF;
}

static void gswap(uint32_t a, uint32_t b, uint32_t w) {
    if (a == b) return;
    uint8_t tmp[256];
    while (w) {
        uint32_t n = w < sizeof tmp ? w : (uint32_t)sizeof tmp;
        memcpy(tmp, G(a), n);
        memmove(G(a), G(b), n);
        memcpy(G(b), tmp, n);
        a += n; b += n; w -= n;
    }
}
static int gcmp(CPU *c, uint32_t f, uint32_t a, uint32_t b) {
    uint32_t args[2] = {a, b};
    return (int32_t)rt_invoke(c, f, 2, args);
}
/* introsort-free quicksort: recurse into the smaller part, loop on the larger (depth <= log2 n) */
static void gqsort(CPU *c, uint32_t base, uint32_t n, uint32_t w, uint32_t f) {
    while (n > 8) {
        uint32_t mid = base + (n / 2) * w, last = base + (n - 1) * w;
        if (gcmp(c, f, mid, base) < 0) gswap(mid, base, w);
        if (gcmp(c, f, last, mid) < 0) { gswap(last, mid, w); if (gcmp(c, f, mid, base) < 0) gswap(mid, base, w); }
        gswap(mid, base, w);   /* pivot to the front */
        uint32_t i = 1, j = n - 1;
        for (;;) {
            while (i <= j && gcmp(c, f, base + i * w, base) < 0) i++;
            while (j >= i && gcmp(c, f, base + j * w, base) > 0) j--;
            if (i >= j) break;
            gswap(base + i * w, base + j * w, w);
            i++;
            j--;
        }
        gswap(base, base + j * w, w);
        uint32_t left = j, right = n - j - 1;
        if (left < right) { gqsort(c, base, left, w, f); base += (j + 1) * w; n = right; }
        else { gqsort(c, base + (j + 1) * w, right, w, f); n = left; }
    }
    for (uint32_t i = 1; i < n; i++)
        for (uint32_t j = i; j > 0 && gcmp(c, f, base + (j - 1) * w, base + j * w) > 0; j--) gswap(base + (j - 1) * w, base + j * w, w);
}
CRT(qsort) {
    uint32_t base = ARG(0), n = ARG(1), w = ARG(2), f = ARG(3);
    if (n > 1 && w) gqsort(c, base, n, w, f);
    return 0;
}

/* ================================================================ environment, locale */
static struct { char name[64]; uint32_t val; } genv_cache[64];
static int genv_n;
static pthread_mutex_t genv_lock = PTHREAD_MUTEX_INITIALIZER;
CRT(getenv) {
    char *n = gstrdup_host(ARG(0));
    if (!n) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    const char *v = rt_getenv(n);
    uint32_t r = 0;
    if (v) {
        pthread_mutex_lock(&genv_lock);
        for (int k = 0; k < genv_n; k++) if (!strcasecmp(genv_cache[k].name, n)) r = genv_cache[k].val;
        if (!r && genv_n < 64 && strlen(n) < 64) {
            uint32_t L = (uint32_t)strlen(v) + 1;
            r = gmalloc(L);
            gstrcpy_n(r, v, L);
            snprintf(genv_cache[genv_n].name, 64, "%s", n);
            genv_cache[genv_n++].val = r;
        }
        pthread_mutex_unlock(&genv_lock);
    }
    free(n);
    return r;
}
CRT(localeconv) {
    static uint32_t lc;
    if (!lc) {
        lc = gcalloc(56);
        uint32_t dot = gcalloc(2), empty = gcalloc(1);
        wr8(dot, '.');
        for (int k = 0; k < 10; k++) wr32(lc + 4u * (uint32_t)k, k == 0 ? dot : empty);
        for (int k = 0; k < 8; k++) wr8(lc + 40 + (uint32_t)k, 127);   /* CHAR_MAX */
    }
    return lc;
}
