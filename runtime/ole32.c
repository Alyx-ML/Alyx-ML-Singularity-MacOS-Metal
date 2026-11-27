/* ole32.dll and oleaut32.dll: COM initialization, CoCreateInstance for the classes the runtime
 * implements natively (see com.h), GUID helpers and BSTR strings.
 * A class that has no native implementation is "not registered" (REGDB_E_CLASSNOTREG), as on a Windows
 * system without it: the Windows Game Explorer and WMI do not exist on macOS. */
#include "com.h"
#include "handles.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint8_t id[16]; const char *name; ComCreate create; } Class;
static Class classes[32];
static int nclasses;

static bool parse_guid(const char *t, uint8_t out[16]) {
    unsigned d1, d2, d3, b[8];
    if (sscanf(t, "{%8x-%4x-%4x-%2x%2x-%2x%2x%2x%2x%2x%2x}", &d1, &d2, &d3, &b[0], &b[1], &b[2], &b[3], &b[4], &b[5], &b[6], &b[7]) != 11) return false;
    out[0] = (uint8_t)d1; out[1] = (uint8_t)(d1 >> 8); out[2] = (uint8_t)(d1 >> 16); out[3] = (uint8_t)(d1 >> 24);
    out[4] = (uint8_t)d2; out[5] = (uint8_t)(d2 >> 8); out[6] = (uint8_t)d3; out[7] = (uint8_t)(d3 >> 8);
    for (int i = 0; i < 8; i++) out[8 + i] = (uint8_t)b[i];
    return true;
}
/* registration runs from constructors, before the guest starts */
void com_register_class(const char *clsid, const char *name, ComCreate create) {
    if (nclasses == 32) rt_fatal("too many native COM classes");
    if (!parse_guid(clsid, classes[nclasses].id)) rt_fatal("bad CLSID %s for %s", clsid, name);
    classes[nclasses].name = name; classes[nclasses].create = create;
    nclasses++;
}
bool guid_equals(uint32_t g, const char *text) {
    uint8_t id[16];
    if (!g || !parse_guid(text, id)) return false;
    return !memcmp(G(g), id, 16);
}
void guid_format(uint32_t g, char out[39]) {
    const uint8_t *b = G(g);
    snprintf(out, 39, "{%08X-%04X-%04X-%02X%02X-%02X%02X%02X%02X%02X%02X}", rd32(g), rd16(g + 4), rd16(g + 6),
             b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
}

/* apartment bookkeeping: COM is initialized per thread; the native classes are free-threaded */
static __thread int com_inits;
STDCALL(ole32, CoInitialize, 1) { return com_inits++ ? S_FALSE : S_OK; }
STDCALL(ole32, CoUninitialize, 0) { if (com_inits > 0) com_inits--; return 0; }

/* CoCreateInstance(rclsid, pUnkOuter, dwClsContext, riid, ppv) */
STDCALL(ole32, CoCreateInstance, 5) {
    uint32_t clsid = ARG(0), outer = ARG(1), riid = ARG(3), out = ARG(4);
    if (!out || !clsid || !riid) return E_POINTER;
    wr32(out, 0);
    char cs[39], is[39];
    guid_format(clsid, cs); guid_format(riid, is);
    if (!com_inits) { rt_log("[ole32] CoCreateInstance(%s) on a thread without CoInitialize", cs); return 0x800401F0u; }   /* CO_E_NOTINITIALIZED */
    for (int i = 0; i < nclasses; i++) {
        if (memcmp(G(clsid), classes[i].id, 16)) continue;
        if (outer) return CLASS_E_NOAGGREGATION;
        uint32_t hr = classes[i].create(c, riid, out);
        rt_log("[ole32] CoCreateInstance(%s %s, %s) -> 0x%08x", cs, classes[i].name, is, hr);
        return hr;
    }
    rt_log("[ole32] CoCreateInstance(%s, %s): the class is not registered", cs, is);
    return REGDB_E_CLASSNOTREG;
}
/* CoSetProxyBlanket(pProxy, ...): every object in this process is in-process and has no proxy
 * (no IClientSecurity), so COM returns E_NOINTERFACE */
STDCALL(ole32, CoSetProxyBlanket, 8) { return ARG(0) ? E_NOINTERFACE : E_INVALIDARG; }
/* CoCreateGuid(pguid): a random (version 4) GUID */
STDCALL(ole32, CoCreateGuid, 1) {
    if (!ARG(0)) return E_INVALIDARG;
    uint8_t b[16];
    arc4random_buf(b, 16);
    b[7] = (uint8_t)((b[7] & 0x0F) | 0x40);   /* Data3 high nibble: version 4 */
    b[8] = (uint8_t)((b[8] & 0x3F) | 0x80);   /* variant */
    memcpy(G(ARG(0)), b, 16);
    return S_OK;
}
/* StringFromGUID2(rguid, lpsz, cchMax): characters written including the NUL, or 0 when too small */
STDCALL(ole32, StringFromGUID2, 3) {
    if (!ARG(0) || !ARG(1) || ARG(2) < 39) return 0;
    char s[39];
    guid_format(ARG(0), s);
    utf8_to_gwcs(s, ARG(1), 39);
    return 39;
}

/* BSTR: a 32-bit byte length, the UTF-16 characters, a NUL; the BSTR points after the length */
STDCALL_AS(oleaut32, _2, "#2", 1) {   /* SysAllocString(psz) */
    uint32_t s = ARG(0);
    if (!s) return 0;
    uint32_t n = (uint32_t)gwcslen(s);
    if (n > 0x3FFFFFF0u) return 0;
    uint32_t p = gmalloc(4 + 2 * n + 2);
    if (!p) return 0;
    wr32(p, 2 * n);
    memcpy(G(p + 4), G(s), 2 * n);
    wr16(p + 4 + 2 * n, 0);
    return p + 4;
}
STDCALL_AS(oleaut32, _6, "#6", 1) {   /* SysFreeString(bstr) */
    if (ARG(0)) gfree(ARG(0) - 4);
    return 0;
}
