/* The test cases of the x86 translator. tests/xlat_cases.py writes the table and the translated functions;
 * tests/rt_tests.c runs them. */
#pragma once
#include "cpu.h"

typedef struct XlatCase {
    const char *name;     /* the function (tests/xlat_cases.py FUNCS) */
    uint32_t addr;        /* its guest address */
    GFn fn;               /* its translated C function */
    int nargs;
    uint32_t args[4];
    uint32_t want;        /* EAX after the call */
} XlatCase;

extern const XlatCase xlat_cases[];
extern const int xlat_ncases;
