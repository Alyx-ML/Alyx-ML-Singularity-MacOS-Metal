/* kernel32: process, modules, memory, time, environment, code pages, locale, resources, messages. */
#include "handles.h"
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include <wctype.h>

uint32_t rt_load_library(const char *name);
bool rt_free_library(uint32_t h);
void rt_loader_disable_thread_calls(uint32_t h);

/* ================================================================ command line and environment */
static uint32_t cmdline_a, cmdline_w;
static char *cmdline_utf8;

/* appends s to the buffer b of capacity cap that holds *len bytes (the caller sized b for all parts) */
static void cmdline_append(char *b, size_t cap, size_t *len, const char *s) {
    size_t n = strlen(s);
    if (n >= cap - *len) rt_fatal("command line: internal size error");
    memcpy(b + *len, s, n);
    *len += n;
    b[*len] = 0;
}
void rt_set_command_line(int argc, char **argv) {
    static const char exe[] = "\"C:\\Games\\Singularity\\Binaries\\Singularity.exe\"";
    size_t cap = sizeof exe;
    for (int k = 1; k < argc; k++) {
        size_t a = strlen(argv[k]);
        if (a > SIZE_MAX - cap - 3) rt_fatal("command line too long");
        cap += a + 3;   /* space, two quotes */
    }
    cmdline_utf8 = malloc(cap);
    if (!cmdline_utf8) rt_fatal("out of memory");
    size_t len = 0;
    cmdline_utf8[0] = 0;
    cmdline_append(cmdline_utf8, cap, &len, exe);
    for (int k = 1; k < argc; k++) {
        bool q = strchr(argv[k], ' ') != NULL;
        cmdline_append(cmdline_utf8, cap, &len, q ? " \"" : " ");
        cmdline_append(cmdline_utf8, cap, &len, argv[k]);
        if (q) cmdline_append(cmdline_utf8, cap, &len, "\"");
    }
}
const char *rt_command_line(void) { return cmdline_utf8; }

static void cmdline_init(void) {
    if (cmdline_a) return;
    size_t n = strlen(cmdline_utf8);
    cmdline_a = gcalloc((uint32_t)n + 1);
    gstrcpy_n(cmdline_a, cmdline_utf8, (uint32_t)n + 1);
    cmdline_w = gcalloc(2 * ((uint32_t)n + 1));
    utf8_to_gwcs(cmdline_utf8, cmdline_w, (uint32_t)n + 1);
}
STDCALL(kernel32, GetCommandLineA, 0) { cmdline_init(); return cmdline_a; }
STDCALL(kernel32, GetCommandLineW, 0) { cmdline_init(); return cmdline_w; }

/* The guest sees a Windows environment, not the host's. */
static char *env_vars[64];
static int env_n;
static pthread_mutex_t env_lock = PTHREAD_MUTEX_INITIALIZER;

static void env_init(void) {
    if (env_n) return;
    char ncpu[64];
    snprintf(ncpu, sizeof ncpu, "NUMBER_OF_PROCESSORS=%ld", sysconf(_SC_NPROCESSORS_ONLN));
    const char *fixed[] = {
        "ALLUSERSPROFILE=C:\\ProgramData", "APPDATA=C:\\users\\player\\AppData\\Roaming",
        "COMPUTERNAME=SINGULARITYMAC", "HOMEDRIVE=C:", "HOMEPATH=\\users\\player",
        "LOCALAPPDATA=C:\\users\\player\\AppData\\Local", ncpu, "OS=Windows_NT",
        "PATH=C:\\Windows\\system32;C:\\Windows", "PROCESSOR_ARCHITECTURE=x86", "ProgramData=C:\\ProgramData",
        "ProgramFiles=C:\\Program Files", "SystemDrive=C:", "SystemRoot=C:\\Windows", "TEMP=C:\\Temp", "TMP=C:\\Temp",
        "USERNAME=player", "USERPROFILE=C:\\users\\player", "windir=C:\\Windows",
    };
    for (size_t k = 0; k < sizeof fixed / sizeof *fixed; k++) env_vars[env_n++] = strdup(fixed[k]);
}

static const char *env_get(const char *name) {
    size_t L = strlen(name);
    for (int k = 0; k < env_n; k++)
        if (!strncasecmp(env_vars[k], name, L) && env_vars[k][L] == '=') return env_vars[k] + L + 1;
    return NULL;
}
const char *rt_getenv(const char *name) {
    pthread_mutex_lock(&env_lock);
    env_init();
    const char *v = env_get(name);
    pthread_mutex_unlock(&env_lock);
    return v;
}

STDCALL(kernel32, GetEnvironmentVariableA, 3) {
    char *n = gstrdup_host(ARG(0));
    const char *v = n ? rt_getenv(n) : NULL;
    free(n);
    if (!v) { rt_set_last_error(ERROR_ENVVAR_NOT_FOUND); return 0; }
    uint32_t L = (uint32_t)strlen(v);
    if (ARG(2) < L + 1) return L + 1;
    gstrcpy_n(ARG(1), v, ARG(2));
    return L;
}
STDCALL(kernel32, GetEnvironmentVariableW, 3) {
    char *n = gwcs_to_utf8(ARG(0));
    const char *v = n ? rt_getenv(n) : NULL;
    free(n);
    if (!v) { rt_set_last_error(ERROR_ENVVAR_NOT_FOUND); return 0; }
    uint16_t tmp[1024];
    uint32_t L = (uint32_t)utf8_to_utf16(v, tmp, 1024);
    if (ARG(2) < L + 1) return L + 1;
    return utf8_to_gwcs(v, ARG(1), ARG(2));
}

static uint32_t env_block(bool wide) {
    pthread_mutex_lock(&env_lock);
    env_init();
    size_t n = 1;
    for (int k = 0; k < env_n; k++) n += strlen(env_vars[k]) + 1;
    uint32_t b = gcalloc((uint32_t)n * (wide ? 2 : 1));
    uint32_t o = 0;
    for (int k = 0; k < env_n; k++) {
        if (wide) o += utf8_to_gwcs(env_vars[k], b + 2 * o, (uint32_t)n - o) + 1;
        else o += gstrcpy_n(b + o, env_vars[k], (uint32_t)n - o) + 1;
    }
    pthread_mutex_unlock(&env_lock);
    return b;
}
STDCALL(kernel32, GetEnvironmentStrings, 0) { return env_block(false); }
STDCALL(kernel32, GetEnvironmentStringsW, 0) { return env_block(true); }
STDCALL(kernel32, FreeEnvironmentStringsA, 1) { gfree(ARG(0)); return 1; }
STDCALL(kernel32, FreeEnvironmentStringsW, 1) { gfree(ARG(0)); return 1; }

STDCALL(kernel32, ExpandEnvironmentStringsA, 3) {
    char *s = gstrdup_host(ARG(0));
    if (!s) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    char out[8192];
    size_t o = 0;
    for (const char *p = s; *p && o < sizeof out - 1;) {
        const char *e = *p == '%' ? strchr(p + 1, '%') : NULL;
        if (e) {
            char name[256];
            size_t L = (size_t)(e - p - 1);
            if (L < sizeof name) {
                memcpy(name, p + 1, L);
                name[L] = 0;
                const char *v = rt_getenv(name);
                if (v) {
                    size_t vl = strlen(v);
                    if (o + vl >= sizeof out) vl = sizeof out - 1 - o;
                    memcpy(out + o, v, vl);
                    o += vl;
                    p = e + 1;
                    continue;
                }
            }
        }
        out[o++] = *p++;
    }
    out[o] = 0;
    free(s);
    uint32_t need = (uint32_t)o + 1;
    if (ARG(2) >= need) gstrcpy_n(ARG(1), out, ARG(2));
    return need;
}

STDCALL(kernel32, GetStartupInfoA, 1) { memset(G(ARG(0)), 0, 68); wr32(ARG(0), 68); return 0; }
STDCALL(kernel32, GetStartupInfoW, 1) { memset(G(ARG(0)), 0, 68); wr32(ARG(0), 68); return 0; }

STDCALL(kernel32, GetSystemDirectoryA, 2) {
    const char *s = "C:\\Windows\\system32";
    uint32_t L = (uint32_t)strlen(s);
    if (ARG(1) < L + 1) return L + 1;
    return gstrcpy_n(ARG(0), s, ARG(1));
}
STDCALL(kernel32, GetWindowsDirectoryA, 2) {
    const char *s = "C:\\Windows";
    uint32_t L = (uint32_t)strlen(s);
    if (ARG(1) < L + 1) return L + 1;
    return gstrcpy_n(ARG(0), s, ARG(1));
}
STDCALL(kernel32, GetComputerNameW, 2) {
    const char *s = "SINGULARITYMAC";
    uint32_t L = (uint32_t)strlen(s);
    if (rd32(ARG(1)) < L + 1) { wr32(ARG(1), L + 1); rt_set_last_error(111); return 0; }   /* ERROR_BUFFER_OVERFLOW */
    utf8_to_gwcs(s, ARG(0), L + 1);
    wr32(ARG(1), L);
    return 1;
}

/* ================================================================ errors, process */
STDCALL(kernel32, GetLastError, 0) { return rt_get_last_error(); }
STDCALL(kernel32, SetLastError, 1) { rt_set_last_error(ARG(0)); return 0; }
static uint32_t error_mode;
STDCALL(kernel32, SetErrorMode, 1) { uint32_t o = error_mode; error_mode = ARG(0); return o; }
STDCALL(kernel32, SetHandleCount, 1) { return ARG(0); }
STDCALL(kernel32, IsDebuggerPresent, 0) { return 0; }
STDCALL(kernel32, DebugBreak, 0) { rt_fatal("the game called DebugBreak (a breakpoint without a debugger)"); }

STDCALL(kernel32, OutputDebugStringA, 1) {
    char *s = gstrdup_host(ARG(0));
    if (s) { size_t L = strlen(s); while (L && (s[L - 1] == '\n' || s[L - 1] == '\r')) s[--L] = 0; rt_log("debug: %s", s); }
    free(s);
    return 0;
}
STDCALL(kernel32, OutputDebugStringW, 1) {
    char *s = gwcs_to_utf8(ARG(0));
    if (s) { size_t L = strlen(s); while (L && (s[L - 1] == '\n' || s[L - 1] == '\r')) s[--L] = 0; rt_log("debug: %s", s); }
    free(s);
    return 0;
}

void rt_process_exit(uint32_t code) __attribute__((noreturn));
void rt_process_exit(uint32_t code) {
    rt_log("process exit with code %u", code);
    fflush(NULL);
    _exit((int)code);
}
STDCALL(kernel32, ExitProcess, 1) { rt_process_exit(ARG(0)); }
STDCALL(kernel32, TerminateProcess, 2) {
    if (ARG(0) == PSEUDO_PROCESS || h_get(ARG(0), H_PROCESS)) rt_process_exit(ARG(1));
    rt_set_last_error(ERROR_INVALID_HANDLE);
    return 0;
}
STDCALL(kernel32, GetExitCodeProcess, 2) {
    if (ARG(0) != PSEUDO_PROCESS && !h_get(ARG(0), H_PROCESS)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    wr32(ARG(1), 259);   /* STILL_ACTIVE: the only process is this one */
    return 1;
}
STDCALL(kernel32, OpenProcess, 3) {
    if (ARG(2) != (uint32_t)getpid()) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    Obj *o;
    return h_new(H_PROCESS, &o);
}
STDCALL(kernel32, CreateProcessW, 10) {
    char *app = ARG(0) ? gwcs_to_utf8(ARG(0)) : NULL, *cmd = ARG(1) ? gwcs_to_utf8(ARG(1)) : NULL;
    rt_log("CreateProcessW(%s, %s): starting Windows programs is not possible on this system", app ? app : "(null)", cmd ? cmd : "(null)");
    free(app);
    free(cmd);
    rt_set_last_error(ERROR_FILE_NOT_FOUND);
    return 0;
}

/* EncodePointer: the same reversible transform as Windows (XOR with a per-process secret, rotated) */
static uint32_t ptr_cookie;
static uint32_t cookie(void) {
    if (!ptr_cookie) {
        uint32_t v = arc4random();
        ptr_cookie = v ? v : 0x5A5A5A5Au;
    }
    return ptr_cookie;
}
uint32_t rt_encode_pointer(uint32_t p) { uint32_t k = cookie(), v = p ^ k; unsigned r = k & 31; return r ? (v >> r) | (v << (32 - r)) : v; }
uint32_t rt_decode_pointer(uint32_t p) { uint32_t k = cookie(); unsigned r = k & 31; uint32_t v = r ? (p << r) | (p >> (32 - r)) : p; return v ^ k; }
STDCALL(kernel32, EncodePointer, 1) { return rt_encode_pointer(ARG(0)); }
STDCALL(kernel32, DecodePointer, 1) { return rt_decode_pointer(ARG(0)); }

/* ================================================================ modules */
STDCALL(kernel32, LoadLibraryA, 1) {
    char *n = gstrdup_host(ARG(0));
    if (!n) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t h = rt_load_library(n);
    rt_log("LoadLibraryA(%s) -> 0x%08x", n, h);
    free(n);
    if (!h) rt_set_last_error(ERROR_MOD_NOT_FOUND);
    return h;
}
STDCALL(kernel32, LoadLibraryW, 1) {
    char *n = gwcs_to_utf8(ARG(0));
    if (!n) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t h = rt_load_library(n);
    rt_log("LoadLibraryW(%s) -> 0x%08x", n, h);
    free(n);
    if (!h) rt_set_last_error(ERROR_MOD_NOT_FOUND);
    return h;
}
STDCALL(kernel32, LoadLibraryExW, 3) {
    char *n = gwcs_to_utf8(ARG(0));
    if (!n) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t h = rt_load_library(n);
    rt_log("LoadLibraryExW(%s, 0x%x) -> 0x%08x", n, ARG(2), h);
    free(n);
    if (!h) rt_set_last_error(ERROR_MOD_NOT_FOUND);
    return h;
}
STDCALL(kernel32, FreeLibrary, 1) {
    if (!rt_free_library(ARG(0))) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return 1;
}
STDCALL(kernel32, DisableThreadLibraryCalls, 1) { rt_loader_disable_thread_calls(ARG(0)); return 1; }
STDCALL(kernel32, GetModuleHandleA, 1) {
    char *n = ARG(0) ? gstrdup_host(ARG(0)) : NULL;
    uint32_t h = rt_module_handle(n);
    free(n);
    if (!h) rt_set_last_error(ERROR_MOD_NOT_FOUND);
    return h;
}
STDCALL(kernel32, GetModuleHandleW, 1) {
    char *n = ARG(0) ? gwcs_to_utf8(ARG(0)) : NULL;
    uint32_t h = rt_module_handle(n);
    free(n);
    if (!h) rt_set_last_error(ERROR_MOD_NOT_FOUND);
    return h;
}
STDCALL(kernel32, GetProcAddress, 2) {
    uint32_t h = ARG(0), np = ARG(1);
    uint32_t r;
    char *name = NULL;
    if (np < 0x10000) r = rt_module_export(h, NULL, np);
    else { name = gstrdup_host(np); r = rt_module_export(h, name, 0); }
    if (rt_trace_imports || !r) {
        if (name) rt_log("GetProcAddress(0x%08x, %s) -> 0x%08x", h, name, r);
        else rt_log("GetProcAddress(0x%08x, #%u) -> 0x%08x", h, np, r);
    }
    free(name);
    if (!r) rt_set_last_error(ERROR_PROC_NOT_FOUND);
    return r;
}
static uint32_t module_file_name(uint32_t h, uint32_t buf, uint32_t cap, bool wide) {
    const char *p = rt_module_path(h ? h : rt_main_module());
    if (!p) { rt_set_last_error(ERROR_MOD_NOT_FOUND); return 0; }
    if (!cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    uint32_t L = (uint32_t)strlen(p);
    uint32_t n = wide ? utf8_to_gwcs(p, buf, cap) : gstrcpy_n(buf, p, cap);
    if (L + 1 > cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return cap; }
    return n;
}
STDCALL(kernel32, GetModuleFileNameA, 3) { return module_file_name(ARG(0), ARG(1), ARG(2), false); }
STDCALL(kernel32, GetModuleFileNameW, 3) { return module_file_name(ARG(0), ARG(1), ARG(2), true); }

/* ================================================================ resources */
static uint32_t res_root(uint32_t hmod, uint32_t *size) {
    if (hmod >= 0xFFE00000u) return 0;
    uint32_t pe = hmod + rd32(hmod + 0x3C);
    if (rd32(pe) != 0x4550) return 0;
    uint32_t rva = rd32(pe + 24 + 96 + 8 * 2);
    if (size) *size = rd32(pe + 24 + 96 + 8 * 2 + 4);
    return rva ? hmod + rva : 0;
}
/* find an entry in a resource directory by integer id or by name (guest UTF-16 string or id) */
static uint32_t res_find(uint32_t root, uint32_t dir, uint32_t key, bool any) {
    uint16_t named = rd16(dir + 12), ids = rd16(dir + 14);
    uint32_t e = dir + 16;
    if (any) return named + ids ? rd32(e + 4) : 0xFFFFFFFFu;
    bool by_id = key < 0x10000;
    for (uint32_t k = 0; k < (uint32_t)named + ids; k++, e += 8) {
        uint32_t nm = rd32(e);
        if (by_id) {
            if (!(nm & 0x80000000u) && nm == key) return rd32(e + 4);
        } else if (nm & 0x80000000u) {
            uint32_t s = root + (nm & 0x7FFFFFFFu);
            uint16_t L = rd16(s);
            uint32_t q = key, k2 = 0;
            for (; k2 < L; k2++) {
                uint16_t a = rd16(s + 2 + 2 * k2), b = rd16(q + 2 * k2);
                if (!b || towupper(a) != towupper(b)) break;
            }
            if (k2 == L && !rd16(q + 2 * L)) return rd32(e + 4);
        }
    }
    return 0xFFFFFFFFu;
}
/* "#123" names are integer ids */
static uint32_t res_key(uint32_t p, uint32_t *owned) {
    *owned = 0;
    if (p < 0x10000) return p;
    if (rd16(p) == '#') {
        uint32_t v = 0;
        for (uint32_t q = p + 2; rd16(q) >= '0' && rd16(q) <= '9'; q += 2) v = v * 10 + (rd16(q) - '0');
        return v;
    }
    return p;
}
/* HRSRC (the IMAGE_RESOURCE_DATA_ENTRY) of a resource; type and name are ids or guest UTF-16 strings */
static uint32_t find_resource(uint32_t hmod, uint32_t name, uint32_t type) {
    if (!hmod) hmod = rt_main_module();
    uint32_t root = res_root(hmod, NULL), o;
    if (!root) { rt_set_last_error(ERROR_RESOURCE_TYPE_NOT_FOUND); return 0; }
    uint32_t t = res_find(root, root, res_key(type, &o), false);
    if (t == 0xFFFFFFFFu || !(t & 0x80000000u)) { rt_set_last_error(ERROR_RESOURCE_TYPE_NOT_FOUND); return 0; }
    uint32_t n = res_find(root, root + (t & 0x7FFFFFFFu), res_key(name, &o), false);
    if (n == 0xFFFFFFFFu || !(n & 0x80000000u)) { rt_set_last_error(ERROR_RESOURCE_NAME_NOT_FOUND); return 0; }
    uint32_t l = res_find(root, root + (n & 0x7FFFFFFFu), 0, true);   /* first language */
    if (l == 0xFFFFFFFFu || (l & 0x80000000u)) { rt_set_last_error(ERROR_RESOURCE_NAME_NOT_FOUND); return 0; }
    return root + l;
}
STDCALL(kernel32, FindResourceW, 3) { return find_resource(ARG(0), ARG(1), ARG(2)); }
/* the guest address and size of a resource's data (user32 bitmaps, icons, dialogs), 0 if none */
uint32_t rt_resource(uint32_t hmod, uint32_t name, uint32_t type, uint32_t *size) {
    if (!hmod) hmod = rt_main_module();
    uint32_t r = find_resource(hmod, name, type);
    if (!r) return 0;
    if (size) *size = rd32(r + 4);
    return hmod + rd32(r);
}
STDCALL(kernel32, LoadResource, 2) {
    uint32_t hmod = ARG(0) ? ARG(0) : rt_main_module();
    if (!ARG(1)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return hmod + rd32(ARG(1));
}
STDCALL(kernel32, LockResource, 1) { return ARG(0); }
STDCALL(kernel32, SizeofResource, 2) {
    if (!ARG(1)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return rd32(ARG(1) + 4);
}

/* ================================================================ memory */
STDCALL(kernel32, VirtualAlloc, 4) {
    uint32_t addr = ARG(0), size = ARG(1), type = ARG(2), prot = ARG(3);
    if (!size) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t base = addr;
    if ((type & 0x1000u) && !addr) type |= 0x2000u;   /* MEM_COMMIT with no address also reserves, as on Windows */
    if (type & 0x2000u) {   /* MEM_RESERVE */
        base = rt_vm_reserve(addr & ~(GRAN - 1), size + (addr & (GRAN - 1)), type & 0x100000u);
        if (!base) {
            rt_log("[kernel32] VirtualAlloc(0x%x, 0x%x, 0x%x): cannot reserve (%llu MB of guest address space free)", addr, size, type,
                   (unsigned long long)(rt_vm_free_bytes() >> 20));
            rt_set_last_error(addr ? 487 /* ERROR_INVALID_ADDRESS */ : ERROR_NOT_ENOUGH_MEMORY);
            return 0;
        }
        if (addr) base = addr & ~(PAGE - 1);
    } else if (!(type & 0x1000u)) {
        rt_set_last_error(ERROR_INVALID_PARAMETER);
        return 0;
    }
    if (type & 0x1000u) {   /* MEM_COMMIT */
        if (!base) { rt_set_last_error(487); return 0; }
        uint32_t lo = base & ~(PAGE - 1);
        if (!rt_vm_commit(lo, size + (base - lo), (int)prot)) {
            rt_log("[kernel32] VirtualAlloc(0x%x, 0x%x, 0x%x, 0x%x): cannot commit at 0x%x", addr, size, type, prot, lo);
            if (type & 0x2000u) rt_vm_release(base & ~(GRAN - 1));
            rt_set_last_error(487);
            return 0;
        }
        base = lo;
    }
    return base;
}
STDCALL(kernel32, VirtualFree, 3) {
    uint32_t addr = ARG(0), size = ARG(1), type = ARG(2);
    bool ok;
    if (type & 0x8000u) ok = size == 0 && rt_vm_release(addr);
    else if (type & 0x4000u) {
        if (!size) {
            uint32_t b, ab, sz, st, pr, ap;
            rt_vm_query(addr, &b, &ab, &sz, &st, &pr, &ap);
            if (ab != addr) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
            /* the whole reservation */
            uint32_t end = addr;
            while (rt_vm_query(end, &b, &ab, &sz, &st, &pr, &ap) && ab == addr && st != 0x10000u) end = b + sz;
            ok = rt_vm_decommit(addr, end - addr);
        } else ok = rt_vm_decommit(addr & ~(PAGE - 1), size + (addr & (PAGE - 1)));
    } else ok = false;
    if (!ok) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    return 1;
}
STDCALL(kernel32, VirtualQuery, 3) {
    uint32_t a = ARG(0), mbi = ARG(1), n = ARG(2);
    if (n < 28) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    uint32_t b, ab, sz, st, pr, ap;
    if (!rt_vm_query(a & ~(PAGE - 1), &b, &ab, &sz, &st, &pr, &ap)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    wr32(mbi + 0, b);
    wr32(mbi + 4, ab);
    wr32(mbi + 8, ap);
    wr32(mbi + 12, sz);
    wr32(mbi + 16, st);
    wr32(mbi + 20, pr);
    wr32(mbi + 24, st == 0x10000u ? 0 : (rt_module_path(ab) ? 0x1000000u : 0x20000u));   /* MEM_IMAGE / MEM_PRIVATE */
    return 28;
}

STDCALL(kernel32, GetProcessHeap, 0) { return rt_process_heap(); }
STDCALL(kernel32, HeapCreate, 3) {
    uint32_t h = rt_heap_create(ARG(0));
    if (!h) rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return h;
}
STDCALL(kernel32, HeapDestroy, 1) {
    if (!rt_heap_destroy(ARG(0))) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return 1;
}
STDCALL(kernel32, HeapAlloc, 3) {
    uint32_t p = rt_heap_alloc(ARG(0), ARG(2), (ARG(1) & 8) != 0);
    if (!p) {
        rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
        if (ARG(1) & 4) rt_fatal("HeapAlloc(%u bytes) failed with HEAP_GENERATE_EXCEPTIONS", ARG(2));
    }
    return p;
}
STDCALL(kernel32, HeapReAlloc, 4) {
    uint32_t h = ARG(0), fl = ARG(1), p = ARG(2), n = ARG(3);
    if (fl & 0x10) {   /* HEAP_REALLOC_IN_PLACE_ONLY */
        uint32_t cur = rt_heap_size(h, p);
        if (cur == 0xFFFFFFFFu || n > cur) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        return rt_heap_realloc(h, p, n, (fl & 8) != 0);
    }
    uint32_t r = rt_heap_realloc(h, p, n, (fl & 8) != 0);
    if (!r) rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return r;
}
STDCALL(kernel32, HeapFree, 3) {
    if (!ARG(2)) return 1;
    if (!rt_heap_free(ARG(0), ARG(2))) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    return 1;
}
STDCALL(kernel32, HeapSize, 3) {
    uint32_t r = rt_heap_size(ARG(0), ARG(2));
    if (r == 0xFFFFFFFFu) rt_set_last_error(ERROR_INVALID_PARAMETER);
    return r;
}
STDCALL(kernel32, HeapValidate, 3) {
    if (!ARG(2)) return 1;
    return rt_heap_size(ARG(0), ARG(2)) != 0xFFFFFFFFu;
}

STDCALL(kernel32, GlobalAlloc, 2) {
    uint32_t p = rt_heap_alloc(rt_process_heap(), ARG(1) ? ARG(1) : 1, (ARG(0) & 0x40) != 0);
    if (!p) rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return p;   /* moveable and fixed memory share one representation: the handle is the pointer */
}
STDCALL(kernel32, GlobalLock, 1) { return ARG(0); }
STDCALL(kernel32, GlobalUnlock, 1) { rt_set_last_error(0); return 0; }
STDCALL(kernel32, LocalAlloc, 2) {
    uint32_t p = rt_heap_alloc(rt_process_heap(), ARG(1) ? ARG(1) : 1, (ARG(0) & 0x40) != 0);
    if (!p) rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY);
    return p;
}
STDCALL(kernel32, LocalFree, 1) {
    if (ARG(0) && !rt_heap_free(rt_process_heap(), ARG(0))) { rt_set_last_error(ERROR_INVALID_HANDLE); return ARG(0); }
    return 0;
}

static uint64_t host_phys(void) {
    uint64_t v = 0;
    size_t n = sizeof v;
    sysctlbyname("hw.memsize", &v, &n, NULL, 0);
    return v;
}
static uint64_t host_avail(void) {
    vm_statistics64_data_t vs;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vs, &cnt) != KERN_SUCCESS) return host_phys() / 2;
    return (uint64_t)(vs.free_count + vs.inactive_count + vs.purgeable_count) * (uint64_t)vm_page_size;
}
STDCALL(kernel32, GlobalMemoryStatusEx, 1) {
    uint32_t m = ARG(0);
    uint64_t tot = host_phys(), av = host_avail();
    wr32(m + 4, tot ? (uint32_t)(100 - av * 100 / tot) : 0);
    wr64(m + 8, tot);
    wr64(m + 16, av);
    wr64(m + 24, tot * 2);
    wr64(m + 32, av + tot);
    wr64(m + 40, 0xFFFE0000ull);          /* large-address-aware 32-bit process on 64-bit Windows */
    wr64(m + 48, rt_vm_free_bytes());
    wr64(m + 56, 0);
    return 1;
}
STDCALL(kernel32, GlobalMemoryStatus, 1) {
    uint32_t m = ARG(0);
    uint64_t tot = host_phys(), av = host_avail();
#define CLAMP32(x) ((x) > 0x7FFFFFFFull ? 0x7FFFFFFFu : (uint32_t)(x))
    wr32(m + 0, 32);
    wr32(m + 4, tot ? (uint32_t)(100 - av * 100 / tot) : 0);
    wr32(m + 8, CLAMP32(tot));
    wr32(m + 12, CLAMP32(av));
    wr32(m + 16, CLAMP32(tot * 2));
    wr32(m + 20, CLAMP32(av + tot));
    wr32(m + 24, 0xFFFE0000u);
    wr32(m + 28, (uint32_t)rt_vm_free_bytes());
    return 0;
}

STDCALL(kernel32, GetSystemInfo, 1) {
    uint32_t s = ARG(0);
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n > 32) n = 32;
    memset(G(s), 0, 36);
    wr16(s + 0, 0);                 /* PROCESSOR_ARCHITECTURE_INTEL */
    wr32(s + 4, PAGE);
    wr32(s + 8, 0x10000);
    wr32(s + 12, 0xFFFEFFFFu);
    wr32(s + 16, n >= 32 ? 0xFFFFFFFFu : (1u << n) - 1);
    wr32(s + 20, (uint32_t)n);
    wr32(s + 24, 586);              /* PROCESSOR_INTEL_PENTIUM */
    wr32(s + 28, GRAN);
    wr16(s + 32, 6);
    wr16(s + 34, 0x1706);
    return 0;
}
STDCALL(kernel32, IsProcessorFeaturePresent, 1) {
    switch (ARG(0)) {
    case 2: /* PF_COMPARE_EXCHANGE_DOUBLE */
    case 3: /* PF_MMX_INSTRUCTIONS_AVAILABLE */
    case 6: /* PF_XMMI_INSTRUCTIONS_AVAILABLE */
    case 8: /* PF_RDTSC_INSTRUCTION_AVAILABLE */
    case 10: /* PF_XMMI64_INSTRUCTIONS_AVAILABLE */
    case 12: /* PF_NX_ENABLED */
        return 1;
    default: return 0;
    }
}

/* ================================================================ version */
STDCALL(kernel32, GetVersion, 0) { return (7601u << 16) | (1u << 8) | 6u; }
static uint32_t version_ex(uint32_t v, bool wide) {
    uint32_t sz = rd32(v);
    wr32(v + 4, 6);
    wr32(v + 8, 1);
    wr32(v + 12, 7601);
    wr32(v + 16, 2);   /* VER_PLATFORM_WIN32_NT */
    if (wide) utf8_to_gwcs("Service Pack 1", v + 20, 128);
    else gstrcpy_n(v + 20, "Service Pack 1", 128);
    uint32_t ext = 20 + (wide ? 256 : 128);
    if (sz >= ext + 8) {   /* OSVERSIONINFOEX */
        wr16(v + ext + 0, 1);
        wr16(v + ext + 2, 0);
        wr16(v + ext + 4, 0x100);   /* VER_SUITE_SINGLEUSERTS */
        wr8(v + ext + 6, 1);        /* VER_NT_WORKSTATION */
        wr8(v + ext + 7, 0);
    }
    return 1;
}
STDCALL(kernel32, GetVersionExA, 1) { return version_ex(ARG(0), false); }
STDCALL(kernel32, GetVersionExW, 1) { return version_ex(ARG(0), true); }

/* ================================================================ time */
static mach_timebase_info_data_t tb;
static void tb_init(void) { mach_timebase_info(&tb); }
static pthread_once_t tb_once = PTHREAD_ONCE_INIT;
static uint64_t qpc_freq(void) {
    pthread_once(&tb_once, tb_init);
    return 1000000000ull * tb.denom / tb.numer;
}
STDCALL(kernel32, QueryPerformanceFrequency, 1) { wr64(ARG(0), qpc_freq()); return 1; }
STDCALL(kernel32, QueryPerformanceCounter, 1) { wr64(ARG(0), mach_absolute_time()); return 1; }
uint32_t rt_tick_ms(void) {
    pthread_once(&tb_once, tb_init);
    return (uint32_t)(mach_continuous_time() * tb.numer / tb.denom / 1000000ull);
}
STDCALL(kernel32, GetTickCount, 0) { return rt_tick_ms(); }

static uint64_t now_filetime(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 10000000ull + (uint64_t)ts.tv_nsec / 100 + 116444736000000000ull;
}
STDCALL(kernel32, GetSystemTimeAsFileTime, 1) {
    uint64_t ft = now_filetime();
    wr32(ARG(0), (uint32_t)ft);
    wr32(ARG(0) + 4, (uint32_t)(ft >> 32));
    return 0;
}
static void put_systemtime(uint32_t a, const struct tm *t, int ms) {
    wr16(a + 0, (uint16_t)(t->tm_year + 1900));
    wr16(a + 2, (uint16_t)(t->tm_mon + 1));
    wr16(a + 4, (uint16_t)t->tm_wday);
    wr16(a + 6, (uint16_t)t->tm_mday);
    wr16(a + 8, (uint16_t)t->tm_hour);
    wr16(a + 10, (uint16_t)t->tm_min);
    wr16(a + 12, (uint16_t)t->tm_sec);
    wr16(a + 14, (uint16_t)ms);
}
STDCALL(kernel32, GetSystemTime, 1) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm t;
    gmtime_r(&tv.tv_sec, &t);
    put_systemtime(ARG(0), &t, tv.tv_usec / 1000);
    return 0;
}
STDCALL(kernel32, GetLocalTime, 1) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm t;
    localtime_r(&tv.tv_sec, &t);
    put_systemtime(ARG(0), &t, tv.tv_usec / 1000);
    return 0;
}
STDCALL(kernel32, GetTimeZoneInformation, 1) {
    uint32_t z = ARG(0);
    memset(G(z), 0, 172);
    time_t now = time(NULL);
    struct tm lt;
    localtime_r(&now, &lt);
    /* standard bias: the offset at a time of year without daylight saving */
    struct tm jan = lt, jul = lt;
    jan.tm_mon = 0; jan.tm_mday = 1; jan.tm_isdst = -1;
    jul.tm_mon = 6; jul.tm_mday = 1; jul.tm_isdst = -1;
    time_t tj = mktime(&jan), tu = mktime(&jul);
    struct tm a, b;
    localtime_r(&tj, &a);
    localtime_r(&tu, &b);
    long off_std = a.tm_isdst ? b.tm_gmtoff : a.tm_gmtoff;
    long off_dst = a.tm_isdst ? a.tm_gmtoff : b.tm_gmtoff;
    wr32(z + 0, (uint32_t)(int32_t)(-off_std / 60));
    utf8_to_gwcs(a.tm_isdst ? b.tm_zone : a.tm_zone, z + 4, 32);
    utf8_to_gwcs(a.tm_isdst ? a.tm_zone : b.tm_zone, z + 88, 32);
    wr32(z + 168, (uint32_t)(int32_t)(-(off_dst - off_std) / 60));
    if (off_std == off_dst) return 0;          /* TIME_ZONE_ID_UNKNOWN: no daylight saving */
    return lt.tm_isdst ? 2 : 1;                /* TIME_ZONE_ID_DAYLIGHT / STANDARD */
}
STDCALL(kernel32, SystemTimeToTzSpecificLocalTime, 3) {
    uint32_t in = ARG(1), out = ARG(2);
    struct tm t = {0};
    t.tm_year = rd16(in) - 1900;
    t.tm_mon = rd16(in + 2) - 1;
    t.tm_mday = rd16(in + 6);
    t.tm_hour = rd16(in + 8);
    t.tm_min = rd16(in + 10);
    t.tm_sec = rd16(in + 12);
    time_t u = timegm(&t);
    struct tm l;
    if (ARG(0)) {
        int32_t bias = (int32_t)rd32(ARG(0));   /* explicit zone: apply its standard bias */
        u -= (time_t)bias * 60;
        gmtime_r(&u, &l);
    } else {
        localtime_r(&u, &l);
    }
    put_systemtime(out, &l, rd16(in + 14));
    return 1;
}

/* ================================================================ code pages */
static const uint16_t cp1252_hi[32] = {
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};
static const uint16_t cp437_hi[128] = {
    0x00C7, 0x00FC, 0x00E9, 0x00E2, 0x00E4, 0x00E0, 0x00E5, 0x00E7, 0x00EA, 0x00EB, 0x00E8, 0x00EF, 0x00EE, 0x00EC, 0x00C4, 0x00C5,
    0x00C9, 0x00E6, 0x00C6, 0x00F4, 0x00F6, 0x00F2, 0x00FB, 0x00F9, 0x00FF, 0x00D6, 0x00DC, 0x00A2, 0x00A3, 0x00A5, 0x20A7, 0x0192,
    0x00E1, 0x00ED, 0x00F3, 0x00FA, 0x00F1, 0x00D1, 0x00AA, 0x00BA, 0x00BF, 0x2310, 0x00AC, 0x00BD, 0x00BC, 0x00A1, 0x00AB, 0x00BB,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
    0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x255E, 0x255F, 0x255A, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256C, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256B, 0x256A, 0x2518, 0x250C, 0x2588, 0x2584, 0x258C, 0x2590, 0x2580,
    0x03B1, 0x00DF, 0x0393, 0x03C0, 0x03A3, 0x03C3, 0x00B5, 0x03C4, 0x03A6, 0x0398, 0x03A9, 0x03B4, 0x221E, 0x03C6, 0x03B5, 0x2229,
    0x2261, 0x00B1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00F7, 0x2248, 0x00B0, 0x2219, 0x00B7, 0x02DC, 0x00B2, 0x207F, 0x25A0, 0x00A0,
};

static int norm_cp(uint32_t cp) {
    if (cp == 0 || cp == 3) return 1252;   /* CP_ACP, CP_THREAD_ACP */
    if (cp == 1) return 437;               /* CP_OEMCP */
    if (cp == 2) return 1252;              /* CP_MACCP: no Mac Roman support, treated as the ANSI page */
    return (int)cp;
}
static bool cp_supported(int cp) { return cp == 1252 || cp == 437 || cp == 65001 || cp == 20127 || cp == 28591; }

uint16_t rt_cp_to_ucs(int cp, uint8_t b) {
    if (b < 0x80) return b;
    if (cp == 1252) return b < 0xA0 ? cp1252_hi[b - 0x80] : b;
    if (cp == 437) return cp437_hi[b - 0x80];
    if (cp == 20127) return '?';
    return b;   /* 28591: Latin-1 */
}
int rt_ucs_to_cp(int cp, uint32_t u) {
    if (u < 0x80) return (int)u;
    if (cp == 28591) return u < 0x100 ? (int)u : -1;
    if (cp == 20127) return -1;
    if (cp == 1252) {
        if (u >= 0xA0 && u < 0x100) return (int)u;
        for (int k = 0; k < 32; k++) if (cp1252_hi[k] == u) return 0x80 + k;
        return -1;
    }
    for (int k = 0; k < 128; k++) if (cp437_hi[k] == u) return 0x80 + k;
    return -1;
}

STDCALL(kernel32, GetACP, 0) { return 1252; }
STDCALL(kernel32, GetOEMCP, 0) { return 437; }
STDCALL(kernel32, IsValidCodePage, 1) { return cp_supported((int)ARG(0)); }
STDCALL(kernel32, GetCPInfo, 2) {
    int cp = norm_cp(ARG(0));
    if (!cp_supported(cp)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t i = ARG(1);
    memset(G(i), 0, 18);
    wr32(i, cp == 65001 ? 4 : 1);
    wr8(i + 4, '?');
    return 1;
}

/* decode one UTF-8 sequence; returns bytes consumed, *u = U+FFFD on invalid input */
static int utf8_dec(const uint8_t *s, size_t n, uint32_t *u) {
    uint8_t b = s[0];
    if (b < 0x80) { *u = b; return 1; }
    int len = b >= 0xF0 && b < 0xF5 ? 4 : b >= 0xE0 ? 3 : b >= 0xC2 && b < 0xE0 ? 2 : 0;
    if (b >= 0xF5) len = 0;
    if (!len || (size_t)len > n) { *u = 0xFFFD; return 1; }
    uint32_t v = b & (0x7F >> len);
    for (int k = 1; k < len; k++) {
        if ((s[k] & 0xC0) != 0x80) { *u = 0xFFFD; return 1; }
        v = (v << 6) | (s[k] & 0x3F);
    }
    if ((len == 3 && v < 0x800) || (len == 4 && (v < 0x10000 || v > 0x10FFFF)) || (v >= 0xD800 && v < 0xE000)) { *u = 0xFFFD; return 1; }
    *u = v;
    return len;
}

STDCALL(kernel32, MultiByteToWideChar, 6) {
    int cp = norm_cp(ARG(0));
    uint32_t src = ARG(2), dst = ARG(4), cap = ARG(5);
    int32_t n = (int32_t)ARG(3);
    if (!cp_supported(cp) || !src || n == 0 || (cap && !dst)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    size_t len = n < 0 ? gstrlen(src) + 1 : (size_t)n;
    const uint8_t *s = (const uint8_t *)G(src);
    uint32_t o = 0;
    for (size_t k = 0; k < len;) {
        uint32_t u;
        if (cp == 65001) k += (size_t)utf8_dec(s + k, len - k, &u);
        else u = rt_cp_to_ucs(cp, s[k++]);
        uint32_t units = u >= 0x10000 ? 2 : 1;
        if (cap) {
            if (o + units > cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
            if (units == 2) {
                wr16(dst + 2 * o, (uint16_t)(0xD800 + ((u - 0x10000) >> 10)));
                wr16(dst + 2 * o + 2, (uint16_t)(0xDC00 + ((u - 0x10000) & 0x3FF)));
            } else wr16(dst + 2 * o, (uint16_t)u);
        }
        o += units;
    }
    return o;
}

STDCALL(kernel32, WideCharToMultiByte, 8) {
    int cp = norm_cp(ARG(0));
    uint32_t src = ARG(2), dst = ARG(4), cap = ARG(5), defc = ARG(6), used = ARG(7);
    int32_t n = (int32_t)ARG(3);
    if (!cp_supported(cp) || !src || n == 0 || (cap && !dst)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    size_t len = n < 0 ? gwcslen(src) + 1 : (size_t)n;
    uint8_t dch = defc ? rd8(defc) : '?';
    bool any_def = false;
    uint32_t o = 0;
    for (size_t k = 0; k < len; k++) {
        uint32_t u = rd16(src + 2 * (uint32_t)k);
        if (u >= 0xD800 && u < 0xDC00 && k + 1 < len) {
            uint32_t lo = rd16(src + 2 * (uint32_t)(k + 1));
            if (lo >= 0xDC00 && lo < 0xE000) { u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00); k++; }
        }
        uint8_t buf[4];
        int bl;
        if (cp == 65001) {
            if (u >= 0xD800 && u < 0xE000) u = 0xFFFD;
            if (u < 0x80) { buf[0] = (uint8_t)u; bl = 1; }
            else if (u < 0x800) { buf[0] = (uint8_t)(0xC0 | (u >> 6)); buf[1] = (uint8_t)(0x80 | (u & 0x3F)); bl = 2; }
            else if (u < 0x10000) { buf[0] = (uint8_t)(0xE0 | (u >> 12)); buf[1] = (uint8_t)(0x80 | ((u >> 6) & 0x3F)); buf[2] = (uint8_t)(0x80 | (u & 0x3F)); bl = 3; }
            else { buf[0] = (uint8_t)(0xF0 | (u >> 18)); buf[1] = (uint8_t)(0x80 | ((u >> 12) & 0x3F)); buf[2] = (uint8_t)(0x80 | ((u >> 6) & 0x3F)); buf[3] = (uint8_t)(0x80 | (u & 0x3F)); bl = 4; }
        } else {
            int b = rt_ucs_to_cp(cp, u);
            if (b < 0) { b = dch; any_def = true; }
            buf[0] = (uint8_t)b;
            bl = 1;
        }
        if (cap) {
            if (o + (uint32_t)bl > cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
            for (int j = 0; j < bl; j++) wr8(dst + o + (uint32_t)j, buf[j]);
        }
        o += (uint32_t)bl;
    }
    if (used) wr32(used, any_def);
    return o;
}

/* ================================================================ character types and case mapping */
static uint16_t ctype1(uint32_t u) {
    uint16_t f = 0;
    if (iswupper((wint_t)u)) f |= 0x001;
    if (iswlower((wint_t)u)) f |= 0x002;
    if (u >= '0' && u <= '9') f |= 0x004;
    if (iswspace((wint_t)u)) f |= 0x008;
    if (iswpunct((wint_t)u)) f |= 0x010;
    if (iswcntrl((wint_t)u)) f |= 0x020;
    if (u == ' ' || u == '\t') f |= 0x040;
    if ((u >= '0' && u <= '9') || ((u | 32) >= 'a' && (u | 32) <= 'f')) f |= 0x080;
    if (iswalpha((wint_t)u)) f |= 0x100;
    if (u || f) f |= 0x200;   /* C1_DEFINED */
    return f;
}
STDCALL(kernel32, GetStringTypeW, 4) {
    uint32_t type = ARG(0), src = ARG(1), out = ARG(3);
    int32_t n = (int32_t)ARG(2);
    if (type != 1) { rt_log("GetStringTypeW: info type %u is not supported", type); rt_set_last_error(1004); return 0; }
    size_t len = n < 0 ? gwcslen(src) + 1 : (size_t)n;
    for (size_t k = 0; k < len; k++) wr16(out + 2 * (uint32_t)k, ctype1(rd16(src + 2 * (uint32_t)k)));
    return 1;
}
STDCALL(kernel32, GetStringTypeA, 5) {
    uint32_t type = ARG(1), src = ARG(2), out = ARG(4);
    int32_t n = (int32_t)ARG(3);
    if (type != 1) { rt_log("GetStringTypeA: info type %u is not supported", type); rt_set_last_error(1004); return 0; }
    size_t len = n < 0 ? gstrlen(src) + 1 : (size_t)n;
    for (size_t k = 0; k < len; k++) wr16(out + 2 * (uint32_t)k, ctype1(rt_cp_to_ucs(1252, rd8(src + (uint32_t)k))));
    return 1;
}
static uint32_t lcmap(uint32_t flags, uint32_t u) {
    if (flags & 0x100) return (uint32_t)towlower((wint_t)u);
    if (flags & 0x200) return (uint32_t)towupper((wint_t)u);
    return u;
}
STDCALL(kernel32, LCMapStringW, 6) {
    uint32_t fl = ARG(1), src = ARG(2), dst = ARG(4), cap = ARG(5);
    int32_t n = (int32_t)ARG(3);
    if ((fl & ~0x300u) || (fl & 0x300) == 0x300) { rt_log("LCMapStringW: flags 0x%x are not supported", fl); rt_set_last_error(1004); return 0; }
    size_t len = n < 0 ? gwcslen(src) + 1 : (size_t)n;
    if (!cap) return (uint32_t)len;
    if (len > cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    for (size_t k = 0; k < len; k++) wr16(dst + 2 * (uint32_t)k, (uint16_t)lcmap(fl, rd16(src + 2 * (uint32_t)k)));
    return (uint32_t)len;
}
STDCALL(kernel32, LCMapStringA, 6) {
    uint32_t fl = ARG(1), src = ARG(2), dst = ARG(4), cap = ARG(5);
    int32_t n = (int32_t)ARG(3);
    if ((fl & ~0x300u) || (fl & 0x300) == 0x300) { rt_log("LCMapStringA: flags 0x%x are not supported", fl); rt_set_last_error(1004); return 0; }
    size_t len = n < 0 ? gstrlen(src) + 1 : (size_t)n;
    if (!cap) return (uint32_t)len;
    if (len > cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    for (size_t k = 0; k < len; k++) {
        uint32_t u = lcmap(fl, rt_cp_to_ucs(1252, rd8(src + (uint32_t)k)));
        int b = rt_ucs_to_cp(1252, u);
        wr8(dst + (uint32_t)k, (uint8_t)(b < 0 ? rd8(src + (uint32_t)k) : b));
    }
    return (uint32_t)len;
}

STDCALL(kernel32, GetLocaleInfoA, 4) {
    const char *v;
    switch (ARG(1) & 0x0FFFFFFFu) {
    case 0x1: v = "0409"; break;          /* LOCALE_ILANGUAGE */
    case 0x3: v = "ENU"; break;           /* LOCALE_SABBREVLANGNAME */
    case 0x7: v = "USA"; break;           /* LOCALE_SABBREVCTRYNAME */
    case 0xB: v = "437"; break;           /* LOCALE_IDEFAULTCODEPAGE */
    case 0xE: v = "."; break;             /* LOCALE_SDECIMAL */
    case 0xF: v = ","; break;             /* LOCALE_STHOUSAND */
    case 0x10: v = "3;0"; break;          /* LOCALE_SGROUPING */
    case 0x14: v = "$"; break;            /* LOCALE_SCURRENCY */
    case 0x1001: v = "English"; break;    /* LOCALE_SENGLANGUAGE */
    case 0x1002: v = "United States"; break;
    case 0x1004: v = "1252"; break;       /* LOCALE_IDEFAULTANSICODEPAGE */
    case 0x59: v = "en"; break;           /* LOCALE_SISO639LANGNAME */
    case 0x5A: v = "US"; break;           /* LOCALE_SISO3166CTRYNAME */
    default:
        rt_log("GetLocaleInfoA: locale data 0x%x is not available", ARG(1));
        rt_set_last_error(1004);
        return 0;
    }
    uint32_t L = (uint32_t)strlen(v) + 1;
    if (!ARG(3)) return L;
    if (ARG(3) < L) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    gstrcpy_n(ARG(2), v, ARG(3));
    return L;
}

STDCALL(kernel32, lstrlenA, 1) { return ARG(0) ? (uint32_t)gstrlen(ARG(0)) : 0; }
STDCALL(kernel32, lstrlenW, 1) { return ARG(0) ? (uint32_t)gwcslen(ARG(0)) : 0; }

/* ================================================================ FormatMessage */
static const struct { uint32_t code; const char *text; } sys_msgs[] = {
    {0, "The operation completed successfully."},
    {2, "The system cannot find the file specified."},
    {3, "The system cannot find the path specified."},
    {5, "Access is denied."},
    {6, "The handle is invalid."},
    {8, "Not enough storage is available to process this command."},
    {18, "There are no more files."},
    {31, "A device attached to the system is not functioning."},
    {32, "The process cannot access the file because it is being used by another process."},
    {38, "Reached the end of the file."},
    {50, "The request is not supported."},
    {80, "The file exists."},
    {87, "The parameter is incorrect."},
    {112, "There is not enough space on the disk."},
    {120, "This function is not supported on this system."},
    {122, "The data area passed to a system call is too small."},
    {126, "The specified module could not be found."},
    {127, "The specified procedure could not be found."},
    {145, "The directory is not empty."},
    {183, "Cannot create a file when that file already exists."},
    {203, "The system could not find the environment option that was entered."},
    {259, "No more data is available."},
    {998, "Invalid access to memory location."},
    {1004, "Invalid flags."},
};

static uint32_t format_message(bool wide, CPU *c) {
    uint32_t fl = ARG(0), srcp = ARG(1), id = ARG(2), buf = ARG(4), cap = ARG(5), args = ARG(6);
    char text[4096];
    if (fl & 0x1000) {   /* FORMAT_MESSAGE_FROM_SYSTEM */
        const char *t = NULL;
        for (size_t k = 0; k < sizeof sys_msgs / sizeof *sys_msgs; k++) if (sys_msgs[k].code == id) t = sys_msgs[k].text;
        if (!t) { rt_set_last_error(317); return 0; }   /* ERROR_MR_MID_NOT_FOUND */
        snprintf(text, sizeof text, "%s\r\n", t);
    } else if (fl & 0x400) {   /* FORMAT_MESSAGE_FROM_STRING */
        char *s = wide ? gwcs_to_utf8(srcp) : gstrdup_host(srcp);
        if (!s) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
        size_t o = 0;
        for (const char *p = s; *p && o < sizeof text - 1;) {
            if (*p == '%' && p[1] >= '1' && p[1] <= '9' && !(fl & 0x200)) {
                int n = 0;
                p++;
                while (*p >= '0' && *p <= '9') n = n * 10 + (*p++ - '0');
                if (*p == '!') {   /* %n!fmt! */
                    const char *e = strchr(p + 1, '!');
                    if (e) p = e + 1;
                }
                uint32_t a = (fl & 0x2000) ? rd32(args + 4u * (uint32_t)(n - 1)) : rd32(rd32(args) + 4u * (uint32_t)(n - 1));
                char *v = a ? (wide ? gwcs_to_utf8(a) : gstrdup_host(a)) : NULL;
                o += (size_t)snprintf(text + o, sizeof text - o, "%s", v ? v : "");
                free(v);
                if (o >= sizeof text) o = sizeof text - 1;
            } else if (*p == '%' && p[1] == 'n') { text[o++] = '\r'; if (o < sizeof text - 1) text[o++] = '\n'; p += 2; }
            else if (*p == '%' && p[1]) { text[o++] = p[1]; p += 2; }
            else text[o++] = *p++;
        }
        text[o] = 0;
        free(s);
    } else {
        rt_log("FormatMessage: source flags 0x%x (message tables in modules) are not supported", fl);
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
    uint16_t w[4096];
    uint32_t L = wide ? (uint32_t)utf8_to_utf16(text, w, 4096) : (uint32_t)strlen(text);
    uint32_t unit = wide ? 2 : 1;
    if (fl & 0x100) {   /* FORMAT_MESSAGE_ALLOCATE_BUFFER */
        uint32_t n = L + 1 > cap ? L + 1 : cap;
        uint32_t p = gcalloc(n * unit);
        if (!p) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        wr32(buf, p);
        buf = p;
        cap = n;
    }
    if (L + 1 > cap) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    if (wide) utf8_to_gwcs(text, buf, cap);
    else gstrcpy_n(buf, text, cap);
    return L;
}
STDCALL(kernel32, FormatMessageA, 7) { return format_message(false, c); }
STDCALL(kernel32, FormatMessageW, 7) { return format_message(true, c); }
