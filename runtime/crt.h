/* Shared definitions for the native Microsoft C runtime (msvcr90.dll and msvcr80.dll). */
#pragma once
#include "rt.h"

/* One implementation serves both DLLs. CRT functions are cdecl: the caller removes the arguments. */
#define CRT(Name) CRT_AS(Name, #Name)
#define CRT_AS(Cn, real) \
    static uint32_t crt_##Cn(CPU *c); \
    void I_msvcr90_##Cn(CPU *restrict c) { uint32_t r_ = crt_##Cn(c); c->eax = r_; c->esp += 4u; } \
    void I_msvcr80_##Cn(CPU *restrict c) { uint32_t r_ = crt_##Cn(c); c->eax = r_; c->esp += 4u; } \
    RT_REGISTER("msvcr90.dll", real, I_msvcr90_##Cn, 0) \
    RT_REGISTER("msvcr80.dll", real, I_msvcr80_##Cn, 0) \
    static uint32_t crt_##Cn(CPU *c)

/* Functions that return a floating-point value in ST(0) or a 64-bit value in EDX:EAX set c themselves.
 * The body runs before the return address is popped, so ARG() works; it must not change c->esp. */
#define CRT_RAW(Name) CRT_RAW_AS(Name, #Name)
#define CRT_RAW_AS(Cn, real) \
    static void crtr_##Cn(CPU *c); \
    void I_msvcr90_##Cn(CPU *restrict c) { crtr_##Cn(c); c->esp += 4u; } \
    void I_msvcr80_##Cn(CPU *restrict c) { crtr_##Cn(c); c->esp += 4u; } \
    RT_REGISTER("msvcr90.dll", real, I_msvcr90_##Cn, 0) \
    RT_REGISTER("msvcr80.dll", real, I_msvcr80_##Cn, 0) \
    static void crtr_##Cn(CPU *c)

#define CRT_DATA(Cn, real) \
    static uint32_t crtd_##Cn(void); \
    RT_REGISTER("msvcr90.dll", real, 0, crtd_##Cn) \
    RT_REGISTER("msvcr80.dll", real, 0, crtd_##Cn) \
    static uint32_t crtd_##Cn(void)

#define RET64(v) do { uint64_t v_ = (uint64_t)(v); c->eax = (uint32_t)v_; c->edx = (uint32_t)(v_ >> 32); } while (0)

/* Microsoft errno values */
#define MS_EPERM 1
#define MS_ENOENT 2
#define MS_EBADF 9
#define MS_ENOMEM 12
#define MS_EACCES 13
#define MS_EEXIST 17
#define MS_EINVAL 22
#define MS_EMFILE 24
#define MS_ENOSPC 28
#define MS_EDOM 33
#define MS_ERANGE 34
#define MS_STRUNCATE 80

/* per-thread CRT data */
typedef struct CrtThread {
    uint32_t errno_p;     /* guest int[2]: errno, _doserrno */
    uint32_t tm_p;        /* guest struct tm for localtime/gmtime */
    uint32_t strerr_p;    /* guest buffer for strerror */
    uint32_t holdrand;
} CrtThread;
CrtThread *crt_thread(void);
void crt_set_errno(int ms_errno);
int crt_errno_from_host(int e);
void crt_invalid_parameter(CPU *c);   /* reports an invalid argument as the CRT does; may not return */

/* guest-varargs formatting (crt_fmt.c) */
typedef struct GOut {
    bool wide;
    size_t n;          /* characters produced (also when not stored) */
    size_t cap;        /* characters that fit in buf, 0 = count only */
    uint8_t *buf;      /* host buffer: bytes or uint16 units */
    bool grow;         /* realloc buf as needed */
} GOut;
void gout_init_grow(GOut *o, bool wide);
void gout_free(GOut *o);
/* fmt: guest address of a narrow or wide format string; ap: guest address of the first argument */
void crt_format(GOut *o, uint32_t fmt, uint32_t ap);
int crt_scan(uint32_t input, bool wide, uint32_t fmt, uint32_t ap, bool secure);

/* stdio (crt_stdio.c) */
uint32_t crt_iob(void);
int crt_fwrite_bytes(uint32_t f, const void *p, size_t n);
