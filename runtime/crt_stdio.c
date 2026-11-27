/* Native Microsoft C runtime: stdio streams, low-level I/O, stat. Streams in text mode translate
 * CR-LF to LF when reading, LF to CR-LF when writing, and end at Ctrl-Z, as msvcr90 does. */
#include "crt.h"
#include "handles.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <termios.h>
#include <unistd.h>

uint16_t rt_cp_to_ucs(int cp, uint8_t b);
uint32_t crt_fmode(void);

#define NSTREAMS 512
#define FILE_SIZE 32u
#define MAXFD 4096

typedef struct HFile {
    bool used;
    FILE *hf;
    bool text;
    bool eof, err;
} HFile;

static HFile streams[NSTREAMS];
static uint32_t iob;               /* guest FILE array */
static uint8_t fd_text[MAXFD];     /* low-level descriptors opened in text mode */
static pthread_mutex_t st_lock = PTHREAD_MUTEX_INITIALIZER;

static void iob_init(void) {
    if (iob) return;
    iob = gcalloc(NSTREAMS * FILE_SIZE);
    if (!iob) rt_fatal("out of guest memory for stdio");
    FILE *std[3] = {stdin, stdout, stderr};
    for (int k = 0; k < 3; k++) {
        streams[k] = (HFile){true, std[k], true, false, false};
        wr32(iob + FILE_SIZE * (uint32_t)k + 12, k == 0 ? 0x1u : 0x2u);   /* _IOREAD / _IOWRT */
        wr32(iob + FILE_SIZE * (uint32_t)k + 16, (uint32_t)k);            /* _file */
        fd_text[k] = 1;
    }
}
uint32_t crt_iob(void) {
    pthread_mutex_lock(&st_lock);
    iob_init();
    pthread_mutex_unlock(&st_lock);
    return iob;
}
CRT(__iob_func) { return crt_iob(); }
CRT_DATA(_iob, "_iob") { return crt_iob(); }

static HFile *stream(uint32_t f) {
    uint32_t base = crt_iob();
    if (f < base || f >= base + NSTREAMS * FILE_SIZE || (f - base) % FILE_SIZE) return NULL;
    HFile *h = &streams[(f - base) / FILE_SIZE];
    return h->used ? h : NULL;
}

void crt_flush_all(void) {
    pthread_mutex_lock(&st_lock);
    for (int k = 0; k < NSTREAMS; k++) if (streams[k].used && streams[k].hf) fflush(streams[k].hf);
    pthread_mutex_unlock(&st_lock);
}

/* ANSI (code page 1252) guest string to a host UTF-8 string */
static char *ansi_to_utf8(uint32_t s) {
    if (!s) return NULL;
    size_t L = gstrlen(s);
    char *out = malloc(3 * L + 1);
    if (!out) rt_fatal("out of memory");
    size_t o = 0;
    for (size_t k = 0; k < L; k++) {
        uint32_t u = rt_cp_to_ucs(1252, rd8(s + (uint32_t)k));
        if (u < 0x80) out[o++] = (char)u;
        else if (u < 0x800) { out[o++] = (char)(0xC0 | (u >> 6)); out[o++] = (char)(0x80 | (u & 0x3F)); }
        else { out[o++] = (char)(0xE0 | (u >> 12)); out[o++] = (char)(0x80 | ((u >> 6) & 0x3F)); out[o++] = (char)(0x80 | (u & 0x3F)); }
    }
    out[o] = 0;
    return out;
}

/* ================================================================ fopen */
static int parse_mode(const char *m, int *oflags, bool *text) {
    int acc, fl = 0;
    switch (*m++) {
    case 'r': acc = O_RDONLY; break;
    case 'w': acc = O_WRONLY; fl = O_CREAT | O_TRUNC; break;
    case 'a': acc = O_WRONLY; fl = O_CREAT | O_APPEND; break;
    default: return -1;
    }
    *text = true;
    for (; *m; m++) {
        if (*m == '+') acc = O_RDWR;
        else if (*m == 'b') *text = false;
        else if (*m == 't') *text = true;
        else if (*m == ',') break;   /* ccs=... encodings are not supported: refuse below */
        else if (strchr("cnSRTDN ", *m)) continue;
        else return -1;
    }
    if (*m == ',') return -2;
    *oflags = acc | fl;
    return 0;
}

static uint32_t open_stream(const char *winpath, const char *mode) {
    int of;
    bool text;
    int pm = parse_mode(mode, &of, &text);
    if (pm == -2) { rt_log("fopen(%s, %s): Unicode stream encodings are not supported", winpath, mode); crt_set_errno(MS_EINVAL); return 0; }
    if (pm < 0) { crt_set_errno(MS_EINVAL); return 0; }
    char host[2048];
    if (!win_to_host(winpath, host, sizeof host)) { crt_set_errno(MS_ENOENT); return 0; }
    int fd = open(host, of | O_CLOEXEC, 0644);
    if (rt_trace_imports) rt_log("fopen(%s, %s) -> %s fd %d", winpath, mode, host, fd);
    if (fd < 0) { crt_set_errno(crt_errno_from_host(errno)); return 0; }
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISDIR(st.st_mode)) { close(fd); crt_set_errno(MS_EACCES); return 0; }
    const char *hm = (of & O_ACCMODE) == O_RDONLY ? "r" : (of & O_APPEND) ? ((of & O_ACCMODE) == O_RDWR ? "a+" : "a") : (of & O_ACCMODE) == O_RDWR ? "r+" : "w";
    FILE *hf = fdopen(fd, hm);
    if (!hf) { close(fd); crt_set_errno(MS_ENOMEM); return 0; }
    pthread_mutex_lock(&st_lock);
    iob_init();
    for (int k = 3; k < NSTREAMS; k++)
        if (!streams[k].used) {
            streams[k] = (HFile){true, hf, text, false, false};
            uint32_t f = iob + FILE_SIZE * (uint32_t)k;
            memset(G(f), 0, FILE_SIZE);
            wr32(f + 12, (of & O_ACCMODE) == O_RDONLY ? 0x1u : (of & O_ACCMODE) == O_WRONLY ? 0x2u : 0x80u);
            wr32(f + 16, (uint32_t)fd);
            if (fd < MAXFD) fd_text[fd] = text;
            pthread_mutex_unlock(&st_lock);
            return f;
        }
    pthread_mutex_unlock(&st_lock);
    fclose(hf);
    crt_set_errno(MS_EMFILE);
    return 0;
}

CRT(fopen) {
    char *p = ansi_to_utf8(ARG(0)), *m = gstrdup_host(ARG(1));
    uint32_t f = (p && m) ? open_stream(p, m) : 0;
    if (!p || !m) crt_set_errno(MS_EINVAL);
    free(p);
    free(m);
    return f;
}
CRT(fopen_s) {
    if (!ARG(0)) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    wr32(ARG(0), 0);
    char *p = ansi_to_utf8(ARG(1)), *m = gstrdup_host(ARG(2));
    if (!p || !m) { free(p); free(m); crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    uint32_t f = open_stream(p, m);
    free(p);
    free(m);
    wr32(ARG(0), f);
    return f ? 0 : rd32(crt_thread()->errno_p);
}
CRT(_wfopen_s) {
    if (!ARG(0)) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    wr32(ARG(0), 0);
    char *p = gwcs_to_utf8(ARG(1)), *m = gwcs_to_utf8(ARG(2));
    if (!p || !m) { free(p); free(m); crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return MS_EINVAL; }
    uint32_t f = open_stream(p, m);
    free(p);
    free(m);
    wr32(ARG(0), f);
    return f ? 0 : rd32(crt_thread()->errno_p);
}

CRT(fclose) {
    HFile *h = stream(ARG(0));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    int r = 0;
    pthread_mutex_lock(&st_lock);
    if (h - streams >= 3) {
        r = fclose(h->hf);
        h->used = false;
        h->hf = NULL;
    } else r = fflush(h->hf);
    pthread_mutex_unlock(&st_lock);
    return r == 0 ? 0 : 0xFFFFFFFFu;
}

/* ================================================================ reading and writing */
static int text_getc(HFile *h) {
    int ch = getc(h->hf);
    if (ch == EOF) { if (ferror(h->hf)) h->err = true; else h->eof = true; return EOF; }
    if (!h->text) return ch;
    if (ch == 0x1A) { ungetc(ch, h->hf); h->eof = true; return EOF; }
    if (ch == '\r') {
        int n = getc(h->hf);
        if (n == '\n') return '\n';
        if (n != EOF) ungetc(n, h->hf);
    }
    return ch;
}

static size_t stream_read(HFile *h, uint32_t buf, size_t n) {
    if (!h->text) {
        size_t r = n ? fread(G(buf), 1, n, h->hf) : 0;
        if (r < n) { if (ferror(h->hf)) h->err = true; else h->eof = true; }
        return r;
    }
    size_t k = 0;
    while (k < n) {
        int ch = text_getc(h);
        if (ch == EOF) break;
        wr8(buf + (uint32_t)k++, (uint8_t)ch);
    }
    return k;
}

static size_t stream_write(HFile *h, const uint8_t *p, size_t n) {
    if (!h->text) {
        size_t r = n ? fwrite(p, 1, n, h->hf) : 0;
        if (r < n) h->err = true;
        return r;
    }
    size_t k = 0;
    for (; k < n; k++) {
        if (p[k] == '\n' && putc('\r', h->hf) == EOF) { h->err = true; break; }
        if (putc(p[k], h->hf) == EOF) { h->err = true; break; }
    }
    return k;
}

int crt_fwrite_bytes(uint32_t f, const void *p, size_t n) {
    HFile *h = stream(f);
    if (!h) return -1;
    return stream_write(h, p, n) == n ? (int)n : -1;
}

CRT(fread) {
    uint32_t buf = ARG(0), sz = ARG(1), cnt = ARG(2);
    HFile *h = stream(ARG(3));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    uint64_t total = (uint64_t)sz * cnt;
    if (!total) return 0;
    if (total > 0xFFFFFFFFull) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    size_t got = stream_read(h, buf, (size_t)total);
    return (uint32_t)(got / sz);
}
CRT(fwrite) {
    uint32_t buf = ARG(0), sz = ARG(1), cnt = ARG(2);
    HFile *h = stream(ARG(3));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    uint64_t total = (uint64_t)sz * cnt;
    if (!total) return 0;
    if (total > 0xFFFFFFFFull) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    size_t put = stream_write(h, G(buf), (size_t)total);
    return (uint32_t)(put / sz);
}
CRT(fgets) {
    uint32_t buf = ARG(0);
    int32_t n = (int32_t)ARG(1);
    HFile *h = stream(ARG(2));
    if (!h || !buf || n <= 0) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    int32_t k = 0;
    while (k < n - 1) {
        int ch = text_getc(h);
        if (ch == EOF) break;
        wr8(buf + (uint32_t)k++, (uint8_t)ch);
        if (ch == '\n') break;
    }
    if (!k) return 0;
    wr8(buf + (uint32_t)k, 0);
    return buf;
}
CRT(fputs) {
    HFile *h = stream(ARG(1));
    if (!h || !ARG(0)) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    size_t L = gstrlen(ARG(0));
    return stream_write(h, G(ARG(0)), L) == L ? 0 : 0xFFFFFFFFu;
}
CRT(fputc) {
    HFile *h = stream(ARG(1));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    uint8_t b = (uint8_t)ARG(0);
    return stream_write(h, &b, 1) == 1 ? b : 0xFFFFFFFFu;
}
CRT(feof) {
    HFile *h = stream(ARG(0));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    return h->eof ? 0x10 : 0;   /* _IOEOF */
}
CRT(ferror) {
    HFile *h = stream(ARG(0));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    return h->err ? 0x20 : 0;   /* _IOERR */
}
CRT(fflush) {
    if (!ARG(0)) { crt_flush_all(); return 0; }
    HFile *h = stream(ARG(0));
    if (!h) { crt_set_errno(MS_EINVAL); return 0xFFFFFFFFu; }
    return fflush(h->hf) == 0 ? 0 : 0xFFFFFFFFu;
}
CRT(fseek) {
    HFile *h = stream(ARG(0));
    int wh = ARG(2) == 0 ? SEEK_SET : ARG(2) == 1 ? SEEK_CUR : ARG(2) == 2 ? SEEK_END : -1;
    if (!h || wh < 0) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    if (fseeko(h->hf, (off_t)(int32_t)ARG(1), wh) != 0) { crt_set_errno(crt_errno_from_host(errno)); return 0xFFFFFFFFu; }
    h->eof = false;
    return 0;
}
CRT(ftell) {
    HFile *h = stream(ARG(0));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    off_t r = ftello(h->hf);
    if (r < 0 || r > 0x7FFFFFFF) { crt_set_errno(MS_EINVAL); return 0xFFFFFFFFu; }
    return (uint32_t)r;
}
CRT(rewind) {
    HFile *h = stream(ARG(0));
    if (!h) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0; }
    rewind(h->hf);
    h->eof = h->err = false;
    return 0;
}
CRT(setvbuf) {
    HFile *h = stream(ARG(0));
    uint32_t mode = ARG(2), size = ARG(3);
    /* _IOFBF 0, _IOLBF 0x40, _IONBF 4 */
    int hm = mode == 0 ? _IOFBF : mode == 0x40 ? _IOLBF : mode == 4 ? _IONBF : -1;
    if (!h || hm < 0 || (hm != _IONBF && (size < 2 || size > 0x7FFFFFFF))) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    /* the host stream owns its buffer; the guest buffer is not used */
    return setvbuf(h->hf, NULL, hm, hm == _IONBF ? 0 : size) == 0 ? 0 : 0xFFFFFFFFu;
}
CRT(_fileno) {
    if (!stream(ARG(0))) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    return rd32(ARG(0) + 16);
}

/* ================================================================ formatted output to streams */
static uint32_t stream_printf(CPU *c, uint32_t f, uint32_t fmt, uint32_t ap, bool wide_fmt) {
    HFile *h = stream(f);
    if (!h || !fmt) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    GOut o;
    gout_init_grow(&o, wide_fmt);
    crt_format(&o, fmt, ap);
    size_t n = o.n;
    uint8_t *bytes = o.buf;
    uint8_t *conv = NULL;
    if (wide_fmt) {
        /* a narrow stream receives each wide character as a "C" locale multibyte character */
        conv = malloc(n ? n : 1);
        if (!conv) rt_fatal("out of memory");
        for (size_t k = 0; k < n; k++) { uint16_t w; memcpy(&w, o.buf + 2 * k, 2); conv[k] = w < 0x100 ? (uint8_t)w : '?'; }
        bytes = conv;
    }
    size_t put = n ? stream_write(h, bytes, n) : 0;
    free(conv);
    gout_free(&o);
    return put == n ? (uint32_t)n : 0xFFFFFFFFu;
}
#define VA(n) (c->esp + 4u + 4u * (n))
CRT(fprintf) { return stream_printf(c, ARG(0), ARG(1), VA(2), false); }
CRT(vfprintf) { return stream_printf(c, ARG(0), ARG(1), ARG(2), false); }
CRT(fwprintf) { return stream_printf(c, ARG(0), ARG(1), VA(2), true); }
CRT(printf) { return stream_printf(c, crt_iob() + FILE_SIZE, ARG(0), VA(1), false); }
CRT(wprintf) { return stream_printf(c, crt_iob() + FILE_SIZE, ARG(0), VA(1), true); }

/* ================================================================ low-level I/O */
static bool fd_ok(int32_t fd) { return fd >= 0 && fd < MAXFD && fcntl(fd, F_GETFD) != -1; }

CRT(_open) {
    char *p = ansi_to_utf8(ARG(0));
    if (!p) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    uint32_t of = ARG(1);
    int fl = (of & 3) == 0 ? O_RDONLY : (of & 3) == 1 ? O_WRONLY : O_RDWR;
    if (of & 0x8) fl |= O_APPEND;
    if (of & 0x100) fl |= O_CREAT;
    if (of & 0x200) fl |= O_TRUNC;
    if (of & 0x400) fl |= O_EXCL;
    bool text = !(of & 0x8000) && ((of & 0x4000) || !(crt_fmode() & 0x8000));
    char host[2048];
    int fd = -1;
    if (win_to_host(p, host, sizeof host)) {
        mode_t m = (of & 0x100) && !(ARG(2) & 0x80) ? 0444 : 0644;
        fd = open(host, fl | O_CLOEXEC, m);
    } else errno = ENOENT;
    free(p);
    if (fd < 0) { crt_set_errno(crt_errno_from_host(errno)); return 0xFFFFFFFFu; }
    if (fd >= MAXFD) { close(fd); crt_set_errno(MS_EMFILE); return 0xFFFFFFFFu; }
    fd_text[fd] = text;
    return (uint32_t)fd;
}
CRT(_close) {
    int32_t fd = (int32_t)ARG(0);
    if (!fd_ok(fd)) { crt_set_errno(MS_EBADF); return 0xFFFFFFFFu; }
    return close(fd) == 0 ? 0 : 0xFFFFFFFFu;
}
CRT(_read) {
    int32_t fd = (int32_t)ARG(0);
    uint32_t buf = ARG(1), n = ARG(2);
    if (!fd_ok(fd)) { crt_set_errno(MS_EBADF); return 0xFFFFFFFFu; }
    ssize_t r;
    do r = read(fd, G(buf), n); while (r < 0 && errno == EINTR);
    if (r < 0) { crt_set_errno(crt_errno_from_host(errno)); return 0xFFFFFFFFu; }
    if (fd_text[fd] && r > 0) {
        /* compact CR-LF pairs; a trailing CR waits for the next byte */
        uint8_t *p = G(buf);
        ssize_t o = 0;
        for (ssize_t k = 0; k < r; k++) {
            if (p[k] == 0x1A) { lseek(fd, (off_t)(k - r), SEEK_CUR); break; }
            if (p[k] == '\r') {
                if (k + 1 < r) { if (p[k + 1] == '\n') continue; }
                else {
                    uint8_t nx;
                    ssize_t q = read(fd, &nx, 1);
                    if (q == 1) { if (nx == '\n') { p[o++] = '\n'; break; } lseek(fd, -1, SEEK_CUR); }
                }
            }
            p[o++] = p[k];
        }
        r = o;
    }
    return (uint32_t)r;
}
CRT_RAW(_lseeki64) {
    int32_t fd = (int32_t)ARG(0);
    int64_t off = (int64_t)rd64(c->esp + 8);
    uint32_t whence = ARG(3);
    int wh = whence == 0 ? SEEK_SET : whence == 1 ? SEEK_CUR : whence == 2 ? SEEK_END : -1;
    if (!fd_ok(fd) || wh < 0) { crt_set_errno(fd_ok(fd) ? MS_EINVAL : MS_EBADF); RET64(-1); return; }
    off_t r = lseek(fd, (off_t)off, wh);
    if (r < 0) { crt_set_errno(crt_errno_from_host(errno)); RET64(-1); return; }
    RET64(r);
}
CRT(_setmode) {
    int32_t fd = (int32_t)ARG(0);
    uint32_t m = ARG(1);
    if (!fd_ok(fd)) { crt_set_errno(MS_EBADF); return 0xFFFFFFFFu; }
    if (m != 0x4000 && m != 0x8000) {
        rt_log("_setmode(%d, 0x%x): Unicode translation modes are not supported", fd, m);
        crt_set_errno(MS_EINVAL);
        return 0xFFFFFFFFu;
    }
    uint32_t old = fd_text[fd] ? 0x4000 : 0x8000;
    fd_text[fd] = m == 0x4000;
    for (int k = 0; k < NSTREAMS; k++)
        if (streams[k].used && streams[k].hf && fileno(streams[k].hf) == fd) streams[k].text = fd_text[fd];
    return old;
}
CRT(_getch) {
    struct termios old, raw;
    bool tty = tcgetattr(0, &old) == 0;
    if (tty) { raw = old; raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO); tcsetattr(0, TCSANOW, &raw); }
    uint8_t b = 0;
    ssize_t r = read(0, &b, 1);
    if (tty) tcsetattr(0, TCSANOW, &old);
    return r == 1 ? b : 0xFFFFFFFFu;
}

/* ================================================================ stat */
static uint16_t ms_mode(const struct stat *st, const char *path) {
    uint16_t m = S_ISDIR(st->st_mode) ? 0x4000 : S_ISCHR(st->st_mode) ? 0x2000 : S_ISFIFO(st->st_mode) ? 0x1000 : 0x8000;
    m |= 0x100;                                  /* _S_IREAD */
    if (st->st_mode & S_IWUSR) m |= 0x80;        /* _S_IWRITE */
    bool exec = S_ISDIR(st->st_mode);
    if (path) {
        const char *dot = strrchr(path, '.');
        if (dot && (!strcasecmp(dot, ".exe") || !strcasecmp(dot, ".bat") || !strcasecmp(dot, ".cmd") || !strcasecmp(dot, ".com"))) exec = true;
    }
    if (exec) m |= 0x40;
    m |= (uint16_t)((m & 0x1C0) >> 3);
    m |= (uint16_t)((m & 0x1C0) >> 6);
    return m;
}
static void put_stat(uint32_t b, const struct stat *st, const char *path, bool size64) {
    memset(G(b), 0, size64 ? 56 : 48);
    wr32(b + 0, 2);                       /* st_dev: drive C: */
    wr16(b + 6, ms_mode(st, path));
    wr16(b + 8, 1);                       /* st_nlink */
    wr32(b + 16, 2);                      /* st_rdev */
    if (size64) {
        wr64(b + 24, (uint64_t)st->st_size);
        wr64(b + 32, (uint64_t)st->st_atimespec.tv_sec);
        wr64(b + 40, (uint64_t)st->st_mtimespec.tv_sec);
        wr64(b + 48, (uint64_t)st->st_birthtimespec.tv_sec);
    } else {
        wr32(b + 20, (uint32_t)st->st_size);
        wr64(b + 24, (uint64_t)st->st_atimespec.tv_sec);
        wr64(b + 32, (uint64_t)st->st_mtimespec.tv_sec);
        wr64(b + 40, (uint64_t)st->st_birthtimespec.tv_sec);
    }
}
static uint32_t do_stat(char *winpath, uint32_t buf, bool size64) {
    if (!winpath) { crt_set_errno(MS_EINVAL); return 0xFFFFFFFFu; }
    char host[2048];
    struct stat st;
    size_t L = strlen(winpath);
    /* a trailing separator is accepted only for directories */
    bool trailing = L > 3 && (winpath[L - 1] == '\\' || winpath[L - 1] == '/');
    if (!win_to_host(winpath, host, sizeof host) || stat(host, &st) != 0 || (trailing && !S_ISDIR(st.st_mode))) {
        free(winpath);
        crt_set_errno(MS_ENOENT);
        return 0xFFFFFFFFu;
    }
    if (!size64 && st.st_size > 0x7FFFFFFF) { free(winpath); crt_set_errno(75); return 0xFFFFFFFFu; }   /* EOVERFLOW */
    put_stat(buf, &st, winpath, size64);
    free(winpath);
    return 0;
}
CRT(_stat64) { return do_stat(ansi_to_utf8(ARG(0)), ARG(1), true); }
CRT(_stat64i32) { return do_stat(ansi_to_utf8(ARG(0)), ARG(1), false); }
CRT(_wstat64) { return do_stat(gwcs_to_utf8(ARG(0)), ARG(1), true); }
CRT(_wstat64i32) { return do_stat(gwcs_to_utf8(ARG(0)), ARG(1), false); }
CRT(_fstat64) {
    int32_t fd = (int32_t)ARG(0);
    struct stat st;
    if (!fd_ok(fd) || fstat(fd, &st) != 0) { crt_set_errno(MS_EBADF); return 0xFFFFFFFFu; }
    put_stat(ARG(1), &st, NULL, true);
    return 0;
}
CRT(_chmod) {
    char *p = ansi_to_utf8(ARG(0));
    char host[2048];
    struct stat st;
    if (!p || !win_to_host(p, host, sizeof host) || stat(host, &st) != 0) { free(p); crt_set_errno(MS_ENOENT); return 0xFFFFFFFFu; }
    free(p);
    mode_t m = st.st_mode & 07777;
    m = (ARG(1) & 0x80) ? (m | S_IWUSR) : (m & ~(mode_t)0222);
    if (chmod(host, m) != 0) { crt_set_errno(crt_errno_from_host(errno)); return 0xFFFFFFFFu; }
    return 0;
}
CRT(_wmkdir) {
    char *p = gwcs_to_utf8(ARG(0));
    char host[2048];
    if (!p || !win_to_host(p, host, sizeof host)) { free(p); crt_set_errno(MS_ENOENT); return 0xFFFFFFFFu; }
    free(p);
    if (mkdir(host, 0755) != 0) { crt_set_errno(crt_errno_from_host(errno)); return 0xFFFFFFFFu; }
    return 0;
}
CRT(_wutime64) {
    char *p = gwcs_to_utf8(ARG(0));
    char host[2048];
    if (!p || !win_to_host(p, host, sizeof host)) { free(p); crt_set_errno(MS_ENOENT); return 0xFFFFFFFFu; }
    free(p);
    struct timeval tv[2];
    if (ARG(1)) {
        tv[0].tv_sec = (time_t)(int64_t)rd64(ARG(1));
        tv[1].tv_sec = (time_t)(int64_t)rd64(ARG(1) + 8);
        tv[0].tv_usec = tv[1].tv_usec = 0;
    }
    if (utimes(host, ARG(1) ? tv : NULL) != 0) { crt_set_errno(crt_errno_from_host(errno)); return 0xFFFFFFFFu; }
    return 0;
}
