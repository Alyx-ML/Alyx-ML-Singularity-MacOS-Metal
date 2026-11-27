/* Structured exception handling, C++ exceptions and setjmp/longjmp.
 *
 * Exceptions are dispatched along the guest SEH chain (fs:[0]) exactly as Windows does: every
 * registration's handler is called with the exception record. A handler that accepts the exception
 * resumes the guest at an address inside the function that owns the registration, with that function's
 * EBP and a saved ESP. In translated code that resumption is a host longjmp to the owner's landing pad
 * (RT_EH_OWNER in cpu.h), which then runs the guest code from the resume address.
 *
 * Implemented here: RaiseException, RtlUnwind, Set/UnhandledExceptionFilter, _except_handler4_common
 * (MSVC 2008 SEH), __CxxFrameHandler3 / _CxxThrowException (MSVC C++ EH), _XcptFilter, __CppXcptFilter,
 * terminate, _setjmp3 / longjmp, std::exception and type_info helpers. */
#include "crt.h"
#include "handles.h"
#include <stdio.h>
#include <stdlib.h>

#define EXC_NONCONTINUABLE 0x1u
#define EXC_UNWINDING 0x2u
#define EXC_EXIT_UNWIND 0x4u
#define EXC_TARGET_UNWIND 0x20u
#define CHAIN_END 0xFFFFFFFFu
#define CXX_EXCEPTION 0xE06D7363u

#define DISP_CONTINUE_EXECUTION 0
#define DISP_CONTINUE_SEARCH 1

#define CTX_SIZE 0x2CCu
#define REC_SIZE 80u

static uint32_t teb_head(CPU *c) { return rd32(c->fs_base); }
static void set_teb_head(CPU *c, uint32_t r) { wr32(c->fs_base, r); }

typedef struct Regs { uint32_t eax, ecx, edx, ebx, esp, ebp, esi, edi; } Regs;
static void save_regs(CPU *c, Regs *r) { *r = (Regs){c->eax, c->ecx, c->edx, c->ebx, c->esp, c->ebp, c->esi, c->edi}; }
static void load_regs(CPU *c, const Regs *r) {
    c->eax = r->eax; c->ecx = r->ecx; c->edx = r->edx; c->ebx = r->ebx;
    c->esp = r->esp; c->ebp = r->ebp; c->esi = r->esi; c->edi = r->edi;
}

/* ================================================================ landing */
void rt_frame_land(CPU *restrict c, RtFrame *f) {
    GFn fn = rt_lookup(f->target);
    if (!fn) rt_fatal("exception handling resumes at guest address 0x%08x, which has no translated function", f->target);
    fn(c);
}

/* resume guest execution at `target` with the given EBP and ESP, inside the function whose frame has
 * that EBP (MSVC exception frames always have EBP = entry ESP - 4) */
static void __attribute__((noreturn)) transfer(CPU *c, uint32_t target, uint32_t ebp, uint32_t esp) {
    uint32_t key = ebp + 4;
    RtFrame *f = c->frames;
    while (f && f->key != key) f = f->prev;
    if (!f) rt_fatal("exception handling: no active function owns the frame at EBP 0x%08x (resume address 0x%08x)", ebp, target);
    c->ebp = ebp;
    c->esp = esp;
    f->target = target;
    c->frames = f;
    _longjmp(f->jb, 1);
}

void rt_jump_ind(CPU *restrict c, uint32_t t) {
    RtFrame *f = c->frames;
    if (f && c->esp > f->key) {
        /* ESP moved above the innermost owner: a handler is transferring control up the stack */
        while (f && f->key <= c->esp) f = f->prev;
        if (!f) rt_fatal("indirect jump to 0x%08x moved ESP to 0x%08x, above every active frame", t, c->esp);
        f->target = t;
        c->frames = f;
        _longjmp(f->jb, 1);
    }
    rt_call_ind(c, t);
}

/* ================================================================ guest calls with a set EBP */
static uint32_t call_with_ebp(CPU *c, uint32_t fn, uint32_t ebp, int nargs, const uint32_t *args) {
    Regs r;
    save_regs(c, &r);
    c->ebp = ebp;
    uint32_t v = rt_invoke(c, fn, nargs, args);
    load_regs(c, &r);
    return v;
}
static uint32_t call_handler(CPU *c, uint32_t handler, uint32_t rec, uint32_t frame, uint32_t ctx, uint32_t dc) {
    Regs r;
    save_regs(c, &r);
    uint32_t a[4] = {rec, frame, ctx, dc};
    uint32_t v = rt_invoke(c, handler, 4, a);
    load_regs(c, &r);
    return v;
}
static uint32_t call_this(CPU *c, uint32_t fn, uint32_t self, int nargs, const uint32_t *args) {
    Regs r;
    save_regs(c, &r);
    uint32_t v = rt_invoke_thiscall(c, fn, self, nargs, args);
    load_regs(c, &r);
    return v;
}

/* ================================================================ records */
static void fill_context(CPU *c, uint32_t ctx, uint32_t eip, uint32_t esp) {
    memset(G(ctx), 0, CTX_SIZE);
    wr32(ctx + 0x00, 0x1003Fu);   /* CONTEXT_FULL | FLOATING_POINT | DEBUG | EXTENDED */
    wr32(ctx + 0x1C, c->fcw);
    wr32(ctx + 0x20, (uint32_t)((c->fsw & ~0x3800u) | ((c->ftop & 7) << 11)));
    wr32(ctx + 0x90, 0x3B);
    wr32(ctx + 0x8C, 0);
    wr32(ctx + 0x94, 0x23); wr32(ctx + 0x98, 0x23);
    wr32(ctx + 0x9C, c->edi); wr32(ctx + 0xA0, c->esi); wr32(ctx + 0xA4, c->ebx);
    wr32(ctx + 0xA8, c->edx); wr32(ctx + 0xAC, c->ecx); wr32(ctx + 0xB0, c->eax);
    wr32(ctx + 0xB4, c->ebp); wr32(ctx + 0xB8, eip); wr32(ctx + 0xBC, 0x1B);
    wr32(ctx + 0xC0, 0x202); wr32(ctx + 0xC4, esp); wr32(ctx + 0xC8, 0x23);
    wr32(ctx + 0xCC + 0x18, c->mxcsr);
}

static uint32_t top_filter;

/* walk the chain; returns only if a handler asked to continue execution */
static void dispatch(CPU *c, uint32_t rec, uint32_t ctx) {
    uint32_t code = rd32(rec), addr = rd32(rec + 12);
    RtThread *t = c->thread;
    uint32_t lo = rd32(t->teb + 8), hi = rd32(t->teb + 4);
    for (uint32_t r = teb_head(c); r != CHAIN_END && r; r = rd32(r)) {
        if (r < lo || r + 8 > hi || (r & 3)) {
            rt_log("exception 0x%08x: registration 0x%08x is outside the stack [0x%08x, 0x%08x)", code, r, lo, hi);
            wr32(rec + 4, rd32(rec + 4) | 0x8u);   /* EXCEPTION_STACK_INVALID */
            break;
        }
        uint32_t d = call_handler(c, rd32(r + 4), rec, r, ctx, 0);
        if (d == DISP_CONTINUE_EXECUTION) {
            if (rd32(rec + 4) & EXC_NONCONTINUABLE)
                rt_fatal("exception 0x%08x at 0x%08x: a handler tried to continue a noncontinuable exception", code, addr);
            return;
        }
        if (d != DISP_CONTINUE_SEARCH && d != 2 && d != 3)
            rt_fatal("exception 0x%08x: handler 0x%08x returned invalid disposition %u", code, rd32(r + 4), d);
    }
    /* unhandled: the top-level filter decides */
    uint32_t ptrs = c->esp - 16;
    c->esp -= 16;
    wr32(ptrs, rec);
    wr32(ptrs + 4, ctx);
    int32_t v = 1;
    if (top_filter) {
        Regs rr;
        save_regs(c, &rr);
        v = (int32_t)rt_invoke(c, top_filter, 1, &ptrs);
        load_regs(c, &rr);
    }
    c->esp += 16;
    if (v == -1) return;   /* EXCEPTION_CONTINUE_EXECUTION */
    if (code == CXX_EXCEPTION && rd32(rec + 16) >= 3) {
        uint32_t ti = rd32(rec + 20 + 8);
        uint32_t cta = ti ? rd32(ti + 12) : 0;
        uint32_t ct0 = cta && rd32(cta) ? rd32(cta + 4) : 0;
        uint32_t td = ct0 ? rd32(ct0 + 4) : 0;
        rt_fatal("unhandled C++ exception of type %s thrown near 0x%08x", td ? (const char *)G(td + 8) : "?", addr);
    }
    rt_fatal("unhandled exception 0x%08x at 0x%08x", code, addr);
}

/* raise from native code on behalf of the guest: record and context live on the guest stack */
static void raise_exc(CPU *c, uint32_t code, uint32_t flags, uint32_t n, const uint32_t *params, uint32_t eip, uint32_t esp_after) {
    Regs r;
    save_regs(c, &r);
    c->esp = (c->esp - (CTX_SIZE + REC_SIZE + 64)) & ~15u;
    uint32_t ctx = c->esp, rec = ctx + CTX_SIZE;
    fill_context(c, ctx, eip, esp_after);
    memset(G(rec), 0, REC_SIZE);
    wr32(rec + 0, code);
    wr32(rec + 4, flags & EXC_NONCONTINUABLE);
    wr32(rec + 12, eip);
    if (n > 15) n = 15;
    wr32(rec + 16, n);
    for (uint32_t k = 0; k < n; k++) wr32(rec + 20 + 4 * k, params[k]);
    dispatch(c, rec, ctx);
    load_regs(c, &r);
}

STDCALL(kernel32, RaiseException, 4) {
    uint32_t n = ARG(2), p = ARG(3), params[15];
    if (n > 15) n = 15;
    for (uint32_t k = 0; k < n && p; k++) params[k] = rd32(p + 4 * k);
    raise_exc(c, ARG(0), ARG(1), p ? n : 0, params, rd32(c->esp), c->esp + 4 + 16);
    return 0;
}

STDCALL(kernel32, SetUnhandledExceptionFilter, 1) { uint32_t o = top_filter; top_filter = ARG(0); return o; }
static uint32_t unhandled_filter(CPU *c, uint32_t ptrs);
STDCALL(kernel32, UnhandledExceptionFilter, 1) { return unhandled_filter(c, ARG(0)); }

/* RtlUnwind(TargetFrame, TargetIp, ExceptionRecord, ReturnValue) */
static void unwind_to(CPU *c, uint32_t target, uint32_t rec_in) {
    Regs r;
    save_regs(c, &r);
    uint32_t rec = rec_in;
    uint32_t ctxa = 0;
    c->esp = (c->esp - (CTX_SIZE + REC_SIZE + 64)) & ~15u;
    ctxa = c->esp;
    fill_context(c, ctxa, 0, r.esp);
    if (!rec) {
        rec = ctxa + CTX_SIZE;
        memset(G(rec), 0, REC_SIZE);
        wr32(rec, 0xC0000027u);   /* STATUS_UNWIND */
    }
    wr32(rec + 4, rd32(rec + 4) | EXC_UNWINDING | (target ? 0 : EXC_EXIT_UNWIND));
    for (uint32_t f = teb_head(c); f != CHAIN_END && f; f = teb_head(c)) {
        if (f == target) {
            wr32(rec + 4, rd32(rec + 4) | EXC_TARGET_UNWIND);
            break;
        }
        if (target && f > target) rt_fatal("RtlUnwind: target frame 0x%08x is not on the registration chain", target);
        uint32_t d = call_handler(c, rd32(f + 4), rec, f, ctxa, 0);
        if (d != DISP_CONTINUE_SEARCH && d != 3) rt_fatal("RtlUnwind: handler 0x%08x returned disposition %u", rd32(f + 4), d);
        set_teb_head(c, rd32(f));
    }
    wr32(rec + 4, rd32(rec + 4) & ~(EXC_UNWINDING | EXC_EXIT_UNWIND | EXC_TARGET_UNWIND));
    load_regs(c, &r);
}
STDCALL(kernel32, RtlUnwind, 4) {
    uint32_t ret = rd32(c->esp), target_ip = ARG(1);
    if (target_ip && target_ip != ret) rt_fatal("RtlUnwind with a target address (0x%08x) other than its return address is not supported", target_ip);
    uint32_t keep_eax = ARG(3);
    unwind_to(c, ARG(0), ARG(2));
    return keep_eax;
}

/* ================================================================ MSVC 2008 SEH (EH4) */
static void check_cookie(uint32_t cookie_p, uint32_t value, const char *what) {
    if (value != rd32(cookie_p)) rt_fatal("security check failed (%s): the stack was corrupted", what);
}
static void eh4_check(uint32_t scope, uint32_t ebp, uint32_t cookie_p) {
    int32_t gs = (int32_t)rd32(scope + 0), gsx = (int32_t)rd32(scope + 4), eh = (int32_t)rd32(scope + 8), ehx = (int32_t)rd32(scope + 12);
    if (gs != -2) check_cookie(cookie_p, rd32(ebp + (uint32_t)gs) ^ (ebp + (uint32_t)gsx), "GS cookie");
    check_cookie(cookie_p, rd32(ebp + (uint32_t)eh) ^ (ebp + (uint32_t)ehx), "EH cookie");
}
static void eh4_local_unwind(CPU *c, uint32_t reg, uint32_t scope, uint32_t ebp, int32_t to) {
    for (;;) {
        int32_t lvl = (int32_t)rd32(reg + 12);
        if (lvl == -2 || lvl == to) break;
        uint32_t e = scope + 16 + 12u * (uint32_t)lvl;
        wr32(reg + 12, rd32(e));   /* enclosing level */
        if (!rd32(e + 4) && rd32(e + 8)) call_with_ebp(c, rd32(e + 8), ebp, 0, NULL);   /* __finally */
    }
}
CRT(_except_handler4_common) {
    uint32_t cookie_p = ARG(0), rec = ARG(2), reg = ARG(3);
    uint32_t ebp = reg + 0x10;
    uint32_t scope = rd32(reg + 8) ^ rd32(cookie_p);
    eh4_check(scope, ebp, cookie_p);
    if (rd32(rec + 4) & (EXC_UNWINDING | EXC_EXIT_UNWIND)) {
        if ((int32_t)rd32(reg + 12) != -2) {
            eh4_local_unwind(c, reg, scope, ebp, -2);
            eh4_check(scope, ebp, cookie_p);
        }
        return DISP_CONTINUE_SEARCH;
    }
    /* exception pointers for GetExceptionInformation() in filters: [ebp-0x14] */
    uint32_t ptrs = (c->esp - 32) & ~15u;
    c->esp = ptrs;
    wr32(ptrs, rec);
    wr32(ptrs + 4, ARG(4));
    wr32(reg - 4, ptrs);
    for (int32_t lvl = (int32_t)rd32(reg + 12); lvl != -2;) {
        uint32_t e = scope + 16 + 12u * (uint32_t)lvl;
        uint32_t filter = rd32(e + 4);
        if (filter) {
            int32_t v = (int32_t)call_with_ebp(c, filter, ebp, 0, NULL);
            if (v < 0) { c->esp = ptrs + 32; return DISP_CONTINUE_EXECUTION; }
            if (v > 0) {
                unwind_to(c, reg, rec);
                eh4_local_unwind(c, reg, scope, ebp, lvl);
                eh4_check(scope, ebp, cookie_p);
                wr32(reg + 12, rd32(e));
                transfer(c, rd32(e + 8), ebp, rd32(reg - 8));
            }
        }
        lvl = (int32_t)rd32(e);
    }
    c->esp = ptrs + 32;
    return DISP_CONTINUE_SEARCH;
}

/* ================================================================ C++ exceptions (MSVC) */
static uint32_t adjust_pointer(uint32_t obj, uint32_t pmd) {
    int32_t mdisp = (int32_t)rd32(pmd), pdisp = (int32_t)rd32(pmd + 4), vdisp = (int32_t)rd32(pmd + 8);
    uint32_t r = obj + (uint32_t)mdisp;
    if (pdisp >= 0) {
        uint32_t vbt = rd32(obj + (uint32_t)pdisp);
        r += rd32(vbt + (uint32_t)vdisp) + (uint32_t)pdisp;
    }
    return r;
}

static bool type_match(uint32_t ht, uint32_t ct, uint32_t ti) {
    uint32_t hadj = rd32(ht), htype = rd32(ht + 4);
    if (!htype || !rd8(htype + 8)) return true;   /* catch (...) */
    uint32_t ctype = rd32(ct + 4);
    if (htype != ctype && strcmp((const char *)G(htype + 8), (const char *)G(ctype + 8)) != 0) return false;
    uint32_t props = rd32(ct);
    if ((props & 2) && !(hadj & 8)) return false;           /* by reference only */
    uint32_t attr = rd32(ti);
    if ((attr & 1) && !(hadj & 1)) return false;            /* const */
    if ((attr & 2) && !(hadj & 2)) return false;            /* volatile */
    return true;
}

static void cxx_unwind_to_state(CPU *c, uint32_t reg, uint32_t fi, int32_t target) {
    uint32_t ebp = reg + 0xC;
    uint32_t umap = rd32(fi + 8);
    int32_t maxs = (int32_t)rd32(fi + 4);
    int32_t cur = (int32_t)rd32(reg + 8);
    while (cur != target) {
        if (cur < -1 || cur >= maxs) rt_fatal("C++ unwind: frame state %d is outside the unwind map (%d states)", cur, maxs);
        uint32_t e = umap + 8u * (uint32_t)cur;
        int32_t next = (int32_t)rd32(e);
        uint32_t action = rd32(e + 4);
        wr32(reg + 8, (uint32_t)next);
        if (action) call_with_ebp(c, action, ebp, 0, NULL);
        cur = next;
    }
    wr32(reg + 8, (uint32_t)target);
}

static void build_catch_object(CPU *c, uint32_t reg, uint32_t ht, uint32_t ct, uint32_t obj) {
    uint32_t hadj = rd32(ht), htype = rd32(ht + 4), disp = rd32(ht + 8);
    if (!htype || !rd8(htype + 8) || !disp) return;
    uint32_t dst = reg + 0xC + disp;
    uint32_t props = rd32(ct);
    if (hadj & 8) { wr32(dst, adjust_pointer(obj, ct + 8)); return; }   /* by reference */
    if (props & 1) {                                                     /* simple type */
        uint32_t size = rd32(ct + 20);
        memcpy(G(dst), G(obj), size);
        if (size == 4 && rd32(dst)) wr32(dst, adjust_pointer(rd32(dst), ct + 8));   /* pointer types */
        return;
    }
    uint32_t copy = rd32(ct + 24);
    uint32_t src = adjust_pointer(obj, ct + 8);
    if (!copy) { memcpy(G(dst), G(src), rd32(ct + 20)); return; }
    if (props & 4) { uint32_t a[2] = {src, 1}; call_this(c, copy, dst, 2, a); }   /* virtual bases */
    else call_this(c, copy, dst, 1, &src);
}

/* __CxxFrameHandler3(rec, reg, ctx, dc) with EAX = FuncInfo */
CRT(__CxxFrameHandler3) {
    uint32_t fi = c->eax, rec = ARG(0), reg = ARG(1);
    uint32_t magic = rd32(fi) & 0x1FFFFFFFu;
    if (magic < 0x19930520u || magic > 0x19930522u) rt_fatal("__CxxFrameHandler3: unknown FuncInfo version 0x%08x", magic);
    uint32_t flags = rd32(rec + 4), code = rd32(rec);
    if (flags & (EXC_UNWINDING | EXC_EXIT_UNWIND)) {
        if ((int32_t)rd32(fi + 4) > 0 && (int32_t)rd32(reg + 8) > -1) cxx_unwind_to_state(c, reg, fi, -1);
        return DISP_CONTINUE_SEARCH;
    }
    uint32_t ntry = rd32(fi + 12), tmap = rd32(fi + 16);
    if (!ntry) return DISP_CONTINUE_SEARCH;
    bool cxx = code == CXX_EXCEPTION && rd32(rec + 16) == 3 &&
               (rd32(rec + 20) == 0x19930520u || rd32(rec + 20) == 0x19930521u || rd32(rec + 20) == 0x19930522u);
    bool ehs = magic >= 0x19930522u && (rd32(fi + 32) & 1);   /* /EHs: catch(...) ignores SEH exceptions */
    if (!cxx && ehs) return DISP_CONTINUE_SEARCH;
    uint32_t obj = cxx ? rd32(rec + 24) : 0, ti = cxx ? rd32(rec + 28) : 0;
    int32_t cur = (int32_t)rd32(reg + 8);
    for (uint32_t k = 0; k < ntry; k++) {
        uint32_t tb = tmap + 20 * k;
        int32_t lo = (int32_t)rd32(tb), hi = (int32_t)rd32(tb + 4);
        if (cur < lo || cur > hi) continue;
        uint32_t nh = rd32(tb + 12), harr = rd32(tb + 16);
        for (uint32_t h = 0; h < nh; h++) {
            uint32_t ht = harr + 16 * h;
            uint32_t ct = 0;
            bool match = false;
            if (cxx) {
                uint32_t cta = rd32(ti + 12), n = rd32(cta);
                for (uint32_t j = 0; j < n && !match; j++) {
                    ct = rd32(cta + 4 + 4 * j);
                    match = type_match(ht, ct, ti);
                }
            } else {
                uint32_t htype = rd32(ht + 4);
                match = !htype || !rd8(htype + 8);   /* only catch (...) */
            }
            if (!match) continue;
            /* found: unwind the frames above, build the catch object, unwind this frame, run the catch */
            unwind_to(c, reg, rec);
            if (cxx) build_catch_object(c, reg, ht, ct, obj);
            cxx_unwind_to_state(c, reg, fi, lo);
            wr32(reg + 8, (uint32_t)(hi + 1));
            RtThread *t = c->thread;
            uint32_t save_obj = t->cur_exc_obj, save_ti = t->cur_exc_info;
            t->cur_exc_obj = obj;
            t->cur_exc_info = ti;
            uint32_t cont = call_with_ebp(c, rd32(ht + 12), reg + 0xC, 0, NULL);
            t->cur_exc_obj = save_obj;
            t->cur_exc_info = save_ti;
            if (cxx && rd32(ti + 4)) call_this(c, rd32(ti + 4), obj, 0, NULL);   /* destroy the thrown object */
            transfer(c, cont, reg + 0xC, rd32(reg - 4));
        }
    }
    return DISP_CONTINUE_SEARCH;
}

/* _CxxThrowException(object, ThrowInfo): stdcall */
STDCALL_AS(msvcr90, _CxxThrowException, "_CxxThrowException", 2) {
    uint32_t obj = ARG(0), ti = ARG(1);
    if (!obj && !ti) {   /* throw; */
        RtThread *t = c->thread;
        if (!t->cur_exc_info) rt_fatal("rethrow (throw;) with no C++ exception being handled: terminate()");
        obj = t->cur_exc_obj;
        ti = t->cur_exc_info;
    }
    uint32_t p[3] = {0x19930520u, obj, ti};
    raise_exc(c, CXX_EXCEPTION, EXC_NONCONTINUABLE, 3, p, rd32(c->esp), c->esp + 12);
    rt_fatal("C++ exception dispatch returned");
}

/* ================================================================ CRT filters, terminate */
static uint32_t unhandled_filter(CPU *c, uint32_t ptrs) {
    uint32_t rec = ptrs ? rd32(ptrs) : 0;
    if (top_filter) {
        Regs r;
        save_regs(c, &r);
        uint32_t v = rt_invoke(c, top_filter, 1, &ptrs);
        load_regs(c, &r);
        if (v != 0) return v;
    }
    rt_log("unhandled exception 0x%08x at 0x%08x", rec ? rd32(rec) : 0, rec ? rd32(rec + 12) : 0);
    return 1;   /* EXCEPTION_EXECUTE_HANDLER: the caller terminates the process */
}
/* _XcptFilter(code, pointers): no signal handlers are installed for exceptions, so this is the
 * unhandled-exception filter */
CRT(_XcptFilter) { return unhandled_filter(c, ARG(1)); }
CRT(__CppXcptFilter) {
    if (ARG(0) != CXX_EXCEPTION) return 0;   /* EXCEPTION_CONTINUE_SEARCH */
    return unhandled_filter(c, ARG(1));
}
RAW_AS(msvcr90, _terminate__YAXXZ, "?terminate@@YAXXZ") { rt_fatal("terminate() was called (unhandled C++ exception or exception specification violation)"); }

/* ================================================================ setjmp / longjmp */
void rt_setjmp3(CPU *restrict c, jmp_buf *host) {
    uint32_t buf = rd32(c->esp + 4), count = rd32(c->esp + 8);
    uint32_t reg = teb_head(c);
    wr32(buf + 0, c->ebp);
    wr32(buf + 4, c->ebx);
    wr32(buf + 8, c->edi);
    wr32(buf + 12, c->esi);
    wr32(buf + 16, c->esp);
    wr32(buf + 20, rd32(c->esp));
    wr32(buf + 24, reg);
    wr32(buf + 32, 0x56433230u);   /* "VC20" */
    wr32(buf + 36, 0);
    if (reg == CHAIN_END) wr32(buf + 28, 0xFFFFFFFFu);
    else if (count) {
        wr32(buf + 36, rd32(c->esp + 12));
        wr32(buf + 28, count > 1 ? rd32(c->esp + 16) : 0xFFFFFFFFu);
        for (uint32_t k = 2; k < count && k < 8; k++) wr32(buf + 40 + 4 * (k - 2), rd32(c->esp + 12 + 4 * k));
    } else wr32(buf + 28, rd32(reg + 12));
    RtThread *t = c->thread;
    int slot = -1;
    for (int k = 0; k < t->nsj; k++) if (t->sj[k].gbuf == buf) slot = k;
    if (slot < 0) {
        if (t->nsj == 32) { memmove(t->sj, t->sj + 1, sizeof t->sj[0] * 31); t->nsj = 31; }
        slot = t->nsj++;
    }
    t->sj[slot].gbuf = buf;
    t->sj[slot].host = host;
    c->eax = 0;
    c->esp += 4;
}

CRT(longjmp) {
    uint32_t buf = ARG(0), val = ARG(1);
    RtThread *t = c->thread;
    jmp_buf *host = NULL;
    for (int k = t->nsj - 1; k >= 0; k--) if (t->sj[k].gbuf == buf) { host = t->sj[k].host; break; }
    if (!host) rt_fatal("longjmp to a jump buffer at 0x%08x that no active _setjmp3 call filled", buf);
    uint32_t reg = rd32(buf + 24);
    if (reg != teb_head(c)) unwind_to(c, reg == CHAIN_END ? 0 : reg, 0);
    if (reg != CHAIN_END && rd32(buf + 32) == 0x56433230u && rd32(buf + 36)) {
        Regs r;
        save_regs(c, &r);
        rt_invoke(c, rd32(buf + 36), 1, &buf);
        load_regs(c, &r);
    }
    c->ebp = rd32(buf + 0);
    c->ebx = rd32(buf + 4);
    c->edi = rd32(buf + 8);
    c->esi = rd32(buf + 12);
    c->esp = rd32(buf + 16) + 4;
    c->eax = val ? val : 1;
    /* drop exception frames of functions deeper than the setjmp caller */
    while (c->frames && (uintptr_t)c->frames < (uintptr_t)host) c->frames = c->frames->prev;
    _longjmp(*host, 1);
}

/* ================================================================ std::exception, type_info */
static uint32_t exc_vtable;
static uint32_t str_dup_g(uint32_t s) {
    uint32_t L = (uint32_t)gstrlen(s) + 1;
    uint32_t p = gmalloc(L);
    if (!p) rt_fatal("out of guest memory");
    memcpy(G(p), G(s), L);
    return p;
}
static void exc_dtor(uint32_t self) {
    wr32(self, exc_vtable);
    if (rd32(self + 8) && rd32(self + 4)) gfree(rd32(self + 4));
    wr32(self + 4, 0);
    wr32(self + 8, 0);
}
static void I_exc_sdtor(CPU *restrict c);
static void I_exc_what(CPU *restrict c);
static uint32_t exception_vtable(void);
/* ??0exception@std@@QAE@XZ */
RAW_AS(msvcr90, __0exception_std__QAE_XZ, "??0exception@std@@QAE@XZ") {
    uint32_t self = c->ecx;
    wr32(self, exception_vtable());
    wr32(self + 4, 0);
    wr32(self + 8, 0);
    c->eax = self;
    c->esp += 4;
}
/* ??0exception@std@@QAE@ABQBD@Z: exception(const char * const &) */
RAW_AS(msvcr90, __0exception_std__QAE_ABQBD_Z, "??0exception@std@@QAE@ABQBD@Z") {
    uint32_t self = c->ecx, ps = rd32(c->esp + 4);
    wr32(self, exception_vtable());
    uint32_t s = rd32(ps);
    wr32(self + 4, s ? str_dup_g(s) : 0);
    wr32(self + 8, s ? 1 : 0);
    c->eax = self;
    c->esp += 8;
}
/* ??0exception@std@@QAE@ABV01@@Z: copy constructor */
RAW_AS(msvcr90, __0exception_std__QAE_ABV01__Z, "??0exception@std@@QAE@ABV01@@Z") {
    uint32_t self = c->ecx, src = rd32(c->esp + 4);
    wr32(self, exception_vtable());
    uint32_t s = rd32(src + 4);
    if (rd32(src + 8) && s) { wr32(self + 4, str_dup_g(s)); wr32(self + 8, 1); }
    else { wr32(self + 4, s); wr32(self + 8, 0); }
    c->eax = self;
    c->esp += 8;
}
/* ??1exception@std@@UAE@XZ */
RAW_AS(msvcr90, __1exception_std__UAE_XZ, "??1exception@std@@UAE@XZ") { exc_dtor(c->ecx); c->esp += 4; }
/* ?what@exception@std@@UBEPBDXZ */
static uint32_t unknown_exc_str;
RAW_AS(msvcr90, _what_exception_std__UBEPBDXZ, "?what@exception@std@@UBEPBDXZ") {
    uint32_t s = rd32(c->ecx + 4);
    if (!s) {
        if (!unknown_exc_str) { unknown_exc_str = gcalloc(32); gstrcpy_n(unknown_exc_str, "Unknown exception", 32); }
        s = unknown_exc_str;
    }
    c->eax = s;
    c->esp += 4;
}
static void I_exc_what(CPU *restrict c) { I_msvcr90__what_exception_std__UBEPBDXZ(c); }
/* scalar deleting destructor (vtable slot 0), thiscall(flags) */
static void I_exc_sdtor(CPU *restrict c) {
    uint32_t self = c->ecx, fl = rd32(c->esp + 4);
    exc_dtor(self);
    if (fl & 1) gfree(self);
    c->eax = self;
    c->esp += 8;
}
static uint32_t exception_vtable(void) {
    if (!exc_vtable) {
        /* RTTI: complete object locator -> type descriptor ".?AVexception@std@@" */
        static const char name[] = ".?AVexception@std@@";
        uint32_t blk = gcalloc(128);
        uint32_t td = blk, bcd = blk + 32, bca = blk + 60, chd = blk + 64, col = blk + 80, vt = blk + 104;
        wr32(td, 0);
        memcpy(G(td + 8), name, sizeof name);
        wr32(bcd + 0, td); wr32(bcd + 4, 0); wr32(bcd + 8, 0); wr32(bcd + 12, 0xFFFFFFFFu); wr32(bcd + 16, 0); wr32(bcd + 20, 0);
        wr32(bca, bcd);
        wr32(chd + 0, 0); wr32(chd + 4, 0); wr32(chd + 8, 1); wr32(chd + 12, bca);
        wr32(col + 0, 0); wr32(col + 4, 0); wr32(col + 8, 0); wr32(col + 12, td); wr32(col + 16, chd);
        wr32(vt - 4, col);
        wr32(vt + 0, rt_thunk_address(I_exc_sdtor, "msvcr90.dll", "??_Gexception@std@@UAEPAXI@Z"));
        wr32(vt + 4, rt_thunk_address(I_exc_what, "msvcr90.dll", "?what@exception@std@@UBEPBDXZ"));
        exc_vtable = vt;
    }
    return exc_vtable;
}

/* ?_type_info_dtor_internal_method@type_info@@QAEXXZ: frees the cached undecorated name */
RAW_AS(msvcr90, __type_info_dtor_internal_method_type_info__QAEXXZ, "?_type_info_dtor_internal_method@type_info@@QAEXXZ") {
    uint32_t self = c->ecx;
    if (rd32(self + 4)) { gfree(rd32(self + 4)); wr32(self + 4, 0); }
    c->esp += 4;
}
/* __clean_type_info_names_internal(__type_info_node *head) */
CRT(__clean_type_info_names_internal) {
    uint32_t head = ARG(0);
    if (!head) return 0;
    uint32_t n = rd32(head + 4);
    while (n) {
        uint32_t next = rd32(n + 4);
        gfree(rd32(n));
        gfree(n);
        n = next;
    }
    wr32(head + 4, 0);
    return 0;
}
