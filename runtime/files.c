/* kernel32: Windows path mapping, files, directories, find handles, file mappings, console handles.
 *
 * Path mapping:
 *   C:\Games\Singularity\...   -> the player's game folder (rt_game_root); a file that is also in the Override
 *                               folder at the same relative path comes from the Override folder
 *                               (the changed menu package of tools/patch_ui.py)
 *   <drive>:\...               -> ~/Library/Application Support/SingularityMac/drive_<drive>/...
 *   relative paths             -> resolved against the Windows current directory
 * Each path component is matched case-insensitively, as on Windows. */
#include "handles.h"
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <copyfile.h>
#include <mach-o/dyld.h>
#include <unistd.h>

#define GAME_WIN_ROOT "C:\\Games\\Singularity"

static char cwd_win[1024] = GAME_WIN_ROOT "\\Binaries";
static pthread_mutex_t cwd_lock = PTHREAD_MUTEX_INITIALIZER;
static char data_root[1024];

uint32_t errno_to_win(int e) {
    switch (e) {
    case 0: return 0;
    case ENOENT: return ERROR_FILE_NOT_FOUND;
    case ENOTDIR: return ERROR_PATH_NOT_FOUND;
    case EACCES: case EPERM: case EROFS: return ERROR_ACCESS_DENIED;
    case EEXIST: return ERROR_ALREADY_EXISTS;
    case ENOMEM: return ERROR_NOT_ENOUGH_MEMORY;
    case EBADF: return ERROR_INVALID_HANDLE;
    case EINVAL: return ERROR_INVALID_PARAMETER;
    case ENOSPC: return 112;      /* ERROR_DISK_FULL */
    case ENOTEMPTY: return 145;   /* ERROR_DIR_NOT_EMPTY */
    case EISDIR: return ERROR_ACCESS_DENIED;
    case EBUSY: return 32;        /* ERROR_SHARING_VIOLATION */
    default: return 31;           /* ERROR_GEN_FAILURE */
    }
}

static void data_root_init(void) {
    const char *home = getenv("HOME");
    snprintf(data_root, sizeof data_root, "%s/Library/Application Support/SingularityMac", home ? home : "/tmp");
    mkdir(data_root, 0755);
}
const char *rt_data_root(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, data_root_init);
    return data_root;
}

const char *rt_cwd_win(void) { return cwd_win; }

/* The Override folder: Contents/Resources/Override in the app bundle, else Override next to the executable
 * (build/Override for build/Singularity). The folder is necessary: without it the game would run without the
 * enhancement rows of its Video options menu, so the program stops with an error. */
static char override_root[1024];
static void override_init(void) {
    char exe[PATH_MAX], real[PATH_MAX];
    uint32_t n = sizeof exe;
    if (_NSGetExecutablePath(exe, &n) != 0 || !realpath(exe, real)) rt_fatal("cannot find the path of the executable");
    char *slash = strrchr(real, '/');
    if (!slash) rt_fatal("the path of the executable %s has no folder", real);
    *slash = 0;
    size_t L = strlen(real);
    static const char macos[] = "/Contents/MacOS";
    if (L >= sizeof macos - 1 && !strcmp(real + L - (sizeof macos - 1), macos)) {
        real[L - (sizeof macos - 1)] = 0;
        snprintf(override_root, sizeof override_root, "%s/Contents/Resources/Override", real);
    } else snprintf(override_root, sizeof override_root, "%s/Override", real);
    struct stat st;
    if (stat(override_root, &st) != 0 || !S_ISDIR(st.st_mode))
        rt_fatal("the Override folder %s is missing. Run make gen (it makes build/Override from the game files) and "
                 "make app", override_root);
    rt_log("game files from the Override folder %s replace the files at the same path in the game folder", override_root);
}
static const char *override_dir(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, override_init);
    return override_root;
}

/* Normalize a Windows path to an absolute form: X:\a\b with '.', '..' and duplicate separators removed. */
void win_full_path(const char *in, char *out, size_t n) {
    char tmp[2048];
    const char *p = in;
    if (!strncmp(p, "\\\\?\\", 4) || !strncmp(p, "\\\\.\\", 4)) p += 4;
    if (((p[0] | 32) >= 'a' && (p[0] | 32) <= 'z') && p[1] == ':' && (p[2] == '\\' || p[2] == '/')) {
        snprintf(tmp, sizeof tmp, "%s", p);
    } else if (((p[0] | 32) >= 'a' && (p[0] | 32) <= 'z') && p[1] == ':') {
        /* drive-relative: only the current drive is tracked */
        pthread_mutex_lock(&cwd_lock);
        snprintf(tmp, sizeof tmp, "%s\\%s", cwd_win, p + 2);
        pthread_mutex_unlock(&cwd_lock);
    } else if (p[0] == '\\' || p[0] == '/') {
        pthread_mutex_lock(&cwd_lock);
        snprintf(tmp, sizeof tmp, "%c:%s", cwd_win[0], p);
        pthread_mutex_unlock(&cwd_lock);
    } else {
        pthread_mutex_lock(&cwd_lock);
        snprintf(tmp, sizeof tmp, "%s\\%s", cwd_win, p);
        pthread_mutex_unlock(&cwd_lock);
    }
    /* split into components and rebuild */
    char drive = (char)(tmp[0] & ~32);
    const char *comp[256];
    size_t clen[256];
    int nc = 0;
    const char *s = tmp + 2;
    while (*s) {
        while (*s == '\\' || *s == '/') s++;
        if (!*s) break;
        const char *e = s;
        while (*e && *e != '\\' && *e != '/') e++;
        size_t L = (size_t)(e - s);
        if (L == 1 && s[0] == '.') {
        } else if (L == 2 && s[0] == '.' && s[1] == '.') {
            if (nc) nc--;
        } else if (nc < 256) {
            comp[nc] = s;
            clen[nc] = L;
            nc++;
        }
        s = e;
    }
    size_t o = 0;
    if (n < 4) { if (n) out[0] = 0; return; }
    out[o++] = drive;
    out[o++] = ':';
    if (!nc) out[o++] = '\\';
    for (int k = 0; k < nc; k++) {
        if (o + clen[k] + 2 >= n) break;
        out[o++] = '\\';
        /* Windows strips trailing dots and spaces from components */
        size_t L = clen[k];
        while (L > 1 && (comp[k][L - 1] == '.' || comp[k][L - 1] == ' ')) L--;
        memcpy(out + o, comp[k], L);
        o += L;
    }
    out[o] = 0;
}

/* find an entry in dir matching name case-insensitively; writes the real name into out */
static bool match_case(const char *dir, const char *name, char *out, size_t n) {
    DIR *d = opendir(dir);
    if (!d) return false;
    struct dirent *e;
    bool ok = false;
    while ((e = readdir(d))) {
        if (!strcasecmp(e->d_name, name)) {
            snprintf(out, n, "%s", e->d_name);
            ok = true;
            break;
        }
    }
    closedir(d);
    return ok;
}

bool win_to_host(const char *win, char *out, size_t n) {
    char full[2048];
    win_full_path(win, full, sizeof full);
    const char *rest;
    char base[1200];
    size_t gl = strlen(GAME_WIN_ROOT);
    if (!strncasecmp(full, GAME_WIN_ROOT, gl) && (full[gl] == 0 || full[gl] == '\\')) {
        snprintf(base, sizeof base, "%s", rt_game_root);
        rest = full + gl;
    } else {
        snprintf(base, sizeof base, "%s/drive_%c", rt_data_root(), full[0] | 32);
        mkdir(base, 0755);
        rest = full + 2;
    }
    /* walk components, fixing case where the exact name does not exist */
    char cur[2048];
    snprintf(cur, sizeof cur, "%s", base);
    const char *s = rest;
    while (*s) {
        while (*s == '\\') s++;
        if (!*s) break;
        const char *e = strchr(s, '\\');
        if (!e) e = s + strlen(s);
        char comp[512];
        size_t L = (size_t)(e - s);
        if (L >= sizeof comp) return false;
        memcpy(comp, s, L);
        comp[L] = 0;
        size_t cl = strlen(cur);
        if (cl + L + 2 >= sizeof cur) return false;
        struct stat st;
        snprintf(cur + cl, sizeof cur - cl, "/%s", comp);
        if (lstat(cur, &st) != 0) {
            char real[512];
            cur[cl] = 0;
            if (match_case(cur, comp, real, sizeof real)) snprintf(cur + cl, sizeof cur - cl, "/%s", real);
            else snprintf(cur + cl, sizeof cur - cl, "/%s", comp);
        }
        s = e;
    }
    if (base[0] && !strcmp(base, rt_game_root)) {
        /* the same relative path in the Override folder */
        char ov[2048];
        struct stat st;
        int w = snprintf(ov, sizeof ov, "%s%s", override_dir(), cur + strlen(base));
        if (w > 0 && (size_t)w < sizeof ov && stat(ov, &st) == 0 && S_ISREG(st.st_mode)) {
            if (strlen(ov) + 1 > n) return false;
            snprintf(out, n, "%s", ov);
            return true;
        }
    }
    if (strlen(cur) + 1 > n) return false;
    snprintf(out, n, "%s", cur);
    return true;
}

void host_to_win_game(const char *host, char *out, size_t n) {
    size_t gl = strlen(rt_game_root);
    if (!strncmp(host, rt_game_root, gl)) {
        snprintf(out, n, "%s%s", GAME_WIN_ROOT, host + gl);
    } else {
        snprintf(out, n, "Z:%s", host);
    }
    for (char *p = out; *p; p++) if (*p == '/') *p = '\\';
}

bool rt_set_cwd_win(const char *win) {
    char full[1024], host[2048];
    win_full_path(win, full, sizeof full);
    if (!win_to_host(full, host, sizeof host)) return false;
    struct stat st;
    if (stat(host, &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    pthread_mutex_lock(&cwd_lock);
    snprintf(cwd_win, sizeof cwd_win, "%s", full);
    pthread_mutex_unlock(&cwd_lock);
    return true;
}

/* ================================================================ helpers */
static uint64_t ts_to_filetime(struct timespec ts) {
    return (uint64_t)ts.tv_sec * 10000000ull + (uint64_t)ts.tv_nsec / 100 + 116444736000000000ull;
}
static void put_ft(uint32_t a, uint64_t ft) { wr32(a, (uint32_t)ft); wr32(a + 4, (uint32_t)(ft >> 32)); }

#define FILE_ATTRIBUTE_READONLY 0x1u
#define FILE_ATTRIBUTE_HIDDEN 0x2u
#define FILE_ATTRIBUTE_DIRECTORY 0x10u
#define FILE_ATTRIBUTE_NORMAL 0x80u
#define FILE_ATTRIBUTE_ARCHIVE 0x20u
#define INVALID_FILE_ATTRIBUTES 0xFFFFFFFFu

static uint32_t attrs_of(const struct stat *st, const char *name) {
    uint32_t a = 0;
    if (S_ISDIR(st->st_mode)) a |= FILE_ATTRIBUTE_DIRECTORY;
    if (!(st->st_mode & S_IWUSR)) a |= FILE_ATTRIBUTE_READONLY;
    if (name && name[0] == '.' && strcmp(name, ".") && strcmp(name, "..")) a |= FILE_ATTRIBUTE_HIDDEN;
    if (!a) a = S_ISDIR(st->st_mode) ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_ARCHIVE;
    return a;
}

static char *path_arg_w(uint32_t p, char *host, size_t n) {
    char *w = gwcs_to_utf8(p);
    if (!w) return NULL;
    if (!win_to_host(w, host, n)) { free(w); return NULL; }
    return w;
}
static char *path_arg_a(uint32_t p, char *host, size_t n) {
    char *w = gstrdup_host(p);
    if (!w) return NULL;
    if (!win_to_host(w, host, n)) { free(w); return NULL; }
    return w;
}

/* ================================================================ console handles */
static uint32_t std_handles[3];
static uint32_t console_handle(int fd) {
    if (!std_handles[fd]) {
        Obj *o;
        std_handles[fd] = h_new(H_CONSOLE, &o);
        o->fd = dup(fd);
    }
    return std_handles[fd];
}
STDCALL(kernel32, GetStdHandle, 1) {
    int32_t which = (int32_t)ARG(0);
    if (which == -10) return console_handle(0);
    if (which == -11) return console_handle(1);
    if (which == -12) return console_handle(2);
    rt_set_last_error(ERROR_INVALID_HANDLE);
    return INVALID_HANDLE;
}
STDCALL(kernel32, SetStdHandle, 2) {
    int32_t which = (int32_t)ARG(0);
    if (which < -12 || which > -10) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    std_handles[-10 - which] = ARG(1);
    return 1;
}

/* ================================================================ CreateFile and I/O */
#define GENERIC_READ 0x80000000u
#define GENERIC_WRITE 0x40000000u
#define FILE_APPEND_DATA 0x4u

static uint32_t create_file(const char *win, const char *host, uint32_t access, uint32_t disp, uint32_t flags) {
    if (!host) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return INVALID_HANDLE; }
    if (!strncasecmp(win, "\\\\.\\", 4) || !strcasecmp(win, "CON") || !strcasecmp(win, "NUL")) {
        if (!strcasecmp(win, "NUL")) host = "/dev/null";
        else { rt_log("CreateFile(%s): device paths are not supported", win); rt_set_last_error(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE; }
    }
    int of = 0;
    bool rd = (access & GENERIC_READ) || (access & 1) || access == 0;
    bool wrt = (access & GENERIC_WRITE) || (access & (2 | FILE_APPEND_DATA)) || (access & 0x10000000u);
    if (access & 0x10000000u) rd = true;   /* GENERIC_ALL */
    of = rd && wrt ? O_RDWR : wrt ? O_WRONLY : O_RDONLY;
    struct stat st;
    bool exists = stat(host, &st) == 0;
    switch (disp) {
    case 1: /* CREATE_NEW */
        if (exists) { rt_set_last_error(ERROR_FILE_EXISTS); return INVALID_HANDLE; }
        of |= O_CREAT | O_EXCL;
        break;
    case 2: /* CREATE_ALWAYS */ of |= O_CREAT | O_TRUNC; break;
    case 3: /* OPEN_EXISTING */ break;
    case 4: /* OPEN_ALWAYS */ of |= O_CREAT; break;
    case 5: /* TRUNCATE_EXISTING */ of |= O_TRUNC; break;
    default: rt_set_last_error(ERROR_INVALID_PARAMETER); return INVALID_HANDLE;
    }
    if ((of & (O_CREAT | O_TRUNC)) && !wrt) of = (of & ~O_ACCMODE) | O_RDWR;
#if !SING_LOGGING
    /* Builds without logging (Makefile LOGGING) do not let the game make files in its log folder
     * (Documents\Singularity\RvGame\Logs: the crash dumps of the game). */
    if ((of & O_CREAT) && !exists) {
        char full[2048];
        win_full_path(win, full, sizeof full);
        if (strcasestr(full, "\\RvGame\\Logs\\")) { rt_set_last_error(ERROR_ACCESS_DENIED); return INVALID_HANDLE; }
    }
#endif
    int fd;
    if (exists && S_ISDIR(st.st_mode)) {
        /* FILE_FLAG_BACKUP_SEMANTICS opens a directory handle */
        if (!(flags & 0x02000000u)) { rt_set_last_error(ERROR_ACCESS_DENIED); return INVALID_HANDLE; }
        fd = open(host, O_RDONLY);
    } else {
        fd = open(host, of | O_CLOEXEC, 0644);
    }
    if (fd < 0) { rt_set_last_error(errno_to_win(errno)); return INVALID_HANDLE; }
    Obj *o;
    uint32_t h = h_new(H_FILE, &o);
    if (!h) { close(fd); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return INVALID_HANDLE; }
    o->fd = fd;
    o->append = (access & FILE_APPEND_DATA) && !(access & GENERIC_WRITE);
    o->host_path = strdup(host);
    rt_set_last_error((disp == 2 || disp == 4) && exists ? ERROR_ALREADY_EXISTS : 0);
    return h;
}

STDCALL(kernel32, CreateFileW, 7) {
    char host[2048];
    char *w = path_arg_w(ARG(0), host, sizeof host);
    uint32_t r = create_file(w ? w : "", w ? host : NULL, ARG(1), ARG(4), ARG(5));
    if (rt_trace_imports) rt_log("CreateFileW(%s) -> %s 0x%x", w ? w : "(null)", host, r);
    free(w);
    return r;
}
STDCALL(kernel32, CreateFileA, 7) {
    char host[2048];
    char *w = path_arg_a(ARG(0), host, sizeof host);
    uint32_t r = create_file(w ? w : "", w ? host : NULL, ARG(1), ARG(4), ARG(5));
    if (rt_trace_imports) rt_log("CreateFileA(%s) -> %s 0x%x", w ? w : "(null)", host, r);
    free(w);
    return r;
}

static int file_fd(uint32_t h) {
    Obj *o = h_get(h, 0);
    if (!o || (o->type != H_FILE && o->type != H_CONSOLE)) return -1;
    return o->fd;
}

/* complete an OVERLAPPED request synchronously */
static void overlapped_done(uint32_t ov, uint32_t status, uint32_t n) {
    wr32(ov + 0, status);   /* Internal */
    wr32(ov + 4, n);        /* InternalHigh */
    uint32_t ev = rd32(ov + 16);
    if (ev) {
        Obj *o = h_get(ev, H_EVENT);
        if (o) {
            pthread_mutex_lock(&wait_lock);
            o->signaled = 1;
            wait_signal_all();
            pthread_mutex_unlock(&wait_lock);
        }
    }
}

STDCALL(kernel32, ReadFile, 5) {
    int fd = file_fd(ARG(0));
    uint32_t buf = ARG(1), want = ARG(2), got_p = ARG(3), ov = ARG(4);
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (!rt_vm_committed(buf, want)) { rt_set_last_error(998); return 0; }   /* ERROR_NOACCESS */
    size_t done = 0;
    off_t off = ov ? (off_t)(((uint64_t)rd32(ov + 12) << 32) | rd32(ov + 8)) : -1;
    while (done < want) {
        ssize_t r = off >= 0 ? pread(fd, G(buf + done), want - done, off + (off_t)done) : read(fd, G(buf + done), want - done);
        if (r < 0) {
            if (errno == EINTR) continue;
            uint32_t e = errno_to_win(errno);
            if (got_p) wr32(got_p, (uint32_t)done);
            rt_set_last_error(e);
            return 0;
        }
        if (r == 0) break;
        done += (size_t)r;
    }
    if (got_p) wr32(got_p, (uint32_t)done);
    if (ov) {
        if (done == 0 && want) { overlapped_done(ov, 0xC0000011u, 0); rt_set_last_error(ERROR_HANDLE_EOF); return 0; }
        overlapped_done(ov, 0, (uint32_t)done);
    }
    return 1;
}

STDCALL(kernel32, WriteFile, 5) {
    uint32_t h = ARG(0), buf = ARG(1), n = ARG(2), put_p = ARG(3), ov = ARG(4);
    Obj *o = h_get(h, 0);
    if (!o || (o->type != H_FILE && o->type != H_CONSOLE)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    off_t off = ov ? (off_t)(((uint64_t)rd32(ov + 12) << 32) | rd32(ov + 8)) : -1;
    if (o->append) { lseek(o->fd, 0, SEEK_END); off = -1; }
    size_t done = 0;
    while (done < n) {
        ssize_t r = off >= 0 ? pwrite(o->fd, G(buf + done), n - done, off + (off_t)done) : write(o->fd, G(buf + done), n - done);
        if (r < 0) {
            if (errno == EINTR) continue;
            if (put_p) wr32(put_p, (uint32_t)done);
            rt_set_last_error(errno_to_win(errno));
            return 0;
        }
        done += (size_t)r;
    }
    if (put_p) wr32(put_p, (uint32_t)done);
    if (ov) overlapped_done(ov, 0, (uint32_t)done);
    return 1;
}

STDCALL(kernel32, SetFilePointer, 4) {
    int fd = file_fd(ARG(0));
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0xFFFFFFFFu; }
    int64_t dist = (int32_t)ARG(1);
    uint32_t hi_p = ARG(2);
    if (hi_p) dist = (int64_t)(((uint64_t)rd32(hi_p) << 32) | ARG(1));
    int wh = ARG(3) == 0 ? SEEK_SET : ARG(3) == 1 ? SEEK_CUR : ARG(3) == 2 ? SEEK_END : -1;
    if (wh < 0) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0xFFFFFFFFu; }
    off_t r = lseek(fd, (off_t)dist, wh);
    if (r < 0) { rt_set_last_error(errno == EINVAL ? 131 /* ERROR_NEGATIVE_SEEK */ : errno_to_win(errno)); return 0xFFFFFFFFu; }
    if (hi_p) wr32(hi_p, (uint32_t)((uint64_t)r >> 32));
    rt_set_last_error(0);
    return (uint32_t)r;
}

STDCALL(kernel32, GetFileSize, 2) {
    int fd = file_fd(ARG(0));
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0xFFFFFFFFu; }
    if (ARG(1)) wr32(ARG(1), (uint32_t)((uint64_t)st.st_size >> 32));
    rt_set_last_error(0);
    return (uint32_t)st.st_size;
}
STDCALL(kernel32, GetFileSizeEx, 2) {
    int fd = file_fd(ARG(0));
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    wr64(ARG(1), (uint64_t)st.st_size);
    return 1;
}
STDCALL(kernel32, GetFileType, 1) {
    Obj *o = h_get(ARG(0), 0);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (o->type == H_CONSOLE) return isatty(o->fd) ? 2 : 1;   /* FILE_TYPE_CHAR / FILE_TYPE_DISK */
    if (o->type == H_FILE) {
        struct stat st;
        if (fstat(o->fd, &st) == 0 && S_ISFIFO(st.st_mode)) return 3;
        return 1;
    }
    return 0;
}
STDCALL(kernel32, FlushFileBuffers, 1) {
    int fd = file_fd(ARG(0));
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    if (fsync(fd) != 0 && errno != EINVAL && errno != ENOTSUP) { rt_set_last_error(errno_to_win(errno)); return 0; }
    return 1;
}
STDCALL(kernel32, SetEndOfFile, 1) {
    int fd = file_fd(ARG(0));
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    off_t pos = lseek(fd, 0, SEEK_CUR);
    if (pos < 0 || ftruncate(fd, pos) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    return 1;
}

/* ================================================================ attributes and directories */
STDCALL(kernel32, GetFileAttributesW, 1) {
    char host[2048];
    char *w = path_arg_w(ARG(0), host, sizeof host);
    if (!w) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return INVALID_FILE_ATTRIBUTES; }
    struct stat st;
    int r = stat(host, &st);
    const char *b = strrchr(host, '/');
    free(w);
    if (r != 0) { rt_set_last_error(errno_to_win(errno)); return INVALID_FILE_ATTRIBUTES; }
    return attrs_of(&st, b ? b + 1 : host);
}
STDCALL(kernel32, SetFileAttributesW, 2) {
    char host[2048];
    char *w = path_arg_w(ARG(0), host, sizeof host);
    if (!w) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    free(w);
    struct stat st;
    if (stat(host, &st) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    mode_t m = st.st_mode & 07777;
    m = (ARG(1) & FILE_ATTRIBUTE_READONLY) ? (m & ~(mode_t)0222) : (m | S_IWUSR);
    if (chmod(host, m) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    return 1;
}
STDCALL(kernel32, CreateDirectoryW, 2) {
    char host[2048];
    char *w = path_arg_w(ARG(0), host, sizeof host);
    if (!w) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    free(w);
    if (mkdir(host, 0755) != 0) { rt_set_last_error(errno == EEXIST ? ERROR_ALREADY_EXISTS : errno == ENOENT ? ERROR_PATH_NOT_FOUND : errno_to_win(errno)); return 0; }
    return 1;
}
STDCALL(kernel32, RemoveDirectoryW, 1) {
    char host[2048];
    char *w = path_arg_w(ARG(0), host, sizeof host);
    if (!w) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    free(w);
    if (rmdir(host) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    return 1;
}
STDCALL(kernel32, DeleteFileW, 1) {
    char host[2048];
    char *w = path_arg_w(ARG(0), host, sizeof host);
    if (!w) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    free(w);
    if (unlink(host) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    return 1;
}
STDCALL(kernel32, CopyFileW, 3) {
    char src[2048], dst[2048];
    char *a = path_arg_w(ARG(0), src, sizeof src), *b = path_arg_w(ARG(1), dst, sizeof dst);
    free(a);
    free(b);
    if (!a || !b) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    struct stat st;
    if (ARG(2) && stat(dst, &st) == 0) { rt_set_last_error(ERROR_FILE_EXISTS); return 0; }
    if (copyfile(src, dst, NULL, COPYFILE_DATA | COPYFILE_STAT) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    return 1;
}
STDCALL(kernel32, MoveFileExW, 3) {
    char src[2048], dst[2048];
    char *a = path_arg_w(ARG(0), src, sizeof src);
    char *b = ARG(1) ? path_arg_w(ARG(1), dst, sizeof dst) : NULL;
    free(a);
    if (!a) { free(b); rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    if (!ARG(1)) {
        /* MOVEFILE_DELAY_UNTIL_REBOOT deletion requests have no meaning here */
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
    free(b);
    if (!b) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    struct stat st;
    if (!(ARG(2) & 1) && stat(dst, &st) == 0) { rt_set_last_error(ERROR_ALREADY_EXISTS); return 0; }
    if (rename(src, dst) == 0) return 1;
    if (errno == EXDEV && (ARG(2) & 2)) {
        if (copyfile(src, dst, NULL, COPYFILE_ALL) == 0 && unlink(src) == 0) return 1;
    }
    rt_set_last_error(errno_to_win(errno));
    return 0;
}

STDCALL(kernel32, GetFullPathNameW, 4) {
    char *w = gwcs_to_utf8(ARG(0));
    if (!w) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    char full[2048];
    win_full_path(w, full, sizeof full);
    free(w);
    uint16_t tmp[2048];
    size_t n = utf8_to_utf16(full, tmp, 2048);
    uint32_t cap = ARG(1), buf = ARG(2), filepart = ARG(3);
    if (n + 1 > cap) return (uint32_t)n + 1;
    for (size_t k = 0; k < n; k++) wr16(buf + 2 * (uint32_t)k, tmp[k]);
    wr16(buf + 2 * (uint32_t)n, 0);
    if (filepart) {
        uint32_t last = 0;
        for (size_t k = 0; k < n; k++) if (tmp[k] == '\\') last = (uint32_t)k + 1;
        wr32(filepart, last < n ? buf + 2 * last : 0);
    }
    return (uint32_t)n;
}

STDCALL(kernel32, SetCurrentDirectoryW, 1) {
    char *w = gwcs_to_utf8(ARG(0));
    if (!w) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    bool ok = rt_set_cwd_win(w);
    rt_log("SetCurrentDirectory(%s) -> %d", w, ok);
    free(w);
    if (!ok) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return 0; }
    return 1;
}

STDCALL(kernel32, GetTempPathW, 2) {
    const char *t = "C:\\Temp\\";
    char host[2048];
    if (win_to_host("C:\\Temp", host, sizeof host)) mkdir(host, 0755);
    uint32_t n = (uint32_t)strlen(t);
    if (ARG(0) < n + 1) return n + 1;
    return utf8_to_gwcs(t, ARG(1), ARG(0));
}

STDCALL(kernel32, GetDriveTypeW, 1) {
    char *w = ARG(0) ? gwcs_to_utf8(ARG(0)) : NULL;
    char d = w && w[0] ? (char)(w[0] | 32) : (char)(cwd_win[0] | 32);
    free(w);
    return d == 'c' ? 3 : 1;   /* DRIVE_FIXED for C:, DRIVE_NO_ROOT_DIR otherwise */
}

/* ================================================================ find handles */
static bool find_next_entry(Obj *o, struct stat *st, char *name, size_t n) {
    struct dirent *e;
    while ((e = readdir(o->dir))) {
        if (fnmatch(o->pattern, e->d_name, FNM_CASEFOLD | FNM_PERIOD * 0) != 0) {
            /* Windows: "*.*" matches names without a dot as well */
            if (strcmp(o->pattern, "*.*") != 0) continue;
        }
        char full[2048];
        snprintf(full, sizeof full, "%s/%s", o->dir_path, e->d_name);
        if (stat(full, st) != 0) continue;
        /* a file of the game folder that the Override folder replaces: the attributes of the replacement */
        size_t gl = strlen(rt_game_root);
        if (!strncmp(full, rt_game_root, gl) && (full[gl] == '/' || full[gl] == 0) && S_ISREG(st->st_mode)) {
            char ov[2048];
            struct stat os;
            int w = snprintf(ov, sizeof ov, "%s%s", override_dir(), full + gl);
            if (w > 0 && (size_t)w < sizeof ov && stat(ov, &os) == 0 && S_ISREG(os.st_mode)) *st = os;
        }
        snprintf(name, n, "%s", e->d_name);
        return true;
    }
    return false;
}

static void fill_find_data(uint32_t fd, const struct stat *st, const char *name, bool wide) {
    memset(G(fd), 0, wide ? 592 : 320);
    wr32(fd + 0, attrs_of(st, name));
    put_ft(fd + 4, ts_to_filetime(st->st_birthtimespec));
    put_ft(fd + 12, ts_to_filetime(st->st_atimespec));
    put_ft(fd + 20, ts_to_filetime(st->st_mtimespec));
    uint64_t sz = S_ISDIR(st->st_mode) ? 0 : (uint64_t)st->st_size;
    wr32(fd + 28, (uint32_t)(sz >> 32));
    wr32(fd + 32, (uint32_t)sz);
    if (wide) utf8_to_gwcs(name, fd + 44, 260);
    else gstrcpy_n(fd + 44, name, 260);
}

static uint32_t find_first(const char *win, uint32_t data, bool wide) {
    char full[2048];
    win_full_path(win, full, sizeof full);
    char *bs = strrchr(full, '\\');
    if (!bs) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return INVALID_HANDLE; }
    char pattern[512];
    snprintf(pattern, sizeof pattern, "%s", bs + 1);
    if (bs == full + 2) bs[1] = 0;
    else *bs = 0;
    char host[2048];
    if (!win_to_host(full, host, sizeof host)) { rt_set_last_error(ERROR_PATH_NOT_FOUND); return INVALID_HANDLE; }
    DIR *d = opendir(host);
    if (!d) { rt_set_last_error(errno == ENOENT || errno == ENOTDIR ? ERROR_PATH_NOT_FOUND : errno_to_win(errno)); return INVALID_HANDLE; }
    Obj *o;
    uint32_t h = h_new(H_FIND, &o);
    if (!h) { closedir(d); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return INVALID_HANDLE; }
    o->dir = d;
    o->dir_path = strdup(host);
    o->pattern = strdup(pattern);
    struct stat st;
    char name[1024];
    if (!find_next_entry(o, &st, name, sizeof name)) {
        h_close(h);
        rt_set_last_error(ERROR_FILE_NOT_FOUND);
        return INVALID_HANDLE;
    }
    fill_find_data(data, &st, name, wide);
    return h;
}

STDCALL(kernel32, FindFirstFileW, 2) {
    char *w = gwcs_to_utf8(ARG(0));
    if (!w) { rt_set_last_error(ERROR_INVALID_PARAMETER); return INVALID_HANDLE; }
    uint32_t r = find_first(w, ARG(1), true);
    free(w);
    return r;
}
STDCALL(kernel32, FindFirstFileA, 2) {
    char *w = gstrdup_host(ARG(0));
    if (!w) { rt_set_last_error(ERROR_INVALID_PARAMETER); return INVALID_HANDLE; }
    uint32_t r = find_first(w, ARG(1), false);
    free(w);
    return r;
}
static uint32_t find_next(uint32_t h, uint32_t data, bool wide) {
    Obj *o = h_get(h, H_FIND);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    struct stat st;
    char name[1024];
    if (!find_next_entry(o, &st, name, sizeof name)) { rt_set_last_error(ERROR_NO_MORE_FILES); return 0; }
    fill_find_data(data, &st, name, wide);
    return 1;
}
STDCALL(kernel32, FindNextFileW, 2) { return find_next(ARG(0), ARG(1), true); }
STDCALL(kernel32, FindNextFileA, 2) { return find_next(ARG(0), ARG(1), false); }
STDCALL(kernel32, FindClose, 1) {
    if (!h_get(ARG(0), H_FIND) || !h_close(ARG(0))) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    return 1;
}

/* ================================================================ file mappings (read-only views) */
STDCALL(kernel32, CreateFileMappingA, 6) {
    uint32_t hf = ARG(0), prot = ARG(2);
    if (hf == INVALID_HANDLE) {
        /* pagefile-backed shared memory: only private use within this process is possible */
        Obj *o;
        uint32_t h = h_new(H_MAPPING, &o);
        if (!h) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        o->map_size = ARG(4);
        o->map_fd = -1;
        return h;
    }
    int fd = file_fd(hf);
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    struct stat st;
    if (fstat(fd, &st) != 0) { rt_set_last_error(errno_to_win(errno)); return 0; }
    uint64_t size = ARG(4) ? ((uint64_t)ARG(3) << 32 | ARG(4)) : (uint64_t)st.st_size;
    if (size > 0x7FFF0000u) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if ((prot & 0xFF) != 0x02 && (prot & 0xFF) != 0x08) {
        rt_log("CreateFileMapping: protection 0x%x (writable file views) is not supported", prot);
        rt_set_last_error(ERROR_NOT_SUPPORTED);
        return 0;
    }
    Obj *o;
    uint32_t h = h_new(H_MAPPING, &o);
    if (!h) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    o->map_fd = dup(fd);
    o->map_size = (uint32_t)size;
    return h;
}

STDCALL(kernel32, MapViewOfFile, 5) {
    Obj *o = h_get(ARG(0), H_MAPPING);
    if (!o) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    uint64_t off = ((uint64_t)ARG(2) << 32) | ARG(3);
    uint32_t n = ARG(4) ? ARG(4) : (uint32_t)(o->map_size - off);
    if (off > o->map_size || n > o->map_size - off) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t a = rt_vm_reserve(0, n ? n : 1, 0);
    if (!a || !rt_vm_commit(a, n ? n : 1, 0x04)) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (o->map_fd >= 0) {
        size_t done = 0;
        while (done < n) {
            ssize_t r = pread(o->map_fd, G(a + done), n - done, (off_t)(off + done));
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) break;
            done += (size_t)r;
        }
    }
    return a;
}
STDCALL(kernel32, UnmapViewOfFile, 1) {
    if (!rt_vm_release(ARG(0))) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    return 1;
}

/* ================================================================ console */
STDCALL(kernel32, WriteConsoleA, 5) {
    int fd = file_fd(ARG(0));
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    ssize_t r = write(fd, G(ARG(1)), ARG(2));
    if (ARG(3)) wr32(ARG(3), r > 0 ? (uint32_t)r : 0);
    return r >= 0;
}
STDCALL(kernel32, WriteConsoleW, 5) {
    int fd = file_fd(ARG(0));
    if (fd < 0) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    char *s = gwcsn_to_utf8(ARG(1), (int)ARG(2));
    if (!s) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    ssize_t r = write(fd, s, strlen(s));
    free(s);
    if (ARG(3)) wr32(ARG(3), r >= 0 ? ARG(2) : 0);
    return r >= 0;
}
STDCALL(kernel32, AllocConsole, 0) { return 1; }        /* the process already has the terminal's stdio */
STDCALL(kernel32, FreeConsole, 0) { return 1; }
STDCALL(kernel32, GetConsoleWindow, 0) { return 0; }    /* no console window exists */
STDCALL(kernel32, GetConsoleCP, 0) { return 65001; }
STDCALL(kernel32, GetConsoleOutputCP, 0) { return 65001; }
STDCALL(kernel32, GetConsoleMode, 2) {
    int fd = file_fd(ARG(0));
    if (fd < 0 || !isatty(fd)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    wr32(ARG(1), 3);
    return 1;
}
STDCALL(kernel32, FlushConsoleInputBuffer, 1) { return file_fd(ARG(0)) >= 0; }
STDCALL(kernel32, SetConsoleTextAttribute, 2) { return file_fd(ARG(0)) >= 0; }
STDCALL(kernel32, SetConsoleScreenBufferSize, 2) { return file_fd(ARG(0)) >= 0; }
STDCALL(kernel32, SetConsoleTitleW, 1) { return 1; }
STDCALL(kernel32, SetConsoleCtrlHandler, 2) { return 1; }
STDCALL(kernel32, GetConsoleScreenBufferInfo, 2) {
    int fd = file_fd(ARG(0));
    if (fd < 0 || !isatty(fd)) { rt_set_last_error(ERROR_INVALID_HANDLE); return 0; }
    uint32_t b = ARG(1);
    memset(G(b), 0, 22);
    wr16(b + 0, 80); wr16(b + 2, 25);      /* dwSize */
    wr16(b + 8, 7);                         /* wAttributes */
    wr16(b + 14, 79); wr16(b + 16, 24);    /* srWindow right/bottom */
    wr16(b + 18, 80); wr16(b + 20, 25);    /* dwMaximumWindowSize */
    return 1;
}
