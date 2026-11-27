/* d3dx9_42.dll: the D3DX 9 functions that the game calls.
 *   D3DXCheckVersion(d3d_sdk, d3dx_sdk): TRUE for D3D_SDK_VERSION 32 and D3DX_SDK_VERSION 42 (this DLL)
 *   D3DXDebugMute(mute): the previous mute state (this D3DX has no debug output)
 *   D3DXCreateBuffer(size, ID3DXBuffer **): a buffer of size bytes in guest memory, zero-filled
 * ID3DXBuffer methods: QueryInterface, AddRef, Release, GetBufferPointer, GetBufferSize. */
#include "com32.h"
#include "com.h"

#define D3DERR_INVALIDCALL 0x8876086Cu
#define IID_ID3DXBUFFER "{8BA5FB08-5195-40E2-AC58-0D989C3A0102}"

STDCALL(d3dx9_42, D3DXCheckVersion, 2) {
    uint32_t d3d = ARG(0), d3dx = ARG(1);
    if (d3d != 32 || d3dx != 42) { rt_log("[d3dx9] D3DXCheckVersion(%u, %u): this is D3DX 42 for Direct3D SDK 32", d3d, d3dx); return 0; }
    return 1;
}

static int muted;
STDCALL(d3dx9_42, D3DXDebugMute, 1) { int was = __atomic_exchange_n(&muted, ARG(0) != 0, __ATOMIC_RELAXED); return (uint32_t)was; }

typedef struct { ComObj com; uint32_t data, size; } XBuffer;
static void xbuf_destroy(ComObj *o) { XBuffer *b = (XBuffer *)o; gfree(b->data); free(b); }
static uint32_t xbuf_QueryInterface(CPU *c, ComObj *self, const ComMethod *m) {
    uint32_t iid = M(1), out = M(2);
    if (!out) return E_POINTER;
    if (!iid || (!guid_equals(iid, IID_IUNKNOWN) && !guid_equals(iid, IID_ID3DXBUFFER))) { wr32(out, 0); return E_NOINTERFACE; }
    com_addref(self);
    wr32(out, self->guest);
    return S_OK;
}
static uint32_t xbuf_GetBufferPointer(CPU *c, ComObj *self, const ComMethod *m) { return ((XBuffer *)self)->data; }
static uint32_t xbuf_GetBufferSize(CPU *c, ComObj *self, const ComMethod *m) { return ((XBuffer *)self)->size; }
static const ComMethod xbuf_m[] = {
    {"QueryInterface", 3, xbuf_QueryInterface, 0, NULL, 0}, {"AddRef", 1, com_AddRef, 0, NULL, 0}, {"Release", 1, com_Release, 0, NULL, 0},
    {"GetBufferPointer", 1, xbuf_GetBufferPointer, 0, NULL, 0}, {"GetBufferSize", 1, xbuf_GetBufferSize, 0, NULL, 0},
};
static ComClass c_xbuf = {"ID3DXBuffer", 5, xbuf_m, 0, xbuf_destroy};

STDCALL(d3dx9_42, D3DXCreateBuffer, 2) {
    uint32_t size = ARG(0), out = ARG(1);
    if (!out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    XBuffer *b = calloc(1, sizeof *b);
    if (!b) return E_OUTOFMEMORY;
    b->size = size;
    b->data = gcalloc(1, size ? size : 1);
    if (!b->data) { free(b); return E_OUTOFMEMORY; }
    wr32(out, com_wrap(&b->com, &c_xbuf));
    return S_OK;
}
