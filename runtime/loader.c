/* Guest module loader.
 *
 * Each translated module (the game executable and the DLLs it uses) is loaded from the player's
 * original file, which must match the SHA-256 recorded at translation time. Its headers and sections
 * are copied into guest memory at the translation base, its base relocations are applied when that
 * base differs from the preferred one (exactly as tools/pe32.py did before translating), its
 * functions are registered for indirect calls, and its import table is bound: native DLLs to runtime
 * thunks, translated DLLs to their guest exports. DLL entry points run after their dependencies. */
#include "rt.h"
#include <CommonCrypto/CommonDigest.h>
#include <ctype.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

extern const GModule mod_Singularity_exe, mod_binkw32_dll, mod_ogg_dll, mod_vorbis_dll, mod_vorbisfile_dll,
    mod_PhysXExtensions_dll, mod_NxCooking_dll, mod_PhysXLoader_dll, mod_PhysXCore_dll, mod_PhysXCooking_dll,
    mod_PhysXDevice_dll;

typedef struct ModuleDesc {
    const GModule *m;
    int where;            /* 0: game Binaries folder, 1: PhysX runtime folder */
} ModuleDesc;

static const ModuleDesc all_modules[] = {
    {&mod_Singularity_exe, 0}, {&mod_binkw32_dll, 0}, {&mod_ogg_dll, 0}, {&mod_vorbis_dll, 0},
    {&mod_vorbisfile_dll, 0}, {&mod_PhysXExtensions_dll, 0}, {&mod_NxCooking_dll, 0},
    {&mod_PhysXLoader_dll, 1}, {&mod_PhysXCore_dll, 1}, {&mod_PhysXCooking_dll, 1}, {&mod_PhysXDevice_dll, 1},
};
#define NMOD (sizeof all_modules / sizeof all_modules[0])

typedef struct Loaded {
    int state;            /* 0 not loaded, 1 loading, 2 mapped, 3 initialized */
    uint32_t refs;
    bool no_thread_calls;     /* DisableThreadLibraryCalls */
    char winpath[512];
} Loaded;
static Loaded loaded[NMOD];
static pthread_mutex_t load_lock = PTHREAD_MUTEX_INITIALIZER;   /* recursive, see rt_loader_init */

char rt_game_dir[1024];
char rt_game_root[1024];
static char physx_dir[1024];

/* fake module handles for natively implemented DLLs: distinct, page-aligned, never mapped */
#define NATIVE_HMOD_BASE 0xFFE00000u
static const char *native_dlls[] = {
    "kernel32.dll", "user32.dll", "gdi32.dll", "advapi32.dll", "msvcr90.dll", "msvcr80.dll", "msvcp90.dll",
    "winmm.dll", "dbghelp.dll", "ws2_32.dll", "wsock32.dll", "ole32.dll", "imm32.dll", "shell32.dll",
    "oleaut32.dll", "dsound.dll", "crypt32.dll", "wininet.dll", "powrprof.dll", "iphlpapi.dll", "faultrep.dll",
    "xinput1_3.dll", "d3d9.dll", "d3dx9_42.dll", "d3dx10_42.dll", "dinput8.dll", "xapofx1_3.dll",
    "cudart32_41_22.dll", "ntdll.dll", "xaudio2_7.dll", "x3daudio1_7.dll",
};
#define NNATIVE (sizeof native_dlls / sizeof native_dlls[0])

static int find_module(const char *name) {
    const char *b = name;
    for (const char *p = name; *p; p++)
        if (*p == '\\' || *p == '/') b = p + 1;
    char tmp[256];
    snprintf(tmp, sizeof tmp, "%s", b);
    if (!strchr(tmp, '.') && strlen(tmp) + 4 < sizeof tmp) strcat(tmp, ".dll");
    for (size_t k = 0; k < NMOD; k++)
        if (!strcasecmp(all_modules[k].m->name, tmp)) return (int)k;
    return -1;
}

static int find_native(const char *name) {
    const char *b = name;
    for (const char *p = name; *p; p++)
        if (*p == '\\' || *p == '/') b = p + 1;
    char tmp[256];
    snprintf(tmp, sizeof tmp, "%s", b);
    if (!strchr(tmp, '.') && strlen(tmp) + 4 < sizeof tmp) strcat(tmp, ".dll");
    for (size_t k = 0; k < NNATIVE; k++)
        if (!strcasecmp(native_dlls[k], tmp)) return (int)k;
    return -1;
}

static void host_path_of(int k, char *out, size_t n) {
    const ModuleDesc *d = &all_modules[k];
    snprintf(out, n, "%s/%s", d->where ? physx_dir : rt_game_dir, d->m->name);
}

static void sha256_file(const uint8_t *data, size_t n, char hex[65]) {
    unsigned char md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data, (CC_LONG)n, md);
    for (int k = 0; k < 32; k++) sprintf(hex + 2 * k, "%02x", md[k]);
}

static uint32_t u32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint16_t u16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }

static void map_image(int k) {
    const GModule *m = all_modules[k].m;
    char path[1200];
    host_path_of(k, path, sizeof path);
    int fd = open(path, O_RDONLY);
    if (fd < 0) rt_fatal("cannot open %s: the game file %s is required", path, m->name);
    struct stat st;
    fstat(fd, &st);
    uint8_t *raw = malloc((size_t)st.st_size);
    if (!raw || read(fd, raw, (size_t)st.st_size) != st.st_size) rt_fatal("cannot read %s", path);
    close(fd);
    char hex[65];
    sha256_file(raw, (size_t)st.st_size, hex);
    if (strcmp(hex, m->sha256))
        rt_fatal("%s is not the supported version (SHA-256 %s, expected %s). This port supports the GOG release of Singularity.",
                 path, hex, m->sha256);
    uint32_t pe = u32(raw + 0x3C);
    uint16_t nsec = u16(raw + pe + 6), optsz = u16(raw + pe + 20);
    const uint8_t *opt = raw + pe + 24;
    uint32_t hdrsz = u32(opt + 60);
    if (!rt_vm_map_fixed(m->base, m->span)) rt_fatal("cannot map %s at 0x%08x: the address range is in use", m->name, m->base);
    memcpy(G(m->base), raw, hdrsz < (uint32_t)st.st_size ? hdrsz : (uint32_t)st.st_size);
    for (uint16_t s = 0; s < nsec; s++) {
        const uint8_t *sh = opt + optsz + 40u * s;
        uint32_t vs = u32(sh + 8), va = u32(sh + 12), rs = u32(sh + 16), ro = u32(sh + 20);
        uint32_t n = rs < (vs ? vs : rs) ? rs : (vs ? vs : rs);
        if (n && (uint64_t)ro + n <= (uint64_t)st.st_size) memcpy(G(m->base + va), raw + ro, n);
    }
    /* relocations, as tools/pe32.py applied them before translation */
    uint32_t delta = m->base - m->preferred_base;
    if (delta) {
        uint32_t rrva = u32(opt + 96 + 5 * 8), rsz = u32(opt + 96 + 5 * 8 + 4);
        uint32_t p = rrva, end = rrva + rsz;
        while (p + 8 <= end) {
            uint32_t page = rd32(m->base + p), bsz = rd32(m->base + p + 4);
            if (bsz < 8) break;
            for (uint32_t e = 0; e < (bsz - 8) / 2; e++) {
                uint16_t ent = rd16(m->base + p + 8 + 2 * e);
                if (ent >> 12 == 3) {
                    uint32_t a = m->base + page + (ent & 0xFFF);
                    wr32(a, rd32(a) + delta);
                } else if (ent >> 12) {
                    rt_fatal("%s: relocation type %d is not supported", m->name, ent >> 12);
                }
            }
            p += bsz;
        }
    }
    free(raw);
    for (uint32_t f = 0; f < m->nfuncs; f++) rt_register_function(m->funcs[f].addr, m->funcs[f].fn);
}

static uint32_t export_of(const GModule *m, const char *name, uint32_t ordinal) {
    for (const GExport *e = m->exports; e->addr; e++) {
        if (name && e->name && !strcmp(e->name, name)) return e->addr;
        if (!name && !e->name && e->ordinal == ordinal) return e->addr;
    }
    return 0;
}

static int load_index(int k, bool run_init);

static void bind_imports(int k) {
    const GModule *m = all_modules[k].m;
    for (const GImport *im = m->imports; im->slot; im++) {
        uint32_t v = 0;
        if (im->thunk) {
            const RtExport *ex = rt_find_export(im->dll, im->name);
            if (ex && ex->data) v = ex->data();
            else v = rt_thunk_address(im->thunk, im->dll, im->name);
        } else {
            int d = find_module(im->dll);
            if (d < 0) rt_fatal("%s imports %s from %s, which is neither native nor translated", m->name, im->name, im->dll);
            load_index(d, true);
            if (im->name[0] == '#') v = export_of(all_modules[d].m, NULL, (uint32_t)atoi(im->name + 1));
            else v = export_of(all_modules[d].m, im->name, 0);
            if (!v) rt_fatal("%s imports %s from %s, which does not export it", m->name, im->name, im->dll);
        }
        wr32(im->slot, v);
    }
}

static void run_dll_main(int k, uint32_t reason) {
    const GModule *m = all_modules[k].m;
    if (!m->entry || !strcasecmp(m->name + strlen(m->name) - 4, ".exe")) return;
    uint32_t args[3] = {m->base, reason, 0};
    rt_log("loader: %s DllMain(%u)", m->name, reason);
    uint32_t r = rt_invoke(rt_cpu(), m->entry, 3, args);
    if (reason == 1 && !r) rt_fatal("%s: DllMain(DLL_PROCESS_ATTACH) failed", m->name);
}

static int load_index(int k, bool run_init) {
    pthread_mutex_lock(&load_lock);
    Loaded *L = &loaded[k];
    if (L->state == 0) {
        L->state = 1;
        map_image(k);
        L->state = 2;
        bind_imports(k);
        const ModuleDesc *d = &all_modules[k];
        snprintf(L->winpath, sizeof L->winpath, "%s\\%s", d->where ? "C:\\Program Files\\NVIDIA Corporation\\PhysX\\Engine\\v2.8.3" : "C:\\Games\\Singularity\\Binaries", d->m->name);
        rt_log("loader: mapped %s at 0x%08x (%u functions)", d->m->name, d->m->base, d->m->nfuncs);
    }
    if (run_init && L->state == 2) {
        L->state = 3;
        run_dll_main(k, 1);
    }
    L->refs++;
    pthread_mutex_unlock(&load_lock);
    return k;
}

static void loader_lock_init(void) {
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&load_lock, &a);
}

/* The folder of the modules that are not in the game folder (where 1; install.sh puts the files there) */
static pthread_once_t physx_dir_once = PTHREAD_ONCE_INIT;
static void physx_dir_init(void) {
    const char *px = getenv("SING_PHYSX_DIR");
    if (px) snprintf(physx_dir, sizeof physx_dir, "%s", px);
    else {
        const char *home = getenv("HOME");
        snprintf(physx_dir, sizeof physx_dir, "%s/Library/Application Support/SingularityMac/PhysX", home ? home : "");
    }
}

bool rt_system_file(size_t i, char *path, size_t n, const char **name, const char **sha256) {
    pthread_once(&physx_dir_once, physx_dir_init);
    for (size_t k = 0; k < NMOD; k++) {
        if (!all_modules[k].where) continue;
        if (i--) continue;
        int r = snprintf(path, n, "%s/%s", physx_dir, all_modules[k].m->name);
        if (r < 0 || (size_t)r >= n) {
            if (n) path[0] = 0;
        }
        *name = all_modules[k].m->name;
        *sha256 = all_modules[k].m->sha256;
        return true;
    }
    return false;
}

void rt_load_modules(const char *game_dir) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, loader_lock_init);
    snprintf(rt_game_dir, sizeof rt_game_dir, "%s", game_dir);
    snprintf(rt_game_root, sizeof rt_game_root, "%s", game_dir);
    char *slash = strrchr(rt_game_root, '/');
    if (slash) *slash = 0;
    pthread_once(&physx_dir_once, physx_dir_init);
    /* the executable, its static imports and their DllMains; the EXE's entry runs from main */
    load_index(0, false);
}

uint32_t rt_main_module(void) { return all_modules[0].m->base; }

const GModule *rt_module_by_name(const char *name) {
    int k = find_module(name);
    return k >= 0 ? all_modules[k].m : NULL;
}

/* LoadLibrary: translated modules are loaded on demand, native DLLs get a fake handle,
 * anything else does not exist on this system. */
uint32_t rt_load_library(const char *name) {
    int k = find_module(name);
    if (k >= 0) {
        char path[1200];
        host_path_of(k, path, sizeof path);
        if (access(path, R_OK) != 0) { rt_log("LoadLibrary(%s): %s not found", name, path); return 0; }
        load_index(k, true);
        return all_modules[k].m->base;
    }
    int n = find_native(name);
    if (n >= 0) return NATIVE_HMOD_BASE + 0x1000u * (uint32_t)n;
    rt_log("LoadLibrary(%s): no such module", name);
    return 0;
}

bool rt_free_library(uint32_t h) {
    for (size_t k = 0; k < NMOD; k++)
        if (all_modules[k].m->base == h) {
            pthread_mutex_lock(&load_lock);
            if (loaded[k].refs) loaded[k].refs--;
            pthread_mutex_unlock(&load_lock);
            return true;   /* modules stay mapped: translated code and data may still be referenced */
        }
    return h >= NATIVE_HMOD_BASE && h < NATIVE_HMOD_BASE + 0x1000u * NNATIVE;
}

uint32_t rt_module_handle(const char *name) {
    if (!name) return all_modules[0].m->base;
    int k = find_module(name);
    if (k >= 0) return loaded[k].state >= 2 ? all_modules[k].m->base : 0;
    int n = find_native(name);
    if (n >= 0) return NATIVE_HMOD_BASE + 0x1000u * (uint32_t)n;
    return 0;
}

uint32_t rt_module_export(uint32_t h, const char *name, uint32_t ordinal) {
    for (size_t k = 0; k < NMOD; k++)
        if (all_modules[k].m->base == h && loaded[k].state >= 2) return export_of(all_modules[k].m, name, ordinal);
    if (h >= NATIVE_HMOD_BASE && h < NATIVE_HMOD_BASE + 0x1000u * NNATIVE && name) {
        const char *dll = native_dlls[(h - NATIVE_HMOD_BASE) / 0x1000u];
        const RtExport *e = rt_find_export(dll, name);
        if (!e) { rt_log("GetProcAddress(%s, %s): not implemented natively", dll, name); return 0; }
        if (e->data) return e->data();
        return rt_thunk_address(e->fn, dll, name);
    }
    return 0;
}

const char *rt_module_path(uint32_t h) {
    for (size_t k = 0; k < NMOD; k++)
        if (all_modules[k].m->base == h && loaded[k].state >= 2) return loaded[k].winpath;
    if (h >= NATIVE_HMOD_BASE && h < NATIVE_HMOD_BASE + 0x1000u * NNATIVE && !(h & 0xFFF)) {
        static char paths[NNATIVE][64];
        size_t k = (h - NATIVE_HMOD_BASE) / 0x1000u;
        pthread_mutex_lock(&load_lock);
        if (!paths[k][0]) snprintf(paths[k], sizeof paths[k], "C:\\Windows\\system32\\%s", native_dlls[k]);
        pthread_mutex_unlock(&load_lock);
        return paths[k];
    }
    return NULL;
}

void rt_loader_disable_thread_calls(uint32_t h) {
    for (size_t k = 0; k < NMOD; k++)
        if (all_modules[k].m->base == h) loaded[k].no_thread_calls = true;
}

/* DLL_THREAD_ATTACH (2) / DLL_THREAD_DETACH (3) for every initialized translated DLL, as Windows does
 * when a thread starts or ends */
void rt_loader_thread_notify(uint32_t reason) {
    pthread_mutex_lock(&load_lock);
    for (size_t k = 1; k < NMOD; k++)
        if (loaded[k].state == 3 && !loaded[k].no_thread_calls) run_dll_main((int)k, reason);
    pthread_mutex_unlock(&load_lock);
}

/* the guest module containing an address, for diagnostics */
const char *rt_module_of(uint32_t a) {
    for (size_t k = 0; k < NMOD; k++) {
        const GModule *m = all_modules[k].m;
        if (a >= m->base && a < m->base + m->span) return m->name;
    }
    return NULL;
}
