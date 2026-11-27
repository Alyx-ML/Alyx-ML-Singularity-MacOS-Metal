/* In-process COM classes that the runtime implements natively (ole32.c dispatches CoCreateInstance). */
#pragma once
#include "rt.h"

/* create an object of the class for interface riid; write the interface pointer to *out (guest) and return an HRESULT */
typedef uint32_t (*ComCreate)(CPU *c, uint32_t riid, uint32_t out);
void com_register_class(const char *clsid, const char *name, ComCreate create);   /* clsid "{XXXXXXXX-XXXX-...}" */
bool guid_equals(uint32_t g, const char *text);                                    /* guest GUID == "{...}" */
void guid_format(uint32_t g, char out[39]);

#define S_OK 0u
#define S_FALSE 1u
#define E_NOTIMPL 0x80004001u
#define E_NOINTERFACE 0x80004002u
#define E_POINTER 0x80004003u
#define E_FAIL 0x80004005u
#define E_OUTOFMEMORY 0x8007000Eu
#define E_INVALIDARG 0x80070057u
#define CLASS_E_NOAGGREGATION 0x80040110u
#define REGDB_E_CLASSNOTREG 0x80040154u
#define IID_IUNKNOWN "{00000000-0000-0000-C000-000000000046}"
