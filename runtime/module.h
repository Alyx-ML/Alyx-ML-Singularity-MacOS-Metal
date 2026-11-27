/* Description of a translated guest module, emitted by tools/translate.py as tables.c. */
#pragma once
#include "cpu.h"

typedef struct GFunc {
    uint32_t addr;
    GFn fn;
} GFunc;

typedef struct GImport {
    uint32_t slot;       /* guest address of the IAT slot */
    const char *dll;     /* lower-case DLL name */
    const char *name;    /* symbol, or "#ordinal" */
    GFn thunk;           /* native implementation; 0 when the DLL is a translated guest module */
} GImport;

typedef struct GExport {
    const char *name;    /* 0 for an ordinal-only entry */
    uint32_t ordinal;
    uint32_t addr;
} GExport;

typedef struct GModule {
    const char *name;            /* file name of the DLL or EXE, e.g. "Singularity.exe" */
    const char *sha256;          /* of the original file; the loader refuses any other file */
    uint32_t base;               /* translation base (relocations applied for it) */
    uint32_t preferred_base;
    uint32_t span;               /* bytes mapped from base */
    uint32_t entry;
    const GFunc *funcs;
    uint32_t nfuncs;
    const GImport *imports;
    const GImport *delay_imports;
    const GExport *exports;
} GModule;
