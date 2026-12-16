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
 *   - the MTSR2.2 upscaler (tests/mtsr_tests.mm): its jitter, and an upscale on the GPU. This test needs a GPU in the
 *     Metal 4 family. */
#include "rt.h"
#include "handles.h"
#include "crt.h"
#include "d3d9_internal.h"
#include "xlat_cases.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
        {"MTSR2.2 upscaler", test_mtsr},
    };
    setvbuf(stdout, NULL, _IOLBF, 0);   /* a fatal error ends the process without a flush of stdout */
    if (setenv("SING_PHYSX_DIR", "/test-system-folder", 1) != 0) { printf("setenv failed\n"); return 2; }
    rt_mem_init();
    rt_thread_create_main(0x100000);
    for (size_t k = 0; k < sizeof tests / sizeof tests[0]; k++) {
        int before = failures;
        tests[k].fn();
        printf("%s  %s\n", failures == before ? "ok    " : "FAILED", tests[k].name);
        fflush(stdout);
    }
    if (failures) {
        printf("%d checks failed\n", failures);
        return 1;
    }
    printf("all tests passed\n");
    return 0;
}
