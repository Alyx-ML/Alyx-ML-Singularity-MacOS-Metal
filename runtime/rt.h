/* Runtime-internal interfaces (not used by the translated code). */
#pragma once
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <pthread.h>
#include "cpu.h"
#include "module.h"
#include "graphics_error.h"

/* ---------------------------------------------------------------- logging and fatal errors */
void rt_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void rt_fatal(const char *fmt, ...) __attribute__((format(printf, 1, 2), noreturn));
extern int rt_trace_imports;
/* A headless run (SING_HEADLESS=1, main.m): no windows and no audio. */
extern bool rt_headless;
/* The first argument of the process that shows the message of a fatal error (rt_fatal); the second argument is the
 * message. main.m shows it in an alert window and ends. */
#define RT_FATAL_ARG "--fatal-message"

/* ---------------------------------------------------------------- guest memory */
#define PAGE 0x1000u
#define GRAN 0x10000u                 /* allocation granularity (VirtualAlloc reservations) */
#define THUNK_BASE 0xFFF00000u        /* fake guest addresses of native functions */
#define THUNK_STRIDE 8u
#define THUNK_MAX 0x1E000u            /* (0xFFFF0000 - THUNK_BASE) / THUNK_STRIDE */
#define RET_MAGIC 0xFFFFFFF0u         /* return address pushed for native -> guest calls */

void rt_mem_init(void);
/* page-level allocation; all sizes rounded to pages. Return 0 on failure. */
uint32_t rt_vm_reserve(uint32_t addr, uint32_t size, uint32_t top_down);  /* addr 0 = anywhere */
bool rt_vm_commit(uint32_t addr, uint32_t size, int prot);
bool rt_vm_decommit(uint32_t addr, uint32_t size);
bool rt_vm_release(uint32_t addr);            /* addr must be a reservation base */
bool rt_vm_query(uint32_t addr, uint32_t *base, uint32_t *alloc_base, uint32_t *size, uint32_t *state, uint32_t *prot, uint32_t *alloc_prot);
bool rt_vm_protect(uint32_t addr, uint32_t size, int prot, int *old);
bool rt_vm_map_fixed(uint32_t addr, uint32_t size);   /* reserve+commit a fixed range (image loading) */
bool rt_vm_committed(uint32_t addr, uint32_t size);
uint64_t rt_vm_free_bytes(void);

/* guest heap (HeapAlloc, malloc) */
uint32_t rt_heap_create(uint32_t flags);
bool rt_heap_destroy(uint32_t heap);
uint32_t rt_heap_alloc(uint32_t heap, uint32_t size, bool zero);
uint32_t rt_heap_realloc(uint32_t heap, uint32_t p, uint32_t size, bool zero);
bool rt_heap_free(uint32_t heap, uint32_t p);
uint32_t rt_heap_size(uint32_t heap, uint32_t p);
uint32_t rt_process_heap(void);
static inline uint32_t gmalloc(uint32_t n) { return rt_heap_alloc(rt_process_heap(), n, false); }
static inline uint32_t gcalloc(uint32_t n) { return rt_heap_alloc(rt_process_heap(), n, true); }
static inline void gfree(uint32_t p) { if (p) rt_heap_free(rt_process_heap(), p); }

/* ---------------------------------------------------------------- function dispatch */
void rt_register_function(uint32_t addr, GFn fn);
GFn rt_lookup(uint32_t addr);
uint32_t rt_thunk_address(GFn fn, const char *dll, const char *name);   /* allocates a fake address */
const char *rt_thunk_name(uint32_t addr);

/* Call guest code from native code. Arguments are pushed right to left; the stack pointer is
 * restored afterwards, so this works for cdecl and stdcall callees. Returns EAX. */
uint32_t rt_invoke(CPU *c, uint32_t fn, int nargs, const uint32_t *args);
uint32_t rt_invoke_thiscall(CPU *c, uint32_t fn, uint32_t self, int nargs, const uint32_t *args);

/* ---------------------------------------------------------------- native exports */
typedef struct RtExport {
    const char *dll;          /* lower case, with .dll */
    const char *name;         /* exported symbol as the guest imports it */
    GFn fn;                   /* code export, or 0 */
    uint32_t (*data)(void);   /* data export: returns the guest address the IAT slot receives */
} RtExport;
const RtExport *rt_find_export(const char *dll, const char *name);
#define RT_EXPORT_SECTION "__DATA,rt_exports"

/* Thunk helpers: ARG(n) is the n-th 32-bit stack argument of the call being serviced. */
#define ARG(n) rd32(c->esp + 4u + 4u * (n))
#define ARGF(n) rdf(c->esp + 4u + 4u * (n))
#define ARGD(n) rdd(c->esp + 4u + 4u * (n))

#define RT_CAT_(a, b) a##b
#define RT_CAT(a, b) RT_CAT_(a, b)
#define RT_REGISTER(dll_, name_, fn_, data_) \
    __attribute__((used, section(RT_EXPORT_SECTION))) static const RtExport RT_CAT(rtexp_, __COUNTER__) = { dll_, name_, fn_, data_ };

/* The C name of a thunk is I_<dll>_<symbol with every non-alphanumeric character replaced by '_'>,
 * which is what tools/xlat.py emits for calls through the import table. */

/* STDCALL(dll, Name, nargs): the callee removes nargs 32-bit arguments; the body returns EAX. */
#define STDCALL(dll, Name, nargs) STDCALL_AS(dll, Name, #Name, nargs)
#define STDCALL_AS(dll, Cn, real, nargs) \
    static uint32_t impl_##dll##_##Cn(CPU *c); \
    void I_##dll##_##Cn(CPU *restrict c) { \
        uint32_t r_ = impl_##dll##_##Cn(c); c->eax = r_; c->esp += 4u + 4u * (nargs); } \
    RT_REGISTER(#dll ".dll", real, I_##dll##_##Cn, 0) \
    static uint32_t impl_##dll##_##Cn(CPU *c)

/* CDECL(dll, Name): the caller removes the arguments. */
#define CDECL(dll, Name) CDECL_AS(dll, Name, #Name)
#define CDECL_AS(dll, Cn, real) \
    static uint32_t impl_##dll##_##Cn(CPU *c); \
    void I_##dll##_##Cn(CPU *restrict c) { \
        uint32_t r_ = impl_##dll##_##Cn(c); c->eax = r_; c->esp += 4u; } \
    RT_REGISTER(#dll ".dll", real, I_##dll##_##Cn, 0) \
    static uint32_t impl_##dll##_##Cn(CPU *c)

/* Functions with unusual returns (EDX:EAX, x87 results, thiscall) manage c themselves; they must pop
 * the return address (c->esp += 4) and, for callee-cleanup conventions, their arguments. */
#define RAW(dll, Name) RAW_AS(dll, Name, #Name)
#define RAW_AS(dll, Cn, real) \
    void I_##dll##_##Cn(CPU *restrict c); \
    RT_REGISTER(#dll ".dll", real, I_##dll##_##Cn, 0) \
    void I_##dll##_##Cn(CPU *restrict c)

/* DATA(dll, Name): the import slot receives the guest address returned by the body. */
#define DATA_AS(dll, Cn, real) \
    static uint32_t data_##dll##_##Cn(void); \
    RT_REGISTER(#dll ".dll", real, 0, data_##dll##_##Cn) \
    static uint32_t data_##dll##_##Cn(void)

/* ---------------------------------------------------------------- threads */
typedef struct RtThread {
    CPU cpu;
    pthread_t host;
    uint32_t teb;
    uint32_t tid;
    uint32_t handle;
    uint32_t stack_base, stack_size;
    uint32_t last_error;
    uint32_t tls[1088];          /* TlsAlloc slots (64 + 1024 expansion) */
    void *native_tls;            /* per-subsystem host data */
    void *start_info;            /* thread.c: start data of a thread that rt_thread_spawn started, else NULL */
    void *thread_obj;            /* sync.c: the thread object of this thread (it holds one reference), else NULL */
    struct { uint32_t gbuf; jmp_buf *host; } sj[32];   /* live _setjmp3 buffers, most recent last */
    int nsj;
    uint32_t cur_exc_obj, cur_exc_info;                 /* C++ exception being handled (for rethrow) */
} RtThread;

RtThread *rt_current(void);                    /* this host thread's guest thread (created on demand) */
CPU *rt_cpu(void);
RtThread *rt_thread_create_main(uint32_t stack_size);
void rt_set_last_error(uint32_t e);
uint32_t rt_get_last_error(void);
uint32_t rt_peb(void);

/* ---------------------------------------------------------------- strings (guest memory) */
size_t gstrlen(uint32_t s);
size_t gwcslen(uint32_t s);
char *gstrdup_host(uint32_t s);                       /* host malloc copy, NULL for guest NULL */
char *gwcs_to_utf8(uint32_t s);                        /* host malloc UTF-8 copy of a UTF-16 string */
char *gwcsn_to_utf8(uint32_t s, int n);
uint32_t utf8_to_gwcs(const char *s, uint32_t dst, uint32_t cap);   /* returns chars written w/o NUL */
uint32_t gstrcpy_n(uint32_t dst, const char *src, uint32_t cap);   /* returns chars w/o NUL */
size_t utf8_to_utf16(const char *s, uint16_t *out, size_t cap);    /* host buffers */
char *utf16_to_utf8(const uint16_t *s, size_t n);

/* ---------------------------------------------------------------- loader */
void rt_load_modules(const char *game_dir);
/* The module files that are not in the game folder (the NVIDIA system files that install.sh puts into the folder of
 * SING_PHYSX_DIR, else ~/Library/Application Support/SingularityMac/PhysX): the host path (empty when it does not fit
 * into n bytes), the name and the SHA-256 value of file i (0, 1, ...). False: there is no file i. main.m checks these
 * files before the game starts; the loader checks each module again when it maps it. */
bool rt_system_file(size_t i, char *path, size_t n, const char **name, const char **sha256);
const GModule *rt_module_by_name(const char *name);
uint32_t rt_module_handle(const char *name);            /* guest HMODULE (image base) or 0 */
uint32_t rt_module_export(uint32_t hmod, const char *name, uint32_t ordinal);
const char *rt_module_path(uint32_t hmod);              /* Windows path of the module file */
uint32_t rt_main_module(void);
uint32_t rt_resource(uint32_t hmod, uint32_t name, uint32_t type, uint32_t *size);   /* resource data address, 0 if none */
bool rt_thread_exists(uint32_t tid);
void rt_tls_clear_slot(uint32_t k);   /* TlsFree: the slot becomes 0 in every guest thread */
void rt_thread_exit_current(uint32_t code) __attribute__((noreturn));   /* ExitThread */
uint32_t rt_tick_ms(void);                               /* milliseconds since the Mac started (GetTickCount) */
extern char rt_game_dir[1024];                           /* host path of the Binaries folder */
extern char rt_game_root[1024];                          /* host path of the install root */
