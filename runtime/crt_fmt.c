/* printf and scanf families with arguments in guest memory, following msvcr90 output conventions:
 * three-digit exponents, "1.#INF00"-style infinities and NaNs, %S as the opposite-width string,
 * I64/I32/I length prefixes. Narrow and wide characters convert through Latin-1, as in the "C" locale. */
#include "crt.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <xlocale.h>

/* ================================================================ output buffer */
void gout_init_grow(GOut *o, bool wide) {
    memset(o, 0, sizeof *o);
    o->wide = wide;
    o->grow = true;
}
void gout_free(GOut *o) { free(o->buf); o->buf = NULL; }

static void put(GOut *o, uint32_t u) {
    size_t unit = o->wide ? 2 : 1;
    if (o->grow && o->n + 2 > o->cap) {
        size_t nc = o->cap ? o->cap * 2 : 256;
        while (nc < o->n + 2) nc *= 2;
        uint8_t *nb = realloc(o->buf, nc * unit);
        if (!nb) rt_fatal("out of memory while formatting");
        o->buf = nb;
        o->cap = nc;
    }
    if (o->n < o->cap) {
        if (o->wide) { uint16_t w = (uint16_t)u; memcpy(o->buf + 2 * o->n, &w, 2); }
        else o->buf[o->n] = (uint8_t)u;
    }
    o->n++;
}
static void put_pad(GOut *o, uint32_t ch, int n) { while (n-- > 0) put(o, ch); }
static void put_ascii(GOut *o, const char *s, size_t n) { for (size_t k = 0; k < n; k++) put(o, (uint8_t)s[k]); }

/* ================================================================ argument access */
typedef struct GAp { uint32_t p; } GAp;
static uint32_t a32(GAp *a) { uint32_t v = rd32(a->p); a->p += 4; return v; }
static uint64_t a64(GAp *a) { uint64_t v = rd64(a->p); a->p += 8; return v; }
static double ad(GAp *a) { double v = rdd(a->p); a->p += 8; return v; }

static uint32_t fch(bool wide, uint32_t p) { return wide ? rd16(p) : rd8(p); }

/* Microsoft text for non-finite values */
static void ms_nonfinite(double v, char conv, int prec, char *out, size_t n) {
    const char *core;
    uint64_t b;
    memcpy(&b, &v, 8);
    if (isinf(v)) core = "#INF";
    else if (signbit(v) && (b & 0x000FFFFFFFFFFFFFull) == 0x0008000000000000ull) core = "#IND";
    else core = "#QNAN";
    const char *sign = signbit(v) ? "-" : "";
    if (prec < 0) prec = 6;
    char lc = (char)(conv | 32);
    if (lc == 'g') {
        snprintf(out, n, "%s1.%s", sign, core);
        return;
    }
    char frac[400];
    size_t cl = strlen(core);
    size_t fl = (size_t)prec < sizeof frac - 1 ? (size_t)prec : sizeof frac - 1;
    for (size_t k = 0; k < fl; k++) frac[k] = k < cl ? core[k] : '0';
    frac[fl] = 0;
    if (lc == 'e') snprintf(out, n, "%s1.%s%ce+000", sign, frac, conv == 'E' ? 'E' : 'e');
    else snprintf(out, n, "%s1.%s", sign, frac);
}

/* widen a two-digit exponent ("e+05") to Microsoft's three digits ("e+005") */
static size_t fix_exponent(char *s, size_t len, size_t cap) {
    char *e = NULL;
    for (size_t k = 0; k < len; k++) if (s[k] == 'e' || s[k] == 'E') e = s + k;
    if (!e || !(e[1] == '+' || e[1] == '-')) return len;
    char *d = e + 2;
    size_t nd = strlen(d);
    if (nd >= 3 || len + 1 >= cap) return len;
    memmove(d + 1, d, nd + 1);
    d[0] = '0';
    return len + 1;
}

static locale_t fmt_loc(void) {
    static locale_t l;
    if (!l) l = newlocale(LC_ALL_MASK, "C", NULL);
    return l;
}

void crt_format(GOut *o, uint32_t fmt, uint32_t ap0) {
    bool wide = o->wide;
    size_t cu = wide ? 2 : 1;
    GAp ap = {ap0};
    for (uint32_t p = fmt;; p += (uint32_t)cu) {
        uint32_t ch = fch(wide, p);
        if (!ch) break;
        if (ch != '%') { put(o, ch); continue; }
        p += (uint32_t)cu;
        ch = fch(wide, p);
        if (ch == '%') { put(o, '%'); continue; }
        if (!ch) break;
        /* flags */
        bool left = false, plus = false, space = false, alt = false, zero = false;
        for (;; p += (uint32_t)cu, ch = fch(wide, p)) {
            if (ch == '-') left = true;
            else if (ch == '+') plus = true;
            else if (ch == ' ') space = true;
            else if (ch == '#') alt = true;
            else if (ch == '0') zero = true;
            else break;
        }
        int width = -1, prec = -1;
        if (ch == '*') {
            width = (int32_t)a32(&ap);
            if (width < 0) { left = true; width = -width; }
            p += (uint32_t)cu; ch = fch(wide, p);
        } else {
            while (ch >= '0' && ch <= '9') { width = (width < 0 ? 0 : width) * 10 + (int)(ch - '0'); p += (uint32_t)cu; ch = fch(wide, p); }
        }
        if (ch == '.') {
            p += (uint32_t)cu; ch = fch(wide, p);
            prec = 0;
            if (ch == '*') { prec = (int32_t)a32(&ap); if (prec < 0) prec = -1; p += (uint32_t)cu; ch = fch(wide, p); }
            else while (ch >= '0' && ch <= '9') { prec = prec * 10 + (int)(ch - '0'); p += (uint32_t)cu; ch = fch(wide, p); }
        }
        /* size */
        int size = 0;   /* 0 default, 'h', 'l', 'L', 64 */
        for (;;) {
            if (ch == 'h') { size = 'h'; }
            else if (ch == 'l') {
                if (fch(wide, p + (uint32_t)cu) == 'l') { size = 64; p += (uint32_t)cu; }
                else size = 'l';
            } else if (ch == 'L') size = 'L';
            else if (ch == 'w') size = 'l';
            else if (ch == 'I') {
                uint32_t n1 = fch(wide, p + (uint32_t)cu), n2 = fch(wide, p + 2 * (uint32_t)cu);
                if (n1 == '6' && n2 == '4') { size = 64; p += 2 * (uint32_t)cu; }
                else if (n1 == '3' && n2 == '2') { size = 0; p += 2 * (uint32_t)cu; }
                else size = 0;
            } else break;
            p += (uint32_t)cu;
            ch = fch(wide, p);
        }
        if (!ch) break;
        char spec[64];
        char *sp = spec;
        *sp++ = '%';
        if (left) *sp++ = '-';
        if (plus) *sp++ = '+';
        if (space) *sp++ = ' ';
        if (alt) *sp++ = '#';
        if (zero && !left) *sp++ = '0';
        switch (ch) {
        case 'd': case 'i': case 'u': case 'o': case 'x': case 'X': {
            uint64_t v;
            if (size == 64) v = a64(&ap);
            else {
                uint32_t x = a32(&ap);
                if (ch == 'd' || ch == 'i') v = (uint64_t)(int64_t)(size == 'h' ? (int16_t)x : (int32_t)x);
                else v = size == 'h' ? (uint16_t)x : x;
            }
            if (width >= 0) sp += snprintf(sp, (size_t)(spec + sizeof spec - sp), "%d", width);
            if (prec >= 0) sp += snprintf(sp, (size_t)(spec + sizeof spec - sp), ".%d", prec);
            *sp++ = 'l'; *sp++ = 'l';
            *sp++ = (char)ch;
            *sp = 0;
            char tmp[128];
            int n = snprintf(tmp, sizeof tmp, spec, v);
            if (n < (int)sizeof tmp) put_ascii(o, tmp, (size_t)n);
            else {
                char *big = malloc((size_t)n + 1);
                if (!big) rt_fatal("out of memory while formatting");
                snprintf(big, (size_t)n + 1, spec, v);
                put_ascii(o, big, (size_t)n);
                free(big);
            }
            break;
        }
        case 'e': case 'E': case 'f': case 'g': case 'G': case 'a': case 'A': {
            double v = ad(&ap);
            char tmp[512];
            size_t L;
            if (!isfinite(v)) {
                ms_nonfinite(v, (char)ch, prec, tmp, sizeof tmp);
                L = strlen(tmp);
                zero = false;
            } else {
                /* format without width, widen the exponent, then pad */
                sp = spec;
                *sp++ = '%';
                if (plus) *sp++ = '+';
                if (space) *sp++ = ' ';
                if (alt) *sp++ = '#';
                if (prec >= 0) sp += snprintf(sp, (size_t)(spec + sizeof spec - sp), ".%d", prec > 340 ? 340 : prec);
                *sp++ = (char)ch;
                *sp = 0;
                int n = snprintf_l(tmp, sizeof tmp - 2, fmt_loc(), spec, v);
                L = n < 0 ? 0 : (size_t)n > sizeof tmp - 3 ? sizeof tmp - 3 : (size_t)n;
                if (ch != 'a' && ch != 'A') L = fix_exponent(tmp, L, sizeof tmp);
            }
            int padn = width > (int)L ? width - (int)L : 0;
            if (left) { put_ascii(o, tmp, L); put_pad(o, ' ', padn); }
            else if (zero) {
                size_t pre = (tmp[0] == '-' || tmp[0] == '+' || tmp[0] == ' ') ? 1 : 0;
                if ((ch == 'a' || ch == 'A') && tmp[pre] == '0' && (tmp[pre + 1] | 32) == 'x') pre += 2;
                put_ascii(o, tmp, pre);
                put_pad(o, '0', padn);
                put_ascii(o, tmp + pre, L - pre);
            } else { put_pad(o, ' ', padn); put_ascii(o, tmp, L); }
            break;
        }
        case 'c': case 'C': {
            uint32_t v = a32(&ap);
            bool wide_ch;
            /* %c has the function's width, %C the other one; h forces narrow, l and w force wide */
            if (size == 'h') wide_ch = false;
            else if (size == 'l') wide_ch = true;
            else wide_ch = (ch == 'c') ? wide : !wide;
            uint32_t u = wide_ch ? (v & 0xFFFF) : (v & 0xFF);
            if (!wide && u > 0xFF) u = '?';
            int padn = width > 1 ? width - 1 : 0;
            if (!left) put_pad(o, zero ? '0' : ' ', padn);
            put(o, u);
            if (left) put_pad(o, ' ', padn);
            break;
        }
        case 's': case 'S': case 'Z': {
            uint32_t s = a32(&ap);
            bool wide_s;
            if (size == 'h') wide_s = false;
            else if (size == 'l') wide_s = true;
            else wide_s = (ch == 's') ? wide : !wide;
            if (ch == 'Z') {   /* ANSI_STRING / UNICODE_STRING */
                if (s) { uint32_t buf = rd32(s + 4); uint16_t bl = rd16(s); s = buf; if (prec < 0 || prec > bl / (wide_s ? 2 : 1)) prec = bl / (wide_s ? 2 : 1); }
            }
            static const char nulls[] = "(null)";
            size_t L = 0;
            if (!s) L = 6;
            else if (wide_s) { while ((prec < 0 || L < (size_t)prec) && rd16(s + 2 * (uint32_t)L)) L++; }
            else { while ((prec < 0 || L < (size_t)prec) && rd8(s + (uint32_t)L)) L++; }
            if (!s && prec >= 0 && (size_t)prec < L) L = (size_t)prec;
            int padn = width > (int)L ? width - (int)L : 0;
            if (!left) put_pad(o, zero ? '0' : ' ', padn);
            for (size_t k = 0; k < L; k++) {
                uint32_t u = !s ? (uint8_t)nulls[k] : wide_s ? rd16(s + 2 * (uint32_t)k) : rd8(s + (uint32_t)k);
                if (!wide && u > 0xFF) u = '?';
                put(o, u);
            }
            if (left) put_pad(o, ' ', padn);
            break;
        }
        case 'p': {
            uint32_t v = a32(&ap);
            char tmp[16];
            int n = snprintf(tmp, sizeof tmp, "%08X", v);
            int padn = width > n ? width - n : 0;
            if (!left) put_pad(o, ' ', padn);
            put_ascii(o, tmp, (size_t)n);
            if (left) put_pad(o, ' ', padn);
            break;
        }
        case 'n': {
            uint32_t dst = a32(&ap);
            if (size == 'h') wr16(dst, (uint16_t)o->n);
            else wr32(dst, (uint32_t)o->n);
            break;
        }
        default:
            put(o, ch);
            break;
        }
    }
    /* terminating NUL is written by callers that need it */
}

/* ================================================================ printf entry points (strings) */
static uint32_t to_guest_buf(GOut *o, uint32_t dst, uint32_t cap_units, bool nul) {
    size_t unit = o->wide ? 2 : 1;
    size_t n = o->n < cap_units ? o->n : cap_units;
    if (n) memcpy(G(dst), o->buf, n * unit);
    if (nul && o->n < cap_units) { if (o->wide) wr16(dst + 2 * (uint32_t)o->n, 0); else wr8(dst + (uint32_t)o->n, 0); }
    return (uint32_t)n;
}

/* sprintf: no length limit */
static uint32_t do_sprintf(uint32_t dst, uint32_t fmt, uint32_t ap, bool wide) {
    GOut o;
    gout_init_grow(&o, wide);
    crt_format(&o, fmt, ap);
    to_guest_buf(&o, dst, (uint32_t)o.n + 1, true);
    uint32_t n = (uint32_t)o.n;
    gout_free(&o);
    return n;
}
/* _snprintf/_vsnprintf: at most count characters; -1 when truncated; NUL only when there is room */
static uint32_t do_snprintf(uint32_t dst, uint32_t count, uint32_t fmt, uint32_t ap, bool wide) {
    GOut o;
    gout_init_grow(&o, wide);
    crt_format(&o, fmt, ap);
    to_guest_buf(&o, dst, count, true);
    uint32_t n = o.n > count ? 0xFFFFFFFFu : (uint32_t)o.n;
    gout_free(&o);
    return n;
}
/* _vsnprintf_s(buf, size, count, fmt, ap): count may be _TRUNCATE */
static uint32_t do_snprintf_s(CPU *c, uint32_t dst, uint32_t size, uint32_t count, uint32_t fmt, uint32_t ap, bool wide) {
    if (!dst || !size || !fmt) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    GOut o;
    gout_init_grow(&o, wide);
    crt_format(&o, fmt, ap);
    bool trunc = count == 0xFFFFFFFFu;   /* _TRUNCATE */
    uint32_t limit = trunc ? size - 1 : count;
    uint32_t r;
    if (o.n <= limit && o.n < size) {
        to_guest_buf(&o, dst, (uint32_t)o.n + 1, true);
        r = (uint32_t)o.n;
    } else if (trunc || count < size) {
        to_guest_buf(&o, dst, limit, false);
        if (wide) wr16(dst + 2 * limit, 0); else wr8(dst + limit, 0);
        r = 0xFFFFFFFFu;
    } else {
        if (wide) wr16(dst, 0); else wr8(dst, 0);
        crt_set_errno(MS_ERANGE);
        crt_invalid_parameter(c);
        r = 0xFFFFFFFFu;
    }
    gout_free(&o);
    return r;
}
/* sprintf_s / vswprintf_s: the result must fit, otherwise invalid parameter */
static uint32_t do_sprintf_s(CPU *c, uint32_t dst, uint32_t size, uint32_t fmt, uint32_t ap, bool wide) {
    if (!dst || !size || !fmt) { crt_set_errno(MS_EINVAL); crt_invalid_parameter(c); return 0xFFFFFFFFu; }
    GOut o;
    gout_init_grow(&o, wide);
    crt_format(&o, fmt, ap);
    uint32_t r;
    if (o.n < size) { to_guest_buf(&o, dst, (uint32_t)o.n + 1, true); r = (uint32_t)o.n; }
    else {
        if (wide) wr16(dst, 0); else wr8(dst, 0);
        crt_set_errno(MS_ERANGE);
        crt_invalid_parameter(c);
        r = 0xFFFFFFFFu;
    }
    gout_free(&o);
    return r;
}

#define VA(n) (c->esp + 4u + 4u * (n))   /* guest address of the n-th stack argument */
CRT(sprintf) { return do_sprintf(ARG(0), ARG(1), VA(2), false); }
CRT(vsprintf) { return do_sprintf(ARG(0), ARG(1), ARG(2), false); }
CRT(_snprintf) { return do_snprintf(ARG(0), ARG(1), ARG(2), VA(3), false); }
CRT(_vsnprintf) { return do_snprintf(ARG(0), ARG(1), ARG(2), ARG(3), false); }
CRT(_vsnprintf_s) { return do_snprintf_s(c, ARG(0), ARG(1), ARG(2), ARG(3), ARG(4), false); }
CRT(_vsnwprintf_s) { return do_snprintf_s(c, ARG(0), ARG(1), ARG(2), ARG(3), ARG(4), true); }
CRT(sprintf_s) { return do_sprintf_s(c, ARG(0), ARG(1), ARG(2), VA(3), false); }
CRT(vswprintf_s) { return do_sprintf_s(c, ARG(0), ARG(1), ARG(2), ARG(3), true); }
CRT(_vscprintf) {
    GOut o;
    gout_init_grow(&o, false);
    crt_format(&o, ARG(0), ARG(1));
    uint32_t n = (uint32_t)o.n;
    gout_free(&o);
    return n;
}

/* ================================================================ scanf */
typedef struct In { uint32_t p; bool wide; int count; } In;
static uint32_t in_peek(In *in) { return in->wide ? rd16(in->p) : rd8(in->p); }
static void in_next(In *in) { in->p += in->wide ? 2 : 1; in->count++; }
static bool is_ws(uint32_t ch) { return ch == ' ' || (ch >= '\t' && ch <= '\r'); }

int crt_scan(uint32_t input, bool wide, uint32_t fmt, uint32_t ap0, bool secure) {
    In in = {input, wide, 0};
    GAp ap = {ap0};
    size_t cu = wide ? 2 : 1;
    int assigned = 0;
    bool any_conv = false;
    for (uint32_t p = fmt;; p += (uint32_t)cu) {
        uint32_t ch = fch(wide, p);
        if (!ch) break;
        if (is_ws(ch)) { while (is_ws(in_peek(&in))) in_next(&in); continue; }
        if (ch != '%') {
            if (in_peek(&in) != ch) break;
            in_next(&in);
            continue;
        }
        p += (uint32_t)cu;
        ch = fch(wide, p);
        if (ch == '%') { while (is_ws(in_peek(&in))) in_next(&in); if (in_peek(&in) != '%') break; in_next(&in); continue; }
        bool suppress = false;
        if (ch == '*') { suppress = true; p += (uint32_t)cu; ch = fch(wide, p); }
        int width = 0;
        while (ch >= '0' && ch <= '9') { width = width * 10 + (int)(ch - '0'); p += (uint32_t)cu; ch = fch(wide, p); }
        int size = 0;
        for (;;) {
            if (ch == 'h') size = 'h';
            else if (ch == 'l') { if (fch(wide, p + (uint32_t)cu) == 'l') { size = 64; p += (uint32_t)cu; } else size = 'l'; }
            else if (ch == 'L') size = 'L';
            else if (ch == 'w') size = 'l';
            else if (ch == 'I') {
                uint32_t n1 = fch(wide, p + (uint32_t)cu), n2 = fch(wide, p + 2 * (uint32_t)cu);
                if (n1 == '6' && n2 == '4') { size = 64; p += 2 * (uint32_t)cu; }
                else if (n1 == '3' && n2 == '2') p += 2 * (uint32_t)cu;
            } else break;
            p += (uint32_t)cu;
            ch = fch(wide, p);
        }
        if (!ch) break;
        if (ch != 'c' && ch != '[' && ch != 'n') while (is_ws(in_peek(&in))) in_next(&in);
        if (ch != 'n' && !in_peek(&in)) { if (!any_conv) return -1; break; }
        any_conv = true;
        if (ch == 'n') {
            if (!suppress) { uint32_t d = a32(&ap); if (size == 'h') wr16(d, (uint16_t)in.count); else wr32(d, (uint32_t)in.count); }
            continue;
        }
        if (ch == 'd' || ch == 'i' || ch == 'u' || ch == 'o' || ch == 'x' || ch == 'X' || ch == 'p') {
            char buf[80];
            int n = 0, max = width ? width : 79;
            if (max > 79) max = 79;
            uint32_t c0 = in_peek(&in);
            if ((c0 == '-' || c0 == '+') && n < max) { buf[n++] = (char)c0; in_next(&in); }
            int base = ch == 'o' ? 8 : (ch == 'x' || ch == 'X' || ch == 'p') ? 16 : ch == 'i' ? 0 : 10;
            if ((base == 16 || base == 0) && in_peek(&in) == '0' && n < max) {
                buf[n++] = '0';
                in_next(&in);
                uint32_t x = in_peek(&in);
                if ((x == 'x' || x == 'X') && n < max) { buf[n++] = 'x'; in_next(&in); base = 16; }
                else if (base == 0) base = 8;
            }
            if (base == 0) base = 10;
            int digits = 0;
            for (;;) {
                uint32_t x = in_peek(&in);
                int d = x >= '0' && x <= '9' ? (int)(x - '0') : (x | 32) >= 'a' && (x | 32) <= 'f' ? (int)((x | 32) - 'a' + 10) : 99;
                if (d >= base || n >= max) break;
                buf[n++] = (char)x;
                in_next(&in);
                digits++;
            }
            buf[n] = 0;
            if (!digits && !(n && buf[n - 1] == '0')) break;
            uint64_t v = (uint64_t)strtoull(buf + ((buf[0] == '-' || buf[0] == '+') ? 1 : 0), NULL, base);
            if (buf[0] == '-') v = 0 - v;
            if (!suppress) {
                uint32_t d = a32(&ap);
                if (size == 64) wr64(d, v);
                else if (size == 'h') wr16(d, (uint16_t)v);
                else wr32(d, (uint32_t)v);
                assigned++;
            }
            continue;
        }
        if (ch == 'e' || ch == 'E' || ch == 'f' || ch == 'g' || ch == 'G' || ch == 'a') {
            char buf[400];
            int n = 0, max = width ? width : 399;
            if (max > 399) max = 399;
            uint32_t x = in_peek(&in);
            if ((x == '-' || x == '+') && n < max) { buf[n++] = (char)x; in_next(&in); }
            int digits = 0;
            while (n < max && (x = in_peek(&in)) >= '0' && x <= '9') { buf[n++] = (char)x; in_next(&in); digits++; }
            if (n < max && in_peek(&in) == '.') { buf[n++] = '.'; in_next(&in); while (n < max && (x = in_peek(&in)) >= '0' && x <= '9') { buf[n++] = (char)x; in_next(&in); digits++; } }
            if (digits && n < max && ((x = in_peek(&in)) == 'e' || x == 'E')) {
                buf[n++] = 'e';
                in_next(&in);
                if (n < max && ((x = in_peek(&in)) == '-' || x == '+')) { buf[n++] = (char)x; in_next(&in); }
                while (n < max && (x = in_peek(&in)) >= '0' && x <= '9') { buf[n++] = (char)x; in_next(&in); }
            }
            buf[n] = 0;
            if (!digits) break;
            double v = strtod_l(buf, NULL, fmt_loc());
            if (!suppress) {
                uint32_t d = a32(&ap);
                if (size == 'l' || size == 'L') wrd(d, v); else wrf(d, (float)v);
                assigned++;
            }
            continue;
        }
        if (ch == 's' || ch == 'c' || ch == 'S' || ch == 'C' || ch == '[') {
            bool wide_dst;
            if (size == 'h') wide_dst = false;
            else if (size == 'l') wide_dst = true;
            else wide_dst = (ch == 's' || ch == 'c' || ch == '[') ? wide : !wide;
            /* scan set */
            bool set[256] = {0};
            bool invert = false, use_set = ch == '[';
            if (use_set) {
                p += (uint32_t)cu;
                uint32_t x = fch(wide, p);
                if (x == '^') { invert = true; p += (uint32_t)cu; x = fch(wide, p); }
                if (x == ']') { set[']'] = true; p += (uint32_t)cu; x = fch(wide, p); }
                uint32_t prev = 0;
                while (x && x != ']') {
                    if (x == '-' && prev && fch(wide, p + (uint32_t)cu) != ']' && fch(wide, p + (uint32_t)cu)) {
                        uint32_t hi = fch(wide, p + (uint32_t)cu);
                        for (uint32_t k = prev; k <= hi && k < 256; k++) set[k] = true;
                        p += 2 * (uint32_t)cu;
                        prev = 0;
                    } else {
                        if (x < 256) set[x] = true;
                        prev = x;
                        p += (uint32_t)cu;
                    }
                    x = fch(wide, p);
                }
                if (!x) break;
            }
            uint32_t d = suppress ? 0 : a32(&ap);
            uint32_t cap = secure && !suppress ? a32(&ap) : 0xFFFFFFFFu;
            int max = width ? width : ((ch == 'c' || ch == 'C') ? 1 : 0x7FFFFFFF);
            int n = 0;
            for (; n < max; n++) {
                uint32_t x = in_peek(&in);
                if (!x) break;
                if (use_set) { bool m = x < 256 ? set[x] : false; if (m == invert) break; }
                else if ((ch == 's' || ch == 'S') && is_ws(x)) break;
                if (d) {
                    if ((uint32_t)n + ((ch == 'c' || ch == 'C') ? 0u : 1u) >= cap) { if (cap && cap != 0xFFFFFFFFu) { if (wide_dst) wr16(d, 0); else wr8(d, 0); } return assigned; }
                    if (wide_dst) wr16(d + 2 * (uint32_t)n, (uint16_t)x);
                    else wr8(d + (uint32_t)n, (uint8_t)(x > 0xFF ? '?' : x));
                }
                in_next(&in);
            }
            if (!n) break;
            if (d) {
                if (ch != 'c' && ch != 'C') { if (wide_dst) wr16(d + 2 * (uint32_t)n, 0); else wr8(d + (uint32_t)n, 0); }
                assigned++;
            }
            continue;
        }
        break;   /* unknown conversion */
    }
    return assigned;
}

CRT(sscanf) { return (uint32_t)crt_scan(ARG(0), false, ARG(1), VA(2), false); }
CRT(swscanf_s) { return (uint32_t)crt_scan(ARG(0), true, ARG(1), VA(2), true); }
CRT(sscanf_s) { return (uint32_t)crt_scan(ARG(0), false, ARG(1), VA(2), true); }
