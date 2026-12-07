/* kernel32: handles, waitable objects, critical sections, interlocked operations, TLS, threads, sleep. */
#include "handles.h"
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

/* ================================================================ handle table */
#define MAX_HANDLES 65536
static Obj *htab[MAX_HANDLES];
static pthread_mutex_t hlock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t hnext = 1;

static uint32_t idx_to_h(uint32_t k) { return 0x100u + 4u * k; }

uint32_t h_new(int type, Obj **out) {
    Obj *o = calloc(1, sizeof *o);
    if (!o) return 0;
    o->type = type;
    o->refs = 1;
    o->fd = -1;
    o->map_fd = -1;
    pthread_mutex_lock(&hlock);
    for (uint32_t n = 0; n < MAX_HANDLES - 1; n++) {
        uint32_t k = hnext;
        hnext = hnext + 1 < MAX_HANDLES ? hnext + 1 : 1;
        if (!htab[k]) {
            htab[k] = o;
            pthread_mutex_unlock(&hlock);
            if (out) *out = o;
            return idx_to_h(k);
        }
    }
    pthread_mutex_unlock(&hlock);
    free(o);
    return 0;
}

Obj *h_get(uint32_t h, int type) {
    if (h < 0x100 || (h - 0x100) % 4) return NULL;
    uint32_t k = (h - 0x100) / 4;
    if (k >= MAX_HANDLES) return NULL;
    pthread_mutex_lock(&hlock);
    Obj *o = htab[k];
    pthread_mutex_unlock(&hlock);
    if (!o || (type && o->type != type)) return NULL;
    return o;
}

uint32_t h_of(Obj *o) {
    pthread_mutex_lock(&hlock);
    for (uint32_t k = 1; k < MAX_HANDLES; k++)
        if (htab[k] == o) { pthread_mutex_unlock(&hlock); return idx_to_h(k); }
    pthread_mutex_unlock(&hlock);
    return 0;
}

Obj *h_find_named(int type, const char *name) {
    if (!name) return NULL;
    pthread_mutex_lock(&hlock);
    for (uint32_t k = 1; k < MAX_HANDLES; k++) {
        Obj *o = htab[k];
        if (o && o->type == type && o->name && !strcmp(o->name, name)) { pthread_mutex_unlock(&hlock); return o; }
    }
    pthread_mutex_unlock(&hlock);
    return NULL;
}

void h_ref(Obj *o) { __atomic_add_fetch(&o->refs, 1, __ATOMIC_ACQ_REL); }

static void obj_release(Obj *o) {
    if (__atomic_sub_fetch(&o->refs, 1, __ATOMIC_ACQ_REL) > 0) return;
    if (o->type == H_FILE && o->fd >= 0) close(o->fd);
    if (o->type == H_FIND && o->dir) closedir(o->dir);
    if (o->type == H_MAPPING && o->map_fd >= 0) close(o->map_fd);
    free(o->name);
    free(o->host_path);
    free(o->pattern);
    free(o->dir_path);
    free(o);   /* a running thread holds a reference to its thread object until it exits (thread_exited) */
}

bool h_close(uint32_t h) {
    if (h < 0x100 || (h - 0x100) % 4) return false;
    uint32_t k = (h - 0x100) / 4;
    if (k >= MAX_HANDLES) return false;
    pthread_mutex_lock(&hlock);
    Obj *o = htab[k];
    htab[k] = NULL;
    pthread_mutex_unlock(&hlock);
    if (!o) return false;
    obj_release(o);
    return true;
}

uint32_t h_dup(uint32_t h) {
    Obj *o = h_get(h, 0);
    if (!o) return 0;
    h_ref(o);
    pthread_mutex_lock(&hlock);
    for (uint32_t k = 1; k < MAX_HANDLES; k++)
        if (!htab[k]) { htab[k] = o; pthread_mutex_unlock(&hlock); return idx_to_h(k); }
    pthread_mutex_unlock(&hlock);
    obj_release(o);
    return 0;
}

STDCALL(kernel32, CloseHandle, 1) {
    uint32_t h = ARG(0);
    if (h == PSEUDO_PROCESS || h == PSEUDO_THREAD) return 1;
    if (!h_close(h)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return 1;
}

STDCALL(kernel32, DuplicateHandle, 7) {
    uint32_t src = ARG(1), out = ARG(3);
    uint32_t r;
    if (src == PSEUDO_THREAD) {
        RtThread *t = rt_current();
        if (!t->handle) {
            Obj *o;
            t->handle = h_new(H_THREAD, &o);
            o->thread = t;
            h_ref(o);
            t->thread_obj = o;
        }
        r = h_dup(t->handle);
    } else if (src == PSEUDO_PROCESS) {
        Obj *o;
        r = h_new(H_PROCESS, &o);
    } else {
        r = h_dup(src);
    }
    if (!r) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (out) wr32(out, r);
    if (ARG(6) & 1) h_close(src);   /* DUPLICATE_CLOSE_SOURCE */
    return 1;
}

/* ================================================================ waiting */
pthread_mutex_t wait_lock = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t wait_cv = PTHREAD_COND_INITIALIZER;

void wait_signal_all(void) { pthread_cond_broadcast(&wait_cv); }

static bool obj_ready(Obj *o, uint32_t tid) {
    switch (o->type) {
    case H_EVENT: case H_THREAD: case H_PROCESS: return o->signaled;
    case H_MUTEX: return o->owner_tid == 0 || o->owner_tid == tid;
    case H_SEMAPHORE: return o->count > 0;
    default: return true;
    }
}
static void obj_acquire(Obj *o, uint32_t tid) {
    switch (o->type) {
    case H_EVENT: if (!o->manual_reset) o->signaled = 0; break;
    case H_MUTEX: o->owner_tid = tid; o->recursion++; break;
    case H_SEMAPHORE: o->count--; break;
    default: break;
    }
}

/* The time in nanoseconds on a clock that does not change when the clock of the Mac is set. The timed waits use it:
 * a change of the wall clock must not make a wait longer or shorter. */
static uint64_t mono_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

/* The object of a handle with one more reference, or NULL. The caller gives the reference back with obj_release.
 * The reference is taken with the handle table locked, so a CloseHandle on another thread cannot free the object
 * first. */
static Obj *h_get_ref(uint32_t h) {
    if (h < 0x100 || (h - 0x100) % 4) return NULL;
    uint32_t k = (h - 0x100) / 4;
    if (k >= MAX_HANDLES) return NULL;
    pthread_mutex_lock(&hlock);
    Obj *o = htab[k];
    if (o) h_ref(o);
    pthread_mutex_unlock(&hlock);
    return o;
}

#define WAIT_OBJECT_0 0u
#define WAIT_TIMEOUT 0x102u
#define WAIT_FAILED 0xFFFFFFFFu
#define INFINITE 0xFFFFFFFFu

/* Each object has a reference of this function during the wait: the game can close a handle on another thread
 * while this thread waits for its object. */
uint32_t wait_objects(uint32_t n, const uint32_t *handles, bool all, uint32_t timeout_ms) {
    if (n == 0 || n > 64) { rt_set_last_error(ERROR_INVALID_PARAMETER); return WAIT_FAILED; }
    Obj *objs[64];
    RtThread *self = rt_current();
    for (uint32_t k = 0; k < n; k++) {
        uint32_t h = handles[k];
        if (h == PSEUDO_THREAD || h == PSEUDO_PROCESS) { objs[k] = NULL; continue; }
        objs[k] = h_get_ref(h);
        if (!objs[k]) {
            for (uint32_t j = 0; j < k; j++) if (objs[j]) obj_release(objs[j]);
            rt_set_last_error(ERROR_INVALID_HANDLE);
            return WAIT_FAILED;
        }
    }
    uint64_t end = timeout_ms != INFINITE ? mono_ns() + (uint64_t)timeout_ms * 1000000ull : 0;
    uint32_t result = WAIT_TIMEOUT;
    bool expired = false;   /* the timeout is over: the loop checks the objects one last time */
    pthread_mutex_lock(&wait_lock);
    for (;;) {
        if (all) {
            bool ok = true;
            for (uint32_t k = 0; k < n; k++)
                if (objs[k] && !obj_ready(objs[k], self->tid)) { ok = false; break; }
            if (ok) {
                for (uint32_t k = 0; k < n; k++) if (objs[k]) obj_acquire(objs[k], self->tid);
                result = WAIT_OBJECT_0;
                break;
            }
        } else {
            uint32_t k = 0;
            while (k < n && !(objs[k] && obj_ready(objs[k], self->tid))) k++;
            if (k < n) {
                obj_acquire(objs[k], self->tid);
                result = WAIT_OBJECT_0 + k;
                break;
            }
        }
        if (timeout_ms == 0 || expired) break;
        if (timeout_ms == INFINITE) { pthread_cond_wait(&wait_cv, &wait_lock); continue; }
        uint64_t now = mono_ns();
        if (now >= end) { expired = true; continue; }
        uint64_t left = end - now;
        struct timespec rel = {(time_t)(left / 1000000000ull), (long)(left % 1000000000ull)};
        if (pthread_cond_timedwait_relative_np(&wait_cv, &wait_lock, &rel) == ETIMEDOUT) expired = true;
    }
    pthread_mutex_unlock(&wait_lock);
    for (uint32_t k = 0; k < n; k++) if (objs[k]) obj_release(objs[k]);
    return result;
}

STDCALL(kernel32, WaitForSingleObject, 2) {
    uint32_t h = ARG(0);
    return wait_objects(1, &h, false, ARG(1));
}
STDCALL(kernel32, WaitForMultipleObjects, 4) {
    uint32_t n = ARG(0), arr = ARG(1), hs[64];
    if (n > 64) { rt_set_last_error(ERROR_INVALID_PARAMETER); return WAIT_FAILED; }
    for (uint32_t k = 0; k < n; k++) hs[k] = rd32(arr + 4 * k);
    return wait_objects(n, hs, ARG(2) != 0, ARG(3));
}

/* ================================================================ events, mutexes, semaphores */
static uint32_t create_named(int type, char *name, Obj **out, bool *existed) {
    *existed = false;
    if (name) {
        Obj *o = h_find_named(type, name);
        if (o) {
            h_ref(o);
            pthread_mutex_lock(&hlock);
            for (uint32_t k = 1; k < MAX_HANDLES; k++)
                if (!htab[k]) { htab[k] = o; pthread_mutex_unlock(&hlock); free(name); *existed = true; *out = o; return idx_to_h(k); }
            pthread_mutex_unlock(&hlock);
            free(name);
            return 0;
        }
    }
    uint32_t h = h_new(type, out);
    if (h) (*out)->name = name;
    else free(name);
    return h;
}

static uint32_t make_event(uint32_t manual, uint32_t initial, char *name) {
    Obj *o;
    bool existed;
    uint32_t h = create_named(H_EVENT, name, &o, &existed);
    if (!h) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (!existed) {
        o->manual_reset = manual != 0;
        o->signaled = initial != 0;
    }
    rt_set_last_error(existed ? ERROR_ALREADY_EXISTS : 0);
    return h;
}

STDCALL(kernel32, CreateEventA, 4) { return make_event(ARG(1), ARG(2), gstrdup_host(ARG(3))); }
STDCALL(kernel32, CreateEventW, 4) { return make_event(ARG(1), ARG(2), gwcs_to_utf8(ARG(3))); }
STDCALL(kernel32, OpenEventW, 3) {
    char *n = gwcs_to_utf8(ARG(2));
    Obj *o = h_find_named(H_EVENT, n);
    free(n);
    if (!o) { rt_set_last_error(ERROR_FILE_NOT_FOUND); return 0; }
    return h_dup(h_of(o));
}

static uint32_t event_set(uint32_t h, int mode) {
    Obj *o = h_get(h, H_EVENT);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    pthread_mutex_lock(&wait_lock);
    if (mode == 0) o->signaled = 0;
    else {
        o->signaled = 1;
        wait_signal_all();
        if (mode == 2) {
            /* PulseEvent: release current waiters, then reset. Waiters re-check under wait_lock, so give
             * them the lock before resetting. */
            pthread_mutex_unlock(&wait_lock);
            sched_yield();
            pthread_mutex_lock(&wait_lock);
            o->signaled = 0;
        }
    }
    pthread_mutex_unlock(&wait_lock);
    return 1;
}
/* SetEvent for host threads that are not guest threads (audio callbacks): false if h is not an event.
 * It does not change a last-error value. */
bool rt_event_signal(uint32_t h) {
    Obj *o = h_get(h, H_EVENT);
    if (!o) return false;
    pthread_mutex_lock(&wait_lock);
    o->signaled = 1;
    wait_signal_all();
    pthread_mutex_unlock(&wait_lock);
    return true;
}
STDCALL(kernel32, SetEvent, 1) { return event_set(ARG(0), 1); }
STDCALL(kernel32, ResetEvent, 1) { return event_set(ARG(0), 0); }
STDCALL(kernel32, PulseEvent, 1) { return event_set(ARG(0), 2); }

static uint32_t make_mutex(uint32_t initial_owner, char *name) {
    Obj *o;
    bool existed;
    uint32_t h = create_named(H_MUTEX, name, &o, &existed);
    if (!h) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (!existed && initial_owner) {
        pthread_mutex_lock(&wait_lock);
        o->owner_tid = rt_current()->tid;
        o->recursion = 1;
        pthread_mutex_unlock(&wait_lock);
    }
    rt_set_last_error(existed ? ERROR_ALREADY_EXISTS : 0);
    return h;
}
STDCALL(kernel32, CreateMutexA, 3) { return make_mutex(ARG(1), gstrdup_host(ARG(2))); }
STDCALL(kernel32, CreateMutexW, 3) { return make_mutex(ARG(1), gwcs_to_utf8(ARG(2))); }
STDCALL(kernel32, ReleaseMutex, 1) {
    Obj *o = h_get(ARG(0), H_MUTEX);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    pthread_mutex_lock(&wait_lock);
    if (o->owner_tid != rt_current()->tid) { pthread_mutex_unlock(&wait_lock); rt_set_last_error(288); return 0; }
    if (--o->recursion == 0) { o->owner_tid = 0; wait_signal_all(); }
    pthread_mutex_unlock(&wait_lock);
    return 1;
}

STDCALL(kernel32, CreateSemaphoreA, 4) {
    Obj *o;
    bool existed;
    uint32_t h = create_named(H_SEMAPHORE, gstrdup_host(ARG(3)), &o, &existed);
    if (!h) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (!existed) { o->count = (int32_t)ARG(1); o->max_count = (int32_t)ARG(2); }
    rt_set_last_error(existed ? ERROR_ALREADY_EXISTS : 0);
    return h;
}
STDCALL(kernel32, ReleaseSemaphore, 3) {
    Obj *o = h_get(ARG(0), H_SEMAPHORE);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    int32_t n = (int32_t)ARG(1);
    pthread_mutex_lock(&wait_lock);
    if (n <= 0 || o->count + n > o->max_count) { pthread_mutex_unlock(&wait_lock); rt_set_last_error(298); return 0; }
    if (ARG(2)) wr32(ARG(2), (uint32_t)o->count);
    o->count += n;
    wait_signal_all();
    pthread_mutex_unlock(&wait_lock);
    return 1;
}

/* ================================================================ critical sections */
/* The guest CRITICAL_SECTION (24 bytes) keeps its Windows layout; LockSemaphore (offset 16) holds the
 * index of the host lock. OwningThread and RecursionCount are kept current for code that reads them. */
typedef struct HostCS {
    pthread_mutex_t m;
    /* protected by cs_alloc_lock: */
    uint32_t owner;       /* the guest address of the critical section that got this lock */
    uint32_t next_free;   /* a free lock: the index of the next free lock, 0 = the last */
    bool is_free;         /* the lock is in the list of free locks */
} HostCS;
#define CS_CHUNK 4096
static HostCS *cs_chunks[1024];
static uint32_t cs_count;
static uint32_t cs_free;      /* the first free lock (DeleteCriticalSection gave it back), 0 = none */
static pthread_mutex_t cs_alloc_lock = PTHREAD_MUTEX_INITIALIZER;

/* A host lock for the critical section at the guest address cs: a free lock (its mutex is initialized and not
 * locked), else a new one. */
static uint32_t cs_alloc(uint32_t cs) {
    pthread_mutex_lock(&cs_alloc_lock);
    if (cs_free) {
        uint32_t f = cs_free;
        HostCS *h = &cs_chunks[f / CS_CHUNK][f % CS_CHUNK];
        cs_free = h->next_free;
        h->next_free = 0;
        h->is_free = false;
        h->owner = cs;
        pthread_mutex_unlock(&cs_alloc_lock);
        return f;
    }
    uint32_t k = ++cs_count;
    if (k / CS_CHUNK >= 1024) rt_fatal("too many critical sections");
    if (!cs_chunks[k / CS_CHUNK]) {
        cs_chunks[k / CS_CHUNK] = calloc(CS_CHUNK, sizeof(HostCS));
        if (!cs_chunks[k / CS_CHUNK]) rt_fatal("out of memory");
    }
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&cs_chunks[k / CS_CHUNK][k % CS_CHUNK].m, &a);
    pthread_mutexattr_destroy(&a);
    cs_chunks[k / CS_CHUNK][k % CS_CHUNK].owner = cs;
    pthread_mutex_unlock(&cs_alloc_lock);
    return k;
}

/* DeleteCriticalSection: the host lock of the critical section at cs goes to the list of free locks, and the guest
 * index becomes 0 (a later use of the deleted critical section gets a new lock in cs_get). Without this, each
 * critical section that the game makes keeps one host lock until the program ends, and the program stops when the
 * table is full. The lock is given back only when it is safe:
 *   - the lock belongs to this address (a copy of the structure at another address does not give it back);
 *   - no thread holds it (a lock that is held is retired with the program, as before). */
static void cs_delete(uint32_t cs) {
    pthread_mutex_lock(&cs_alloc_lock);
    uint32_t k = __atomic_load_n((uint32_t *)G(cs + 16), __ATOMIC_ACQUIRE);
    if (k && k <= cs_count) {
        HostCS *h = &cs_chunks[k / CS_CHUNK][k % CS_CHUNK];
        if (h->owner == cs && !h->is_free && pthread_mutex_trylock(&h->m) == 0) {
            /* the mutex is recursive: a RecursionCount above 0 tells that this thread held it before the trylock */
            bool held = rd32(cs + 8) != 0;
            pthread_mutex_unlock(&h->m);
            if (!held) {
                __atomic_store_n((uint32_t *)G(cs + 16), 0, __ATOMIC_RELEASE);
                h->owner = 0;
                h->is_free = true;
                h->next_free = cs_free;
                cs_free = k;
            }
        }
    }
    pthread_mutex_unlock(&cs_alloc_lock);
}

static HostCS *cs_get(uint32_t cs) {
    uint32_t k = __atomic_load_n((uint32_t *)G(cs + 16), __ATOMIC_ACQUIRE);
    if (!k || k > cs_count) {
        /* a critical section that was never initialized (zeroed static storage): initialize it once */
        static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
        pthread_mutex_lock(&m);
        k = rd32(cs + 16);
        if (!k || k > cs_count) {
            k = cs_alloc(cs);
            __atomic_store_n((uint32_t *)G(cs + 16), k, __ATOMIC_RELEASE);
        }
        pthread_mutex_unlock(&m);
    }
    return &cs_chunks[k / CS_CHUNK][k % CS_CHUNK];
}

static void cs_init(uint32_t cs, uint32_t spin) {
    wr32(cs + 0, 0xFFFFFFFFu);   /* DebugInfo */
    wr32(cs + 4, 0xFFFFFFFFu);   /* LockCount: -1 = free */
    wr32(cs + 8, 0);             /* RecursionCount */
    wr32(cs + 12, 0);            /* OwningThread */
    wr32(cs + 16, cs_alloc(cs));   /* LockSemaphore: host lock index */
    wr32(cs + 20, spin);         /* SpinCount */
}

STDCALL(kernel32, InitializeCriticalSection, 1) { cs_init(ARG(0), 0); return 0; }
STDCALL(kernel32, InitializeCriticalSectionAndSpinCount, 2) { cs_init(ARG(0), ARG(1)); return 1; }
STDCALL(kernel32, SetCriticalSectionSpinCount, 2) { uint32_t o = rd32(ARG(0) + 20); wr32(ARG(0) + 20, ARG(1)); return o; }
STDCALL(kernel32, DeleteCriticalSection, 1) { cs_delete(ARG(0)); return 0; }
STDCALL(kernel32, EnterCriticalSection, 1) {
    uint32_t cs = ARG(0);
    HostCS *h = cs_get(cs);
    pthread_mutex_lock(&h->m);
    wr32(cs + 12, rt_current()->tid);
    wr32(cs + 8, rd32(cs + 8) + 1);
    return 0;
}
STDCALL(kernel32, TryEnterCriticalSection, 1) {
    uint32_t cs = ARG(0);
    HostCS *h = cs_get(cs);
    if (pthread_mutex_trylock(&h->m) != 0) return 0;
    wr32(cs + 12, rt_current()->tid);
    wr32(cs + 8, rd32(cs + 8) + 1);
    return 1;
}
STDCALL(kernel32, LeaveCriticalSection, 1) {
    uint32_t cs = ARG(0);
    HostCS *h = cs_get(cs);
    uint32_t r = rd32(cs + 8);
    if (r) {
        wr32(cs + 8, r - 1);
        if (r == 1) wr32(cs + 12, 0);
    }
    pthread_mutex_unlock(&h->m);
    return 0;
}

/* ================================================================ interlocked */
#define IP(a) ((uint32_t *)G(a))
STDCALL(kernel32, InterlockedIncrement, 1) { return __atomic_add_fetch(IP(ARG(0)), 1, __ATOMIC_SEQ_CST); }
STDCALL(kernel32, InterlockedDecrement, 1) { return __atomic_sub_fetch(IP(ARG(0)), 1, __ATOMIC_SEQ_CST); }
STDCALL(kernel32, InterlockedExchange, 2) { return __atomic_exchange_n(IP(ARG(0)), ARG(1), __ATOMIC_SEQ_CST); }
STDCALL(kernel32, InterlockedExchangeAdd, 2) { return __atomic_fetch_add(IP(ARG(0)), ARG(1), __ATOMIC_SEQ_CST); }
STDCALL(kernel32, InterlockedCompareExchange, 3) {
    uint32_t exp = ARG(2);
    __atomic_compare_exchange_n(IP(ARG(0)), &exp, ARG(1), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return exp;
}

/* ================================================================ TLS */
#define TLS_SLOTS 1088
static uint8_t tls_used[TLS_SLOTS];
static pthread_mutex_t tls_lock = PTHREAD_MUTEX_INITIALIZER;

STDCALL(kernel32, TlsAlloc, 0) {
    pthread_mutex_lock(&tls_lock);
    for (uint32_t k = 0; k < TLS_SLOTS; k++)
        if (!tls_used[k]) {
            tls_used[k] = 1;
            pthread_mutex_unlock(&tls_lock);
            return k;
        }
    pthread_mutex_unlock(&tls_lock);
    return 0xFFFFFFFFu;   /* TLS_OUT_OF_INDEXES */
}
STDCALL(kernel32, TlsFree, 1) {
    uint32_t k = ARG(0);
    if (k >= TLS_SLOTS) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    pthread_mutex_lock(&tls_lock);
    int used = tls_used[k];
    if (used) { rt_tls_clear_slot(k); tls_used[k] = 0; }
    pthread_mutex_unlock(&tls_lock);
    if (!used) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    return 1;
}
STDCALL(kernel32, TlsGetValue, 1) {
    uint32_t k = ARG(0);
    if (k >= TLS_SLOTS) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    RtThread *t = rt_current();
    t->last_error = 0;   /* TlsGetValue clears the last error on success */
    return __atomic_load_n(&t->tls[k], __ATOMIC_RELAXED);
}
STDCALL(kernel32, TlsSetValue, 2) {
    uint32_t k = ARG(0);
    if (k >= TLS_SLOTS) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    RtThread *t = rt_current();
    __atomic_store_n(&t->tls[k], ARG(1), __ATOMIC_RELAXED);
    if (k < 64) wr32(t->teb + 0xE10 + 4 * k, ARG(1));
    return 1;
}

/* ================================================================ threads */
RtThread *rt_thread_spawn(uint32_t start, uint32_t param, uint32_t stack_size, bool suspended,
                          void (*on_exit)(RtThread *, uint32_t), void **resume_token);
void rt_thread_resume(void *token);

/* The thread object comes from t->thread_obj, not from the handle: the game can close the handle (and the
 * number can go to a new object) while the thread runs. The start data (the resume token) is freed when the
 * thread ends. Then the reference of the running thread is released. */
static void thread_exited(RtThread *t, uint32_t code) {
    Obj *o = t->thread_obj;
    pthread_mutex_lock(&wait_lock);
    if (o) { o->exit_code = code; o->signaled = 1; o->resume_token = NULL; o->thread = NULL; }
    wait_signal_all();
    pthread_mutex_unlock(&wait_lock);
    t->thread_obj = NULL;
    if (o) obj_release(o);
}

uint32_t rt_create_thread(uint32_t start, uint32_t param, uint32_t stack, uint32_t flags, uint32_t tid_out) {
    Obj *o;
    uint32_t h = h_new(H_THREAD, &o);
    if (!h) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    o->exit_code = 259;   /* STILL_ACTIVE */
    h_ref(o);             /* the running thread's own reference */
    bool susp = (flags & 4) != 0;
    /* the thread must know its handle before it can exit, so create it suspended internally */
    void *tok;
    RtThread *t = rt_thread_spawn(start, param, (flags & 0x10000) ? stack : (stack > 0x100000 ? stack : 0x100000), true, thread_exited, &tok);
    t->handle = h;
    t->thread_obj = o;
    o->thread = t;
    o->resume_token = tok;
    o->suspend_count = susp ? 1 : 0;
    if (tid_out) wr32(tid_out, t->tid);
    if (!susp) rt_thread_resume(tok);
    return h;
}

STDCALL(kernel32, CreateThread, 6) { return rt_create_thread(ARG(2), ARG(3), ARG(1), ARG(4), ARG(5)); }
STDCALL(kernel32, ResumeThread, 1) {
    Obj *o = h_get(ARG(0), H_THREAD);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0xFFFFFFFFu; }
    pthread_mutex_lock(&wait_lock);
    int prev = o->suspend_count;
    if (o->suspend_count > 0 && --o->suspend_count == 0 && o->resume_token) {
        rt_thread_resume(o->resume_token);
        o->resume_token = NULL;
    }
    pthread_mutex_unlock(&wait_lock);
    return (uint32_t)prev;
}
STDCALL(kernel32, SuspendThread, 1) {
    Obj *o = h_get(ARG(0), H_THREAD);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0xFFFFFFFFu; }
    /* Suspending a running host thread asynchronously is not possible with POSIX threads. A thread that
     * has not started yet stays parked; for a running thread the request is refused. */
    pthread_mutex_lock(&wait_lock);
    if (o->resume_token) { uint32_t prev = (uint32_t)o->suspend_count++; pthread_mutex_unlock(&wait_lock); return prev; }
    pthread_mutex_unlock(&wait_lock);
    rt_log("SuspendThread on a running thread is not supported; refused");
    rt_set_last_error(ERROR_NOT_SUPPORTED);
    return 0xFFFFFFFFu;
}
STDCALL(kernel32, GetExitCodeThread, 2) {
    Obj *o = h_get(ARG(0), H_THREAD);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    pthread_mutex_lock(&wait_lock);
    wr32(ARG(1), o->exit_code);
    pthread_mutex_unlock(&wait_lock);
    return 1;
}
RAW(kernel32, ExitThread) { rt_thread_exit_current(ARG(0)); }
STDCALL(kernel32, TerminateThread, 2) {
    rt_log("TerminateThread is not supported (threads cannot be killed safely); refused");
    rt_set_last_error(ERROR_NOT_SUPPORTED);
    return 0;
}
STDCALL(kernel32, GetCurrentThread, 0) { return PSEUDO_THREAD; }
STDCALL(kernel32, GetCurrentThreadId, 0) { return rt_current()->tid; }
STDCALL(kernel32, GetCurrentProcess, 0) { return PSEUDO_PROCESS; }
STDCALL(kernel32, GetCurrentProcessId, 0) { return (uint32_t)getpid(); }
STDCALL(kernel32, GetProcessId, 1) { return (uint32_t)getpid(); }
STDCALL(kernel32, SetThreadPriority, 2) { return 1; }          /* scheduling hints: accepted */
STDCALL(kernel32, GetThreadPriority, 1) { return 0; }
STDCALL(kernel32, SetThreadAffinityMask, 2) { return 1; }
STDCALL(kernel32, SetThreadIdealProcessor, 2) { return 0; }
STDCALL(kernel32, SetPriorityClass, 2) { return 1; }
STDCALL(kernel32, GetPriorityClass, 1) { return 0x20; }        /* NORMAL_PRIORITY_CLASS */
STDCALL(kernel32, GetProcessAffinityMask, 3) {
    uint32_t n = (uint32_t)sysconf(_SC_NPROCESSORS_ONLN);
    uint32_t m = n >= 32 ? 0xFFFFFFFFu : (1u << n) - 1;
    wr32(ARG(1), m);
    wr32(ARG(2), m);
    return 1;
}
STDCALL(kernel32, SetProcessAffinityMask, 2) { return 1; }

/* ================================================================ sleep */
static void sleep_ms(uint32_t ms) {
    if (ms == 0) { sched_yield(); return; }
    struct timespec ts = {(time_t)(ms / 1000), (long)(ms % 1000) * 1000000L};
    while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {}
}
STDCALL(kernel32, Sleep, 1) { sleep_ms(ARG(0)); return 0; }
STDCALL(kernel32, SleepEx, 2) { sleep_ms(ARG(0)); return 0; }
