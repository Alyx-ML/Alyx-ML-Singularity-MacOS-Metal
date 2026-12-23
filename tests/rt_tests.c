/* Automated tests of the runtime and of the x86 translator (make test).
 *
 * The test program links the runtime without main.m and without the translated game code. It needs no game files.
 * It has no window and no audio (rt_headless). Each test prints one line; the exit status is 1 when a check fails.
 *
 * The tests:
 *   - fatal errors and memory faults of a headless run end the process with the exit status 3 and 4;
 *   - Windows path names (win_full_path);
 *   - printf formatting with arguments in guest memory (crt_format);
 *   - waits: the timeout, the signal of an event, and a handle that another thread closes during the wait;
 *   - critical sections: DeleteCriticalSection gives the host lock back, and the lock still excludes threads;
 *   - the Direct3D 9 shader translator with a small vertex shader;
 *   - the list of the module files that are not in the game folder (rt_system_file);
 *   - the x86 translator: tests/xlat_cases.py translates small x86 functions, and this program runs them;
 *   - the mouse: the camera gets each movement also at the edges of a picture with black bars, and the Mac pointer is
 *     hidden while the game shows none (pointer.h), with the user32 and DirectInput calls that the game makes;
 *   - an app switch: the pointer is held again and the held keys are up, also when the game handles its messages late;
 *   - the registry file: a start with a damaged file goes on with the good lines and keeps the damaged file;
 *   - the display modes: the resolution list of the game keeps the full width of each Mac screen (d3d9_display_modes and
 *     sing_enh_screen_shape);
 *   - graphics failures: a build without a log writes GraphicsErrors.txt, and the player gets one message;
 *   - the MTSR2.2 upscaler (tests/mtsr_tests.mm): its jitter, and an upscale on the GPU. This test needs a GPU in the
 *     Metal 4 family. */
#include "rt.h"
#include "handles.h"
#include "crt.h"
#include "d3d9_internal.h"
#include "pointer.h"
#include "cocoa.h"
#include "user32.h"
#include "xlat_cases.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

bool rt_headless = true;
void rt_install_fault_handlers(void);

/* The loader needs the module descriptions of the translated game code. The tests load no module: the descriptions
 * hold only a name and a value in place of the SHA-256 value. */
#define TEST_MODULE(sym, file) const GModule sym = {.name = file, .sha256 = "sha-of-" file}
TEST_MODULE(mod_Singularity_exe, "Singularity.exe");
TEST_MODULE(mod_binkw32_dll, "binkw32.dll");
TEST_MODULE(mod_ogg_dll, "ogg.dll");
TEST_MODULE(mod_vorbis_dll, "vorbis.dll");
TEST_MODULE(mod_vorbisfile_dll, "vorbisfile.dll");
TEST_MODULE(mod_PhysXExtensions_dll, "PhysXExtensions.dll");
TEST_MODULE(mod_NxCooking_dll, "NxCooking.dll");
TEST_MODULE(mod_PhysXLoader_dll, "PhysXLoader.dll");
TEST_MODULE(mod_PhysXCore_dll, "PhysXCore.dll");
TEST_MODULE(mod_PhysXCooking_dll, "PhysXCooking.dll");
TEST_MODULE(mod_PhysXDevice_dll, "PhysXDevice.dll");

/* kernel32 functions of the runtime (sync.c) */
void I_kernel32_CreateEventA(CPU *restrict c);
void I_kernel32_SetEvent(CPU *restrict c);
void I_kernel32_InitializeCriticalSection(CPU *restrict c);
void I_kernel32_DeleteCriticalSection(CPU *restrict c);
void I_kernel32_EnterCriticalSection(CPU *restrict c);
void I_kernel32_LeaveCriticalSection(CPU *restrict c);

/* user32 and dinput8 functions of the runtime (window.c, dinput.c) */
void I_user32_SetCursor(CPU *restrict c);
void I_user32_ShowCursor(CPU *restrict c);
void I_user32_ClipCursor(CPU *restrict c);
void I_user32_GetClipCursor(CPU *restrict c);
void I_user32_RegisterClassExW(CPU *restrict c);
void I_user32_CreateWindowExW(CPU *restrict c);
void I_user32_DestroyWindow(CPU *restrict c);
void I_user32_PeekMessageW(CPU *restrict c);
void I_user32_GetKeyState(CPU *restrict c);
void I_dinput8_DirectInput8Create(CPU *restrict c);
void I_advapi32_RegOpenKeyExW(CPU *restrict c);                         /* advapi32.c */
void I_advapi32_RegCreateKeyExW(CPU *restrict c);
void I_advapi32_RegSetValueExW(CPU *restrict c);
void I_advapi32_RegQueryValueExW(CPU *restrict c);
void sing_enh_screen_shape(uint32_t ebp, int screen_w, int screen_h);   /* sing_enh.c */
int mtsr_start_failure(void);                                          /* tests/mtsr_tests.mm */

static int failures;
#define CHECK(cond) \
    do { \
        if (!(cond)) { \
            failures++; \
            printf("    FAILED %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        } \
    } while (0)
#define CHECK_STR(got, want) \
    do { \
        const char *g_ = (got), *w_ = (want); \
        if (strcmp(g_, w_) != 0) { \
            failures++; \
            printf("    FAILED %s:%d: got \"%s\", expected \"%s\"\n", __FILE__, __LINE__, g_, w_); \
        } \
    } while (0)

/* Call a function of the runtime as the guest calls it: the arguments and a return address on the guest stack of
 * this thread. The result is EAX. */
static uint32_t call(GFn fn, int nargs, const uint32_t *args) {
    CPU *c = &rt_current()->cpu;
    uint32_t save = c->esp;
    for (int k = nargs - 1; k >= 0; k--) { c->esp -= 4; wr32(c->esp, args[k]); }
    c->esp -= 4;
    wr32(c->esp, RET_MAGIC);
    fn(c);
    c->esp = save;
    return c->eax;
}
static uint32_t call1(GFn fn, uint32_t a) { return call(fn, 1, &a); }

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
static void sleep_ms(long ms) {
    struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {}
}

/* A copy of a host string in guest memory (the process heap). */
static uint32_t gstr(const char *s) {
    uint32_t p = gmalloc((uint32_t)strlen(s) + 1);
    if (!p) { printf("out of guest memory\n"); exit(2); }
    memcpy(G(p), s, strlen(s) + 1);
    return p;
}

/* ---------------------------------------------------------------- fatal errors and faults */
static void child_fatal(void) { rt_fatal("a test of the fatal error path"); }
static void child_fault(void) {
    rt_install_fault_handlers();
    wr32(0x10, 1);   /* guest address 0x10 is not mapped */
}
/* Run fn in a child process with no stderr output; the result is its exit status, or -1. */
static int exit_status_of(void (*fn)(void)) {
    fflush(stdout);
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        int fd = open("/dev/null", O_WRONLY);
        if (fd >= 0) dup2(fd, 2);
        fn();
        _exit(0);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}
static void test_fatal(void) {
    CHECK(exit_status_of(child_fatal) == 3);
    CHECK(exit_status_of(child_fault) == 4);
}

/* ---------------------------------------------------------------- path names */
static void test_paths(void) {
    char out[512], want[512];
    win_full_path("C:\\a\\.\\b\\..\\c", out, sizeof out);
    CHECK_STR(out, "C:\\a\\c");
    win_full_path("c:/x//y/", out, sizeof out);
    CHECK_STR(out, "C:\\x\\y");
    win_full_path("\\\\?\\D:\\q\\file.txt", out, sizeof out);
    CHECK_STR(out, "D:\\q\\file.txt");
    win_full_path("C:\\", out, sizeof out);
    CHECK_STR(out, "C:\\");
    win_full_path("C:\\..\\..", out, sizeof out);
    CHECK_STR(out, "C:\\");
    win_full_path("C:\\dir.\\name. ", out, sizeof out);   /* Windows removes dots and spaces at the end of a component */
    CHECK_STR(out, "C:\\dir\\name");
    win_full_path("sub\\file.ini", out, sizeof out);
    snprintf(want, sizeof want, "%s\\sub\\file.ini", rt_cwd_win());
    CHECK_STR(out, want);
    win_full_path("\\top", out, sizeof out);
    snprintf(want, sizeof want, "%c:\\top", rt_cwd_win()[0]);
    CHECK_STR(out, want);
    /* a buffer that is too small: no write after the buffer, and the result ends with NUL */
    char small[8];
    memset(small, 'x', sizeof small);
    win_full_path("C:\\long-component\\other", small, 3);
    CHECK(small[0] == 0 && small[3] == 'x');
    memset(small, 'x', sizeof small);
    win_full_path("C:\\long-component\\other", small, 7);
    CHECK(strlen(small) < 7 && small[7] == 'x');
}

/* ---------------------------------------------------------------- printf */
/* Format fmt with the argument words args (guest memory) and compare the text. */
static void check_format(const char *fmt, const void *args, size_t nbytes, const char *want) {
    uint32_t gfmt = gstr(fmt), gargs = gmalloc((uint32_t)nbytes + 8);
    if (!gargs) { printf("out of guest memory\n"); exit(2); }
    memcpy(G(gargs), args, nbytes);
    GOut o;
    gout_init_grow(&o, false);
    crt_format(&o, gfmt, gargs);
    char got[256] = "";
    if (o.n < sizeof got && o.buf) { memcpy(got, o.buf, o.n); got[o.n] = 0; }
    CHECK(o.n == strlen(want));
    CHECK_STR(got, want);
    gout_free(&o);
    gfree(gfmt);
    gfree(gargs);
}
static void test_format(void) {
    uint32_t text = gstr("hi");
    struct __attribute__((packed)) { int32_t d; double f; uint32_t s; uint32_t x; } a1 = {-42, 3.14159, text, 0xBEEF};
    check_format("%d %5.2f %s %x", &a1, sizeof a1, "-42  3.14 hi beef");
    struct __attribute__((packed)) { uint32_t u; int32_t d; int32_t c; } a2 = {42, 7, 'A'};
    check_format("%05u|%-4d|%c", &a2, sizeof a2, "00042|7   |A");
    double e = 12345.678;
    check_format("%e", &e, sizeof e, "1.234568e+004");   /* msvcr90 writes three exponent digits */
    int64_t big = -1234567890123ll;
    check_format("%I64d", &big, sizeof big, "-1234567890123");
    check_format("100%%", &big, 0, "100%");
    gfree(text);
}

/* ---------------------------------------------------------------- waits */
static uint32_t new_event(int manual) {
    uint32_t args[4] = {0, (uint32_t)manual, 0, 0};
    return call(I_kernel32_CreateEventA, 4, args);
}

/* the reference count of an object; other threads change it */
static int refs_of(Obj *o) { return __atomic_load_n(&o->refs, __ATOMIC_ACQUIRE); }

typedef struct Waiter { uint32_t h, timeout, result; } Waiter;
static void *waiter_main(void *arg) {
    Waiter *w = arg;
    w->result = wait_objects(1, &w->h, false, w->timeout);
    return NULL;
}

static void test_waits(void) {
    const uint32_t WAIT_TIMEOUT = 0x102, WAIT_FAILED = 0xFFFFFFFFu;
    uint32_t a = new_event(0), b = new_event(0);
    CHECK(a && b);
    Obj *oa = h_get(a, H_EVENT);
    CHECK(oa && refs_of(oa) == 1);

    /* the timeout: not shorter than asked, and not much longer */
    uint64_t t0 = now_ns();
    CHECK(wait_objects(1, &a, false, 60) == WAIT_TIMEOUT);
    uint64_t ms = (now_ns() - t0) / 1000000;
    CHECK(ms >= 60 && ms < 1000);
    CHECK(wait_objects(1, &a, false, 0) == WAIT_TIMEOUT);

    /* an event with automatic reset: one wait gets the signal */
    CHECK(call1(I_kernel32_SetEvent, a) == 1);
    CHECK(wait_objects(1, &a, false, 1000) == 0);
    CHECK(wait_objects(1, &a, false, 0) == WAIT_TIMEOUT);

    /* a wait for one of two objects gives the index; a wait for all needs all */
    uint32_t both[2] = {a, b};
    CHECK(call1(I_kernel32_SetEvent, b) == 1);
    CHECK(wait_objects(2, both, false, 0) == 1);
    CHECK(call1(I_kernel32_SetEvent, a) == 1);
    CHECK(wait_objects(2, both, true, 20) == WAIT_TIMEOUT);
    CHECK(call1(I_kernel32_SetEvent, b) == 1);
    CHECK(wait_objects(2, both, true, 20) == 0);

    /* a handle that is not valid: the wait fails and keeps no reference */
    uint32_t bad[2] = {a, 0x00ABCDE0u};
    CHECK(wait_objects(2, bad, false, 0) == WAIT_FAILED);
    CHECK(refs_of(oa) == 1);

    /* a signal from another thread ends an infinite wait */
    Waiter w1 = {a, 0xFFFFFFFFu, 12345};
    pthread_t th;
    CHECK(pthread_create(&th, NULL, waiter_main, &w1) == 0);
    sleep_ms(50);
    CHECK(call1(I_kernel32_SetEvent, a) == 1);
    pthread_join(th, NULL);
    CHECK(w1.result == 0);
    CHECK(refs_of(oa) == 1);

    /* CloseHandle on this thread during the wait of another thread: the wait keeps the object, and a signal through
     * a second handle of the object still ends the wait. The wait has started when the object has its reference. */
    uint32_t dup = h_dup(a);
    CHECK(dup != 0 && refs_of(oa) == 2);   /* two handles */
    Waiter w2 = {a, 0xFFFFFFFFu, 12345};
    CHECK(pthread_create(&th, NULL, waiter_main, &w2) == 0);
    for (int tries = 0; tries < 10000 && refs_of(oa) != 3; tries++) sleep_ms(1);
    CHECK(refs_of(oa) == 3);       /* two handles and the wait */
    CHECK(h_close(a));
    CHECK(h_get(a, 0) == NULL);
    CHECK(refs_of(oa) == 2);       /* one handle and the wait */
    CHECK(call1(I_kernel32_SetEvent, dup) == 1);
    pthread_join(th, NULL);
    CHECK(w2.result == 0);
    CHECK(refs_of(oa) == 1);       /* the wait gave its reference back */
    CHECK(h_close(dup));
    CHECK(h_close(b));
}

/* ---------------------------------------------------------------- critical sections */
#define CS_INDEX(cs) rd32((cs) + 16)   /* the index of the host lock (sync.c) */

typedef struct Counter { uint32_t cs, value_addr; int rounds; } Counter;
static void *counter_main(void *arg) {
    Counter *k = arg;
    for (int i = 0; i < k->rounds; i++) {
        call1(I_kernel32_EnterCriticalSection, k->cs);
        wr32(k->value_addr, rd32(k->value_addr) + 1);   /* not atomic: only the lock makes the count correct */
        call1(I_kernel32_LeaveCriticalSection, k->cs);
    }
    return NULL;
}

static void test_critical_sections(void) {
    uint32_t a = gcalloc(24), b = gcalloc(24), copy = gcalloc(24), value = gcalloc(4);
    CHECK(a && b && copy && value);

    call1(I_kernel32_InitializeCriticalSection, a);
    uint32_t ka = CS_INDEX(a);
    CHECK(ka != 0);
    call1(I_kernel32_EnterCriticalSection, a);
    CHECK(rd32(a + 8) == 1 && rd32(a + 12) == rt_current()->tid);
    /* a lock that a thread holds is not given back */
    call1(I_kernel32_DeleteCriticalSection, a);
    CHECK(CS_INDEX(a) == ka);
    call1(I_kernel32_LeaveCriticalSection, a);
    CHECK(rd32(a + 8) == 0 && rd32(a + 12) == 0);

    /* a copy of the structure at another address does not give the lock back */
    memcpy(G(copy), G(a), 24);
    call1(I_kernel32_DeleteCriticalSection, copy);
    CHECK(CS_INDEX(copy) == ka);
    call1(I_kernel32_InitializeCriticalSection, b);
    uint32_t kb = CS_INDEX(b);
    CHECK(kb != 0 && kb != ka);

    /* the delete gives the lock back, and the next critical section gets it */
    call1(I_kernel32_DeleteCriticalSection, a);
    CHECK(CS_INDEX(a) == 0);
    call1(I_kernel32_DeleteCriticalSection, a);   /* a second delete does nothing */
    call1(I_kernel32_DeleteCriticalSection, b);
    CHECK(CS_INDEX(b) == 0);
    call1(I_kernel32_InitializeCriticalSection, a);
    call1(I_kernel32_InitializeCriticalSection, b);
    CHECK((CS_INDEX(a) == ka && CS_INDEX(b) == kb) || (CS_INDEX(a) == kb && CS_INDEX(b) == ka));

    /* a deleted critical section that the game uses again gets a lock */
    call1(I_kernel32_DeleteCriticalSection, b);
    call1(I_kernel32_EnterCriticalSection, b);
    CHECK(CS_INDEX(b) != 0 && rd32(b + 8) == 1);
    call1(I_kernel32_LeaveCriticalSection, b);
    call1(I_kernel32_DeleteCriticalSection, b);

    /* Five million critical sections, one after the other. The table has 4194304 host locks: without the list of
     * free locks the program stops with "too many critical sections". */
    uint32_t first = 0;
    int same = 1;
    for (int i = 0; i < 5000000; i++) {
        call1(I_kernel32_InitializeCriticalSection, b);
        if (i == 0) first = CS_INDEX(b);
        else if (CS_INDEX(b) != first) same = 0;
        call1(I_kernel32_DeleteCriticalSection, b);
    }
    CHECK(same);

    /* a lock that was given back and used again still excludes threads */
    enum { THREADS = 4, ROUNDS = 100000 };
    Counter k = {a, value, ROUNDS};
    pthread_t th[THREADS];
    wr32(value, 0);
    for (int i = 0; i < THREADS; i++) CHECK(pthread_create(&th[i], NULL, counter_main, &k) == 0);
    for (int i = 0; i < THREADS; i++) pthread_join(th[i], NULL);
    CHECK(rd32(value) == THREADS * ROUNDS);
    call1(I_kernel32_DeleteCriticalSection, a);
    gfree(a); gfree(b); gfree(copy); gfree(value);
}

/* ---------------------------------------------------------------- the shader translator */
static void test_shader(void) {
    /* vs_2_0: dcl_position v0; mov oPos, v0; end */
    static const uint32_t vs[] = {0xFFFE0200, 0x0200001F, 0x80000000, 0x900F0000,
                                  0x02000001, 0xC00F0000, 0x90E40000, 0x0000FFFF};
    /* ps_2_0: dcl t0; mov oC0, t0; end */
    static const uint32_t ps[] = {0xFFFF0200, 0x0200001F, 0x80000000, 0xB00F0000,
                                  0x02000001, 0x800F0800, 0xB0E40000, 0x0000FFFF};
    enum { N = 8 };
    ShaderInfo si;
    CHECK(d3d9_shader_length(vs, N) == N);
    CHECK(d3d9_shader_length(vs, 64) == N);   /* the length ends at the end token */
    int ok = d3d9_translate_shader(vs, N, NULL, &si);
    CHECK(ok && si.msl != NULL);
    if (ok && si.msl) {
        CHECK(si.stage == 0 && si.version == 0xFFFE0200);
        CHECK(si.in[0].used && si.in[0].usage == 0 && si.in[0].index == 0);   /* usage 0: POSITION */
        CHECK(strstr(si.msl, "static void vs_") != NULL);
        char *src = d3d9_vs_source(&si, NULL, NULL);
        CHECK(src != NULL);
        if (src) CHECK(strstr(src, "vs_main") != NULL);
        free(src);
    }
    free(si.msl);

    ok = d3d9_translate_shader(ps, N, NULL, &si);
    CHECK(ok && si.msl != NULL);
    if (ok && si.msl) {
        CHECK(si.stage == 1 && si.version == 0xFFFF0200);
        CHECK(si.color_mask & 1);
        CHECK(strstr(si.msl, "static void ps_") != NULL);
        char *src = d3d9_ps_source(&si);
        CHECK(src != NULL);
        if (src) CHECK(strstr(src, "ps_main") != NULL);
        free(src);
    }
    free(si.msl);

    /* a shader that stops before its end token, and data that is not a shader: an error message, no code */
    CHECK(d3d9_shader_length(vs, 5) == 0);
    ok = d3d9_translate_shader(vs, 5, NULL, &si);
    CHECK(!ok && si.msl == NULL && si.error[0] != 0);
    free(si.msl);
    static const uint32_t junk[] = {0x12345678, 0x0000FFFF};
    ok = d3d9_translate_shader(junk, 2, NULL, &si);
    CHECK(!ok && si.msl == NULL && si.error[0] != 0);
    free(si.msl);
}

/* ---------------------------------------------------------------- the mouse */
/* Call method `index` of the guest COM object obj. */
static uint32_t method(uint32_t obj, int index, int nargs, const uint32_t *args) {
    uint32_t a[8] = {obj};
    for (int k = 0; k < nargs; k++) a[k + 1] = args[k];
    return rt_invoke(&rt_current()->cpu, rd32(rd32(obj) + 4u * (uint32_t)index), nargs + 1, a);
}
/* The mouse device of the game: GUID_SysMouse, relative axes, 256 buffered events, cooperative level 6 (not exclusive,
 * foreground). */
static uint32_t shared_mouse(void) {
    static const uint32_t guid[4] = {0x6F1D2B60, 0x11CFD5A0, 0x4544C7BF, 0x00005453};
    uint32_t p = gcalloc(256), iid = p, out = p + 16, sys = p + 32, fmt = p + 48, objs = p + 80, prop = p + 128;
    wr32(iid, 0xBF798031u);
    CHECK(call(I_dinput8_DirectInput8Create, 5, (uint32_t[]){0, 0x800, iid, out, 0}) == 0);
    uint32_t di = rd32(out);
    for (uint32_t k = 0; k < 4; k++) wr32(sys + 4 * k, guid[k]);
    CHECK(method(di, 3, 3, (uint32_t[]){sys, out, 0}) == 0);   /* CreateDevice */
    uint32_t dev = rd32(out);
    wr32(fmt, 24); wr32(fmt + 4, 16); wr32(fmt + 8, 2); wr32(fmt + 12, 12); wr32(fmt + 16, 3); wr32(fmt + 20, objs);
    for (uint32_t k = 0; k < 3; k++) { wr32(objs + 16 * k + 4, 4 * k); wr32(objs + 16 * k + 8, 3 | k << 8); }
    CHECK(method(dev, 11, 1, (uint32_t[]){fmt}) == 0);         /* SetDataFormat */
    CHECK(method(dev, 13, 2, (uint32_t[]){0, 6}) == 0);        /* SetCooperativeLevel */
    wr32(prop, 20); wr32(prop + 4, 16); wr32(prop + 16, 256);
    CHECK(method(dev, 6, 2, (uint32_t[]){1, prop}) == 0);      /* SetProperty(DIPROP_BUFFERSIZE) */
    CHECK(method(dev, 7, 0, NULL) == 0);                       /* Acquire */
    return dev;
}
/* The sum of the camera movement that the game reads (GetDeviceData). */
static void read_mouse(uint32_t dev, int *x, int *y) {
    static uint32_t p;
    if (!p) p = gcalloc(20 * 256 + 4);
    uint32_t count = p + 20 * 256;
    do {
        wr32(count, 256);
        CHECK(method(dev, 10, 4, (uint32_t[]){20, p, count, 0}) == 0);
        for (uint32_t k = 0; k < rd32(count); k++) *(rd32(p + 20 * k) == 0 ? x : y) += (int)rd32(p + 20 * k + 4);
    } while (rd32(count) == 256);
}
/* A Mac with a screen of w x h points and a picture of pw x ph guest pixels in its middle, as macOS moves the pointer:
 * the pointer stays on the screen, and the distance of a jump goes into the next movement. */
static struct { double w, h, x, y, jx, jy; } mac;
static void mac_jump(double x, double y) {
    pointer_jumped(x - mac.x, y - mac.y);
    mac.jx += x - mac.x; mac.jy += y - mac.y;
    mac.x = x; mac.y = y;
}
/* One movement of the mouse, with the steps of cocoa.m (moved:, cocoa_pointer_update). */
static void mac_move(double dx, double dy, double k, double ox, double oy) {
    int px, py, held = pointer_held(&px, &py);
    if (!held) {
        mac.x = fmin(fmax(mac.x + dx, 0), mac.w - 1); mac.y = fmin(fmax(mac.y + dy, 0), mac.h - 1);
    }
    int mx, my;
    pointer_moved(dx + mac.jx, dy + mac.jy, 1.0, k, &mx, &my);
    mac.jx = mac.jy = 0;
    di_mouse_move(mx, my);
    if (held) return;
    px = (int)lround((mac.x - ox) * k); py = (int)lround((mac.y - oy) * k);
    if (pointer_clamp(&px, &py)) mac_jump(ox + px / k, oy + py / k);
}
static void test_mouse(void) {
    uint32_t dev = shared_mouse(), rect = gcalloc(16);
    /* a picture of 2560x1440 on a 21:9 screen (bars left and right) and of 1920x1080 on a 16:10 screen (bars above and
     * below), both with 1 guest pixel per point */
    static const struct { double w, h; int pw, ph; } scr[] = {{3440, 1440, 2560, 1440}, {1920, 1200, 1920, 1080}};
    for (int s = 0; s < 2; s++) {
        double ox = (scr[s].w - scr[s].pw) / 2, oy = (scr[s].h - scr[s].ph) / 2;
        wr32(rect, 0); wr32(rect + 4, 0); wr32(rect + 8, (uint32_t)scr[s].pw); wr32(rect + 12, (uint32_t)scr[s].ph);
        for (int play = 0; play < 2; play++) {   /* 0: the game shows a pointer image; 1: it shows none */
            pointer_hold(0, 0, 0);
            pointer_set_active(1);
            call1(I_user32_SetCursor, play ? 0 : 1);
            CHECK(call1(I_user32_ClipCursor, rect) == 1);
            CHECK(pointer_wants_hidden() == play);
            CHECK(pointer_wants_hold() == play);
            mac.w = scr[s].w; mac.h = scr[s].h; mac.x = mac.w / 2; mac.y = mac.h / 2; mac.jx = mac.jy = 0;
            if (play) pointer_hold(1, scr[s].pw / 2, scr[s].ph / 2);
            /* far past each edge, and one step back */
            static const int dir[4][2] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}};
            for (int d = 0; d < 4; d++) {
                int x = 0, y = 0;
                for (int k = 0; k < 200; k++) mac_move(37 * dir[d][0], 37 * dir[d][1], 1.0, ox, oy);
                mac_move(-5 * dir[d][0], -5 * dir[d][1], 1.0, ox, oy);
                read_mouse(dev, &x, &y);
                CHECK(x == (200 * 37 - 5) * dir[d][0]);
                CHECK(y == (200 * 37 - 5) * dir[d][1]);
                int px, py;
                if (pointer_held(&px, &py)) {   /* the game's own pointer stays inside the picture */
                    CHECK(px >= 0 && px < scr[s].pw && py >= 0 && py < scr[s].ph);
                    if (dir[d][0] > 0) CHECK(px == scr[s].pw - 1 - 5);
                }
            }
        }
    }
    /* another app or an alert is in front: the pointer is free and visible */
    pointer_set_active(0);
    CHECK(!pointer_wants_hidden() && !pointer_wants_hold());
    pointer_set_active(1);
    CHECK(pointer_wants_hidden() && pointer_wants_hold());
    /* in a window: ShowCursor hides the pointer, and the menus show it again */
    call1(I_user32_SetCursor, 1);
    CHECK(!pointer_wants_hidden());
    CHECK((int32_t)call1(I_user32_ShowCursor, 0) == -1);
    CHECK(pointer_wants_hidden() && pointer_wants_hold());
    CHECK((int32_t)call1(I_user32_ShowCursor, 1) == 0);
    CHECK(!pointer_wants_hidden() && !pointer_wants_hold());
    call1(I_user32_ClipCursor, 0);
}

/* ---------------------------------------------------------------- an app switch */
STDCALL(test, WindowProc, 4) { return ARG(1) == WM_NCCREATE; }
static uint32_t gwstr(const char *s) {
    uint32_t n = (uint32_t)strlen(s) + 1, p = gcalloc(2 * n);
    utf8_to_gwcs(s, p, n);
    return p;
}
/* the messages of AppKit when another app gets the keyboard, and when the game has it again (cocoa.m) */
static void app_leaves(uint32_t h) {
    win_from_cocoa(h, WM_ACTIVATE, 0, 0);
    win_from_cocoa(h, WM_KILLFOCUS, 0, 0);
    pointer_set_active(0);
    win_from_cocoa(0, WM_ACTIVATEAPP, 0, 0);
}
static void app_returns(uint32_t h) {
    win_from_cocoa(0, WM_ACTIVATEAPP, 1, 0);
    pointer_set_active(1);
    win_from_cocoa(h, WM_ACTIVATE, 1, 0);
    win_from_cocoa(h, WM_SETFOCUS, 0, 0);
}
/* The game retrieves all its messages. The result is the number of the key-up messages for the key vk. */
static int read_messages(uint32_t vk) {
    static uint32_t m;
    int ups = 0;
    if (!m) m = gcalloc(32);
    while (call(I_user32_PeekMessageW, 5, (uint32_t[]){m, 0, 0, 0, 1})) ups += (rd32(m + 4) == WM_KEYUP || rd32(m + 4) == WM_SYSKEYUP) && rd32(m + 8) == vk;
    return ups;
}
static int key_down(uint32_t vk) { return (call1(I_user32_GetKeyState, vk) & 0x8000) != 0; }
static void test_app_switch(void) {
    enum { MAC_W = 0x0D, MAC_SHIFT = 0x38, MAC_COMMAND = 0x37 };
    uint32_t cls = gcalloc(48), name = gwstr("test window"), rect = gcalloc(16), got = gcalloc(16);
    wr32(cls, 48); wr32(cls + 8, rt_thunk_address(I_test_WindowProc, "test", "WindowProc")); wr32(cls + 40, name);
    CHECK(call1(I_user32_RegisterClassExW, cls) != 0);
    uint32_t h = call(I_user32_CreateWindowExW, 12, (uint32_t[]){0, name, name, 0x90000000u, 0, 0, 1920, 1080, 0, 0, 0, 0});
    CHECK(h != 0);
    app_returns(h);
    read_messages(0);

    /* the mouse during play: the game keeps the pointer in its window and shows none */
    wr32(rect + 8, 1920); wr32(rect + 12, 1080);
    call1(I_user32_SetCursor, 0);
    call1(I_user32_ClipCursor, rect);
    CHECK(pointer_wants_hold() && pointer_wants_hidden());
    app_leaves(h);
    CHECK(!pointer_wants_hold() && !pointer_wants_hidden());
    app_returns(h);   /* the game has not handled a message yet: the pointer is held without a new ClipCursor call */
    CHECK(pointer_wants_hold() && pointer_wants_hidden());
    call1(I_user32_GetClipCursor, got);
    CHECK(rd32(got) == 0 && rd32(got + 4) == 0 && rd32(got + 8) == 1920 && rd32(got + 12) == 1080);
    read_messages(0);

    /* held keys: another app gets their key-up events */
    static const uint16_t w = 'w';
    for (int busy = 0; busy < 2; busy++) {   /* 1: the game handles its messages only after the player is back */
        win_key_from_cocoa(h, MAC_W, 1, 0, &w, 1);
        win_key_from_cocoa(h, MAC_SHIFT, 1, 0, NULL, 0);
        win_key_from_cocoa(h, MAC_COMMAND, 1, 0, NULL, 0);
        if (!busy) {
            read_messages(0);
            CHECK(key_down('W') && key_down(VK_SHIFT) && key_down(VK_LSHIFT) && key_down(0x5B));
        }
        app_leaves(h);
        CHECK(!user32_key_down('W') && !user32_key_down(VK_SHIFT) && !user32_key_down(VK_LSHIFT) && !user32_key_down(0x5B));
        if (!busy) CHECK(read_messages('W') == 1);
        app_returns(h);
        if (busy) CHECK(read_messages('W') == 1);
        CHECK(!key_down('W') && !key_down(VK_SHIFT) && !key_down(VK_LSHIFT) && !key_down(0x5B));
    }
    /* a key that the player releases before the switch gets no second key-up message */
    win_key_from_cocoa(h, MAC_W, 1, 0, &w, 1);
    win_key_from_cocoa(h, MAC_W, 0, 0, NULL, 0);
    app_leaves(h);
    app_returns(h);
    CHECK(read_messages('W') == 1);
    CHECK(!key_down('W'));

    call1(I_user32_ClipCursor, 0);
    call1(I_user32_SetCursor, 1);
    call1(I_user32_DestroyWindow, h);
}

/* ---------------------------------------------------------------- the registry file */
/* Each start of the program is a child process, because a process reads the file one time. */
#define REG_KEY "Software\\RegistryTest"
static uint32_t reg_read(const char *name, char *text, uint32_t size) {   /* 0: found; the text of the value */
    uint32_t hk = gcalloc(4), type = gcalloc(4), data = gcalloc(size), n = gcalloc(4);
    wr32(n, size);
    uint32_t r = call(I_advapi32_RegOpenKeyExW, 5, (uint32_t[]){0x80000001u, gwstr(REG_KEY), 0, 0x20019, hk});
    if (!r) r = call(I_advapi32_RegQueryValueExW, 6, (uint32_t[]){rd32(hk), gwstr(name), 0, type, data, n});
    snprintf(text, size, "%s", r ? "" : (const char *)G(data));
    return r;
}
static void child_registry_write(void) {
    uint32_t hk = gcalloc(4), a = gstr("first"), b = gstr("second");
    if (call(I_advapi32_RegCreateKeyExW, 9, (uint32_t[]){0x80000001u, gwstr(REG_KEY), 0, 0, 0, 0xF003F, 0, hk, 0})) _exit(10);
    if (call(I_advapi32_RegSetValueExW, 6, (uint32_t[]){rd32(hk), gwstr("A"), 0, 3, a, 6})) _exit(11);
    if (call(I_advapi32_RegSetValueExW, 6, (uint32_t[]){rd32(hk), gwstr("B"), 0, 3, b, 7})) _exit(12);
    if (call(I_advapi32_RegSetValueExW, 6, (uint32_t[]){rd32(hk), gwstr("Empty"), 0, 3, a, 0})) _exit(13);
}
static void child_registry_both(void) {   /* the values A, B and Empty are there */
    char t[64];
    if (reg_read("A", t, sizeof t) || strcmp(t, "first")) _exit(20);
    if (reg_read("B", t, sizeof t) || strcmp(t, "second")) _exit(21);
    if (reg_read("Empty", t, sizeof t)) _exit(22);
}
static void child_registry_first(void) {   /* only the value A is there */
    char t[64];
    if (reg_read("A", t, sizeof t) || strcmp(t, "first")) _exit(30);
    if (reg_read("B", t, sizeof t) == 0) _exit(31);
}
static void child_registry_none(void) {   /* the program goes on without a value */
    char t[64];
    if (reg_read("A", t, sizeof t) == 0) _exit(40);
}
static size_t read_all(const char *path, char *buf, size_t size) {
    FILE *f = fopen(path, "r");
    size_t n = f ? fread(buf, 1, size, f) : 0;
    if (f) fclose(f);
    return n;
}
static void write_all(const char *path, const char *buf, size_t n) {
    FILE *f = fopen(path, "w");
    CHECK(f && fwrite(buf, 1, n, f) == n);
    if (f) fclose(f);
}
static void test_registry(void) {
    char path[1100], keep[1100], good[4096], now[4096];
    snprintf(path, sizeof path, "%s/registry.txt", rt_data_root());
    snprintf(keep, sizeof keep, "%s/registry.damaged.txt", rt_data_root());
    CHECK(access(path, F_OK) != 0);
    CHECK(exit_status_of(child_registry_write) == 0);
    CHECK(exit_status_of(child_registry_both) == 0);
    CHECK(access(keep, F_OK) != 0);
    size_t n = read_all(path, good, sizeof good - 1);
    good[n] = 0;
    char *b = strstr(good, " 42 ");   /* the name B of the second value, in hex digits */
    CHECK(n > 0 && n < sizeof good - 1 && b != NULL);
    if (!b) return;
    char *line = b;
    while (line > good && line[-1] != '\n') line--;
    char *end = strchr(b, '\n');

    /* the file ends in the middle of the value B (after an even number of digits), zero bytes, a digit that is not a
     * hex digit, and a file with only zero bytes */
    char bad[4][4096];
    size_t size[4] = {(size_t)(end - good) - 4, n, n, 8};
    for (int k = 0; k < 4; k++) memcpy(bad[k], good, sizeof good);
    memset(bad[1] + (line - good) + 10, 0, 6);
    bad[2][end - good - 1] = '?';
    memset(bad[3], 0, 8);
    for (int k = 0; k < 4; k++) {
        write_all(path, bad[k], size[k]);
        CHECK(exit_status_of(k < 3 ? child_registry_first : child_registry_none) == 0);
        CHECK(read_all(keep, now, sizeof now) == size[k] && !memcmp(now, bad[k], size[k]));   /* the damaged file is kept */
        unlink(keep);
        CHECK(exit_status_of(k < 3 ? child_registry_first : child_registry_none) == 0);       /* the next start */
        CHECK(access(keep, F_OK) != 0);                                                       /* finds a good file */
    }
    unlink(path);
}

/* ---------------------------------------------------------------- display modes */
/* The filter of the game (0xf0ad70): the shape of a mode is one of these. The frame of that function is in guest memory:
 * the hook changes the value that the game compares. */
static int game_keeps(int w, int h, int screen_w, int screen_h) {
    static const float shapes[5] = {1.33333f, 1.25f, 1.77778f, 1.66667f, 1.6f};
    static uint32_t frame;
    if (!frame) frame = gcalloc(256);
    uint32_t ebp = frame + 0x80;
    for (uint32_t k = 0; k < 5; k++) wrf(ebp - 0x7c + 16 * k, shapes[k]);
    wr32(ebp + 0xc, (uint32_t)w); wr32(ebp + 0x10, (uint32_t)h);
    wrf(ebp - 0x14, (float)((double)w / h) * 100.0f);
    sing_enh_screen_shape(ebp, screen_w, screen_h);
    for (uint32_t k = 0; k < 5; k++)
        if (fabs((double)rdf(ebp - 0x7c + 16 * k) * 100.0 - (double)rdf(ebp - 0x14)) < 0.001) return 1;
    return 0;
}
static void test_modes(void) {
    /* MacBook Air 13" and 15", MacBook Pro 14" and 16", 21:9, 4K, 5K, 1080p, and a 14" MacBook Pro with "More Space" */
    static const uint32_t scr[][2] = {{2560, 1664}, {2880, 1864}, {3024, 1964}, {3456, 2234}, {3440, 1440}, {3840, 2160},
                                      {5120, 2880}, {1920, 1080}, {3600, 2338}};
    for (size_t s = 0; s < sizeof scr / sizeof scr[0]; s++) {
        uint32_t m[D3D9_MAX_MODES][2], n = d3d9_display_modes(scr[s][0], scr[s][1], m);
        int w = (int)scr[s][0], h = (int)scr[s][1], native = 0, wide = 0;
        CHECK(n > 0 && n <= D3D9_MAX_MODES);
        for (uint32_t i = 0; i < n; i++) {
            CHECK(m[i][0] <= scr[s][0] && m[i][1] <= scr[s][1]);
            if (i) CHECK(m[i][0] > m[i - 1][0] || (m[i][0] == m[i - 1][0] && m[i][1] > m[i - 1][1]));
            if (!game_keeps((int)m[i][0], (int)m[i][1], w, h)) continue;
            if (m[i][0] == scr[s][0] && m[i][1] == scr[s][1]) native = 1;
            else if (m[i][0] == scr[s][0]) wide = 1;
        }
        CHECK(native);
        if (s < 4) CHECK(wide);   /* a MacBook: also a 16:10 or 16:9 size with the full width */
    }
    CHECK(!game_keeps(1366, 768, 2560, 1664));   /* the filter still drops the other shapes, as on Windows */
}

/* ---------------------------------------------------------------- graphics failures */
/* The test program links rt.c without the log, as the builds of the players do. main() sets HOME to an empty folder. */
static void test_graphics_error(void) {
    char path[1100], text[8192];
    snprintf(path, sizeof path, "%s/GraphicsErrors.txt", rt_data_root());
    CHECK(access(path, F_OK) != 0);
    CHECK_STR(rt_graphics_message(), "");
    if (!mtsr_start_failure()) { CHECK(!"MTSR2.2 started without its shaders"); return; }
    CHECK(strstr(rt_graphics_message(), "Anti-Aliasing could not start") != NULL);
    CHECK(strstr(rt_graphics_message(), path) != NULL);
    char first[2048];
    snprintf(first, sizeof first, "%s", rt_graphics_message());
    for (int k = 0; k < 1000; k++) rt_graphics_error("a second message", "failure %d", k);   /* one message, a small file */
    CHECK_STR(rt_graphics_message(), first);
    FILE *f = fopen(path, "r");
    CHECK(f != NULL);
    if (!f) return;
    size_t n = fread(text, 1, sizeof text - 1, f);
    fclose(f);
    text[n] = 0;
    CHECK(strstr(text, "MTSR2.2 did not start") != NULL);
    CHECK(strstr(text, "failure 0\n") != NULL && strstr(text, "failure 999") == NULL);
}

/* ---------------------------------------------------------------- the MTSR2.2 upscaler (tests/mtsr_tests.mm) */
int mtsr_tests(void);
static void test_mtsr(void) { failures += mtsr_tests(); }

/* ---------------------------------------------------------------- module files outside the game folder */
static void test_system_files(void) {
    static const char *names[] = {"PhysXLoader.dll", "PhysXCore.dll", "PhysXCooking.dll", "PhysXDevice.dll"};
    char path[256], want[256];
    const char *name = NULL, *sum = NULL;
    for (size_t i = 0; i < 4; i++) {
        CHECK(rt_system_file(i, path, sizeof path, &name, &sum));
        CHECK_STR(name, names[i]);
        snprintf(want, sizeof want, "/test-system-folder/%s", names[i]);
        CHECK_STR(path, want);
        snprintf(want, sizeof want, "sha-of-%s", names[i]);
        CHECK_STR(sum, want);
    }
    CHECK(!rt_system_file(4, path, sizeof path, &name, &sum));
    /* a path that does not fit is empty */
    CHECK(rt_system_file(0, path, 8, &name, &sum) && path[0] == 0);
}

/* ---------------------------------------------------------------- the x86 translator */
static void test_translator(void) {
    CPU *c = &rt_current()->cpu;
    for (int k = 0; k < xlat_ncases; k++) rt_register_function(xlat_cases[k].addr, xlat_cases[k].fn);
    for (int k = 0; k < xlat_ncases; k++) {
        const XlatCase *t = &xlat_cases[k];
        uint32_t esp = c->esp;
        uint32_t got = rt_invoke(c, t->addr, t->nargs, t->args);
        if (got != t->want) {
            failures++;
            printf("    FAILED %s (case %d): EAX is 0x%08x, expected 0x%08x\n", t->name, k, got, t->want);
        }
        CHECK(c->esp == esp);
    }
    CHECK(xlat_ncases > 0);
}

int main(void) {
    static const struct { const char *name; void (*fn)(void); } tests[] = {
        {"fatal errors and faults (headless)", test_fatal},
        {"path names", test_paths},
        {"printf formatting", test_format},
        {"waits", test_waits},
        {"critical sections", test_critical_sections},
        {"shader translator", test_shader},
        {"module files outside the game folder", test_system_files},
        {"x86 translator", test_translator},
        {"mouse and pointer", test_mouse},
        {"app switch", test_app_switch},
        {"registry file", test_registry},
        {"display modes", test_modes},
        {"MTSR2.2 upscaler", test_mtsr},
        {"graphics failures", test_graphics_error},
    };
    setvbuf(stdout, NULL, _IOLBF, 0);   /* a fatal error ends the process without a flush of stdout */
    /* an empty home folder: the tests must not read or change the data folder of the game */
    char home[1024], dir[1100];
    const char *tmp = getenv("TMPDIR");
    snprintf(home, sizeof home, "%s/rt_tests.XXXXXX", tmp ? tmp : "/tmp");
    if (!mkdtemp(home) || setenv("HOME", home, 1) != 0) { printf("cannot make a home folder for the tests\n"); return 2; }
    static const char *const parts[] = {"Library", "Library/Application Support", "Library/Application Support/SingularityMac"};
    for (int k = 0; k < 3; k++) { snprintf(dir, sizeof dir, "%s/%s", home, parts[k]); mkdir(dir, 0755); }
    if (setenv("SING_PHYSX_DIR", "/test-system-folder", 1) != 0) { printf("setenv failed\n"); return 2; }
    rt_mem_init();
    rt_thread_create_main(0x100000);
    for (size_t k = 0; k < sizeof tests / sizeof tests[0]; k++) {
        int before = failures;
        tests[k].fn();
        printf("%s  %s\n", failures == before ? "ok    " : "FAILED", tests[k].name);
        fflush(stdout);
    }
    snprintf(dir, sizeof dir, "%s/GraphicsErrors.txt", rt_data_root());
    unlink(dir);
    for (int k = 2; k >= 0; k--) { snprintf(dir, sizeof dir, "%s/%s", home, parts[k]); rmdir(dir); }
    rmdir(home);
    if (failures) {
        printf("%d checks failed\n", failures);
        return 1;
    }
    printf("all tests passed\n");
    return 0;
}
