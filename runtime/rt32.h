/* Compatibility header for the Direct3D 9 on Metal layer (d3d9_metal.m, d3d9_enhance.m, com32.c).
 *
 * These files come from the user's Call of Cthulhu port (Recomp-Framework/win32/runtime). That runtime
 * names its services differently. This header maps each name that the files use to the service of this
 * runtime (rt.h). The meaning of each service is the same:
 *   G2H, gp, hg       guest address <-> host pointer (G, H2G in cpu.h)
 *   guest_call        rt_invoke: call guest code, the stack pointer is restored
 *   gvm_alloc         rt_vm_reserve + rt_vm_commit (VirtualAlloc with MEM_RESERVE | MEM_COMMIT)
 *   gvm_free          rt_vm_release (VirtualFree with MEM_RELEASE)
 *   gcalloc(n, size)  rt.h gcalloc(n * size), 0 if n * size overflows
 * The host functions of the presentation window are in d3d9_host.m. */
#pragma once
#include "rt.h"
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>

#define G2H(a) G(a)
static inline void *gp(uint32_t a) { return a ? G(a) : NULL; }
static inline uint32_t hg(const void *p) { return p ? H2G(p) : 0; }

#define guest_call rt_invoke

extern int rt_verbose;    /* SING_VERBOSE=1: more D3D9 log lines (d3d9_host.m) */
extern bool rt_headless;  /* SING_HEADLESS=1: no windows, no audio (main.m) */

/* gvm_alloc(addr, size, commit, prot): a new reservation (committed when commit != 0); 0 on failure */
static inline uint32_t gvm_alloc(uint32_t addr, uint32_t size, int commit, uint32_t prot) {
    uint32_t a = rt_vm_reserve(addr, size, 0);
    if (!a) return 0;
    if (commit && !rt_vm_commit(a, size, (int)prot)) { rt_vm_release(a); return 0; }
    return a;
}
static inline int gvm_free(uint32_t addr) { return rt_vm_release(addr) ? 1 : 0; }

static inline uint32_t gcalloc_n(uint32_t n, uint32_t size) {
    uint64_t t = (uint64_t)n * size;
    return t <= 0xFFFFFFFFull ? gcalloc((uint32_t)t) : 0;
}
#define gcalloc(n, size) gcalloc_n((n), (size))
