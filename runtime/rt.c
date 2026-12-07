/* Runtime core: guest memory, guest heaps, function dispatch, native -> guest calls, faults, and the
 * helpers that translated code calls for complex instructions. */
#include "rt.h"
#include <errno.h>
#include <execinfo.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <mach-o/getsect.h>
#include <mach-o/dyld.h>
#include <os/lock.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

extern char **environ;

/* ================================================================ logging */
int rt_trace_imports;

/* SING_LOGGING (Makefile LOGGING) is 1 only in development builds. The other builds write no log file and
 * nothing to stderr: rt_log then does nothing. */
#if SING_LOGGING
static FILE *log_file;
static pthread_mutex_t log_lock = PTHREAD_MUTEX_INITIALIZER;

static void log_open(void) {
    if (log_file) return;
    const char *home = getenv("HOME");
    char path[1024];
    snprintf(path, sizeof path, "%s/Library/Logs/SingularityMac.log", home ? home : "/tmp");
    log_file = fopen(path, "w");
}

void rt_log(const char *fmt, ...) {
    va_list ap;
    pthread_mutex_lock(&log_lock);
    log_open();
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    if (log_file) {
        va_start(ap, fmt);
        vfprintf(log_file, fmt, ap);
        va_end(ap);
        fputc('\n', log_file);
        fflush(log_file);
    }
    pthread_mutex_unlock(&log_lock);
}
#else
void rt_log(const char *fmt, ...) { (void)fmt; }
#endif

static void host_backtrace(void) {
    void *frames[64];
    int n = backtrace(frames, 64);
    char **sym = backtrace_symbols(frames, n);
    for (int k = 0; k < n; k++) rt_log("  #%d %s", k, sym ? sym[k] : "?");
}

/* The player sees the message of a fatal error (a run with windows; the builds of the players write no log). This
 * process cannot show a window safely: the error can come from any thread, and the main thread can wait for that
 * thread. Thus the program starts itself again with RT_FATAL_ARG and the message. That process shows the message in
 * an alert window and ends (main.m). This process does not wait for it. */
static void fatal_window(const char *msg) {
    char exe[4096];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n) != 0) {
        rt_log("the error window cannot open: the path of the program is too long");
        return;
    }
    char arg[] = RT_FATAL_ARG;
    char text[2048];
    snprintf(text, sizeof text, "%s", msg);
    char *argv[] = {exe, arg, text, NULL};
    pid_t pid;
    int rc = posix_spawn(&pid, exe, NULL, NULL, argv, environ);
    if (rc != 0) rt_log("the error window cannot open: posix_spawn error %d", rc);
}

void rt_fatal(const char *fmt, ...) {
    char buf[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    rt_log("FATAL: %s", buf);
    CPU *c = rt_cpu();
    if (c)
        rt_log("  guest eax=%08x ecx=%08x edx=%08x ebx=%08x esp=%08x ebp=%08x esi=%08x edi=%08x",
               c->eax, c->ecx, c->edx, c->ebx, c->esp, c->ebp, c->esi, c->edi);
    host_backtrace();
    /* Only one thread goes on from here; a second thread with a fatal error waits for the end of the process. */
    static atomic_flag ending = ATOMIC_FLAG_INIT;
    if (atomic_flag_test_and_set(&ending))
        for (;;) pause();
    if (!rt_headless) fatal_window(buf);
    _exit(3);
}

/* ================================================================ guest virtual memory */
enum { PG_FREE = 0, PG_RESERVED = 1, PG_COMMITTED = 2 };
static uint8_t *pg_state;        /* one byte per 4 KiB page: state | prot << 2 */
static uint32_t *res_size;       /* per 64 KiB granule: size of the reservation starting there, 0 otherwise */
static uint32_t *gran_owner;     /* per granule: base of the reservation covering it, 0 = free (base 0 is never used) */
static pthread_mutex_t vm_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t vm_hint = 0x00010000u;

#define NPAGES (1u << 20)
#define NGRAN (1u << 16)

void rt_mem_init(void) {
    /* VM_FLAGS_FIXED fails instead of replacing existing mappings */
    mach_vm_address_t want = (mach_vm_address_t)GBASE;
    kern_return_t kr = mach_vm_allocate(mach_task_self(), &want, 1ull << 32, VM_FLAGS_FIXED);
    if (kr != KERN_SUCCESS || want != (mach_vm_address_t)GBASE)
        rt_fatal("cannot reserve the 4 GiB guest address space at 0x%llx (mach_vm_allocate error %d)", GBASE, kr);
    if (mprotect(G(0), 1ull << 32, PROT_NONE) != 0) rt_fatal("cannot protect the guest address space (errno %d)", errno);
    pg_state = calloc(NPAGES, 1);
    res_size = calloc(NGRAN, 4);
    gran_owner = calloc(NGRAN, 4);
    if (!pg_state || !res_size || !gran_owner) rt_fatal("out of host memory for the page tables");
    /* the first 64 KiB and the top 64 KiB stay unusable, as on Windows */
    gran_owner[0] = 0xFFFFFFFFu;
    gran_owner[NGRAN - 1] = 0xFFFFFFFFu;
    /* the thunk area: readable bytes so code that inspects function pointers does not fault */
    for (uint32_t g = THUNK_BASE / GRAN; g < 0xFFFF0000u / GRAN; g++) gran_owner[g] = THUNK_BASE;
    if (mprotect(G(THUNK_BASE), 0xFFFF0000u - THUNK_BASE, PROT_READ | PROT_WRITE) != 0)
        rt_fatal("mprotect thunk area failed (errno %d)", errno);
    memset(G(THUNK_BASE), 0xCC, 0xFFFF0000u - THUNK_BASE);
}

static int prot_host(int wprot) {
    switch (wprot & 0xFF) {
    case 0x01: return PROT_NONE;                          /* PAGE_NOACCESS */
    case 0x02: case 0x20: return PROT_READ;               /* READONLY, EXECUTE_READ */
    case 0x10: return PROT_READ;                          /* EXECUTE */
    default: return PROT_READ | PROT_WRITE;               /* READWRITE, WRITECOPY, EXECUTE_READWRITE... */
    }
}
static int prot_code(int wprot) {
    int k;
    switch (wprot & 0xFF) {
    case 0x01: k = 0; break; case 0x02: k = 1; break; case 0x04: k = 2; break; case 0x08: k = 3; break;
    case 0x10: k = 4; break; case 0x20: k = 5; break; case 0x40: k = 6; break; default: k = 7; break;
    }
    if (wprot & 0x100) k = 0;   /* PAGE_GUARD pages are inaccessible */
    return k;
}
static const int prot_win[8] = {0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80};

static bool gran_range_free(uint32_t g0, uint32_t n) {
    if ((uint64_t)g0 + n > NGRAN) return false;
    for (uint32_t g = g0; g < g0 + n; g++)
        if (gran_owner[g]) return false;
    return true;
}

uint32_t rt_vm_reserve(uint32_t addr, uint32_t size, uint32_t top_down) {
    if (!size) return 0;
    uint32_t n = (uint32_t)(((uint64_t)size + GRAN - 1) / GRAN);
    pthread_mutex_lock(&vm_lock);
    uint32_t g0 = 0;
    bool ok = false;
    if (addr) {
        g0 = addr / GRAN;
        ok = gran_range_free(g0, n);
    } else if (top_down) {
        for (uint32_t g = 0x7FFF0000u / GRAN - n; g >= 1; g--)
            if (gran_range_free(g, n)) { g0 = g; ok = true; break; }
    } else {
        uint32_t start = vm_hint / GRAN;
        for (int pass = 0; pass < 2 && !ok; pass++) {
            uint32_t lo = pass ? 1 : start, hi = pass ? start : THUNK_BASE / GRAN;
            for (uint32_t g = lo; g + n <= hi; ) {
                uint32_t k = 0;
                while (k < n && !gran_owner[g + k]) k++;
                if (k == n) { g0 = g; ok = true; break; }
                g += k + 1;
            }
        }
        if (ok) vm_hint = (g0 + n) * GRAN;
    }
    if (!ok) { pthread_mutex_unlock(&vm_lock); return 0; }
    uint32_t base = g0 * GRAN;
    for (uint32_t g = g0; g < g0 + n; g++) gran_owner[g] = base;
    res_size[g0] = n * GRAN;
    for (uint32_t p = base / PAGE; p < (base + n * GRAN) / PAGE; p++) pg_state[p] = PG_RESERVED;
    pthread_mutex_unlock(&vm_lock);
    return base;
}

bool rt_vm_commit(uint32_t addr, uint32_t size, int prot) {
    uint32_t a = addr & ~(PAGE - 1);
    uint64_t end = ((uint64_t)addr + size + PAGE - 1) & ~(uint64_t)(PAGE - 1);
    if (end > 0x100000000ull || end <= a) return false;
    pthread_mutex_lock(&vm_lock);
    for (uint64_t p = a; p < end; p += PAGE)
        if ((pg_state[p / PAGE] & 3) == PG_FREE) { pthread_mutex_unlock(&vm_lock); return false; }
    /* pages committed for the first time are already zero (anonymous memory); only change protection */
    if (mprotect(G(a), (size_t)(end - a), prot_host(prot)) != 0) {
        pthread_mutex_unlock(&vm_lock);
        rt_log("vm: mprotect(%08x, %llx) failed errno %d", a, end - a, errno);
        return false;
    }
    for (uint64_t p = a; p < end; p += PAGE) pg_state[p / PAGE] = (uint8_t)(PG_COMMITTED | prot_code(prot) << 2);
    pthread_mutex_unlock(&vm_lock);
    return true;
}

bool rt_vm_decommit(uint32_t addr, uint32_t size) {
    uint32_t a = addr & ~(PAGE - 1);
    uint64_t end = ((uint64_t)addr + size + PAGE - 1) & ~(uint64_t)(PAGE - 1);
    if (end > 0x100000000ull || end <= a) return false;
    pthread_mutex_lock(&vm_lock);
    /* replace the pages with fresh inaccessible anonymous memory: content discarded, zero on recommit */
    void *r = mmap(G(a), (size_t)(end - a), PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_FIXED | MAP_NORESERVE, -1, 0);
    if (r == MAP_FAILED) { pthread_mutex_unlock(&vm_lock); return false; }
    for (uint64_t p = a; p < end; p += PAGE)
        if (pg_state[p / PAGE] & 3) pg_state[p / PAGE] = PG_RESERVED;
    pthread_mutex_unlock(&vm_lock);
    return true;
}

bool rt_vm_release(uint32_t addr) {
    pthread_mutex_lock(&vm_lock);
    uint32_t g0 = addr / GRAN;
    if (addr % GRAN || gran_owner[g0] != addr || !res_size[g0]) { pthread_mutex_unlock(&vm_lock); return false; }
    uint32_t n = res_size[g0] / GRAN;
    void *r = mmap(G(addr), (size_t)n * GRAN, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_FIXED | MAP_NORESERVE, -1, 0);
    if (r == MAP_FAILED) { pthread_mutex_unlock(&vm_lock); return false; }
    for (uint32_t g = g0; g < g0 + n; g++) gran_owner[g] = 0;
    res_size[g0] = 0;
    memset(pg_state + addr / PAGE, 0, (size_t)n * (GRAN / PAGE));
    if (addr < vm_hint) vm_hint = addr;
    pthread_mutex_unlock(&vm_lock);
    return true;
}

bool rt_vm_protect(uint32_t addr, uint32_t size, int prot, int *old) {
    uint32_t a = addr & ~(PAGE - 1);
    uint64_t end = ((uint64_t)addr + size + PAGE - 1) & ~(uint64_t)(PAGE - 1);
    pthread_mutex_lock(&vm_lock);
    for (uint64_t p = a; p < end; p += PAGE)
        if ((pg_state[p / PAGE] & 3) != PG_COMMITTED) { pthread_mutex_unlock(&vm_lock); return false; }
    if (old) *old = prot_win[pg_state[a / PAGE] >> 2];
    if (mprotect(G(a), (size_t)(end - a), prot_host(prot)) != 0) { pthread_mutex_unlock(&vm_lock); return false; }
    for (uint64_t p = a; p < end; p += PAGE) pg_state[p / PAGE] = (uint8_t)(PG_COMMITTED | prot_code(prot) << 2);
    pthread_mutex_unlock(&vm_lock);
    return true;
}

bool rt_vm_query(uint32_t addr, uint32_t *base, uint32_t *alloc_base, uint32_t *size, uint32_t *state, uint32_t *prot, uint32_t *alloc_prot) {
    pthread_mutex_lock(&vm_lock);
    uint32_t p0 = addr / PAGE;
    uint8_t s = pg_state[p0];
    uint32_t p = p0;
    while (p < NPAGES && pg_state[p] == s && (s || !gran_owner[p * PAGE / GRAN])) p++;
    uint32_t owner = gran_owner[addr / GRAN];
    *base = p0 * PAGE;
    *alloc_base = (s & 3) ? owner : 0;
    *size = (p - p0) * PAGE;
    *state = (s & 3) == PG_COMMITTED ? 0x1000u : (s & 3) == PG_RESERVED ? 0x2000u : 0x10000u;
    *prot = (s & 3) == PG_COMMITTED ? (uint32_t)prot_win[s >> 2] : 0;
    *alloc_prot = (s & 3) ? 0x04u : 0;
    pthread_mutex_unlock(&vm_lock);
    return true;
}

bool rt_vm_map_fixed(uint32_t addr, uint32_t size) {
    uint32_t base = rt_vm_reserve(addr, size, 0);
    if (base != (addr & ~(GRAN - 1))) return false;
    return rt_vm_commit(addr, size, 0x04);
}

/* true when every page of [a, a+n) is committed and accessible */
bool rt_vm_committed(uint32_t a, uint32_t n) {
    if (!n) return true;
    if ((uint64_t)a + n > 0x100000000ull) return false;
    pthread_mutex_lock(&vm_lock);
    bool ok = true;
    for (uint32_t p = a / PAGE; p <= (a + n - 1) / PAGE; p++)
        if ((pg_state[p] & 3) != PG_COMMITTED || (pg_state[p] >> 2) == 0) { ok = false; break; }
    pthread_mutex_unlock(&vm_lock);
    return ok;
}

/* bytes of guest address space not covered by any reservation */
uint64_t rt_vm_free_bytes(void) {
    uint64_t n = 0;
    pthread_mutex_lock(&vm_lock);
    for (uint32_t g = 0; g < NGRAN; g++) if (!gran_owner[g]) n += GRAN;
    pthread_mutex_unlock(&vm_lock);
    return n;
}

/* ================================================================ guest heaps */
/* Blocks carry a 16-byte header just before the user pointer:
 *   u32 size (requested), u32 cls (size class, or 0xFFFF for a large block), u32 heap id, u32 magic.
 * Small blocks come from 1 MiB slabs and are recycled through per-class free lists. */
#define HMAGIC 0x48504C42u
#define NCLS 48
#define SLAB (1u << 20)
#define HEAP_HANDLE_BASE 0x00050000u
#define MAX_HEAPS 256

typedef struct Heap {
    os_unfair_lock lock;
    bool live;
    uint32_t free_list[NCLS];     /* guest address of first free block header */
    uint32_t slab_cur, slab_end;  /* bump region of the current slab */
} Heap;

static Heap heaps[MAX_HEAPS];
static uint32_t cls_size[NCLS];
static pthread_once_t heap_once = PTHREAD_ONCE_INIT;

static void heap_init_classes(void) {
    uint32_t s = 16;
    int k = 0;
    for (; k < 8; k++) cls_size[k] = 16 * (k + 1);             /* 16..128 */
    s = 128;
    while (k < NCLS) {
        for (int j = 1; j <= 4 && k < NCLS; j++) cls_size[k++] = s + s / 4 * j;
        s *= 2;
    }
}
static int size_class(uint32_t n) {
    for (int k = 0; k < NCLS; k++)
        if (n <= cls_size[k]) return k;
    return -1;
}

uint32_t rt_heap_create(uint32_t flags) {
    (void)flags;
    pthread_once(&heap_once, heap_init_classes);
    for (int k = 1; k < MAX_HEAPS; k++) {
        if (!__atomic_load_n(&heaps[k].live, __ATOMIC_ACQUIRE)) {
            bool expect = false;
            if (__atomic_compare_exchange_n(&heaps[k].live, &expect, true, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
                heaps[k].lock = OS_UNFAIR_LOCK_INIT;
                memset(heaps[k].free_list, 0, sizeof heaps[k].free_list);
                heaps[k].slab_cur = heaps[k].slab_end = 0;
                return HEAP_HANDLE_BASE + 16u * k;
            }
        }
    }
    return 0;
}

static Heap *heap_get(uint32_t h) {
    if (h < HEAP_HANDLE_BASE || (h - HEAP_HANDLE_BASE) % 16) return NULL;
    uint32_t k = (h - HEAP_HANDLE_BASE) / 16;
    if (k == 0 || k >= MAX_HEAPS || !heaps[k].live) return NULL;
    return &heaps[k];
}

bool rt_heap_destroy(uint32_t h) {
    Heap *hp = heap_get(h);
    if (!hp) return false;
    /* slabs and large blocks of a destroyed heap stay reserved; guest code may still reference them */
    hp->live = false;
    return true;
}

static uint32_t process_heap;
uint32_t rt_process_heap(void) {
    if (!process_heap) {
        static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
        pthread_mutex_lock(&m);
        if (!process_heap) process_heap = rt_heap_create(0);
        pthread_mutex_unlock(&m);
    }
    return process_heap;
}

uint32_t rt_heap_alloc(uint32_t h, uint32_t size, bool zero) {
    Heap *hp = heap_get(h);
    if (!hp) return 0;
    uint32_t need = size ? size : 1;
    int k = size_class(need);
    uint32_t hdr;
    if (k < 0) {
        uint64_t total = ((uint64_t)need + 16 + PAGE - 1) & ~(uint64_t)(PAGE - 1);
        if (total > 0xF0000000ull) return 0;
        uint32_t base = rt_vm_reserve(0, (uint32_t)total, 0);
        if (!base) return 0;
        if (!rt_vm_commit(base, (uint32_t)total, 0x04)) { rt_vm_release(base); return 0; }
        hdr = base;   /* fresh pages are zero */
        wr32(hdr, size); wr32(hdr + 4, 0xFFFF); wr32(hdr + 8, h); wr32(hdr + 12, HMAGIC);
        return hdr + 16;
    }
    uint32_t bsz = cls_size[k] + 16;
    os_unfair_lock_lock(&hp->lock);
    hdr = hp->free_list[k];
    if (hdr) {
        uint32_t next = rd32(hdr + 16);   /* next pointer stored in the user area */
        /* a write to a block after its free changes this pointer: stop with a report, not with a wild access */
        if (rd32(hdr + 12) != 0x46524545u || (next && (next < 0x10000 || (next & 15) || rd32(next + 12) != 0x46524545u || rd32(next + 4) != (uint32_t)k))) {
            char dump[200], nd[200] = ""; size_t o = 0;
            for (uint32_t i = 0; i < 48 && i < cls_size[k]; i += 4) o += (size_t)snprintf(dump + o, sizeof dump - o, " %08x", rd32(hdr + 16 + i));
            /* the header of the next free block and the 32 bytes before it (the end of the block below it) */
            if (next >= 0x10000 && !(next & 15) && rt_vm_committed(next - 32, 48)) {
                o = 0;
                for (uint32_t i = 0; i < 48; i += 4) o += (size_t)snprintf(nd + o, sizeof nd - o, " %08x", rd32(next - 32 + i));
            }
            rt_fatal("heap: the free block %08x (class %d, %u bytes) or the next free block was written after its free: "
                     "next header %08x, magic %08x; block:%s; 32 bytes before the next header, then the header:%s",
                     hdr + 16, k, cls_size[k], next, rd32(hdr + 12), dump, nd);
        }
        hp->free_list[k] = next;
    } else {
        if (hp->slab_cur + bsz > hp->slab_end || !hp->slab_cur) {
            uint32_t s = rt_vm_reserve(0, SLAB, 0);
            if (!s || !rt_vm_commit(s, SLAB, 0x04)) { os_unfair_lock_unlock(&hp->lock); return 0; }
            hp->slab_cur = s;
            hp->slab_end = s + SLAB;
        }
        hdr = hp->slab_cur;
        hp->slab_cur += bsz;
        zero = false;   /* never used: still zero */
    }
    os_unfair_lock_unlock(&hp->lock);
    wr32(hdr, size); wr32(hdr + 4, (uint32_t)k); wr32(hdr + 8, h); wr32(hdr + 12, HMAGIC);
    if (zero) memset(G(hdr + 16), 0, cls_size[k]);
    return hdr + 16;
}

static bool block_ok(uint32_t p) {
    return p >= 0x10010 && rd32(p - 4) == HMAGIC;
}

uint32_t rt_heap_size(uint32_t h, uint32_t p) {
    (void)h;
    if (!block_ok(p)) return 0xFFFFFFFFu;
    return rd32(p - 16);
}

bool rt_heap_free(uint32_t h, uint32_t p) {
    if (!p) return true;
    if (!block_ok(p)) {
        rt_log("heap: free of a pointer that is not a heap block: %08x", p);
        return false;
    }
    uint32_t hdr = p - 16, k = rd32(hdr + 4), owner = rd32(hdr + 8);
    Heap *hp = heap_get(owner);
    (void)h;
    if (k == 0xFFFF) {
        wr32(hdr + 12, 0);
        return rt_vm_release(hdr);
    }
    if (!hp || k >= NCLS) return false;
    wr32(hdr + 12, 0x46524545u);   /* "FREE": a second free is reported, not corrupting the list */
    os_unfair_lock_lock(&hp->lock);
    wr32(p, hp->free_list[k]);
    hp->free_list[k] = hdr;
    os_unfair_lock_unlock(&hp->lock);
    return true;
}

uint32_t rt_heap_realloc(uint32_t h, uint32_t p, uint32_t size, bool zero) {
    if (!p) return rt_heap_alloc(h, size, zero);
    if (!block_ok(p)) return 0;
    uint32_t hdr = p - 16, k = rd32(hdr + 4), old = rd32(hdr);
    if (k != 0xFFFF && size <= cls_size[k] && size) {
        if (zero && size > old) memset(G(p + old), 0, size - old);
        wr32(hdr, size);
        return p;
    }
    uint32_t owner = rd32(hdr + 8);
    uint32_t q = rt_heap_alloc(owner, size, zero);
    if (!q) return 0;
    memcpy(G(q), G(p), old < size ? old : size);
    rt_heap_free(owner, p);
    return q;
}

/* ================================================================ function dispatch */
#define HBITS 20
#define HSIZE (1u << HBITS)
typedef struct { uint32_t key; GFn fn; } Slot;
static Slot *ftab;
static GFn thunk_fn[THUNK_MAX];
static const char *thunk_names[THUNK_MAX];
static uint32_t nthunks;
static pthread_mutex_t thunk_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint32_t hslot(uint32_t a) { return (a * 0x9E3779B1u) >> (32 - HBITS); }

void rt_register_function(uint32_t addr, GFn fn) {
    if (!ftab) {
        ftab = calloc(HSIZE, sizeof(Slot));
        if (!ftab) rt_fatal("out of memory for the function table");
    }
    uint32_t h = hslot(addr);
    while (ftab[h].fn && ftab[h].key != addr) h = (h + 1) & (HSIZE - 1);
    ftab[h].key = addr;
    ftab[h].fn = fn;
}

GFn rt_lookup(uint32_t addr) {
    if (addr >= THUNK_BASE && addr < THUNK_BASE + THUNK_MAX * THUNK_STRIDE) {
        uint32_t k = (addr - THUNK_BASE) / THUNK_STRIDE;
        return (addr - THUNK_BASE) % THUNK_STRIDE == 0 ? thunk_fn[k] : NULL;
    }
    if (!ftab) return NULL;
    uint32_t h = hslot(addr);
    while (ftab[h].fn) {
        if (ftab[h].key == addr) return ftab[h].fn;
        h = (h + 1) & (HSIZE - 1);
    }
    return NULL;
}

uint32_t rt_thunk_address(GFn fn, const char *dll, const char *name) {
    pthread_mutex_lock(&thunk_lock);
    for (uint32_t k = 0; k < nthunks; k++)
        if (thunk_fn[k] == fn) { pthread_mutex_unlock(&thunk_lock); return THUNK_BASE + k * THUNK_STRIDE; }
    if (nthunks >= THUNK_MAX) rt_fatal("too many native thunks");
    uint32_t k = nthunks++;
    thunk_fn[k] = fn;
    char *nm = malloc(strlen(dll) + strlen(name) + 2);
    if (!nm) rt_fatal("out of memory");
    sprintf(nm, "%s!%s", dll, name);
    thunk_names[k] = nm;
    pthread_mutex_unlock(&thunk_lock);
    return THUNK_BASE + k * THUNK_STRIDE;
}

const char *rt_thunk_name(uint32_t addr) {
    if (addr < THUNK_BASE) return NULL;
    uint32_t k = (addr - THUNK_BASE) / THUNK_STRIDE;
    return k < nthunks ? thunk_names[k] : NULL;
}

static void unknown_target(CPU *c, uint32_t t, const char *what) {
    uint32_t ret = rd32(c->esp);
    rt_fatal("%s to guest address 0x%08x that has no translated function (return address 0x%08x)", what, t, ret);
}

void rt_call_ind(CPU *restrict c, uint32_t t) {
    GFn f = rt_lookup(t);
    if (!f) unknown_target(c, t, "indirect call or jump");
    f(c);
}
void rt_call(CPU *restrict c, uint32_t t) {
    GFn f = rt_lookup(t);
    if (!f) unknown_target(c, t, "call");
    f(c);
}
void rt_jump(CPU *restrict c, uint32_t t) {
    GFn f = rt_lookup(t);
    if (!f) unknown_target(c, t, "jump");
    f(c);
}

uint32_t rt_invoke(CPU *c, uint32_t fn, int nargs, const uint32_t *args) {
    GFn f = rt_lookup(fn);
    if (!f) rt_fatal("native code called guest address 0x%08x, which has no translated function", fn);
    uint32_t save = c->esp;
    for (int k = nargs - 1; k >= 0; k--) { c->esp -= 4; wr32(c->esp, args[k]); }
    c->esp -= 4;
    wr32(c->esp, RET_MAGIC);
    f(c);
    c->esp = save;
    return c->eax;
}

uint32_t rt_invoke_thiscall(CPU *c, uint32_t fn, uint32_t self, int nargs, const uint32_t *args) {
    uint32_t save_ecx = c->ecx;
    c->ecx = self;
    uint32_t r = rt_invoke(c, fn, nargs, args);
    c->ecx = save_ecx;
    return r;
}

/* ================================================================ native exports */
static const RtExport *exports_begin, *exports_end;
static void exports_init(void) {
    unsigned long size = 0;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    uint8_t *p = getsectiondata(mh, "__DATA", "rt_exports", &size);
    exports_begin = (const RtExport *)p;
    exports_end = (const RtExport *)(p + size);
}
const RtExport *rt_find_export(const char *dll, const char *name) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, exports_init);
    for (const RtExport *e = exports_begin; e < exports_end; e++)
        if (!strcasecmp(e->dll, dll) && !strcmp(e->name, name)) return e;
    return NULL;
}

/* ================================================================ faults */
static void on_fault(int sig, siginfo_t *si, void *uc_) {
    ucontext_t *uc = uc_;
    uintptr_t a = (uintptr_t)si->si_addr;
    char buf[256];
    int n;
    if (a >= GBASE && a < GBASE + (1ull << 32))
        n = snprintf(buf, sizeof buf, "\nguest memory fault (signal %d) at guest address 0x%08x, host pc %p\n",
                     sig, (uint32_t)(a - GBASE), (void *)uc->uc_mcontext->__ss.__pc);
    else
        n = snprintf(buf, sizeof buf, "\nhost memory fault (signal %d) at %p, host pc %p\n", sig, (void *)a,
                     (void *)uc->uc_mcontext->__ss.__pc);
    write(2, buf, (size_t)n);
    rt_log("%.*s", n - 2, buf + 1);
    host_backtrace();
    if (rt_headless) _exit(4);
    /* A run with windows: macOS ends the program and writes its crash report, so the player sees that the game
     * stopped and can send the report. The default action is set again, then the handler returns: the instruction
     * faults again. A signal that another process sent does not come again, thus it is raised. */
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    if (sigaction(sig, &dfl, NULL) != 0) _exit(4);
    if (si->si_code == SI_USER && raise(sig) != 0) _exit(4);
}

void rt_install_fault_handlers(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);
    sigaction(SIGFPE, &sa, NULL);
}

/* ================================================================ translated-code helpers */
void rt_bad_code(CPU *restrict c, uint32_t addr) { (void)c; rt_fatal("execution reached undecodable guest code at 0x%08x", addr); }
void rt_bad_switch(CPU *restrict c, uint32_t addr, uint32_t index) { (void)c; rt_fatal("switch at 0x%08x: index %u is outside the recovered jump table", addr, index); }
void rt_trap(CPU *restrict c, uint32_t addr, const char *what) { (void)c; rt_fatal("guest executed %s at 0x%08x", what, addr); }
void rt_unsupported(CPU *restrict c, uint32_t addr, const char *what) { (void)c; rt_fatal("untranslated instruction at 0x%08x: %s", addr, what); }
void rt_div_fault(CPU *restrict c, uint32_t addr) { (void)c; rt_fatal("integer division fault (divide by zero or overflow) at 0x%08x", addr); }
void rt_unimpl(CPU *restrict c, const char *name) {
    rt_fatal("the guest called %s, which this runtime does not implement (return address 0x%08x)", name, rd32(c->esp));
}

void rt_rep_movs(uint32_t dst, uint32_t src, uint32_t count, uint32_t width, uint32_t df) {
    uint64_t nb = (uint64_t)count * width;
    if (!df) {
        /* a forward copy that overlaps its own output replicates the pattern, like the hardware */
        if (dst > src && dst < src + nb) {
            for (uint64_t k = 0; k < nb; k++) wr8(dst + (uint32_t)k, rd8(src + (uint32_t)k));
        } else {
            memmove(G(dst), G(src), (size_t)nb);
        }
    } else {
        /* backwards: elements at dst, dst-w, ...; equivalent to copying the block ending at dst+w */
        for (uint32_t k = 0; k < count; k++) {
            uint32_t o = k * width;
            memmove(G(dst - o), G(src - o), width);
        }
    }
}

void rt_rep_stos(uint32_t dst, uint32_t v, uint32_t count, uint32_t width, uint32_t df) {
    if (df) {
        for (uint32_t k = 0; k < count; k++) {
            uint32_t a = dst - k * width;
            if (width == 1) wr8(a, (uint8_t)v); else if (width == 2) wr16(a, (uint16_t)v); else wr32(a, v);
        }
        return;
    }
    if (width == 1) { memset(G(dst), (int)(v & 0xFF), count); return; }
    if (width == 4) { memset_pattern4(G(dst), &v, (size_t)count * 4); return; }
    uint16_t w = (uint16_t)v;
    for (uint32_t k = 0; k < count; k++) wr16(dst + 2 * k, w);
}

uint64_t rt_rdtsc(void) { return mach_absolute_time(); }

void rt_cpuid(uint32_t *eax, uint32_t *ebx, uint32_t *ecx, uint32_t *edx) {
    /* Report exactly what the translator implements: x87, CMOV, MMX, SSE, SSE2, CX8, TSC, FXSR. */
    uint32_t leaf = *eax;
    switch (leaf) {
    case 0:
        *eax = 1;
        *ebx = 0x756E6547; *edx = 0x49656E69; *ecx = 0x6C65746E;   /* "GenuineIntel" */
        break;
    case 1:
        *eax = 0x000006F6;        /* family 6 model 15 (Core 2) */
        *ebx = 0x00040800;        /* 4 logical processors in the package (CLFLUSH size 8) */
        *ecx = 0;
        *edx = (1u << 0) | (1u << 4) | (1u << 5) | (1u << 8) | (1u << 15) | (1u << 23) | (1u << 24) |
               (1u << 25) | (1u << 26);
        break;
    default:
        *eax = *ebx = *ecx = *edx = 0;
        break;
    }
}

void rt_ldmxcsr(CPU *c, uint32_t v) { c->mxcsr = v; }
void rt_fldcw(CPU *c, uint16_t v) { c->fcw = v; }
void rt_fninit(CPU *c) { c->fcw = 0x037F; c->fsw = 0; c->ftop = 0; }
void rt_fxam(CPU *c) {
    double v = ST(0);
    uint16_t s = c->fsw & ~0x4700u;
    if (signbit(v)) s |= 0x0200u;
    if (isnan(v)) s |= 0x0100u;
    else if (isinf(v)) s |= 0x0500u;
    else if (v == 0.0) s |= 0x4000u;
    else if (fpclassify(v) == FP_SUBNORMAL) s |= 0x4400u;
    else s |= 0x0400u;
    c->fsw = s;
}
void rt_fprem(CPU *c, int ieee) {
    double a = ST(0), b = ST(1);
    ST(0) = ieee ? remainder(a, b) : fmod(a, b);
    double q = trunc(a / b);
    uint64_t qi = (uint64_t)fabs(q);
    uint16_t s = c->fsw & ~0x4700u;   /* C2 = 0: reduction complete */
    if (qi & 1) s |= 0x0200u;
    if (qi & 2) s |= 0x4000u;
    if (qi & 4) s |= 0x0100u;
    c->fsw = s;
}
void rt_fnstenv(CPU *c, uint32_t a) {
    wr32(a, c->fcw | 0xFFFF0000u);
    wr32(a + 4, FSW() | 0xFFFF0000u);
    wr32(a + 8, 0xFFFFFFFFu);       /* tags are not tracked: report all empty except the in-use ones is unknowable */
    wr32(a + 12, 0); wr32(a + 16, 0); wr32(a + 20, 0); wr32(a + 24, 0);
    c->fcw |= 0x3F;                 /* fnstenv masks all exceptions */
}
void rt_fldenv(CPU *c, uint32_t a) {
    c->fcw = (uint16_t)rd32(a);
    uint16_t s = (uint16_t)rd32(a + 4);
    c->ftop = (s >> 11) & 7;
    c->fsw = s & ~0x3800u;
}
void rt_fnsave(CPU *c, uint32_t a) {
    uint16_t fcw = c->fcw;
    rt_fnstenv(c, a);
    for (int k = 0; k < 8; k++) wr80(a + 28 + 10 * k, ST(k));
    c->fcw = fcw;
    rt_fninit(c);
}
void rt_frstor(CPU *c, uint32_t a) {
    rt_fldenv(c, a);
    for (int k = 0; k < 8; k++) ST(k) = rd80(a + 28 + 10 * k);
}
double rt_fbld(uint32_t a) {
    double v = 0;
    for (int k = 8; k >= 0; k--) {
        uint8_t b = rd8(a + (uint32_t)k);
        v = v * 100 + (b >> 4) * 10 + (b & 15);
    }
    return (rd8(a + 9) & 0x80) ? -v : v;
}
void rt_fbstp(CPU *c, uint32_t a, double v) {
    double r = rt_round_mode(c->fcw >> 10, fabs(v));
    uint64_t n = (uint64_t)r;
    for (int k = 0; k < 9; k++) {
        uint8_t lo = n % 10; n /= 10;
        uint8_t hi = n % 10; n /= 10;
        wr8(a + (uint32_t)k, (uint8_t)(hi << 4 | lo));
    }
    wr8(a + 9, signbit(v) ? 0x80 : 0);
}

/* ================================================================ guest strings */
size_t gstrlen(uint32_t s) { return strlen((const char *)G(s)); }
size_t gwcslen(uint32_t s) { size_t n = 0; while (rd16(s + 2 * (uint32_t)n)) n++; return n; }
char *gstrdup_host(uint32_t s) { return s ? strdup((const char *)G(s)) : NULL; }

size_t utf8_to_utf16(const char *s, uint16_t *out, size_t cap) {
    size_t n = 0;
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        uint32_t cp;
        if (*p < 0x80) cp = *p++;
        else if ((*p & 0xE0) == 0xC0 && p[1]) { cp = (uint32_t)(*p & 0x1F) << 6 | (p[1] & 0x3F); p += 2; }
        else if ((*p & 0xF0) == 0xE0 && p[1] && p[2]) { cp = (uint32_t)(*p & 0x0F) << 12 | (uint32_t)(p[1] & 0x3F) << 6 | (p[2] & 0x3F); p += 3; }
        else if ((*p & 0xF8) == 0xF0 && p[1] && p[2] && p[3]) { cp = (uint32_t)(*p & 0x07) << 18 | (uint32_t)(p[1] & 0x3F) << 12 | (uint32_t)(p[2] & 0x3F) << 6 | (p[3] & 0x3F); p += 4; }
        else { cp = 0xFFFD; p++; }
        if (cp >= 0x10000) {
            if (out && n + 2 <= cap) { out[n] = (uint16_t)(0xD800 + ((cp - 0x10000) >> 10)); out[n + 1] = (uint16_t)(0xDC00 + ((cp - 0x10000) & 0x3FF)); }
            n += 2;
        } else {
            if (out && n < cap) out[n] = (uint16_t)cp;
            n++;
        }
    }
    return n;
}

char *utf16_to_utf8(const uint16_t *s, size_t n) {
    char *o = malloc(n * 3 + 1);
    if (!o) rt_fatal("out of memory");
    size_t k = 0;
    for (size_t i = 0; i < n; i++) {
        uint32_t cp = s[i];
        if (cp >= 0xD800 && cp < 0xDC00 && i + 1 < n && s[i + 1] >= 0xDC00 && s[i + 1] < 0xE000) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (s[i + 1] - 0xDC00);
            i++;
        }
        if (cp < 0x80) o[k++] = (char)cp;
        else if (cp < 0x800) { o[k++] = (char)(0xC0 | cp >> 6); o[k++] = (char)(0x80 | (cp & 0x3F)); }
        else if (cp < 0x10000) { o[k++] = (char)(0xE0 | cp >> 12); o[k++] = (char)(0x80 | (cp >> 6 & 0x3F)); o[k++] = (char)(0x80 | (cp & 0x3F)); }
        else { o[k++] = (char)(0xF0 | cp >> 18); o[k++] = (char)(0x80 | (cp >> 12 & 0x3F)); o[k++] = (char)(0x80 | (cp >> 6 & 0x3F)); o[k++] = (char)(0x80 | (cp & 0x3F)); }
    }
    o[k] = 0;
    return o;
}

char *gwcsn_to_utf8(uint32_t s, int n) {
    if (!s) return NULL;
    if (n < 0) n = (int)gwcslen(s);
    uint16_t *tmp = malloc(((size_t)n + 1) * 2);
    if (!tmp) rt_fatal("out of memory");
    for (int k = 0; k < n; k++) tmp[k] = rd16(s + 2u * (uint32_t)k);
    char *r = utf16_to_utf8(tmp, (size_t)n);
    free(tmp);
    return r;
}
char *gwcs_to_utf8(uint32_t s) { return gwcsn_to_utf8(s, -1); }

uint32_t utf8_to_gwcs(const char *s, uint32_t dst, uint32_t cap) {
    size_t n = utf8_to_utf16(s, NULL, 0);
    uint16_t *tmp = malloc((n + 1) * 2);
    if (!tmp) rt_fatal("out of memory");
    utf8_to_utf16(s, tmp, n);
    uint32_t w = cap ? (uint32_t)(n < cap - 1 ? n : cap - 1) : 0;
    for (uint32_t k = 0; k < w; k++) wr16(dst + 2 * k, tmp[k]);
    if (cap) wr16(dst + 2 * w, 0);
    free(tmp);
    return w;
}

uint32_t gstrcpy_n(uint32_t dst, const char *src, uint32_t cap) {
    if (!cap) return 0;
    size_t n = strlen(src);
    if (n > cap - 1) n = cap - 1;
    memcpy(G(dst), src, n);
    wr8(dst + (uint32_t)n, 0);
    return (uint32_t)n;
}
