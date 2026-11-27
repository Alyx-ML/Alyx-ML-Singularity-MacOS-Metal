/* Guest threads: each guest thread runs on its own host thread with its own CPU state, a guest stack
 * and a TEB in guest memory (FS points at it). Host threads that call into guest code without having
 * been created by the guest (audio callbacks) get a guest thread on first use. */
#include "rt.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

void rt_loader_thread_notify(uint32_t reason);
static pthread_key_t thread_key;
static pthread_once_t key_once = PTHREAD_ONCE_INIT;
static uint32_t peb_addr;
static uint32_t next_tid = 0x1000;
static pthread_mutex_t tid_lock = PTHREAD_MUTEX_INITIALIZER;
/* thread ids handed out so far (PostThreadMessage validates against them) */
static uint32_t *known_tids; static size_t n_known, cap_known;
/* the threads that have not ended (a thread that ends frees its RtThread: thread_end) */
static RtThread **live; static size_t n_live, cap_live;

#define TEB_SIZE 0x1000u

static void make_key(void) { pthread_key_create(&thread_key, NULL); }

uint32_t rt_peb(void) {
    if (!peb_addr) {
        peb_addr = rt_vm_reserve(0, GRAN, 0);
        if (!peb_addr || !rt_vm_commit(peb_addr, PAGE, 0x04)) rt_fatal("cannot allocate the PEB");
        wr8(peb_addr + 0x02, 0);                        /* BeingDebugged */
        wr32(peb_addr + 0x08, rt_main_module());        /* ImageBaseAddress */
        wr32(peb_addr + 0x18, rt_process_heap());       /* ProcessHeap */
        wr32(peb_addr + 0x64, (uint32_t)sysconf(_SC_NPROCESSORS_ONLN));   /* NumberOfProcessors */
        wr32(peb_addr + 0xA4, 6);                       /* OSMajorVersion: Windows 7 SP1, as GetVersionEx reports */
        wr32(peb_addr + 0xA8, 1);
        wr16(peb_addr + 0xAC, 7601);                    /* OSBuildNumber */
        wr32(peb_addr + 0xB0, 2);                       /* OSPlatformId */
    }
    return peb_addr;
}

static RtThread *thread_new(uint32_t stack_size) {
    pthread_once(&key_once, make_key);
    RtThread *t = calloc(1, sizeof *t);
    if (!t) rt_fatal("out of host memory for a thread");
    if (stack_size < 0x40000) stack_size = 0x40000;
    stack_size = (stack_size + GRAN - 1) & ~(GRAN - 1);
    uint32_t base = rt_vm_reserve(0, stack_size + TEB_SIZE + GRAN, 0);
    if (!base || !rt_vm_commit(base, stack_size + TEB_SIZE + GRAN, 0x04)) rt_fatal("cannot allocate a guest stack of %u bytes", stack_size);
    t->stack_base = base + stack_size;       /* stacks grow down from here */
    t->stack_size = stack_size;
    t->teb = base + stack_size + GRAN;       /* one granule of slack above the stack, then the TEB */
    pthread_mutex_lock(&tid_lock);
    t->tid = next_tid;
    next_tid += 4;
    if (n_known == cap_known) {
        size_t nc = cap_known ? cap_known * 2 : 64;
        uint32_t *nk = realloc(known_tids, nc * sizeof *nk);
        if (!nk) rt_fatal("out of host memory for the thread list");
        known_tids = nk; cap_known = nc;
    }
    known_tids[n_known++] = t->tid;
    if (n_live == cap_live) {
        size_t nc = cap_live ? cap_live * 2 : 64;
        RtThread **nl = realloc(live, nc * sizeof *nl);
        if (!nl) rt_fatal("out of host memory for the thread list");
        live = nl; cap_live = nc;
    }
    live[n_live++] = t;
    pthread_mutex_unlock(&tid_lock);
    uint32_t teb = t->teb;
    wr32(teb + 0x00, 0xFFFFFFFFu);           /* ExceptionList: end of chain */
    wr32(teb + 0x04, t->stack_base);         /* StackBase */
    wr32(teb + 0x08, base);                  /* StackLimit */
    wr32(teb + 0x18, teb);                   /* Self */
    wr32(teb + 0x20, (uint32_t)getpid());    /* ClientId.UniqueProcess */
    wr32(teb + 0x24, t->tid);                /* ClientId.UniqueThread */
    wr32(teb + 0x2C, teb + 0xE10);           /* ThreadLocalStoragePointer (static TLS is not used) */
    wr32(teb + 0x30, rt_peb());
    CPU *c = &t->cpu;
    c->esp = t->stack_base - 16;
    c->fs_base = teb;
    c->fcw = 0x027F;                         /* Windows default: 53-bit precision, all exceptions masked */
    c->mxcsr = 0x1F80;
    c->thread = t;
    return t;
}

static void bind_host(RtThread *t) {
    t->host = pthread_self();
    pthread_setspecific(thread_key, t);
}

bool rt_thread_exists(uint32_t tid) {
    bool r = false;
    pthread_mutex_lock(&tid_lock);
    for (size_t i = 0; i < n_known && !r; i++) r = known_tids[i] == tid;
    pthread_mutex_unlock(&tid_lock);
    return r;
}

/* Windows sets a freed TLS slot to 0 in all threads, so the next TlsAlloc of that index starts from 0
 * everywhere: the value, and the TEB copy (TlsSlots at TEB+0xE10) of the first 64 slots. */
void rt_tls_clear_slot(uint32_t k) {
    pthread_mutex_lock(&tid_lock);
    for (size_t i = 0; i < n_live; i++) {
        RtThread *t = live[i];
        __atomic_store_n(&t->tls[k], 0u, __ATOMIC_RELAXED);
        if (k < 64) wr32(t->teb + 0xE10 + 4 * k, 0);
    }
    pthread_mutex_unlock(&tid_lock);
}

RtThread *rt_thread_create_main(uint32_t stack_size) {
    RtThread *t = thread_new(stack_size);
    bind_host(t);
    return t;
}

RtThread *rt_current(void) {
    pthread_once(&key_once, make_key);
    RtThread *t = pthread_getspecific(thread_key);
    if (!t) {
        t = thread_new(0x100000);
        bind_host(t);
    }
    return t;
}

CPU *rt_cpu(void) {
    pthread_once(&key_once, make_key);
    RtThread *t = pthread_getspecific(thread_key);
    return t ? &t->cpu : NULL;
}

void rt_set_last_error(uint32_t e) { rt_current()->last_error = e; wr32(rt_current()->teb + 0x34, e); }
uint32_t rt_get_last_error(void) { return rt_current()->last_error; }

/* ---------------------------------------------------------------- guest thread creation */
typedef struct StartInfo {
    RtThread *t;
    uint32_t start, param;
    void (*on_exit)(RtThread *t, uint32_t code);
    pthread_mutex_t m;
    pthread_cond_t cv;
    int suspended;
} StartInfo;

/* The end of a thread that rt_thread_spawn started, on that thread, after its last guest code (its
 * DLL_THREAD_DETACH calls and its on_exit callback). The thread's guest stack and TEB, its start data and
 * its RtThread are freed; the host thread is detached, so its resources go when it returns. */
static void thread_end(RtThread *t) {
    pthread_mutex_lock(&tid_lock);
    for (size_t i = 0; i < n_live; i++) if (live[i] == t) { live[i] = live[--n_live]; break; }
    pthread_mutex_unlock(&tid_lock);
    pthread_setspecific(thread_key, NULL);
    uint32_t base = t->stack_base - t->stack_size;
    if (!rt_vm_release(base)) rt_log("thread %u: the guest stack and TEB at 0x%08x were not released", t->tid, base);
    StartInfo *si = t->start_info;
    if (si) { pthread_mutex_destroy(&si->m); pthread_cond_destroy(&si->cv); free(si); }
    free(t);
}

static void *thread_main(void *p) {
    StartInfo *si = p;
    RtThread *t = si->t;
    bind_host(t);
    pthread_mutex_lock(&si->m);
    while (si->suspended) pthread_cond_wait(&si->cv, &si->m);
    pthread_mutex_unlock(&si->m);
    uint32_t arg = si->param;
    rt_loader_thread_notify(2);
    uint32_t code = rt_invoke(&t->cpu, si->start, 1, &arg);
    rt_loader_thread_notify(3);
    if (si->on_exit) si->on_exit(t, code);
    thread_end(t);
    return NULL;
}

/* ExitThread: the DLL_THREAD_DETACH calls, on_exit(code), then the end of the thread (no return).
 * A thread that rt_thread_spawn did not start (the main thread, a host thread that called guest code)
 * keeps its RtThread: the code outside that called it can still use it. */
void rt_thread_exit_current(uint32_t code) {
    RtThread *t = rt_current();
    StartInfo *si = t->start_info;
    rt_loader_thread_notify(3);
    if (si && si->on_exit) si->on_exit(t, code);
    if (si) thread_end(t);
    pthread_exit(NULL);
}

/* Starts a guest thread at start(param). Returns the RtThread; *resume_token is used by
 * rt_thread_resume when the thread was created suspended. */
RtThread *rt_thread_spawn(uint32_t start, uint32_t param, uint32_t stack_size, bool suspended,
                          void (*on_exit)(RtThread *, uint32_t), void **resume_token) {
    RtThread *t = thread_new(stack_size ? stack_size : 0x100000);
    StartInfo *si = calloc(1, sizeof *si);
    if (!si) rt_fatal("out of memory");
    si->t = t;
    si->start = start;
    si->param = param;
    si->on_exit = on_exit;
    si->suspended = suspended;
    t->start_info = si;
    pthread_mutex_init(&si->m, NULL);
    pthread_cond_init(&si->cv, NULL);
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, 8u << 20);   /* host stack: translated frames nest like the guest's */
    pthread_t h;
    if (pthread_create(&h, &a, thread_main, si) != 0) rt_fatal("pthread_create failed");
    pthread_attr_destroy(&a);
    int de = pthread_detach(h);   /* no one joins a guest thread: WaitForSingleObject uses the thread object */
    if (de) rt_fatal("pthread_detach failed (error %d)", de);
    t->host = h;
    if (resume_token) *resume_token = si;
    return t;
}

void rt_thread_resume(void *token) {
    StartInfo *si = token;
    pthread_mutex_lock(&si->m);
    si->suspended = 0;
    pthread_cond_broadcast(&si->cv);
    pthread_mutex_unlock(&si->m);
}
