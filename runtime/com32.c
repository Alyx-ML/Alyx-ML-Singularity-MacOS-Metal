#include "com32.h"

#define COM_MAGIC 0xC0C0A32Bu
#define NOBJ (1 << 20)
static ComObj **objs;
static uint32_t nobj = 1, free_head;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;

/* Vtable slot i of every class is the same thunk: slot_fn[i] reads the class from `this` (stack
 * argument 0), because the thunks of this runtime have no context value. */
#define MAX_METHODS 128
static void trampoline(CPU *c, int idx) {
    ComObj *self = com_host(ARG(0));
    if (!self) rt_fatal("[com] method %d called on 0x%x, which is not an object of the runtime", idx, ARG(0));
    if (idx >= self->cls->nmethods) rt_fatal("[com] %s has no method %d", self->cls->name, idx);
    const ComMethod *m = &self->cls->methods[idx];
    uint32_t r;
    if (m->fn) r = m->fn(c, self, m);
    else {
        static const char *seen[1024]; static int nseen;
        static pthread_mutex_t smu = PTHREAD_MUTEX_INITIALIZER;
        int known = 0;
        pthread_mutex_lock(&smu);
        for (int i = 0; i < nseen; i++) if (seen[i] == m->name) known = 1;
        if (!known && nseen < 1024) seen[nseen++] = m->name;
        pthread_mutex_unlock(&smu);
        if (!known) rt_log("[com] unimplemented %s::%s -> 0x%x", self->cls->name, m->name, m->dflt);
        r = m->dflt;
    }
    static int trace = -1;
    if (trace < 0) trace = getenv("RT_TRACE_COM") != NULL;
    if (trace) {
        char args[96] = ""; size_t n = 0;
        for (int i = 1; i < m->nargs && n < sizeof args - 12; i++) n += (size_t)snprintf(args + n, sizeof args - n, "%s%x", i > 1 ? "," : "", ARG(i));
        rt_log("[com] %s::%s(%s) -> 0x%x", self->cls->name, m->name, args, r);
    }
    c->eax = r;
    c->esp += 4u + 4u * m->nargs;   /* stdcall: the return address and the arguments, `this` included */
}
#define SLOT1(g, k) static void slot_##g##_##k(CPU *restrict c) { trampoline(c, (g) * 8 + (k)); }
#define SLOT8(g) SLOT1(g, 0) SLOT1(g, 1) SLOT1(g, 2) SLOT1(g, 3) SLOT1(g, 4) SLOT1(g, 5) SLOT1(g, 6) SLOT1(g, 7)
SLOT8(0) SLOT8(1) SLOT8(2) SLOT8(3) SLOT8(4) SLOT8(5) SLOT8(6) SLOT8(7)
SLOT8(8) SLOT8(9) SLOT8(10) SLOT8(11) SLOT8(12) SLOT8(13) SLOT8(14) SLOT8(15)
#define REF1(g, k) slot_##g##_##k,
#define REF8(g) REF1(g, 0) REF1(g, 1) REF1(g, 2) REF1(g, 3) REF1(g, 4) REF1(g, 5) REF1(g, 6) REF1(g, 7)
static const GFn slot_fn[MAX_METHODS] = { REF8(0) REF8(1) REF8(2) REF8(3) REF8(4) REF8(5) REF8(6) REF8(7)
                                         REF8(8) REF8(9) REF8(10) REF8(11) REF8(12) REF8(13) REF8(14) REF8(15) };

static uint32_t build_vtable(const ComClass *cls) {
    if (cls->nmethods > MAX_METHODS) rt_fatal("[com] %s has %d methods (at most %d)", cls->name, cls->nmethods, MAX_METHODS);
    uint32_t vt = gcalloc((uint32_t)cls->nmethods, 4);
    if (!vt) rt_fatal("[com] out of guest memory for the vtable of %s", cls->name);
    for (int i = 0; i < cls->nmethods; i++) {
        char nm[16]; snprintf(nm, sizeof nm, "slot%d", i);
        wr32(vt + 4u * (uint32_t)i, rt_thunk_address(slot_fn[i], "com", nm));
    }
    return vt;
}

uint32_t com_wrap(ComObj *o, const ComClass *cls) {
    pthread_mutex_lock(&mu);
    if (!objs) {
        ComObj **t = calloc(NOBJ, sizeof *t);
        if (!t) rt_fatal("[com] out of memory for the object table");
        __atomic_store_n(&objs, t, __ATOMIC_RELEASE);
    }
    if (!cls->vtable) ((ComClass *)cls)->vtable = build_vtable(cls);
    uint32_t idx;
    if (free_head) { idx = free_head; free_head = (uint32_t)(uintptr_t)__atomic_load_n(&objs[idx], __ATOMIC_RELAXED); }
    else { if (nobj >= NOBJ) rt_fatal("too many COM objects"); idx = nobj; }
    __atomic_store_n(&objs[idx], o, __ATOMIC_RELEASE);
    if (idx == nobj) __atomic_store_n(&nobj, idx + 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&mu);
    o->cls = cls; o->refs = 1;
    o->guest = gcalloc(1, 16);
    if (!o->guest) rt_fatal("[com] out of guest memory for a %s object", cls->name);
    wr32(o->guest, cls->vtable); wr32(o->guest + 4, COM_MAGIC); wr32(o->guest + 8, idx);
    return o->guest;
}

/* com_host runs for each method call of the guest, so it does not take the mutex: the table, nobj and the entries are
 * read and written with atomic operations (the writers still hold the mutex among themselves). */
ComObj *com_host(uint32_t g) {
    if (!g || rd32(g + 4) != COM_MAGIC) return NULL;
    uint32_t idx = rd32(g + 8);
    ComObj **t = __atomic_load_n(&objs, __ATOMIC_ACQUIRE);
    if (!t || !idx || idx >= __atomic_load_n(&nobj, __ATOMIC_ACQUIRE)) return NULL;
    return __atomic_load_n(&t[idx], __ATOMIC_ACQUIRE);
}

uint32_t com_addref(ComObj *o) { return (uint32_t)__atomic_add_fetch(&o->refs, 1, __ATOMIC_SEQ_CST); }
uint32_t com_release(ComObj *o) {
    int r = __atomic_sub_fetch(&o->refs, 1, __ATOMIC_SEQ_CST);
    if (r == 0) {
        uint32_t g = o->guest, idx = rd32(g + 8);
        if (o->cls->destroy) o->cls->destroy(o);
        pthread_mutex_lock(&mu);
        __atomic_store_n(&objs[idx], (ComObj *)(uintptr_t)free_head, __ATOMIC_RELEASE); free_head = idx;
        pthread_mutex_unlock(&mu);
        wr32(g + 4, 0);
        gfree(g);
    }
    return (uint32_t)(r < 0 ? 0 : r);
}
void com_unwrap_free(ComObj *o) {
    uint32_t g = o->guest, idx = rd32(g + 8);
    pthread_mutex_lock(&mu);
    __atomic_store_n(&objs[idx], (ComObj *)(uintptr_t)free_head, __ATOMIC_RELEASE); free_head = idx;
    pthread_mutex_unlock(&mu);
    wr32(g + 4, 0);
    gfree(g);
}
uint32_t com_QueryInterface(CPU *c, ComObj *self, const ComMethod *m) {
    // the game asks for the interface it already has (or a base): hand back this object
    if (M(2)) { wr32(M(2), self->guest); com_addref(self); }
    return 0;
}
uint32_t com_AddRef(CPU *c, ComObj *self, const ComMethod *m) { return com_addref(self); }
uint32_t com_Release(CPU *c, ComObj *self, const ComMethod *m) { return com_release(self); }
