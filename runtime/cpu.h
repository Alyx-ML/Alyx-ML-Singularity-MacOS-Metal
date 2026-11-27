/* Guest CPU state and guest memory access, shared by the translated code and the runtime.
 *
 * Guest memory: the whole 32-bit guest address space is one 4 GiB reservation at GBASE in the host
 * address space, so guest address a is host address GBASE + a. The runtime maps that reservation at
 * start-up (rt_mem_init) and stops with an error if the range is not free.
 */
#pragma once
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <setjmp.h>

/* 1 TiB: below it, macOS on Apple silicon reserves large ranges (0x10_0000_0000 - 0x70_0000_0000) */
#define GBASE 0x10000000000ull
#define G(a) ((void *)(uintptr_t)(GBASE + (uint32_t)(a)))
#define H2G(p) ((uint32_t)((uintptr_t)(p) - GBASE))

typedef union XMM {
    float f[4];
    double d[2];
    uint8_t b[16];
    int8_t sb[16];
    uint16_t w[8];
    int16_t sw[8];
    uint32_t u[4];
    int32_t i[4];
    uint64_t q[2];
    int64_t sq[2];
} XMM;

struct RtThread;

typedef struct CPU {
    uint32_t eax, ecx, edx, ebx, esp, ebp, esi, edi;
    uint32_t fs_base;            /* guest address of this thread's TEB */
    uint32_t ftop;               /* x87 stack top (0..7) */
    uint16_t fcw, fsw;           /* x87 control word, status word without TOP */
    uint32_t mxcsr;
    double st[8];                /* x87 registers, physical order; extended precision is kept as double */
    XMM xmm[8];
    uint64_t mm[8];
    struct RtThread *thread;     /* runtime per-thread data */
    struct RtFrame *frames;      /* host frames of active functions that own SEH / C++ EH registrations */
} CPU;

/* Exception landing pads. A translated function that installs an SEH or C++ EH registration runs inside
 * a wrapper that records its entry stack pointer (key) and a host jump buffer. When the exception
 * dispatcher (runtime/seh.c) resumes execution in that function at guest address `target`, it sets the
 * guest registers, cuts the frame list back to this frame and jumps here; the wrapper then runs the
 * guest code from `target` (which ends with the function's own return) and returns. */
typedef struct RtFrame {
    struct RtFrame *prev;
    uint32_t key;                /* guest ESP at function entry (address of the return address) */
    uint32_t target;
    jmp_buf jb;
} RtFrame;
void rt_frame_land(CPU *restrict c, RtFrame *f);
#define RT_EH_OWNER(c, body) do { \
        RtFrame fr_; \
        fr_.prev = (c)->frames; fr_.key = (c)->esp; fr_.target = 0; \
        (c)->frames = &fr_; \
        if (_setjmp(fr_.jb)) { rt_frame_land((c), &fr_); (c)->frames = fr_.prev; return; } \
        body(c); \
        (c)->frames = fr_.prev; \
    } while (0)

/* _setjmp3 call sites: the translated caller provides a host jump buffer in its own frame. */
void rt_setjmp3(CPU *restrict c, jmp_buf *host);

/* ---------------------------------------------------------------- memory */
static inline uint8_t rd8(uint32_t a) { return *(const uint8_t *)G(a); }
static inline uint16_t rd16(uint32_t a) { uint16_t v; memcpy(&v, G(a), 2); return v; }
static inline uint32_t rd32(uint32_t a) { uint32_t v; memcpy(&v, G(a), 4); return v; }
static inline uint64_t rd64(uint32_t a) { uint64_t v; memcpy(&v, G(a), 8); return v; }
static inline float rdf(uint32_t a) { float v; memcpy(&v, G(a), 4); return v; }
static inline double rdd(uint32_t a) { double v; memcpy(&v, G(a), 8); return v; }
static inline XMM rdx(uint32_t a) { XMM v; memcpy(&v, G(a), 16); return v; }
static inline XMM rdx64(uint32_t a) { XMM v = {{0}}; memcpy(&v, G(a), 8); return v; }
static inline XMM rdx32(uint32_t a) { XMM v = {{0}}; memcpy(&v, G(a), 4); return v; }
static inline void wr8(uint32_t a, uint8_t v) { *(uint8_t *)G(a) = v; }
static inline void wr16(uint32_t a, uint16_t v) { memcpy(G(a), &v, 2); }
static inline void wr32(uint32_t a, uint32_t v) { memcpy(G(a), &v, 4); }
static inline void wr64(uint32_t a, uint64_t v) { memcpy(G(a), &v, 8); }
static inline void wrf(uint32_t a, float v) { memcpy(G(a), &v, 4); }
static inline void wrd(uint32_t a, double v) { memcpy(G(a), &v, 8); }
static inline void wrx(uint32_t a, XMM v) { memcpy(G(a), &v, 16); }

/* Shared memory in x86 memory order (TSO). x86 makes the stores of one thread visible to other threads in
 * program order, and it does not reorder loads. ARM64 does not, so the translated code uses acquire loads
 * (LDAPR) and release stores (STLR) for 8-, 16- and 32-bit general-purpose memory operands. Accesses
 * relative to esp (the thread's own stack) and fs (its TEB) use rd/wr above.
 * LDAPR and STLR permit an unaligned address only if the access stays in one 16-byte block (FEAT_LSE2);
 * else they cause an alignment fault. An access that crosses a block boundary uses a plain access and
 * a fence: a load followed by an acquire fence, or a release fence followed by a store. */
static inline uint8_t rd8s(uint32_t a) { return __atomic_load_n((const uint8_t *)G(a), __ATOMIC_ACQUIRE); }
static inline void wr8s(uint32_t a, uint8_t v) { __atomic_store_n((uint8_t *)G(a), v, __ATOMIC_RELEASE); }
static inline uint16_t rd16s(uint32_t a) {
    if (__builtin_expect((a & 15u) <= 14u, 1)) return __atomic_load_n((const uint16_t *)G(a), __ATOMIC_ACQUIRE);
    uint16_t v; memcpy(&v, G(a), 2); __atomic_thread_fence(__ATOMIC_ACQUIRE); return v;
}
static inline void wr16s(uint32_t a, uint16_t v) {
    if (__builtin_expect((a & 15u) <= 14u, 1)) { __atomic_store_n((uint16_t *)G(a), v, __ATOMIC_RELEASE); return; }
    __atomic_thread_fence(__ATOMIC_RELEASE); memcpy(G(a), &v, 2);
}
static inline uint32_t rd32s(uint32_t a) {
    if (__builtin_expect((a & 15u) <= 12u, 1)) return __atomic_load_n((const uint32_t *)G(a), __ATOMIC_ACQUIRE);
    uint32_t v; memcpy(&v, G(a), 4); __atomic_thread_fence(__ATOMIC_ACQUIRE); return v;
}
static inline void wr32s(uint32_t a, uint32_t v) {
    if (__builtin_expect((a & 15u) <= 12u, 1)) { __atomic_store_n((uint32_t *)G(a), v, __ATOMIC_RELEASE); return; }
    __atomic_thread_fence(__ATOMIC_RELEASE); memcpy(G(a), &v, 4);
}

/* x87 80-bit extended precision <-> double */
static inline double rd80(uint32_t a) {
    uint64_t m = rd64(a);
    uint16_t se = rd16(a + 8);
    int sign = se >> 15, ex = se & 0x7FFF;
    double v;
    if (ex == 0 && m == 0) v = 0.0;
    else if (ex == 0x7FFF) v = (m << 1) ? NAN : INFINITY;
    else v = ldexp((double)m, ex - 16383 - 63);
    return sign ? -v : v;
}
static inline void wr80(uint32_t a, double v) {
    uint64_t m = 0;
    uint16_t se = signbit(v) ? 0x8000 : 0;
    double av = fabs(v);
    if (av == 0.0) {
    } else if (isinf(av)) {
        se |= 0x7FFF; m = 0x8000000000000000ull;
    } else if (isnan(av)) {
        se |= 0x7FFF; m = 0xC000000000000000ull;
    } else {
        int ex;
        double fr = frexp(av, &ex);           /* av = fr * 2^ex, fr in [0.5, 1) */
        m = (uint64_t)ldexp(fr, 64);
        se |= (uint16_t)(ex - 1 + 16383);
    }
    wr64(a, m);
    wr16(a + 8, se);
}

/* ---------------------------------------------------------------- flags */
#define PF(r) ((uint32_t)!__builtin_parity((uint32_t)(r) & 0xFFu))

/* ---------------------------------------------------------------- x87 */
#define ST(i) (c->st[(c->ftop + (i)) & 7])
#define FPUSH(v) do { double fpv_ = (v); c->ftop = (c->ftop - 1) & 7; c->st[c->ftop] = fpv_; } while (0)
#define FPOP() do { c->ftop = (c->ftop + 1) & 7; } while (0)
#define FSW() ((uint16_t)((c->fsw & ~0x3800u) | ((c->ftop & 7) << 11)))

static inline void fcom(CPU *c, double a, double b) {
    uint16_t s = c->fsw & ~0x4500u;
    if (a != a || b != b) s |= 0x4500u;
    else if (a < b) s |= 0x0100u;
    else if (a == b) s |= 0x4000u;
    c->fsw = s;
}
#define fucom fcom
static inline void fcomi(double a, double b, uint32_t *zf, uint32_t *pf, uint32_t *cf) {
    if (a != a || b != b) { *zf = *pf = *cf = 1; }
    else { *zf = a == b; *pf = 0; *cf = a < b; }
}

static inline double rt_round_mode(uint32_t rc, double v) {
    switch (rc & 3) {
    case 0: return nearbyint(v);
    case 1: return floor(v);
    case 2: return ceil(v);
    default: return trunc(v);
    }
}
/* fist/fistp round by the control word; fisttp (trunc != 0) truncates. Out of range gives the
 * integer indefinite value, as the hardware does with the invalid exception masked. */
static inline int16_t fist16(CPU *c, double v, int trunc_) {
    double r = trunc_ ? trunc(v) : rt_round_mode(c->fcw >> 10, v);
    if (!(r >= -32768.0 && r <= 32767.0)) return (int16_t)0x8000;
    return (int16_t)r;
}
static inline int32_t fist32(CPU *c, double v, int trunc_) {
    double r = trunc_ ? trunc(v) : rt_round_mode(c->fcw >> 10, v);
    if (!(r >= -2147483648.0 && r <= 2147483647.0)) return (int32_t)0x80000000u;
    return (int32_t)r;
}
static inline int64_t fist64(CPU *c, double v, int trunc_) {
    double r = trunc_ ? trunc(v) : rt_round_mode(c->fcw >> 10, v);
    if (!(r >= -9223372036854775808.0 && r < 9223372036854775808.0)) return (int64_t)0x8000000000000000ull;
    return (int64_t)r;
}
static inline double rt_frndint(CPU *c, double v) { return rt_round_mode(c->fcw >> 10, v); }

/* ---------------------------------------------------------------- SSE */
static inline uint32_t rt_cvtt_i32(double v) {
    if (!(v > -2147483649.0 && v < 2147483648.0)) return 0x80000000u;
    return (uint32_t)(int32_t)v;
}
static inline uint32_t rt_cvt_i32(CPU *c, double v) {
    double r = rt_round_mode(c->mxcsr >> 13, v);
    if (!(r >= -2147483648.0 && r <= 2147483647.0)) return 0x80000000u;
    return (uint32_t)(int32_t)r;
}
static inline XMM mmx(uint64_t v) { XMM x = {{0}}; x.q[0] = v; return x; }
static inline uint32_t rt_pmovmskb(XMM x) { uint32_t r = 0; for (int k = 0; k < 16; k++) r |= (uint32_t)(x.b[k] >> 7) << k; return r; }
static inline uint32_t rt_pmovmskb8(uint64_t v) { uint32_t r = 0; for (int k = 0; k < 8; k++) r |= (uint32_t)((v >> (8 * k + 7)) & 1) << k; return r; }
static inline XMM rt_pslldq(XMM x, int n) { XMM r = {{0}}; if (n < 16) memcpy(r.b + n, x.b, 16 - n); return r; }
static inline XMM rt_psrldq(XMM x, int n) { XMM r = {{0}}; if (n < 16) memcpy(r.b, x.b + n, 16 - n); return r; }

/* ---------------------------------------------------------------- control transfer */
#define TAILCALL(call) do { __attribute__((musttail)) return call; } while (0)

typedef void (*GFn)(CPU *restrict c);

void rt_call_ind(CPU *restrict c, uint32_t target);   /* call guest address (return address already pushed) */
/* indirect jump; also detects non-local transfers (static-CRT exception handlers that reset ESP and jump
 * into a function further up the stack) and resumes them in that function's landing pad */
void rt_jump_ind(CPU *restrict c, uint32_t target);
void rt_call(CPU *restrict c, uint32_t target);       /* direct call to an address outside the function table */
void rt_jump(CPU *restrict c, uint32_t target);       /* direct jump to an address outside the function table */
void rt_bad_code(CPU *restrict c, uint32_t addr) __attribute__((noreturn));
void rt_bad_switch(CPU *restrict c, uint32_t addr, uint32_t index) __attribute__((noreturn));
void rt_trap(CPU *restrict c, uint32_t addr, const char *what) __attribute__((noreturn));
void rt_unsupported(CPU *restrict c, uint32_t addr, const char *what) __attribute__((noreturn));
void rt_div_fault(CPU *restrict c, uint32_t addr) __attribute__((noreturn));
void rt_unimpl(CPU *restrict c, const char *name) __attribute__((noreturn));

void rt_rep_movs(uint32_t dst, uint32_t src, uint32_t count, uint32_t width, uint32_t df);
void rt_rep_stos(uint32_t dst, uint32_t value, uint32_t count, uint32_t width, uint32_t df);
uint64_t rt_rdtsc(void);
void rt_cpuid(uint32_t *eax, uint32_t *ebx, uint32_t *ecx, uint32_t *edx);
void rt_ldmxcsr(CPU *c, uint32_t v);
void rt_fldcw(CPU *c, uint16_t v);
void rt_fninit(CPU *c);
void rt_fxam(CPU *c);
void rt_fprem(CPU *c, int ieee);
void rt_fnstenv(CPU *c, uint32_t a);
void rt_fldenv(CPU *c, uint32_t a);
void rt_fnsave(CPU *c, uint32_t a);
void rt_frstor(CPU *c, uint32_t a);
double rt_fbld(uint32_t a);
void rt_fbstp(CPU *c, uint32_t a, double v);
