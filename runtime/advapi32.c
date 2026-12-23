/* advapi32.dll: registry, CryptoAPI random numbers, user name, event log.
 *
 * Registry: one store for all predefined roots, kept in memory and written to
 * <data root>/registry.txt after every change (written to a temporary file, then renamed). When lines of the file are
 * damaged at the start, the program keeps that file as registry.damaged.txt and goes on with the other lines.
 * File format, one record per line, every field hex-encoded UTF-8 or bytes:
 *   K <path>                          a key ("HKEY_LOCAL_MACHINE\SOFTWARE\...")
 *   V <path> <name> <type> <data>     a value
 * Key paths and value names compare case-insensitively, as on Windows. */
#include "handles.h"
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define REG_SZ 1u
#define REG_EXPAND_SZ 2u
#define REG_MULTI_SZ 7u
#define MAXKEYS 4096
#define MAXVALS 16384
#define MAXDATA (1u << 20)

typedef struct { char *path; } Key;
typedef struct { char *path, *name; uint32_t type, size; uint8_t *data; } Val;

static pthread_mutex_t rmu = PTHREAD_MUTEX_INITIALIZER;
static Key keys[MAXKEYS]; static int nkeys;
static Val vals[MAXVALS]; static int nvals;
static int loaded;
static char reg_file[1200];

/* open key handles: HKEY = 0x7E000000 + 4 * index */
#define HKEY_BASE 0x7E000000u
#define MAXOPEN 1024
static char *open_keys[MAXOPEN];

static const char *root_name(uint32_t h) {
    switch (h) {
    case 0x80000000u: return "HKEY_CLASSES_ROOT";
    case 0x80000001u: return "HKEY_CURRENT_USER";
    case 0x80000002u: return "HKEY_LOCAL_MACHINE";
    case 0x80000003u: return "HKEY_USERS";
    case 0x80000005u: return "HKEY_CURRENT_CONFIG";
    default: return NULL;
    }
}

/* ---------------- persistence ---------------- */
static void hex_out(FILE *f, const uint8_t *p, size_t n) {
    if (!n) { fputc('-', f); return; }
    for (size_t i = 0; i < n; i++) fprintf(f, "%02x", p[i]);
}
static uint8_t *hex_in(const char *s, size_t *n) {   /* NULL: not hex digits */
    if (!strcmp(s, "-")) { *n = 0; return calloc(1, 1); }
    size_t L = strlen(s);
    if (L % 2 || strspn(s, "0123456789abcdefABCDEF") != L) return NULL;
    uint8_t *o = malloc(L / 2 + 1);
    if (!o) rt_fatal("out of memory for the registry");
    for (size_t i = 0; i < L / 2; i++) {
        unsigned v;
        if (sscanf(s + 2 * i, "%2x", &v) != 1) { free(o); return NULL; }
        o[i] = (uint8_t)v;
    }
    o[L / 2] = 0;
    *n = L / 2;
    return o;
}
static int find_key(const char *path) {
    for (int i = 0; i < nkeys; i++) if (!strcasecmp(keys[i].path, path)) return i;
    return -1;
}
static int find_val(const char *path, const char *name) {
    for (int i = 0; i < nvals; i++) if (!strcasecmp(vals[i].path, path) && !strcasecmp(vals[i].name, name)) return i;
    return -1;
}
static bool add_key(const char *path) {   /* rmu held; adds the key and its parents */
    char tmp[1024];
    snprintf(tmp, sizeof tmp, "%s", path);
    for (char *p = tmp; ; p++) {
        if (*p == '\\' || !*p) {
            char save = *p; *p = 0;
            if (find_key(tmp) < 0) {
                if (nkeys == MAXKEYS) return false;
                char *d = strdup(tmp);
                if (!d) return false;
                keys[nkeys++].path = d;
            }
            *p = save;
            if (!save) break;
        }
    }
    return true;
}
/* Values that installed system software writes on Windows. The PhysX System Software installer records
 * the engine folder; PhysXLoader.dll loads "<PhysXCore Path>\v2.8.3\PhysXCore.dll" from it. The loader
 * (loader.c) gives the PhysX modules the Windows folder C:\Program Files\NVIDIA Corporation\PhysX\Engine\v2.8.3.
 * REG_SZ data is stored as UTF-16, as RegSetValueExW stores it. */
static void add_system_values(void) {   /* rmu held */
    static const struct { const char *path, *name, *sz; } sys[] = {
        { "HKEY_LOCAL_MACHINE\\SOFTWARE\\AGEIA Technologies", "PhysXCore Path", "C:\\Program Files\\NVIDIA Corporation\\PhysX\\Engine" },
    };
    for (size_t i = 0; i < sizeof sys / sizeof sys[0]; i++) {
        if (find_val(sys[i].path, sys[i].name) >= 0) continue;
        if (nvals == MAXVALS || !add_key(sys[i].path)) rt_fatal("the registry is full");
        uint16_t w[256];
        size_t nw = utf8_to_utf16(sys[i].sz, w, 256);
        char *p = strdup(sys[i].path), *nm = strdup(sys[i].name);
        uint8_t *d = malloc(2 * (nw + 1));
        if (!p || !nm || !d) rt_fatal("out of memory for the registry");
        memcpy(d, w, 2 * nw);
        d[2 * nw] = d[2 * nw + 1] = 0;
        vals[nvals++] = (Val){ p, nm, REG_SZ, (uint32_t)(2 * (nw + 1)), d };
    }
}
static void read_file(void);
static void load(void) {   /* rmu held */
    if (loaded) return;
    loaded = 1;
    read_file();
    add_system_values();
}
/* One line of the file; false: the line is damaged. save() ends each line with a line feed, so a line without one is cut
 * off, and its last field can be too short. */
static bool read_line(char *line, size_t len) {   /* rmu held */
    if (line[len - 1] != '\n') return false;
    line[--len] = 0;
    if (strlen(line) != len) return false;   /* a zero byte */
    if (!len) return true;
    char *f1 = strtok(line, " "), *f2 = strtok(NULL, " "), *f3 = strtok(NULL, " "), *f4 = strtok(NULL, " "), *f5 = strtok(NULL, " ");
    size_t n;
    if (f1 && !strcmp(f1, "K") && f2) {
        char *p = (char *)hex_in(f2, &n);
        if (!p) return false;
        if (!add_key(p)) rt_fatal("the registry is full");
        free(p);
        return true;
    }
    if (!f1 || strcmp(f1, "V") || !f5) return false;
    char *end, *p = (char *)hex_in(f2, &n), *nm = (char *)hex_in(f3, &n);
    uint32_t type = (uint32_t)strtoul(f4, &end, 16);
    uint8_t *d = hex_in(f5, &n);
    if (!p || !nm || !d || *end) { free(p); free(nm); free(d); return false; }
    if (nvals == MAXVALS || !add_key(p)) rt_fatal("the registry is full");
    vals[nvals++] = (Val){ p, nm, type, (uint32_t)n, d };
    return true;
}
static bool save(void);
static void read_file(void) {   /* rmu held */
    snprintf(reg_file, sizeof reg_file, "%s/registry.txt", rt_data_root());
    FILE *f = fopen(reg_file, "r");
    if (!f) { if (errno != ENOENT) rt_fatal("cannot read the registry file %s: %s", reg_file, strerror(errno)); return; }
    char *line = NULL; size_t cap = 0; ssize_t len; int damaged = 0;
    while ((len = getline(&line, &cap, f)) > 0) if (!read_line(line, (size_t)len)) damaged++;
    if (ferror(f)) rt_fatal("cannot read the registry file %s: %s", reg_file, strerror(errno));
    free(line);
    fclose(f);
    if (!damaged) return;
    char keep[1300];
    snprintf(keep, sizeof keep, "%s/registry.damaged.txt", rt_data_root());
    if (rename(reg_file, keep) != 0) { rt_log("[advapi32] cannot rename the damaged registry file %s: %s", reg_file, strerror(errno)); return; }
    rt_log("[advapi32] %d lines of the registry file are damaged: the file is now %s, and the other lines are in use (%d keys, %d values)",
           damaged, keep, nkeys, nvals);
    save();
}
static bool save(void) {   /* rmu held */
    char tmp[1300];
    snprintf(tmp, sizeof tmp, "%s.new", reg_file);
    FILE *f = fopen(tmp, "w");
    if (!f) { rt_log("[advapi32] cannot write %s: %s", tmp, strerror(errno)); return false; }
    for (int i = 0; i < nkeys; i++) { fputs("K ", f); hex_out(f, (const uint8_t *)keys[i].path, strlen(keys[i].path)); fputc('\n', f); }
    for (int i = 0; i < nvals; i++) {
        Val *v = &vals[i];
        fputs("V ", f); hex_out(f, (const uint8_t *)v->path, strlen(v->path));
        fputc(' ', f); hex_out(f, (const uint8_t *)v->name, strlen(v->name));
        fprintf(f, " %x ", v->type); hex_out(f, v->data, v->size); fputc('\n', f);
    }
    /* the data must be on the disk before the new name is: a power loss must not leave an empty or part file */
    bool ok = !ferror(f) && fflush(f) == 0 && (fcntl(fileno(f), F_BARRIERFSYNC) != -1 || fsync(fileno(f)) == 0);
    if (fclose(f) != 0) ok = false;
    if (!ok || rename(tmp, reg_file) != 0) { rt_log("[advapi32] cannot write the registry file %s", reg_file); unlink(tmp); return false; }
    return true;
}

/* ---------------- handles ---------------- */
static const char *key_path(uint32_t h) {   /* rmu held */
    const char *r = root_name(h);
    if (r) return r;
    if (h >= HKEY_BASE && h < HKEY_BASE + 4 * MAXOPEN && !(h & 3)) return open_keys[(h - HKEY_BASE) / 4];
    return NULL;
}
static uint32_t new_handle(const char *path) {   /* rmu held */
    for (int i = 0; i < MAXOPEN; i++)
        if (!open_keys[i]) { if (!(open_keys[i] = strdup(path))) return 0; return HKEY_BASE + 4u * (uint32_t)i; }
    return 0;
}
/* parent path + "\" + sub (sub may be empty or start with "\") */
static bool join(const char *parent, const char *sub, char *out, size_t n) {
    while (*sub == '\\') sub++;
    char clean[1024]; size_t k = 0;
    for (const char *s = sub; *s && k + 1 < sizeof clean; s++) if (!(*s == '\\' && (s[1] == '\\' || !s[1]))) clean[k++] = *s;
    clean[k] = 0;
    int w = *clean ? snprintf(out, n, "%s\\%s", parent, clean) : snprintf(out, n, "%s", parent);
    return w > 0 && (size_t)w < n;
}

static uint32_t open_key(uint32_t parent, const char *sub, uint32_t out, bool create, uint32_t disp) {
    if (!out) return ERROR_INVALID_PARAMETER;
    wr32(out, 0);
    pthread_mutex_lock(&rmu);
    load();
    const char *pp = key_path(parent);
    char path[1024];
    uint32_t err = ERROR_SUCCESS;
    if (!pp) err = ERROR_INVALID_HANDLE;
    else if (!join(pp, sub ? sub : "", path, sizeof path)) err = ERROR_INVALID_PARAMETER;
    else {
        bool existed = find_key(path) >= 0 || !strcasecmp(path, pp);   /* the key itself, or an existing subkey */
        if (!existed && !create) err = ERROR_FILE_NOT_FOUND;
        else {
            if (!existed) {
                if (!add_key(path)) err = ERROR_NOT_ENOUGH_MEMORY;
                else if (!save()) err = ERROR_ACCESS_DENIED;
            }
            if (!err) {
                uint32_t h = new_handle(path);
                if (!h) err = ERROR_NOT_ENOUGH_MEMORY;
                else { wr32(out, h); if (disp) wr32(disp, existed ? 2u : 1u); }   /* REG_OPENED_EXISTING_KEY, REG_CREATED_NEW_KEY */
            }
        }
    }
    pthread_mutex_unlock(&rmu);
    return err;
}

/* RegOpenKeyEx(hKey, lpSubKey, ulOptions, samDesired, phkResult) */
STDCALL(advapi32, RegOpenKeyExA, 5) {
    char *s = gstrdup_host(ARG(1));
    uint32_t r = open_key(ARG(0), s, ARG(4), false, 0);
    free(s);
    return r;
}
STDCALL(advapi32, RegOpenKeyExW, 5) {
    char *s = ARG(1) ? gwcs_to_utf8(ARG(1)) : NULL;
    uint32_t r = open_key(ARG(0), s, ARG(4), false, 0);
    free(s);
    return r;
}
/* RegCreateKeyExW(hKey, lpSubKey, Reserved, lpClass, dwOptions, samDesired, lpSecurityAttributes, phkResult, lpdwDisposition) */
STDCALL(advapi32, RegCreateKeyExW, 9) {
    if (!ARG(1)) return ERROR_INVALID_PARAMETER;
    char *s = gwcs_to_utf8(ARG(1));
    uint32_t r = open_key(ARG(0), s, ARG(7), true, ARG(8));
    free(s);
    return r;
}
STDCALL(advapi32, RegCloseKey, 1) {
    uint32_t h = ARG(0);
    if (root_name(h)) return ERROR_SUCCESS;
    pthread_mutex_lock(&rmu);
    uint32_t r = ERROR_INVALID_HANDLE;
    if (h >= HKEY_BASE && h < HKEY_BASE + 4 * MAXOPEN && !(h & 3) && open_keys[(h - HKEY_BASE) / 4]) {
        free(open_keys[(h - HKEY_BASE) / 4]); open_keys[(h - HKEY_BASE) / 4] = NULL; r = ERROR_SUCCESS;
    }
    pthread_mutex_unlock(&rmu);
    return r;
}

/* REG_SZ data is stored as the caller gave it (UTF-16 for the W functions). The A query converts it to
 * the ANSI code page (Windows-1252; characters outside it become '?'). */
static uint8_t *wide_to_ansi(const uint8_t *w, uint32_t size, uint32_t *out_n) {
    uint32_t n = size / 2;
    uint8_t *o = malloc(n + 1);
    if (!o) return NULL;
    for (uint32_t i = 0; i < n; i++) { uint16_t ch = (uint16_t)(w[2 * i] | w[2 * i + 1] << 8); o[i] = ch < 256 ? (uint8_t)ch : '?'; }
    *out_n = n;
    return o;
}
/* RegQueryValueEx(hKey, lpValueName, lpReserved, lpType, lpData, lpcbData) */
static uint32_t query(CPU *c, bool wide) {
    uint32_t h = ARG(0), pname = ARG(1), ptype = ARG(3), pdata = ARG(4), pcb = ARG(5);
    if (pdata && !pcb) return ERROR_INVALID_PARAMETER;
    char *name = pname ? (wide ? gwcs_to_utf8(pname) : gstrdup_host(pname)) : strdup("");
    if (!name) return ERROR_NOT_ENOUGH_MEMORY;
    pthread_mutex_lock(&rmu);
    load();
    const char *path = key_path(h);
    uint32_t err = ERROR_SUCCESS;
    int vi = path ? find_val(path, name) : -1;
    if (!path) err = ERROR_INVALID_HANDLE;
    else if (vi < 0) err = ERROR_FILE_NOT_FOUND;
    else {
        Val *v = &vals[vi];
        const uint8_t *d = v->data; uint32_t n = v->size; uint8_t *conv = NULL;
        if (!wide && (v->type == REG_SZ || v->type == REG_EXPAND_SZ || v->type == REG_MULTI_SZ)) {
            conv = wide_to_ansi(v->data, v->size, &n);
            if (!conv) err = ERROR_NOT_ENOUGH_MEMORY;
            d = conv;
        }
        if (!err) {
            if (ptype) wr32(ptype, v->type);
            if (pcb) {
                uint32_t cap = rd32(pcb);
                wr32(pcb, n);
                if (pdata) { if (cap < n) err = ERROR_MORE_DATA; else if (n) memcpy(G(pdata), d, n); }
            }
        }
        free(conv);
    }
    pthread_mutex_unlock(&rmu);
    free(name);
    return err;
}
STDCALL(advapi32, RegQueryValueExA, 6) { return query(c, false); }
STDCALL(advapi32, RegQueryValueExW, 6) { return query(c, true); }

/* RegSetValueExW(hKey, lpValueName, Reserved, dwType, lpData, cbData) */
STDCALL(advapi32, RegSetValueExW, 6) {
    uint32_t h = ARG(0), pname = ARG(1), type = ARG(3), pdata = ARG(4), n = ARG(5);
    if (n > MAXDATA || (n && !pdata)) return ERROR_INVALID_PARAMETER;
    char *name = pname ? gwcs_to_utf8(pname) : strdup("");
    uint8_t *d = malloc(n + 1);
    if (!name || !d) { free(name); free(d); return ERROR_NOT_ENOUGH_MEMORY; }
    if (n) memcpy(d, G(pdata), n);
    pthread_mutex_lock(&rmu);
    load();
    const char *path = key_path(h);
    uint32_t err = ERROR_SUCCESS;
    if (!path) err = ERROR_INVALID_HANDLE;
    else {
        int vi = find_val(path, name);
        if (vi >= 0) { free(vals[vi].data); free(name); vals[vi].data = d; vals[vi].size = n; vals[vi].type = type; name = NULL; d = NULL; }
        else if (nvals == MAXVALS) err = ERROR_NOT_ENOUGH_MEMORY;
        else {
            char *p = strdup(path);
            if (!p) err = ERROR_NOT_ENOUGH_MEMORY;
            else { vals[nvals++] = (Val){ p, name, type, n, d }; name = NULL; d = NULL; }
        }
        if (!err && !save()) err = ERROR_ACCESS_DENIED;
    }
    pthread_mutex_unlock(&rmu);
    free(name); free(d);
    return err;
}

/* ---------------- CryptoAPI: random numbers only ---------------- */
#define PROV_HANDLE 0x43525950u
static int prov_refs;
/* CryptAcquireContextA(phProv, szContainer, szProvider, dwProvType, dwFlags) */
STDCALL(advapi32, CryptAcquireContextA, 5) {
    uint32_t out = ARG(0), fl = ARG(4);
    if (!out) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    if (!(fl & 0xF0000000u)) {   /* CRYPT_VERIFYCONTEXT: no key container is needed for CryptGenRandom */
        char *cont = gstrdup_host(ARG(1));
        rt_log("[advapi32] CryptAcquireContextA: key container \"%s\" (flags 0x%x) is not supported; only CRYPT_VERIFYCONTEXT", cont ? cont : "", fl);
        free(cont);
        rt_set_last_error(0x80090016u);   /* NTE_BAD_KEYSET */
        return 0;
    }
    __atomic_add_fetch(&prov_refs, 1, __ATOMIC_SEQ_CST);
    wr32(out, PROV_HANDLE);
    return 1;
}
/* CryptGenRandom(hProv, dwLen, pbBuffer) */
STDCALL(advapi32, CryptGenRandom, 3) {
    if (ARG(0) != PROV_HANDLE) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (ARG(1) && !ARG(2)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    if (ARG(1)) arc4random_buf(G(ARG(2)), ARG(1));
    return 1;
}
STDCALL(advapi32, CryptReleaseContext, 2) {
    if (ARG(0) != PROV_HANDLE) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    __atomic_sub_fetch(&prov_refs, 1, __ATOMIC_SEQ_CST);
    return 1;
}

/* GetUserNameW(lpBuffer, pcbBuffer): the macOS login name; the count includes the NUL */
STDCALL(advapi32, GetUserNameW, 2) {
    uint32_t buf = ARG(0), pn = ARG(1);
    if (!pn) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    struct passwd *pw = getpwuid(getuid());
    const char *name = pw && pw->pw_name ? pw->pw_name : NULL;
    if (!name) { rt_set_last_error(ERROR_NOT_SUPPORTED); return 0; }
    uint16_t tmp[257];
    size_t n = utf8_to_utf16(name, tmp, 256);
    uint32_t cap = rd32(pn);
    wr32(pn, (uint32_t)n + 1);
    if (!buf || cap < n + 1) { rt_set_last_error(ERROR_INSUFFICIENT_BUFFER); return 0; }
    for (size_t i = 0; i < n; i++) wr16(buf + 2 * (uint32_t)i, tmp[i]);
    wr16(buf + 2 * (uint32_t)n, 0);
    return 1;
}

/* ---------------- event log: entries go to the runtime log ---------------- */
#define EVENT_HANDLE 0x45564C47u
STDCALL(advapi32, RegisterEventSourceA, 2) {
    char *s = gstrdup_host(ARG(1));
    rt_log("[eventlog] source \"%s\" registered", s ? s : "");
    free(s);
    return EVENT_HANDLE;
}
STDCALL(advapi32, DeregisterEventSource, 1) {
    if (ARG(0) != EVENT_HANDLE) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return 1;
}
/* ReportEventA(hEventLog, wType, wCategory, dwEventID, lpUserSid, wNumStrings, dwDataSize, lpStrings, lpRawData) */
STDCALL(advapi32, ReportEventA, 9) {
    if (ARG(0) != EVENT_HANDLE) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    uint32_t n = ARG(5) & 0xFFFF, strs = ARG(7);
    static const char *kind[] = { "success", "error", "warning", "?", "information" };
    uint32_t t = ARG(1) & 0xFFFF;
    rt_log("[eventlog] %s event %u (category %u), %u strings", t < 5 ? kind[t] : "audit", ARG(3), ARG(2) & 0xFFFF, n);
    for (uint32_t i = 0; i < n && strs; i++) {
        char *s = gstrdup_host(rd32(strs + 4 * i));
        rt_log("[eventlog]   %s", s ? s : "");
        free(s);
    }
    return 1;
}
