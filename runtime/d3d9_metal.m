// Direct3D 9 on Metal.
//
// The guest's IDirect3D9, IDirect3DDevice9 and every resource interface are implemented here directly on Metal.
// Shaders (shader model 1-3) and the fixed-function pipeline become Metal Shading Language (d3d9_shader.c,
// d3d9_ffp.c), compiled the first time a draw needs them.
//
// Objects: each interface is a COM object (com32.h) whose host struct starts with Obj. Public references are the
// guest's AddRef/Release. Private references are the device's bindings (SetTexture, SetStreamSource, render
// targets...): an object the game released while it is still bound lives until it is unbound, as in Direct3D 9.
// Every object keeps a private reference on its device.
//
// Memory: vertex and index buffers live in guest memory wrapped by no-copy MTLBuffers, so Lock returns the guest
// address and the GPU reads what the game wrote. A lock of a buffer that the GPU can still read gets new storage
// (D3DLOCK_DISCARD: uninitialized; no flags: a copy of the old contents); the old storage is released when the GPU
// has finished with it. Textures are Metal textures: a lock gives the game a staging block in guest memory that
// the unlock copies into the texture, directly when the GPU does not use the texture, else with a blit in command
// order. SYSTEMMEM and SCRATCH resources stay in guest memory.
//
// Submission: one command buffer is recorded at a time and committed at Present (and when the CPU must wait for
// GPU results). Each command buffer has a serial; its completion handler records the last completed serial, which
// decides when memory can be used again. At most three frames are in flight.
//
// Threads: every method holds one recursive mutex.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include "com32.h"
#include "d3d9_internal.h"
#include "d3d9_prelude.h"
#include "rt_enh.h"
#include "graphics_error.h"
#include <errno.h>
#include <math.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

void *rt_window_layer(uint32_t hwnd);
void rt_window_size(uint32_t hwnd, int *w, int *h);
void rt_cocoa_screen_size(int *w, int *h);
void rt_cocoa_set_size(uint32_t hwnd, int w, int h);
void rt_cocoa_full_screen(uint32_t hwnd, int on);
void rt_cocoa_layer_edr(void *layer, int on, int refresh_only);
float rt_cocoa_edr_headroom(void);
float rt_cocoa_edr_potential(void);
id<MTLDevice> rt_metal_device(void);
void rt_window_cursor(uint32_t hwnd, int *x, int *y);   // the cursor in client pixels of hwnd (d3d9_host.m)
double rt_display_refresh_hz(void);                      // the maximum refresh rate of the display (d3d9_host.m)
int rt_display_vsync(double *ts, double *period);       // the last refresh of the display and the refresh interval (d3d9_host.m)

#define D3D_OK                  0u
#define S_FALSE_                1u
#define D3DOK_NOAUTOGEN         0x0876086Fu
#define D3DERR_INVALIDCALL      0x8876086Cu
#define D3DERR_NOTAVAILABLE     0x8876086Au
#define D3DERR_NOTFOUND         0x88760866u
#define D3DERR_MOREDATA         0x88760867u
#define D3DERR_OUTOFVIDEOMEMORY 0x8876017Cu
#define E_NOINTERFACE_          0x80004002u
#define E_POINTER_              0x80004003u
#define E_OUTOFMEMORY_          0x8007000Eu

// D3DFORMAT
#define FOURCC(a, b, c, d) ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
enum { FMT_UNKNOWN = 0, FMT_A8R8G8B8 = 21, FMT_X8R8G8B8 = 22, FMT_R5G6B5 = 23, FMT_X1R5G5B5 = 24, FMT_A1R5G5B5 = 25,
       FMT_D16_LOCKABLE = 70, FMT_D32 = 71, FMT_D15S1 = 73, FMT_D24S8 = 75, FMT_D24X8 = 77, FMT_D24X4S4 = 79,
       FMT_D16 = 80, FMT_D32F_LOCKABLE = 82, FMT_D24FS8 = 83, FMT_VERTEXDATA = 100, FMT_INDEX16 = 101,
       FMT_INDEX32 = 102 };
// D3DPOOL, D3DUSAGE, D3DLOCK, D3DRESOURCETYPE
enum { POOL_DEFAULT = 0, POOL_MANAGED = 1, POOL_SYSTEMMEM = 2, POOL_SCRATCH = 3 };
enum { USAGE_RENDERTARGET = 1, USAGE_DEPTHSTENCIL = 2, USAGE_WRITEONLY = 8, USAGE_DYNAMIC = 0x200,
       USAGE_AUTOGENMIPMAP = 0x400, USAGE_DMAP = 0x4000, USAGE_QUERY_LEGACYBUMPMAP = 0x8000,
       USAGE_QUERY_SRGBREAD = 0x10000, USAGE_QUERY_FILTER = 0x20000, USAGE_QUERY_SRGBWRITE = 0x40000,
       USAGE_QUERY_POSTPIXELSHADER_BLENDING = 0x80000, USAGE_QUERY_VERTEXTEXTURE = 0x100000,
       USAGE_QUERY_WRAPANDMIP = 0x200000 };
enum { LOCK_READONLY = 0x10, LOCK_NOOVERWRITE = 0x1000, LOCK_DISCARD = 0x2000 };
enum { RTYPE_SURFACE = 1, RTYPE_VOLUME = 2, RTYPE_TEXTURE = 3, RTYPE_VOLUMETEXTURE = 4, RTYPE_CUBETEXTURE = 5,
       RTYPE_VERTEXBUFFER = 6, RTYPE_INDEXBUFFER = 7 };

// The device lock: one recursive lock for all Direct3D 9 objects (a method can call code that takes it again). It is an
// os_unfair_lock with an owner and a depth: a profile showed the recursive pthread mutex (always its slow path) at
// about 12% of the time of the game's render thread, which makes thousands of Direct3D calls in each frame.
// g_owner is the thread that holds the lock (0: none). Only the holder writes g_owner other than 0 and g_depth, so a
// thread that reads its own id in g_owner holds the lock.
static os_unfair_lock g_lk = OS_UNFAIR_LOCK_INIT;
static _Atomic(uintptr_t) g_owner;
static uint32_t g_depth;
static void g_lock(void) {
    uintptr_t me = (uintptr_t)pthread_self();
    if (atomic_load_explicit(&g_owner, memory_order_relaxed) == me) { g_depth++; return; }
    os_unfair_lock_lock(&g_lk);
    atomic_store_explicit(&g_owner, me, memory_order_relaxed);
    g_depth = 1;
}
static void g_unlock(void) {
    if (--g_depth) return;
    atomic_store_explicit(&g_owner, 0, memory_order_relaxed);
    os_unfair_lock_unlock(&g_lk);
}
// a COM method body that runs under the device lock and an autorelease pool
#define METHOD(name) static uint32_t name##_(CPU *c, ComObj *self, const ComMethod *m); \
    static uint32_t name(CPU *c, ComObj *self, const ComMethod *m) { \
        g_lock(); uint32_t r_; @autoreleasepool { r_ = name##_(c, self, m); } \
        g_unlock(); return r_; } \
    static uint32_t name##_(CPU *c, ComObj *self, const ComMethod *m)
// a COM method body that runs under the device lock without an autorelease pool. Only for the state methods that the
// game calls many times for each draw: their bodies use only C data. Their paths that can call Metal (obj_free,
// targets_changing, the commit in q_GetData) have an autorelease pool of their own.
#define METHOD_NP(name) static uint32_t name##_(CPU *c, ComObj *self, const ComMethod *m); \
    static uint32_t name(CPU *c, ComObj *self, const ComMethod *m) { \
        g_lock(); uint32_t r_ = name##_(c, self, m); \
        g_unlock(); return r_; } \
    static uint32_t name##_(CPU *c, ComObj *self, const ComMethod *m)

// log a message the first time a call site reaches it
#define LOG_ONCE(...) do { static int once_; if (!once_) { once_ = 1; rt_log(__VA_ARGS__); } } while (0)

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static float fbits(uint32_t v) { float f; memcpy(&f, &v, 4); return f; }
static uint32_t ubits(float f) { uint32_t v; memcpy(&v, &f, 4); return v; }
static void color4(uint32_t argb, float *o) {
    o[0] = (float)((argb >> 16) & 0xFF) / 255.0f; o[1] = (float)((argb >> 8) & 0xFF) / 255.0f;
    o[2] = (float)(argb & 0xFF) / 255.0f; o[3] = (float)(argb >> 24) / 255.0f;
}

// ---------------- objects ----------------
typedef struct Device Device;
#define CS_MAX 32   // the objects per frame that cam_shift compares (Device.cs_cur)
typedef struct Obj Obj;
typedef struct PrivData { uint8_t guid[16]; uint32_t flags, size; uint8_t *data; uint32_t unk; struct PrivData *next; } PrivData;
struct Obj {
    ComObj com;
    int priv;                     // private references
    Obj *container;               // a surface or volume of a texture: references count on the texture
    Device *dev;                  // creating device (NULL for the device itself and IDirect3D9)
    void (*destroy)(Obj *o);      // frees the host object (the guest side is freed before)
    void (*last_public)(Obj *o);  // optional: the last public reference went away
    PrivData *pd;
    int rtype;                    // D3DRESOURCETYPE (0: not a resource)
    uint32_t priority;
};
static void priv_unref(Obj *o);
static void pd_free(PrivData *p);

static void obj_free(Obj *o) {
    while (o->pd) { PrivData *n = o->pd->next; pd_free(o->pd); o->pd = n; }
    Device *d = o->dev;
    if (o->com.guest) com_unwrap_free(&o->com);
    o->destroy(o);
    if (d) priv_unref((Obj *)d);
}
static uint32_t obj_addref(Obj *o) {
    while (o->container) o = o->container;
    return (uint32_t)++o->com.refs;
}
static uint32_t obj_release(Obj *o) {
    while (o->container) o = o->container;
    if (o->com.refs <= 0) { rt_log("[d3d9] Release of %s without a reference", o->com.cls ? o->com.cls->name : "?"); return 0; }
    int r = --o->com.refs;
    if (r == 0) {
        o->priv++;   // keeps the object while it releases what it holds
        if (o->last_public) o->last_public(o);
        priv_unref(o);
    }
    return (uint32_t)r;
}
static void priv_ref(Obj *o) {
    if (!o) return;
    while (o->container) o = o->container;
    o->priv++;
}
static void priv_unref(Obj *o) {
    if (!o) return;
    while (o->container) o = o->container;
    if (--o->priv == 0 && o->com.refs == 0) { @autoreleasepool { obj_free(o); } }   // also from METHOD_NP methods
}
// replace a private reference
#define REBIND(slot, obj) do { Obj *n_ = (Obj *)(obj), *o_ = (Obj *)(slot); if (n_ != o_) { priv_ref(n_); (slot) = (void *)n_; priv_unref(o_); } } while (0)

static uint32_t obj_wrap(Obj *o, ComClass *cls, Device *d, void (*destroy)(Obj *)) {
    o->dev = d; o->destroy = destroy;
    if (d) priv_ref((Obj *)d);
    return com_wrap(&o->com, cls);
}
// a host object behind a guest interface pointer, if it is one of `n` classes
static Obj *obj_of(uint32_t g, ComClass *const *cls, int n) {
    ComObj *o = com_host(g);
    if (!o) return NULL;
    for (int i = 0; i < n; i++) if (o->cls == cls[i]) return (Obj *)o;
    return NULL;
}

// ---- private data (IDirect3DResource9::SetPrivateData) ----
#define SPD_IUNKNOWN 1
static void guest_iunknown_call(uint32_t unk, int slot) {
    ComObj *h = com_host(unk);
    if (h) { if (slot == 1) obj_addref((Obj *)h); else obj_release((Obj *)h); return; }
    CPU *c = rt_cpu();
    uint32_t a[1] = {unk};
    guest_call(c, rd32(rd32(unk) + 4u * (uint32_t)slot), 1, a);
}
static void pd_free(PrivData *p) {
    if (p->flags & SPD_IUNKNOWN) guest_iunknown_call(p->unk, 2);
    free(p->data);
    free(p);
}

// ---- interface IDs ----
typedef struct { uint32_t a; uint16_t b, c; uint8_t d[8]; } Guid;
static const Guid IID_Unknown = {0, 0, 0, {0xC0, 0, 0, 0, 0, 0, 0, 0x46}};
static const Guid IID_D3D9 = {0x81BDCBCA, 0x64D4, 0x426D, {0xAE, 0x8D, 0xAD, 0x01, 0x47, 0xF4, 0x27, 0x5C}};
static const Guid IID_Device = {0xD0223B96, 0xBF7A, 0x43FD, {0x92, 0xBD, 0xA4, 0x3B, 0x0D, 0x82, 0xB9, 0xEB}};
static const Guid IID_Resource = {0x05EEC05D, 0x8F7D, 0x4362, {0xB9, 0x99, 0xD1, 0xBA, 0xF3, 0x57, 0xC7, 0x04}};
static const Guid IID_VB = {0xB64BB1B5, 0xFD70, 0x4DF6, {0xBF, 0x91, 0x19, 0xD0, 0xA1, 0x24, 0x55, 0xE3}};
static const Guid IID_Volume = {0x24F416E6, 0x1F67, 0x4AA7, {0xB8, 0x8E, 0xD3, 0x3F, 0x6F, 0x31, 0x28, 0xA1}};
static const Guid IID_Swap = {0x794950F2, 0xADFC, 0x458A, {0x90, 0x5E, 0x10, 0xA1, 0x0B, 0x0B, 0x50, 0x3B}};
static const Guid IID_Surface = {0x0CFBAF3A, 0x9FF6, 0x429A, {0x99, 0xB3, 0xA2, 0x79, 0x6A, 0xF8, 0xB8, 0x9B}};
static const Guid IID_IB = {0x7C9DD65E, 0xD3F7, 0x4529, {0xAC, 0xEE, 0x78, 0x58, 0x30, 0xAC, 0xDE, 0x35}};
static const Guid IID_BaseTex = {0x580CA87E, 0x1D3C, 0x4D54, {0x99, 0x1D, 0xB7, 0xD3, 0xE3, 0xC2, 0x98, 0xCE}};
static const Guid IID_Tex = {0x85C31227, 0x3DE5, 0x4F00, {0x9B, 0x3A, 0xF1, 0x1A, 0xC3, 0x8C, 0x18, 0xB5}};
static const Guid IID_Cube = {0xFFF32F81, 0xD953, 0x473A, {0x92, 0x23, 0x93, 0xD6, 0x52, 0xAB, 0xA9, 0x3F}};
static const Guid IID_VolTex = {0x2518526C, 0xE789, 0x4111, {0xA7, 0xB9, 0x47, 0xEF, 0x32, 0x8D, 0x13, 0xE6}};
static const Guid IID_Decl = {0xDD13C59C, 0x36FA, 0x4098, {0xA8, 0xFB, 0xC7, 0xED, 0x39, 0xDC, 0x85, 0x46}};
static const Guid IID_VS = {0xEFC5557E, 0x6265, 0x4613, {0x8A, 0x94, 0x43, 0x85, 0x78, 0x89, 0xEB, 0x36}};
static const Guid IID_PS = {0x6D3BDBDC, 0x5B02, 0x4415, {0xB8, 0x52, 0xCE, 0x5E, 0x8B, 0xCC, 0xB2, 0x89}};
static const Guid IID_SB = {0xB07C4FE5, 0x310D, 0x4BA8, {0xA2, 0x3C, 0x4F, 0x0F, 0x20, 0x6F, 0x21, 0x8B}};
static const Guid IID_Query = {0xD9771460, 0xA695, 0x4F26, {0xBB, 0xD3, 0x27, 0xB8, 0x40, 0xB5, 0x41, 0xCC}};
static int guid_eq(const void *g, const Guid *h) { return memcmp(g, h, 16) == 0; }

// ---------------- formats ----------------
typedef struct {
    uint32_t d3d;
    MTLPixelFormat mtl, srgb;      // srgb: the sRGB variant (D3DSAMP_SRGBTEXTURE, D3DRS_SRGBWRITEENABLE) or Invalid
    uint8_t bpp;                   // bytes per pixel, or per 4x4 block
    uint8_t block;                 // block-compressed
    uint8_t kind;                  // 0 color, 1 depth, 2 depth and stencil
    uint8_t rt;                    // can be a render target
    uint8_t blend;                 // render target blending
    uint8_t alpha;                 // has an alpha channel (else alpha reads 1 and is never written)
    uint8_t bump;                  // signed (D3DUSAGE_QUERY_LEGACYBUMPMAP)
    uint8_t f32;                   // 32-bit float channels (filtering depends on the GPU)
    uint8_t has_swz;
    MTLTextureSwizzleChannels swz; // how D3D9 reads the channels (missing ones are 1, luminance replicates)
} Fmt;
#define SWZ(r, g, b, a) {MTLTextureSwizzle##r, MTLTextureSwizzle##g, MTLTextureSwizzle##b, MTLTextureSwizzle##a}
#define NOSWZ 0, SWZ(Red, Green, Blue, Alpha)
#define FMT(d, m, s, bpp, blk, kind, rt, blend, alpha, bump, f32, ...) \
    {d, MTLPixelFormat##m, MTLPixelFormat##s, bpp, blk, kind, rt, blend, alpha, bump, f32, __VA_ARGS__}
static const Fmt fmt_table[] = {
    FMT(21, BGRA8Unorm, BGRA8Unorm_sRGB, 4, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                  // A8R8G8B8
    FMT(22, BGRA8Unorm, BGRA8Unorm_sRGB, 4, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, Blue, One)),   // X8R8G8B8
    FMT(23, B5G6R5Unorm, Invalid, 2, 0, 0, 1, 1, 0, 0, 0, NOSWZ),                          // R5G6B5
    FMT(24, BGR5A1Unorm, Invalid, 2, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, Blue, One)),  // X1R5G5B5
    FMT(25, BGR5A1Unorm, Invalid, 2, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                          // A1R5G5B5
    FMT(26, ABGR4Unorm, Invalid, 2, 0, 0, 0, 0, 1, 0, 0, 1, SWZ(Green, Blue, Alpha, Red)), // A4R4G4B4
    FMT(28, A8Unorm, Invalid, 1, 0, 0, 0, 0, 1, 0, 0, NOSWZ),                              // A8
    FMT(30, ABGR4Unorm, Invalid, 2, 0, 0, 0, 0, 0, 0, 0, 1, SWZ(Green, Blue, Alpha, One)), // X4R4G4B4
    FMT(31, RGB10A2Unorm, Invalid, 4, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                         // A2B10G10R10
    FMT(32, RGBA8Unorm, RGBA8Unorm_sRGB, 4, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                   // A8B8G8R8
    FMT(33, RGBA8Unorm, RGBA8Unorm_sRGB, 4, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, Blue, One)),   // X8B8G8R8
    FMT(34, RG16Unorm, Invalid, 4, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, One, One)),     // G16R16
    FMT(35, BGR10A2Unorm, Invalid, 4, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                         // A2R10G10B10
    FMT(36, RGBA16Unorm, Invalid, 8, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                          // A16B16G16R16
    FMT(50, R8Unorm, Invalid, 1, 0, 0, 0, 0, 0, 0, 0, 1, SWZ(Red, Red, Red, One)),         // L8
    FMT(51, RG8Unorm, Invalid, 2, 0, 0, 0, 0, 1, 0, 0, 1, SWZ(Red, Red, Red, Green)),      // A8L8
    FMT(60, RG8Snorm, Invalid, 2, 0, 0, 0, 0, 0, 1, 0, 1, SWZ(Red, Green, One, One)),      // V8U8
    FMT(63, RGBA8Snorm, Invalid, 4, 0, 0, 0, 0, 1, 1, 0, NOSWZ),                           // Q8W8V8U8
    FMT(64, RG16Snorm, Invalid, 4, 0, 0, 0, 0, 0, 1, 0, 1, SWZ(Red, Green, One, One)),     // V16U16
    FMT(81, R16Unorm, Invalid, 2, 0, 0, 0, 0, 0, 0, 0, 1, SWZ(Red, Red, Red, One)),        // L16
    FMT(110, RGBA16Snorm, Invalid, 8, 0, 0, 0, 0, 1, 1, 0, NOSWZ),                         // Q16W16V16U16
    FMT(111, R16Float, Invalid, 2, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, One, One, One)),       // R16F
    FMT(112, RG16Float, Invalid, 4, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, One, One)),    // G16R16F
    FMT(113, RGBA16Float, Invalid, 8, 0, 0, 1, 1, 1, 0, 0, NOSWZ),                         // A16B16G16R16F
    FMT(114, R32Float, Invalid, 4, 0, 0, 1, 0, 0, 0, 1, 1, SWZ(Red, One, One, One)),       // R32F
    FMT(115, RG32Float, Invalid, 8, 0, 0, 1, 0, 0, 0, 1, 1, SWZ(Red, Green, One, One)),    // G32R32F
    FMT(116, RGBA32Float, Invalid, 16, 0, 0, 1, 0, 1, 0, 1, NOSWZ),                        // A32B32G32R32F
    FMT(FOURCC('D', 'X', 'T', '1'), BC1_RGBA, BC1_RGBA_sRGB, 8, 1, 0, 0, 0, 1, 0, 0, NOSWZ),
    FMT(FOURCC('D', 'X', 'T', '2'), BC2_RGBA, BC2_RGBA_sRGB, 16, 1, 0, 0, 0, 1, 0, 0, NOSWZ),
    FMT(FOURCC('D', 'X', 'T', '3'), BC2_RGBA, BC2_RGBA_sRGB, 16, 1, 0, 0, 0, 1, 0, 0, NOSWZ),
    FMT(FOURCC('D', 'X', 'T', '4'), BC3_RGBA, BC3_RGBA_sRGB, 16, 1, 0, 0, 0, 1, 0, 0, NOSWZ),
    FMT(FOURCC('D', 'X', 'T', '5'), BC3_RGBA, BC3_RGBA_sRGB, 16, 1, 0, 0, 0, 1, 0, 0, NOSWZ),
    // depth formats: 24-bit depth is stored as 32-bit float (Apple GPUs have no 24-bit depth format)
    FMT(FMT_D16_LOCKABLE, Depth16Unorm, Invalid, 2, 0, 1, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D32, Depth32Float, Invalid, 4, 0, 1, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D15S1, Depth32Float_Stencil8, Invalid, 4, 0, 2, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D24S8, Depth32Float_Stencil8, Invalid, 4, 0, 2, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D24X8, Depth32Float, Invalid, 4, 0, 1, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D24X4S4, Depth32Float_Stencil8, Invalid, 4, 0, 2, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D16, Depth16Unorm, Invalid, 2, 0, 1, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D32F_LOCKABLE, Depth32Float, Invalid, 4, 0, 1, 0, 0, 0, 0, 0, NOSWZ),
    FMT(FMT_D24FS8, Depth32Float_Stencil8, Invalid, 4, 0, 2, 0, 0, 0, 0, 0, NOSWZ),
};
static const Fmt *fmt_find(uint32_t d3d) {
    for (size_t i = 0; i < sizeof fmt_table / sizeof fmt_table[0]; i++) if (fmt_table[i].d3d == d3d) return &fmt_table[i];
    return NULL;
}
// Storage that differs from the Direct3D format (rt_enh.h). Reduced banding: 32-bit color render targets keep 16 bits
// per channel; a unorm format keeps the [0, 1] range and the clamping of the 8-bit format. Sharp shadows: the shadow
// targets of d3d9_enh_shadow_target (R5G6B5) keep 8 bits per channel. The Direct3D format (Tex.fmt) does not change.
static const Fmt fmt_hp_argb = FMT(21, RGBA16Unorm, Invalid, 8, 0, 0, 1, 1, 1, 0, 0, NOSWZ);
static const Fmt fmt_hp_xrgb = FMT(22, RGBA16Unorm, Invalid, 8, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, Blue, One));
static const Fmt fmt_sh_rgb = FMT(23, BGRA8Unorm, Invalid, 4, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, Blue, One));
// d3d9_enh_scene_target: a back buffer that the CPU cannot lock keeps the HDR range of the scene (RGBA16Float)
static const Fmt fmt_bb_f16_argb = FMT(21, RGBA16Float, Invalid, 8, 0, 0, 1, 1, 1, 0, 0, NOSWZ);
static const Fmt fmt_bb_f16_xrgb = FMT(22, RGBA16Float, Invalid, 8, 0, 0, 1, 1, 0, 0, 0, 1, SWZ(Red, Green, Blue, One));
static struct { int on; uint32_t fmt; } enh_st;       // d3d9_enh_scene_target
void d3d9_enh_scene_target(uint32_t fmt) {
    if (fmt != 113) rt_fatal("[d3d9] d3d9_enh_scene_target: format %u is not supported (only 113, A16B16G16R16F)", fmt);
    enh_st.on = 1; enh_st.fmt = fmt;
}
static struct { uint32_t w, h, fmt, scale; } enh_sh;   // d3d9_enh_shadow_target
void d3d9_enh_shadow_target(uint32_t w, uint32_t h, uint32_t fmt, uint32_t scale) {
    if (!w || !h || fmt != 23 || scale < 2 || scale > 8 || (uint64_t)w * scale > 16384 || (uint64_t)h * scale > 16384)
        rt_fatal("[d3d9] d3d9_enh_shadow_target: bad shadow target %ux%u, format %u, scale %u", w, h, fmt, scale);
    enh_sh.w = w; enh_sh.h = h; enh_sh.fmt = fmt; enh_sh.scale = scale;
}
// bytes per row and rows of a w x h image (block formats: rows of 4x4 blocks)
static uint32_t fmt_pitch(const Fmt *f, uint32_t w) { return f->block ? ((w + 3) / 4) * f->bpp : w * f->bpp; }
static uint32_t fmt_rows(const Fmt *f, uint32_t h) { return f->block ? (h + 3) / 4 : h; }
static uint32_t mip(uint32_t v, uint32_t l) { v >>= l; return v ? v : 1; }

// ---------------- device structures ----------------
typedef struct { pthread_mutex_t mu; pthread_cond_t cv; uint64_t done; } Sync;
typedef struct { uint64_t serial; int kind; uint32_t a, b; void *ref; } Deferred;   // see process_deferred
// guest-memory storage of a vertex or index buffer: a block of a slab (cls >= 0) or its own region (cls < 0)
typedef struct { uint32_t g, size; int cls; uint32_t slab; void *buf; uint32_t off; } Store;
#define NCLS 9                     // slab block sizes 256 B .. 64 KiB
#define SLAB_SIZE (4u << 20)
typedef struct { void *buf; uint8_t *p; uint32_t used; uint64_t serial; } Chunk;
#define CHUNK_SIZE (4u << 20)
#define RING_SOFT_CAP 64u          // chunks kept before waiting for the GPU to free one
#define VIS_SLOTS 4096u

typedef struct Tex Tex;
typedef struct Surf {
    Obj o;
    Tex *tex;                      // the texture holding the pixels (standalone surfaces own theirs)
    uint32_t face, level, w, h, d; // d > 1 or volume: a level of a volume texture
    int volume;
    int locked; uint32_t lflags, lmem, lpitch, lslice, lx, ly, lz, lw, lh, ld;
    struct Swap *swap;             // back buffers: the swap chain (GetContainer)
} Surf;
struct Tex {
    Obj o;
    uint32_t fmt, usage, pool, w, h, d, levels, mtl_levels, faces, ms, msq;
    uint32_t sn, sd;               // Metal pixels per Direct3D pixel in x and y: sn / sd (1 / 1; the d3d9_enh_shadow_target
                                   // scale / 1; or the MetalFX render size of rt_enh.h aa, RT_ENH_AA_SCALE_NUM / _DEN)
    struct Device *up_d;           // MetalFX upscaling: the device whose list up_next / up_prev holds this texture (NULL:
    struct Tex *up_next, *up_prev; // the texture is not of the back buffer size, its scale does not change)
    int cube, volume, lockable, discard;
    const Fmt *f;                  // the storage format (fmt_find(fmt), or an rt_enh.h storage format)
    id<MTLTexture> mtl;            // storage (multisampled for MSAA surfaces)
    id<MTLTexture> resolve;        // MSAA surfaces: the resolved image
    id<MTLTexture> view;           // sampling view with the D3D9 channel mapping (lazily)
    id<MTLTexture> srgb;           // sRGB sampling view (lazily)
    id<MTLTexture> rtsrgb;         // sRGB render target view (lazily)
    uint32_t *sys;                 // SYSTEMMEM / SCRATCH: guest storage of each subresource (face * levels + level)
    uint8_t *init;                 // GPU storage: subresource written at least once
    Surf **subs;                   // surface / volume objects of the subresources (lazily)
    uint64_t last_use, last_write;
    uint32_t lod, filter;
    int mips_dirty, nlocked;
};
typedef struct VB {
    Obj o;
    uint32_t len, usage, fmt, pool, fvf;
    Store st;
    uint64_t last_use;
    int nlocked;
    uint64_t rt_gen;               // ray-traced ambient occlusion: the contents version of the buffer (0: none yet; a lock
                                   // that can write sets 0, the next capture gives a new number)
} VB;
typedef struct Decl {
    Obj o;
    uint32_t n;                    // elements without the end marker
    struct { uint16_t stream, offset; uint8_t type, method, usage, index; } el[64];
    uint32_t fvf;
} Decl;
@interface D3D9Fn : NSObject {
@public
    id<MTLFunction> fn;            // nil: the compilation failed (logged once)
    uint64_t fid;
    uint32_t samplers;
    uint8_t stype[16];
    dispatch_semaphore_t pending;  // non-nil: the compilation runs; fn_wait waits for it (render thread only)
    const char *what;              // the kind of shader and its hash (the verbose log of fn_wait)
    uint32_t hash;
    uint64_t sl_id;                // the identifier of its shader list entry (sl_rec_id; 0: no entry)
}
@end
@implementation D3D9Fn
@end
// a pipeline state that Metal creates in the background (pso_get with wait 0); Device.pso_cache holds it until pso_get
// finds it complete and replaces it with the pipeline state (or NSNull)
@interface D3D9PSOPend : NSObject {
@public
    dispatch_semaphore_t done;     // signaled when Metal has completed the creation; publishes p and err
    id<MTLRenderPipelineState> p;  // nil: not created (err)
    NSString *err;
    uint64_t vsl, psl;             // the shader list entries of the two stages (sl_add_pso when the state is created)
}
@end
@implementation D3D9PSOPend
@end
// fn: [flat << 1 | sprite]; rtl: the entry with ray-traced light shadows (ps_entry, Shader.enh_rtl; not flat, no sprite);
// rfl: the entry that records the material reflection (ps_entry, Shader.enh_cube; not flat, no sprite)
typedef struct PVar { ShaderVariant key; ShaderInfo info; int ok; D3D9Fn *fn[4], *rtl, *rfl; } PVar;
#define MAX_PVAR 64
typedef struct Shader {
    Obj o;
    int ps;
    uint32_t *tok, ntok;
    ShaderInfo info;               // translation without a variant (vertex shaders, shader model 2-3 pixel shaders)
    NSMutableDictionary *fns;      // vertex shaders: input layout -> D3D9Fn
    uint8_t memo_cls[16]; uint16_t memo_present; uint8_t memo_points;   // vertex shaders: the last vs_fn lookup
    __unsafe_unretained D3D9Fn *memo_vf;   // an entry of fns (nil: no memo; cleared when fns is cleared)
    PVar *var; uint32_t nvar;      // pixel shaders: per variant
    // d3d9_enh_scene_target (rt_enh.h), from the constant table of the shader; -1 = no such constant
    int enh_post;                  // pixel shader: 1 the UberPostProcess shader of UE3, 2 a post-processing shader of
                                   // Singularity (HUD overlay); post_msl replaces or changes its code
    int enh_bloomscale;            // pixel shader: the register of "BloomScale"
    int enh_lightcolor;            // pixel shader: the register of "LightColor"
    int enh_lightdir;              // vertex shader: the register of "LightDirection" (directional lights only)
    int enh_l2w;                   // vertex shader: the first of the 4 registers of "LocalToWorld" (ray-traced ambient
                                   // occlusion: the world transform of the mesh, row-vector matrix)
    int enh_bones;                 // vertex shader: the first register of "BoneMatrices" (GPU skinning: 3 registers for each
                                   // bone, the columns of its 4x3 matrix), -1: none
    int enh_vel;                   // pixel shader: the register of "IndividualVelocityScale" (UE3 velocity pass)
    int enh_light;                 // pixel shader: 1 a light pass of UE3 (dynamic light or modulated shadow)
    int enh_fog;                   // pixel shader: 1 the height fog pass of UE3
    int enh_video;                 // pixel shader: 1 a Bink movie shader of UE3 (FBinkYCrCb...PixelShader); video_msl
                                   // changes its output for HDR output
    int enh_esm;                   // pixel shader: 1 the modulated shadow projection of UE3 with an exponential shadow map
                                   // and a point light (TModShadowProjectionPixelShader, F4SampleESM); esm_msl gives it
                                   // soft shadows
    uint16_t enh_bicubic;          // pixel shader: the samplers of the baked lighting of UE3 ("LightMapTextures",
                                   // "ShadowTexture"): always bicubic filtering (with rt_enh)
    // ray-traced light shadows (rt_enh.h contact 2): a light pass of a point or spot light of UE3 (TLightPixelShader:
    // "LightAttenuationTexture" and "LightColorAndFalloffExponent"), and the constants of its vertex shader
    int enh_rtl;                   // pixel shader: 1 such a light pass (shader model 3)
    int enh_rtl_shadow;            // pixel shader: the sampler of "ShadowTexture" (the baked shadow of the light), -1: none
    int enh_lightpos;              // vertex shader: the register of "LightPositionAndInvRadius" (world position, 1 / radius)
    int enh_campos;                // vertex shader: the register of "CameraPosition"
    int enh_vpm;                   // vertex shader: the first of the 4 registers of "ViewProjectionMatrix" (row-vector matrix)
    // material reflections (rt_enh.h ssr): a base pass of a UE3 material that samples a cube map ("TextureCube_0", the
    // reflection of the material; not a light pass, no scene color)
    int enh_cube;                  // pixel shader: the sampler of "TextureCube_0" (shader model 3), -1: none
} Shader;
typedef struct Query {
    Obj o;
    uint32_t type;
    int issued;
    uint64_t serial;
    uint32_t *slots; uint32_t nslots, capslots;   // occlusion: visibility result slots not yet counted
    uint64_t acc;                                 // occlusion: samples counted from released slots
    int active;
} Query;
typedef struct Swap {
    Obj o;
    uint32_t pp[14];
    uint32_t hwnd;
    CAMetalLayer *layer;
    Surf *bb;
    id<MTLTexture> front;          // the last presented image (GetFrontBufferData)
    uint16_t ramp[768];
    int implicit;
    int edr;                       // the layer was switched to EDR output (rt_enh.h hdr)
} Swap;

typedef struct { uint32_t idx; uint32_t data[26]; uint8_t enabled; } Light;
typedef struct State {
    uint32_t rs[256];
    uint32_t tss[8][33];
    uint32_t samp[20][14];
    Obj *tex[20];
    Shader *vs, *ps;
    Decl *decl;
    uint32_t fvf;
    struct { VB *vb; uint32_t off, stride, freq; } stream[16];
    VB *ib;
    float vsf[256][4]; int32_t vsi[16][4]; uint32_t vsb[16];
    float psf[224][4]; int32_t psi[16][4]; uint32_t psb[16];
    float xf[512][16];
    uint32_t vp[6];
    int32_t scissor[4];
    float material[17];
    float clip[8][4];
    Light *lights; uint32_t nlights, caplights;
    uint32_t active[8]; uint32_t nactive;
    float npatch;
    uint32_t clipstatus[2];
    uint32_t cur_palette;
    int swvp;
} State;
// what a state block holds
typedef struct {
    uint64_t rs[4], tss[8], vsf[4], psf[4], xf[8];
    uint32_t samp[20], tex, streams, freq;
    uint16_t vsi, vsb, psi, psb;
    uint8_t vs, ps, decl, ib, vp, scissor, material, clip, npatch;
    uint8_t lights_all;
    uint32_t *light_idx; uint32_t nlight_idx, caplight_idx;
} Mask;
typedef struct SB { Obj o; uint32_t type; State st; Mask mk; } SB;

// the cache keys of pipeline and depth-stencil states (pso_get, dss_get)
typedef struct {
    struct { uint8_t fmt, buf; uint16_t off; } attr[16];
    struct { uint32_t stride; uint8_t step; uint8_t pad; uint16_t rate; } lay[17];
} VLayout;
typedef struct {
    uint64_t vid, pid;
    VLayout vl;
    struct { uint16_t fmt; uint8_t mask, en, sb, db, op, sba, dba, opa; } c[4];
    uint16_t dfmt, sfmt;
    uint8_t samples;
} PSOKey;
#define PSO_MEMO 256
#define SAMP_MEMO 64
typedef struct { uint8_t zf, zw, sen, pad; uint8_t f[4], b[4]; uint8_t rmask, wmask; } DSSKey;
struct Device {
    Obj o;
    Obj *d3d;
    uint32_t adapter, devtype, focus, behavior;
    id<MTLDevice> mtl;
    M4Queue *queue;
    M4Cmd *cmd;
    M4Render *enc;
    M4Compute *blit;
    Sync *sy;
    uint64_t serial, submitted;
    Deferred *defq; uint32_t ndef, capdef;
    struct { uint32_t g; void *buf; } *slabs; uint32_t nslabs, capslabs;
    uint64_t *freel[NCLS]; uint32_t nfree[NCLS], capfree[NCLS];
    Chunk *chunks; uint32_t nchunks, capchunks; int curchunk;
    NSMutableDictionary *pso_cache, *dss_cache, *samp_cache, *ff_fns, *util;
    uint64_t next_fid;
    id<MTLLibrary> util_lib;
    id<MTLTexture> dummy[5];       // unbound samplers read (0, 0, 0, 1): [2] 2D, [3] cube, [4] 3D
    id<MTLTexture> white;          // a 2D texture that reads (1, 1, 1, 1): ray-traced light shadows in place of ShadowTexture
    id<MTLTexture> white_cube;     // a cube map that reads (1, 1, 1, 1): the material reflection (ps_entry rfl_k1)
    // the material reflection (ps_entry rfl): the depth, the weight and the game's reflection of the nearest fragment of
    // each pixel with a material cube map, at the size of the scene depth buffer; rfl_z reads 1 where no such fragment
    // came since its last clear (rfl_clear)
    id<MTLTexture> rfl_z, rfl_w, rfl_g;
    uint32_t rfl_frame;            // the last frame with a draw that wrote them
    int rfl_dirty;                 // 1: rfl_z has writes since its last clear
    int rfl_logged;
    id<MTLBuffer> vis; uint64_t vis_serial[VIS_SLOTS]; uint32_t vis_next; struct Query *vis_owner[VIS_SLOTS];
    Swap *swap;
    Surf *rt[4], *ds;
    struct { int active; uint32_t flags; float color[4]; float z; uint32_t stencil; } pend;
    uint32_t pass_w, pass_h, pass_ms;
    State st;
    SB *rec;
    int in_scene;
    struct { uint32_t fvf; Decl *decl; } *fvfd; uint32_t nfvfd, capfvfd;
    Query *occl;
    uint32_t frame; uint64_t frame_serial[3];
    uint64_t stat_draws, stat_skipped;   // RT_VERBOSE frame statistics: draws issued / not drawn since the last report
    // RT_VERBOSE timing: shader compiles and pipeline creations since the last report, in this frame, frame times
    uint64_t stat_cc, stat_cc_ns, stat_cc_max, stat_pso, stat_pso_ns, stat_pso_max, stat_long, stat_frame_max;
    uint64_t fr_cc_ns, fr_pso_ns, fr_cc, fr_pso, last_present_ns;
    uint64_t fr_gpu_ns, fr_dr_ns;   // in this frame: the waits for the GPU (wait_serial) and for drawables (nextDrawable)
    // per-encoder state
    __unsafe_unretained id<MTLRenderPipelineState> cur_pso;
    __unsafe_unretained id<MTLDepthStencilState> cur_dss;
    // the fixed-function state of the current encoder that prepare sets (enc_ok 0: not set in this encoder yet)
    int enc_ok; uint32_t enc_cull, enc_fill, enc_sref, enc_bias, enc_blend;
    // the bindings of the current encoder that prepare set (valid while enc_ok is 1): a binding that is the same as the
    // last one is not sent to Metal again. The encoder keeps a reference to each object that it has bound, so the
    // address of a bound object cannot be used by another object while the encoder is open.
    __unsafe_unretained id enc_vbuf[17], enc_fbuf0, enc_ftex[16], enc_fsmp[16], enc_vtex[4], enc_vsmp[4];
    __unsafe_unretained id enc_rtl;   // the TLAS whose BLAS this encoder made resident (ray-traced light shadows)
    int enc_rfl;                   // 1: this encoder has the textures of the material reflection (rfl_bind)
    NSUInteger enc_voff[17], enc_foff0;
    MTLViewport enc_vp; MTLScissorRect enc_sc;
    // the last lookup of pso_get, dss_get and samp_get (the same state draw after draw: no key object, no hashing)
    PSOKey memo_pk; id memo_pso;   // memo_pso: the pipeline state or NSNull (not created); nil: no memo
    DSSKey memo_dk; id<MTLDepthStencilState> memo_dss;
    uint64_t memo_sk[20]; id<MTLSamplerState> memo_samp[20];
    // more earlier lookups of pso_get and samp_get, by a hash of the key (PSO_MEMO and SAMP_MEMO entries): a draw that
    // changes between a few pipeline or sampler states does not make a key object and a dictionary lookup
    PSOKey memo_pks[PSO_MEMO]; id memo_psos[PSO_MEMO];
    uint64_t memo_sks[SAMP_MEMO]; id<MTLSamplerState> memo_samps[SAMP_MEMO];
    // constant uploads (reused while nothing changed in the same command buffer)
    int vsc_dirty, psc_dirty, ffc_dirty;
    struct { void *buf; uint32_t off; uint64_t serial; } vsc_up, psc_up, ffc_up;
    // cursor (SetCursorProperties)
    id<MTLTexture> cursor; int cursor_show, cur_x, cur_y, hot_x, hot_y, cur_w, cur_h, last_mx, last_my;
    // palettes (stored; paletted formats are not offered)
    struct { uint32_t n; uint8_t e[1024]; } *pal; uint32_t npal, cappal;
    uint32_t caps_ms_counts[4]; uint32_t n_ms;
    id<MTLSamplerState> samp_lin, samp_pt;   // utility copies
    Surf *auto_ds;                 // the automatic depth-stencil surface
    uint32_t pp[14];               // creation / last Reset presentation parameters
    // scene enhancements (rt_enh.h): frame numbers are stored as frame + 1, so 0 means "never"
    uint32_t enh_done;             // the frame in which the passes ran
    int rtl_ok;                    // ray-traced light shadows can run (dev_init_metal)
    float rtl_ivp[16];             // prepare: the clip -> world matrix of the light pass of this draw (rtl_want)
    uint32_t enh_scene;            // the frame of the captured scene
    uint32_t enh_light_frame;      // the frame of the captured light
    uint32_t enh_lit_frame;        // d3d9_enh_scene_target: the frame of the last light pass into the scene target
    EnhScene enh_sc;
    id<MTLTexture> enh_color, enh_depth;
    // d3d9_enh_camera_vs: the cameras of this frame's opaque back-buffer draws and their draw counts
    struct { float view[16], proj[16]; uint32_t n; } enh_cam[4];
    uint32_t enh_ncam, enh_cam_frame;
    int enh_cam_logged;
    // HDR output and tone mapping (rt_enh.h): the scene of the back buffer before the UI (tm_note)
    id<MTLTexture> tm_ref;         // a copy of the back buffer at the last change from scene draws to UI draws
    uint32_t tm_scene;             // the frame of the last scene draw into the back buffer
    uint32_t tm_ref_frame;         // the frame of tm_ref
    uint32_t tm_copies;            // the copies into tm_ref in tm_ref_frame
    int tm_ui;                     // the last draw into the back buffer was a UI draw
    struct { float headroom, potential; int peak, paper; } tm_logged;
    // d3d9_enh_scene_target (rt_enh.h); frame numbers are stored as frame + 1
    int making_bb;                 // swap_make_bb is making a back buffer
    uint32_t enh_dl_frame;         // the frame of the directional light in enh_dl
    float enh_dl[3], enh_dl_lum;   // the direction toward the brightest directional light of the frame, its luminance
    uint32_t enh_bloom_frame;      // the frame in which the bloom ran
    uint32_t post_frame;           // the frame in which the replaced post-processing shader drew into the back buffer
    uint32_t video_frame;          // the frame in which a Bink movie shader drew into the back buffer with HDR output
                                   // (video_consts): the back buffer has values above paper white
    // temporal anti-aliasing (rt_enh.h aa, d3d9_enhance.m); frame numbers are stored as frame + 1
    id<MTLTexture> taa_ds;         // the depth buffer of the scene target (draws that test against it get the jitter)
    uint32_t taa_last;             // the frame in which MetalFX ran (the next frame is drawn with the jitter)
    uint32_t taa_mv_frame;         // the frame of the motion vectors (enh_apply)
    uint32_t taa_fore_frame;       // the frame in which the scene depth buffer was cleared after the motion vectors
    float taa_fore_p22, taa_fore_p32;   // the projection of the foreground of taa_fore_pframe (P22, P32 of its camera)
    uint32_t taa_fore_pframe;
    uint32_t taa_cam_frame;        // the frame of taa_m
    float taa_m[16];               // the camera of taa_cam_frame (clip = position * M, row-major)
    uint32_t taa_prev_frame;       // the frame of taa_prev_m (the last frame with MetalFX and a camera)
    uint64_t stat_taa, stat_taa_reset, stat_taa_still;   // RT_VERBOSE: MetalFX frames, history resets, frames with motion 0
    float taa_prev_m[16];
    // the camera movement of Unreal Engine 3 (cam_shift): its scene camera (taa_m) has no translation, the
    // LocalToWorld of each object holds the world position of the object minus the camera position. The objects of
    // the scene draws of the frames cs_frame and cs_prev_frame (0: none): rows 0 to 2 and row 3 (the translation) of
    // their LocalToWorld (row-major, 3 values per row).
    uint32_t cs_frame, cs_prev_frame, cs_n, cs_prev_n;
    float cs_cur[CS_MAX][12], cs_prev[CS_MAX][12];
    uint32_t enh_prev_frame;       // the last frame of enh_apply with global illumination or reflections (0: none)
    float enh_prev_m[16];          // the camera of enh_prev_frame (clip = position * M, row-major)
    int taa_jit_up;                // the jitter phase in the uploaded vertex constants (0: no jitter)
    // the last draw that passed prepare (gm_record): its vertex layout, input classes and registers, streams and
    // vertex function
    VLayout last_vl; uint8_t last_cls[16]; uint16_t last_present; uint32_t last_streams;
    __unsafe_unretained D3D9Fn *last_vf;
    int enh_view_draw;             // 1: enh_note_draw counted the last draw as a depth-writing draw of the scene view (sm_record)
    uint32_t enh_depth_w, enh_depth_h;   // the Direct3D size of enh_depth
    id<MTLTexture> taa_vel;        // the velocity buffer of the game in taa_vel_frame (the motion of moving objects)
    uint32_t taa_vel_frame;
    float taa_vel_ivs[2];          // its "IndividualVelocityScale" x, y
    int taa_vel_ok;                // 0: the velocity draws of taa_vel_frame do not agree (target or scale)
    id<MTLTexture> taa_pre_src;    // the scene target copied by taa_pre_draw in taa_pre_frame (reactive mask)
    uint32_t taa_pre_frame, taa_mask_frame, taa_mask_ok;   // the frames of the copy, of the mask pass, of a made mask
    id<MTLTexture> taa_up, taa_up_src;   // MetalFX upscaling in taa_up_frame: the output, and the scene it replaces
    uint32_t taa_up_frame;
    uint32_t pass_sn, pass_sd;     // the storage scale (Tex.sn / Tex.sd) of the color targets of the render pass
    int pass_nods;                 // 1: the render pass has no depth buffer: it is smaller than the color target (upscaling)
    // MetalFX frame generation (rt_enh.h fg); frame numbers are stored as frame + 1
    id<MTLTexture> fg_scene[2];    // the back buffer before the UI draws (fg_copy) of the last two frames
    uint32_t fg_scene_frame[2];
    int fg_cur;                    // the index of this frame's copy in fg_scene
    uint32_t fg_copy_frame;        // the frame of the last copy
    uint32_t fg_enc_frame;         // the last frame with a generated frame
    float fg_cam[4];               // the camera of fg_cam_frame: vertical field of view (degrees), near, far, aspect
    float fg_view[16], fg_proj[16];   // its view and projection matrices (row-major)
    uint64_t stat_vel, stat_mask;  // RT_VERBOSE: MetalFX frames with the motion of moving objects, with a reactive mask
    uint32_t fg_cam_frame;
    float fg_jx, fg_jy;            // the MetalFX jitter of fg_cam_frame
    uint64_t fg_last_ns;           // the time of the last Present
    double fg_interval;            // the smoothed time between frames (seconds)
    int fg_n;                      // the refresh intervals of the generated frame on the screen (fg_frame; 0: not chosen)
    double fg_refresh;             // the refresh interval of the display (seconds; 0: not read yet)
    double fps_next;               // frame rate limit (rt_enh.h fps): the start of the next frame (seconds; 0: none)
    uint64_t stat_fg;              // RT_VERBOSE: generated frames
    // MetalFX upscaling: the render targets and depth buffers of the back buffer size (their storage scale follows
    // rt_enh.h aa), and the aa value of their scale (1: the native size)
    Tex *up_list;
    int up_mode;
    // occlusion queries ended in the command buffer being recorded: the next draw outside a query commits it (q_flush_check)
    int q_flush;
};
// a Direct3D size or coordinate in the storage pixels of t (rounded to the nearest pixel)
static int64_t st_c(const Tex *t, int64_t v) {
    int64_t n = v * (int64_t)t->sn, h = (int64_t)t->sd / 2;
    return n >= 0 ? (n + h) / (int64_t)t->sd : -((-n + h) / (int64_t)t->sd);
}
// MetalFX: the jitter phases of a render size sn / sd of the output size: ceil(8 x (sd / sn)^2) (Apple's recommendation)
static uint32_t taa_phases(const Tex *t) {
    uint64_t n = 8ull * t->sd * t->sd, q = (uint64_t)t->sn * t->sn;
    return (uint32_t)((n + q - 1) / q);
}

// ---------------- submission ----------------
static uint64_t done_serial(Device *d) { return __atomic_load_n(&d->sy->done, __ATOMIC_ACQUIRE); }

static void defer_push(Device *d, Deferred e) {
    if (d->ndef == d->capdef) {
        uint32_t cap = d->capdef ? d->capdef * 2 : 256;
        Deferred *q = realloc(d->defq, cap * sizeof *q);
        if (!q) rt_fatal("[d3d9] out of memory for deferred releases");
        d->defq = q; d->capdef = cap;
    }
    d->defq[d->ndef++] = e;
}
static void slab_block_free(Device *d, uint32_t g, int cls, uint32_t slab) {
    if (d->nfree[cls] == d->capfree[cls]) {
        uint32_t cap = d->capfree[cls] ? d->capfree[cls] * 2 : 64;
        uint64_t *q = realloc(d->freel[cls], cap * sizeof *q);
        if (!q) rt_fatal("[d3d9] out of memory for buffer storage");
        d->freel[cls] = q; d->capfree[cls] = cap;
    }
    d->freel[cls][d->nfree[cls]++] = ((uint64_t)slab << 32) | g;
}
// releases whose command buffers completed: kind 0 slab block (a guest, b class << 24 | slab), kind 1 region
// (a guest, ref the CF-retained MTLBuffer)
static void process_deferred(Device *d) {
    uint64_t done = done_serial(d);
    uint32_t k = 0;
    for (uint32_t i = 0; i < d->ndef; i++) {
        Deferred *e = &d->defq[i];
        if (e->serial > done) { d->defq[k++] = *e; continue; }
        if (e->kind == 0) slab_block_free(d, e->a, (int)(e->b >> 24), e->b & 0xFFFFFF);
        else { CFRelease(e->ref); gvm_free(e->a); }
    }
    d->ndef = k;
}
static void ensure_cmd(Device *d) {
    if (d->cmd) return;
    process_deferred(d);
    d->cmd = [d->queue commandBuffer];
    if (!d->cmd) rt_fatal("[d3d9] Metal did not create a command buffer");
    d->serial = d->submitted + 1;
}
static uint64_t cur_serial(Device *d) { ensure_cmd(d); return d->serial; }
static void begin_pass_flush_clear(Device *d);
static void end_pass(Device *d) {
    if (d->enc) { [d->enc endEncoding]; d->enc = nil; }
}
static void end_encoders(Device *d) {
    end_pass(d);
    if (d->blit) { [d->blit endEncoding]; d->blit = nil; }
}
// SING_GPU_TIMING=1: as means per frame of every 600 frames in the log, the time in which the GPU ran at least one
// command buffer (the union of the start-to-end intervals on the GPU of all command buffers: command buffers can run
// at the same time), and the GPU times of the ray tracing builds and of the scene passes of the enhancements
// (enh_apply), which then have their own command buffers.
#define GPT_MAXIV 32768            // command buffer intervals of a report (more are not counted, and the report says so)
static struct {
    int on;
    _Atomic uint64_t rta_ns, enh_ns;
    _Atomic uint32_t rta_n, enh_n;
    uint32_t frames;
    pthread_mutex_t mu;            // iv, niv, lost
    double (*iv)[2];
    uint32_t niv, lost;
} gpt = {.mu = PTHREAD_MUTEX_INITIALIZER};
static uint64_t gpu_ns(M4Cmd *cb) {
    double t = cb.GPUEndTime - cb.GPUStartTime;
    return t > 0.0 && t < 10.0 ? (uint64_t)(t * 1e9) : 0;
}
static void gpt_interval(M4Cmd *cb) {
    double a = cb.GPUStartTime, b = cb.GPUEndTime;
    if (!(b > a) || b - a > 10.0) return;
    pthread_mutex_lock(&gpt.mu);
    if (gpt.niv < GPT_MAXIV) { gpt.iv[gpt.niv][0] = a; gpt.iv[gpt.niv][1] = b; gpt.niv++; } else gpt.lost++;
    pthread_mutex_unlock(&gpt.mu);
}
static int gpt_cmp(const void *x, const void *y) {
    double a = ((const double *)x)[0], b = ((const double *)y)[0];
    return a < b ? -1 : a > b;
}
// the length of the union of the intervals of the report (seconds); clears them
static double gpt_busy(uint32_t *lost) {
    pthread_mutex_lock(&gpt.mu);
    qsort(gpt.iv, gpt.niv, sizeof gpt.iv[0], gpt_cmp);
    double sum = 0.0, a = 0.0, b = 0.0;
    for (uint32_t i = 0; i < gpt.niv; i++) {
        if (i == 0 || gpt.iv[i][0] > b) { sum += b - a; a = gpt.iv[i][0]; b = gpt.iv[i][1]; }
        else if (gpt.iv[i][1] > b) b = gpt.iv[i][1];
    }
    sum += b - a;
    *lost = gpt.lost;
    gpt.niv = gpt.lost = 0;
    pthread_mutex_unlock(&gpt.mu);
    return sum;
}
static void commit(Device *d) {
    if (d->pend.active) begin_pass_flush_clear(d);
    if (!d->cmd) return;
    end_encoders(d);
    uint64_t s = d->serial;
    Sync *sy = d->sy;
    int timing = gpt.on;
    [d->cmd addCompletedHandler:^(M4Cmd *cb) {
        if (cb.status == MTLCommandBufferStatusError)
            rt_graphics_error("The graphics processor could not draw a part of the picture. If you see this message again, select "
                              "lower values on the Enhancements page.", "[d3d9] GPU command buffer %llu failed: %s",
                              (unsigned long long)s, cb.error ? cb.error.localizedDescription.UTF8String : "no error text");
        else if (timing) gpt_interval(cb);
        pthread_mutex_lock(&sy->mu);
        if (s > sy->done) __atomic_store_n(&sy->done, s, __ATOMIC_RELEASE);
        pthread_cond_broadcast(&sy->cv);
        pthread_mutex_unlock(&sy->mu);
    }];
    [d->cmd commit];
    d->cmd = nil;
    d->submitted = s;
    d->q_flush = 0;
}
// SING_GPU_TIMING: commit the command buffer of a timed part (its GPU time into *acc) and start the next one
static void gpt_commit(Device *d, _Atomic uint64_t *acc, _Atomic uint32_t *n) {
    if (d->pend.active) begin_pass_flush_clear(d);
    if (d->cmd) {
        end_encoders(d);
        [d->cmd addCompletedHandler:^(M4Cmd *cb) {
            if (cb.status != MTLCommandBufferStatusError) { atomic_fetch_add(acc, gpu_ns(cb)); if (n) atomic_fetch_add(n, 1u); }
        }];
    }
    commit(d);
    ensure_cmd(d);
}
// wait until the GPU completed command buffer `s` (committing it first when it is the one being recorded)
static void wait_serial(Device *d, uint64_t s) {
    if (!s) return;
    if (d->cmd && s >= d->serial) commit(d);
    pthread_mutex_lock(&d->sy->mu);
    if (d->sy->done < s) {
        uint64_t t0 = now_ns();
        while (d->sy->done < s) pthread_cond_wait(&d->sy->cv, &d->sy->mu);
        d->fr_gpu_ns += now_ns() - t0;
    }
    pthread_mutex_unlock(&d->sy->mu);
}
static M4Compute *get_blit(Device *d) {
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_pass(d);
    if (!d->blit) d->blit = [d->cmd blitCommandEncoder];
    return d->blit;
}

// ---------------- guest-memory buffer storage ----------------
static int store_alloc(Device *d, uint32_t size, Store *out) {
    memset(out, 0, sizeof *out);
    if (!size) size = 1;
    if (size <= (256u << (NCLS - 1))) {
        int cls = 0;
        while ((256u << cls) < size) cls++;
        uint32_t bs = 256u << cls;
        if (!d->nfree[cls]) {
            uint32_t g = gvm_alloc(0, SLAB_SIZE, 1, 4);
            if (!g) return 0;
            id<MTLBuffer> b = [d->mtl newBufferWithBytesNoCopy:G2H(g) length:SLAB_SIZE options:MTLResourceStorageModeShared deallocator:nil];
            if (!b) { gvm_free(g); return 0; }
            if (d->nslabs == d->capslabs) {
                uint32_t cap = d->capslabs ? d->capslabs * 2 : 16;
                void *q = realloc(d->slabs, cap * sizeof *d->slabs);
                if (!q) { gvm_free(g); return 0; }
                d->slabs = q; d->capslabs = cap;
            }
            d->slabs[d->nslabs].g = g; d->slabs[d->nslabs].buf = (void *)CFBridgingRetain(b);
            for (uint32_t o = SLAB_SIZE; o >= bs; o -= bs) slab_block_free(d, g + o - bs, cls, d->nslabs);
            d->nslabs++;
        }
        uint64_t e = d->freel[cls][--d->nfree[cls]];
        out->g = (uint32_t)e; out->slab = (uint32_t)(e >> 32); out->cls = cls; out->size = size;
        out->buf = d->slabs[out->slab].buf; out->off = out->g - d->slabs[out->slab].g;
        return 1;
    }
    uint32_t rs = (uint32_t)(((uint64_t)size + 0xFFFF) & ~0xFFFFull);
    if (rs < size) return 0;
    uint32_t g = gvm_alloc(0, rs, 1, 4);
    if (!g) return 0;
    id<MTLBuffer> b = [d->mtl newBufferWithBytesNoCopy:G2H(g) length:rs options:MTLResourceStorageModeShared deallocator:nil];
    if (!b) { gvm_free(g); return 0; }
    out->g = g; out->size = size; out->cls = -1; out->buf = (void *)CFBridgingRetain(b); out->off = 0;
    return 1;
}
// release storage once the GPU finished command buffer `serial`
static void store_free(Device *d, Store *s, uint64_t serial) {
    if (!s->g) return;
    Deferred e = {serial, s->cls >= 0 ? 0 : 1, s->g, s->cls >= 0 ? ((uint32_t)s->cls << 24 | s->slab) : 0, s->cls >= 0 ? NULL : s->buf};
    if (serial > done_serial(d)) defer_push(d, e);
    else if (e.kind == 0) slab_block_free(d, e.a, s->cls, s->slab);
    else { CFRelease(e.ref); gvm_free(e.a); }
    memset(s, 0, sizeof *s);
}

// ---------------- per-draw data ring ----------------
// `size` bytes for the command buffer being recorded; returns the CPU pointer, the buffer and the offset
static void *ring_alloc(Device *d, uint32_t size, __unsafe_unretained id<MTLBuffer> *buf, uint32_t *off) {
    uint64_t s = cur_serial(d);
    size = (size + 255u) & ~255u;
    if (size > CHUNK_SIZE) {
        // larger than a chunk: its own buffer, kept alive by the command buffer that uses it
        id<MTLBuffer> b = [d->mtl newBufferWithLength:size options:MTLResourceStorageModeShared];
        if (!b) rt_fatal("[d3d9] out of GPU memory (%u bytes)", size);
        CFAutorelease(CFBridgingRetain(b));
        *buf = b; *off = 0;
        return b.contents;
    }
    Chunk *c = d->curchunk >= 0 ? &d->chunks[d->curchunk] : NULL;
    if (!c || c->used + size > CHUNK_SIZE) {
        uint64_t done = done_serial(d);
        int pick = -1;
        uint64_t oldest = UINT64_MAX; int oldest_i = -1;
        for (uint32_t i = 0; i < d->nchunks; i++) {
            if ((int)i == d->curchunk) continue;
            if (d->chunks[i].serial <= done) { pick = (int)i; break; }
            if (d->chunks[i].serial < oldest) { oldest = d->chunks[i].serial; oldest_i = (int)i; }
        }
        if (pick < 0 && d->nchunks >= RING_SOFT_CAP && oldest_i >= 0 && oldest < s) {
            wait_serial(d, oldest);   // submitted earlier: waiting does not end the command buffer being recorded
            pick = oldest_i;
        }
        if (pick < 0) {
            if (d->nchunks == d->capchunks) {
                uint32_t cap = d->capchunks ? d->capchunks * 2 : 8;
                Chunk *q = realloc(d->chunks, cap * sizeof *q);
                if (!q) rt_fatal("[d3d9] out of memory for the draw data ring");
                d->chunks = q; d->capchunks = cap;
            }
            id<MTLBuffer> b = [d->mtl newBufferWithLength:CHUNK_SIZE options:MTLResourceStorageModeShared];
            if (!b) rt_fatal("[d3d9] out of GPU memory for the draw data ring");
            d->chunks[d->nchunks] = (Chunk){(void *)CFBridgingRetain(b), b.contents, 0, 0};
            pick = (int)d->nchunks++;
        }
        d->curchunk = pick;
        c = &d->chunks[pick];
        c->used = 0;
    }
    c->serial = s;
    *buf = (__bridge id<MTLBuffer>)c->buf;
    *off = c->used;
    c->used += size;
    return c->p + *off;
}
// ---------------- textures and surfaces ----------------
static ComClass c_d3d9, c_device, c_texture, c_cube, c_voltex, c_volume, c_surface, c_vb, c_ib, c_decl, c_vs, c_ps,
                c_query, c_sb, c_swap;
typedef struct { int locked; uint32_t flags, mem, pitch, slice, x, y, z, w, h, d; } LockSt;
static LockSt *tex_locks(Tex *t);

static int fmt_filterable(Device *d, const Fmt *f) {
    if (f->kind) return 0;
    if (f->f32) return d->mtl.supports32BitFloatFiltering;
    return 1;
}
static uint32_t full_levels(uint32_t w, uint32_t h, uint32_t dd) {
    uint32_t m = w > h ? w : h; if (dd > m) m = dd;
    uint32_t n = 1; while (m > 1) { m >>= 1; n++; }
    return n;
}
static void up_unlink(Tex *t);
static void tex_free_storage(Tex *t) {
    up_unlink(t);
    uint32_t n = t->faces * t->levels;
    if (t->subs) for (uint32_t i = 0; i < n; i++) if (t->subs[i]) {
        Surf *sub = t->subs[i];
        while (sub->o.pd) { PrivData *nx = sub->o.pd->next; pd_free(sub->o.pd); sub->o.pd = nx; }
        if (sub->o.com.guest) com_unwrap_free(&sub->o.com);
        free(sub);
    }
    LockSt *L = tex_locks(t);
    if (L) for (uint32_t i = 0; i < n; i++) if (L[i].locked && L[i].mem && !t->sys) gfree(L[i].mem);
    if (t->sys) for (uint32_t i = 0; i < n; i++) gfree(t->sys[i]);
    free(t->sys); free(t->init); free(t->subs); free(L);
    t->mtl = nil; t->resolve = nil; t->view = nil; t->srgb = nil; t->rtsrgb = nil;
}
// lock state per subresource lives right after the subresource arrays (allocated with them)
typedef struct { Tex t; LockSt *locks; } TexL;
// MetalFX upscaling: the storage scale of rt_enh.h aa value `mode` (1 / 1 for the native size)
static void up_scale(int mode, uint32_t *sn, uint32_t *sd) {
    static const uint32_t num[RT_ENH_AA_MODES] = RT_ENH_AA_SCALE_NUM, den[RT_ENH_AA_MODES] = RT_ENH_AA_SCALE_DEN;
    if (mode >= 2 && mode < RT_ENH_AA_MODES) { *sn = num[mode]; *sd = den[mode]; } else { *sn = 1; *sd = 1; }
}
static void up_unlink(Tex *t) {
    Device *d = t->up_d;
    if (!d) return;
    if (t->up_prev) t->up_prev->up_next = t->up_next; else d->up_list = t->up_next;
    if (t->up_next) t->up_next->up_prev = t->up_prev;
    t->up_d = NULL; t->up_next = t->up_prev = NULL;
}
static LockSt *tex_locks(Tex *t) { return ((TexL *)t)->locks; }

// a texture (or the storage of a standalone surface); not yet a COM object
static Tex *tex_new(Device *d, uint32_t w, uint32_t h, uint32_t dd, uint32_t levels, uint32_t usage, uint32_t fmt,
                    uint32_t pool, int cube, int volume, uint32_t ms, uint32_t msq, int standalone, int lockable, uint32_t *err) {
    *err = D3DERR_INVALIDCALL;
    const Fmt *f = fmt_find(fmt);
    if (!f) { rt_log("[d3d9] format 0x%x is not supported", fmt); return NULL; }
    if (!w || !h || !dd || w > 16384 || h > 16384 || dd > 2048) return NULL;
    if ((usage & (USAGE_RENDERTARGET | USAGE_DEPTHSTENCIL)) && pool != POOL_DEFAULT) return NULL;
    if ((usage & USAGE_DYNAMIC) && pool == POOL_MANAGED) return NULL;
    if ((usage & USAGE_RENDERTARGET) && !f->rt) return NULL;
    if ((usage & USAGE_DEPTHSTENCIL) && !f->kind) return NULL;
    if (f->kind && !(usage & USAGE_DEPTHSTENCIL)) return NULL;   // depth formats are depth-stencil surfaces only
    if (f->kind && (!standalone || cube || volume)) return NULL;
    if (volume && (f->block || f->kind)) return NULL;
    uint32_t maxl = full_levels(w, h, volume ? dd : 1);
    if (!levels) levels = maxl;
    if (levels > maxl) return NULL;
    uint32_t mtl_levels = levels;
    if (usage & USAGE_AUTOGENMIPMAP) {
        if (f->rt && fmt_filterable(d, f) && !volume && pool != POOL_SYSTEMMEM && pool != POOL_SCRATCH) { levels = 1; mtl_levels = maxl; }
        else { rt_log("[d3d9] no automatic mipmaps for format 0x%x", fmt); usage &= ~(uint32_t)USAGE_AUTOGENMIPMAP; }
    }
    TexL *tl = calloc(1, sizeof *tl);
    if (!tl) { *err = E_OUTOFMEMORY_; return NULL; }
    Tex *t = &tl->t;
    t->fmt = fmt; t->usage = usage; t->pool = pool; t->w = w; t->h = h; t->d = volume ? dd : 1; t->levels = levels;
    t->mtl_levels = mtl_levels; t->faces = cube ? 6 : 1; t->cube = cube; t->volume = volume; t->f = f;
    t->ms = ms > 1 ? ms : 1; t->msq = msq; t->filter = 2;   // D3DTEXF_LINEAR
    t->sn = t->sd = 1;
    // rt_enh.h storage of render targets. The back buffer of d3d9_enh_scene_target also when it is lockable: a lock
    // reads and writes through a copy in the Direct3D format (tex_read, tex_upload). Other render targets only when
    // the CPU never reads or writes them directly (not lockable).
    if (rt_enh && pool == POOL_DEFAULT && (usage & USAGE_RENDERTARGET) && !volume && enh_st.on && d->making_bb && (fmt == 21 || fmt == 22)) {
        f = fmt == 21 ? &fmt_bb_f16_argb : &fmt_bb_f16_xrgb;
        if (rt_verbose) rt_log("[d3d9] back buffer %ux%u (format %u%s) stored as RGBA16Float for the HDR range of the scene", w, h, fmt,
                               lockable ? ", lockable" : "");
    } else if (rt_enh && pool == POOL_DEFAULT && (usage & USAGE_RENDERTARGET) && !lockable && !volume) {
        if (rt_enh->shadows == 1 && enh_sh.w && w == enh_sh.w && h == enh_sh.h && fmt == enh_sh.fmt && !cube && t->ms == 1 && levels == 1) {
            f = &fmt_sh_rgb; t->sn = enh_sh.scale;
            if (rt_verbose) rt_log("[d3d9] shadow target %ux%u (format %u) stored at %ux%u, 8 bits per channel", w, h, fmt, w * t->sn, h * t->sn);
        } else if (rt_enh->banding == 1 && (fmt == 21 || fmt == 22)) {
            f = fmt == 21 ? &fmt_hp_argb : &fmt_hp_xrgb;
            if (rt_verbose) rt_log("[d3d9] render target %ux%u (format %u) stored with 16 bits per channel", w, h, fmt);
        }
    }
    // MetalFX or MTSR upscaling (rt_enh.h aa 2..4, 6..8): the render targets and depth buffers of the back buffer size are stored at
    // the render size. The back buffer keeps its size (MetalFX writes the output size; the UI draws at the output size).
    // A change of aa changes the storage of these textures at the end of the frame (up_apply).
    if (rt_enh && enh_st.on && pool == POOL_DEFAULT && (usage & (USAGE_RENDERTARGET | USAGE_DEPTHSTENCIL)) && !lockable &&
        !volume && !cube && mtl_levels == 1 && t->ms == 1 && t->sn == 1 && !d->making_bb && d->swap && d->swap->bb &&
        w == d->swap->bb->w && h == d->swap->bb->h) {
        if (!d->up_mode) d->up_mode = rt_enh->aa >= 2 && rt_enh->aa < RT_ENH_AA_MODES ? rt_enh->aa : 1;
        up_scale(d->up_mode, &t->sn, &t->sd);
        t->up_d = d;
        t->up_next = d->up_list; t->up_prev = NULL;
        if (d->up_list) d->up_list->up_prev = t;
        d->up_list = t;
        if (rt_verbose && t->sd != 1)
            rt_log("[d3d9] %s %ux%u (format %u) stored at %lldx%lld for MetalFX upscaling",
                   (usage & USAGE_DEPTHSTENCIL) ? "depth buffer" : "render target", w, h, fmt, st_c(t, w), st_c(t, h));
    }
    t->f = f;
    uint32_t n = t->faces * t->levels;
    t->init = calloc(n, 1); t->subs = calloc(n, sizeof *t->subs); tl->locks = calloc(n, sizeof(LockSt));
    if (!t->init || !t->subs || !tl->locks) { tex_free_storage(t); free(tl); *err = E_OUTOFMEMORY_; return NULL; }
    if (pool == POOL_SYSTEMMEM || pool == POOL_SCRATCH) {
        if (f->kind) { tex_free_storage(t); free(tl); return NULL; }
        t->sys = calloc(n, sizeof *t->sys);
        if (!t->sys) { tex_free_storage(t); free(tl); *err = E_OUTOFMEMORY_; return NULL; }
        for (uint32_t fa = 0; fa < t->faces; fa++) for (uint32_t l = 0; l < levels; l++) {
            uint64_t sz = (uint64_t)fmt_pitch(f, mip(w, l)) * fmt_rows(f, mip(h, l)) * mip(t->d, l);
            uint32_t g = sz <= 0x7FFFFFFFu ? gcalloc(1, (uint32_t)sz) : 0;
            if (!g) { tex_free_storage(t); free(tl); *err = E_OUTOFMEMORY_; return NULL; }
            t->sys[fa * levels + l] = g;
        }
        return t;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = volume ? MTLTextureType3D : cube ? MTLTextureTypeCube : t->ms > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    td.pixelFormat = f->mtl;
    td.width = (NSUInteger)st_c(t, w); td.height = (NSUInteger)st_c(t, h); td.depth = t->d;
    td.mipmapLevelCount = mtl_levels;
    td.sampleCount = t->ms;
    int rt = (usage & (USAGE_RENDERTARGET | USAGE_DEPTHSTENCIL)) || (standalone && f->rt && pool == POOL_DEFAULT) ||
             (usage & USAGE_AUTOGENMIPMAP);
    td.usage = MTLTextureUsageShaderRead | (rt ? MTLTextureUsageRenderTarget : 0) |
               ((f->has_swz || f->srgb != MTLPixelFormatInvalid) ? MTLTextureUsagePixelFormatView : 0);
    td.storageMode = (f->kind || t->ms > 1 || (usage & (USAGE_RENDERTARGET | USAGE_DEPTHSTENCIL))) ? MTLStorageModePrivate : MTLStorageModeShared;
    t->mtl = [d->mtl newTextureWithDescriptor:td];
    if (t->mtl && t->ms > 1 && !f->kind) {
        td.textureType = MTLTextureType2D; td.sampleCount = 1;
        t->resolve = [d->mtl newTextureWithDescriptor:td];
    }
    if (!t->mtl || (t->ms > 1 && !f->kind && !t->resolve)) {
        rt_log("[d3d9] Metal did not create a %ux%ux%u texture (format 0x%x, %u levels, %u samples)", w, h, t->d, fmt, mtl_levels, t->ms);
        tex_free_storage(t); free(tl); *err = D3DERR_OUTOFVIDEOMEMORY; return NULL;
    }
    // render targets start cleared like fresh video memory; alpha-less formats keep alpha at 1
    *err = D3D_OK;
    return t;
}
static void tex_destroy(Obj *o) { Tex *t = (Tex *)o; tex_free_storage(t); free(t); }

// the sampling view: the D3D9 channel mapping, sRGB when asked
// a render target stored with 16 bits per channel (reduced banding) that has no sRGB view: a pixel shader decodes
// sRGB for it (ShaderVariant srgb_dec)
static int srgb_in_shader(const Tex *t) {
    return t->f->srgb == MTLPixelFormatInvalid && fmt_find(t->fmt)->srgb != MTLPixelFormatInvalid;
}
static id<MTLTexture> tex_view(Tex *t, int srgb) {
    id<MTLTexture> base = t->ms > 1 ? t->resolve : t->mtl;
    if (srgb && t->f->srgb != MTLPixelFormatInvalid) {
        if (!t->srgb) t->srgb = [base newTextureViewWithPixelFormat:t->f->srgb textureType:base.textureType
                                                              levels:NSMakeRange(0, base.mipmapLevelCount)
                                                              slices:NSMakeRange(0, base.textureType == MTLTextureTypeCube ? 6 : 1)
                                                             swizzle:t->f->swz];
        return t->srgb;
    }
    if (!t->f->has_swz) return base;
    if (!t->view) t->view = [base newTextureViewWithPixelFormat:base.pixelFormat textureType:base.textureType
                                                         levels:NSMakeRange(0, base.mipmapLevelCount)
                                                         slices:NSMakeRange(0, base.textureType == MTLTextureTypeCube ? 6 : 1)
                                                        swizzle:t->f->swz];
    return t->view;
}

static M4Render *util_pass(Device *d, id<MTLTexture> tex, NSUInteger level, NSUInteger slice, int clear,
                                             MTLClearColor cc);
static void util_quad(Device *d, M4Render *e, char tag, int blend, MTLPixelFormat dfmt, id<MTLTexture> src,
                      id<MTLSamplerState> smp, const int32_t *sr, uint32_t sw, uint32_t sh, const int32_t *dr, uint32_t dw, uint32_t dh,
                      __unsafe_unretained id<MTLBuffer> fbuf, uint32_t foff, const uint32_t *fbytes);
// ---- storage in another format or size than the Direct3D format (rt_enh.h) ----
// CPU reads and writes of such a texture go through a temporary texture in the Direct3D format and size, which a
// render pass copies from or into the storage
static int tex_alt(const Tex *t) { return t->sn != t->sd || t->f != fmt_find(t->fmt); }
static id<MTLTexture> alt_temp(Device *d, Tex *t, uint32_t w, uint32_t h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt_find(t->fmt)->mtl width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> x = [d->mtl newTextureWithDescriptor:td];
    if (!x) rt_fatal("[d3d9] out of GPU memory for a %ux%u format conversion texture", w, h);
    return x;
}
// level `level` of face `face` as a 2D texture of one level (the stored values, no channel mapping)
static id<MTLTexture> level_view(id<MTLTexture> base, const Tex *t, uint32_t face, uint32_t level) {
    id<MTLTexture> v = [base newTextureViewWithPixelFormat:base.pixelFormat textureType:MTLTextureType2D
                                                    levels:NSMakeRange(level, 1) slices:NSMakeRange(t->cube ? face : 0, 1)];
    if (!v) rt_fatal("[d3d9] Metal did not create a texture view for a format conversion");
    return v;
}
static uint32_t mtl_dim(id<MTLTexture> t, int height, uint32_t level) { return mip((uint32_t)(height ? t.height : t.width), level); }

// copy pixels into a subresource, in command order
static void tex_upload(Device *d, Tex *t, uint32_t face, uint32_t level, uint32_t x, uint32_t y, uint32_t z,
                       uint32_t w, uint32_t h, uint32_t dd, const uint8_t *src, uint32_t pitch, uint32_t slice) {
    const Fmt *f = t->f;
    uint32_t rowb = fmt_pitch(f, w), rows = fmt_rows(f, h);
    NSUInteger sl = t->cube ? face : 0;
    if (d->pend.active) begin_pass_flush_clear(d);   // a pending clear of this texture comes first
    if (tex_alt(t)) {
        // the pixels in the Direct3D format into a temporary texture, then a scaled copy into the storage
        if (dd != 1 || t->ms > 1) rt_fatal("[d3d9] upload into converted storage: %u slices, %u samples", dd, t->ms);
        const Fmt *bf = fmt_find(t->fmt);
        uint32_t brow = fmt_pitch(bf, w), brows = fmt_rows(bf, h);
        id<MTLTexture> tmp = alt_temp(d, t, w, h);
        __unsafe_unretained id<MTLBuffer> buf; uint32_t off;
        uint8_t *dst = ring_alloc(d, brow * brows, &buf, &off);
        for (uint32_t r = 0; r < brows; r++) memcpy(dst + r * brow, src + (size_t)r * pitch, brow);
        [get_blit(d) copyFromBuffer:buf sourceOffset:off sourceBytesPerRow:brow sourceBytesPerImage:(NSUInteger)brow * brows
                         sourceSize:MTLSizeMake(w, h, 1) toTexture:tmp destinationSlice:0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0, 0, 0)];
        M4Render *e = util_pass(d, t->mtl, level, sl, 0, MTLClearColorMake(0, 0, 0, 0));
        int32_t sr[4] = {0, 0, (int32_t)w, (int32_t)h};
        int32_t dr[4] = {(int32_t)st_c(t, x), (int32_t)st_c(t, y), (int32_t)st_c(t, x + w), (int32_t)st_c(t, y + h)};
        util_quad(d, e, 'K', 0, t->f->mtl, tmp, d->samp_pt, sr, w, h, dr, mtl_dim(t->mtl, 0, level), mtl_dim(t->mtl, 1, level), nil, 0, NULL);
        [e endEncoding];
        t->last_use = t->last_write = cur_serial(d);
        return;
    }
    if (t->mtl.storageMode != MTLStorageModePrivate && t->last_use <= done_serial(d)) {
        [t->mtl replaceRegion:MTLRegionMake3D(x, y, z, w, h, dd) mipmapLevel:level slice:sl withBytes:src
                  bytesPerRow:pitch bytesPerImage:t->volume ? slice : 0];
        return;
    }
    uint64_t img = (uint64_t)rowb * rows, total = img * dd;
    if (total > 0xFFFFFFFFull) rt_fatal("[d3d9] texture upload of %llu bytes", (unsigned long long)total);
    __unsafe_unretained id<MTLBuffer> buf; uint32_t off;
    uint8_t *dst = ring_alloc(d, (uint32_t)total, &buf, &off);
    for (uint32_t k = 0; k < dd; k++)
        for (uint32_t r = 0; r < rows; r++) memcpy(dst + k * img + r * rowb, src + (size_t)k * slice + (size_t)r * pitch, rowb);
    [get_blit(d) copyFromBuffer:buf sourceOffset:off sourceBytesPerRow:rowb sourceBytesPerImage:(NSUInteger)img
                     sourceSize:MTLSizeMake(w, h, dd) toTexture:t->mtl destinationSlice:sl destinationLevel:level
              destinationOrigin:MTLOriginMake(x, y, z)];
    t->last_use = t->last_write = cur_serial(d);
}
static void tex_gen_mips(Device *d, Tex *t) {
    if (!t->mtl || t->mtl_levels < 2) { t->mips_dirty = 0; return; }
    [get_blit(d) generateMipmapsForTexture:t->mtl];
    t->last_use = t->last_write = cur_serial(d);
    t->mips_dirty = 0;
}
// multisampled surfaces: resolve into t->resolve
static void tex_resolve(Device *d, Tex *t) {
    if (t->ms <= 1 || !t->resolve) return;
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_encoders(d);
    MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
    p.colorAttachments[0].texture = t->mtl;
    p.colorAttachments[0].loadAction = MTLLoadActionLoad;
    p.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
    p.colorAttachments[0].resolveTexture = t->resolve;
    M4Render *e = [d->cmd renderCommandEncoderWithDescriptor:p];
    [e endEncoding];
    t->last_use = t->last_write = d->serial;
}
// read pixels of a subresource (waits for the GPU when it still writes the texture)
static void tex_read(Device *d, Tex *t, uint32_t face, uint32_t level, uint32_t x, uint32_t y, uint32_t z,
                     uint32_t w, uint32_t h, uint32_t dd, uint8_t *dst, uint32_t pitch, uint32_t slice) {
    const Fmt *f = t->f;
    NSUInteger sl = t->cube ? face : 0;
    if (d->pend.active) begin_pass_flush_clear(d);
    if (t->ms > 1) tex_resolve(d, t);
    id<MTLTexture> src = t->ms > 1 ? t->resolve : t->mtl;
    if (tex_alt(t)) {
        // a scaled copy of the storage into a temporary texture in the Direct3D format, which is read back
        if (dd != 1) rt_fatal("[d3d9] read of converted storage: %u slices", dd);
        id<MTLTexture> tmp = alt_temp(d, t, w, h);
        M4Render *e = util_pass(d, tmp, 0, 0, 0, MTLClearColorMake(0, 0, 0, 0));
        int32_t sr[4] = {(int32_t)x, (int32_t)y, (int32_t)(x + w), (int32_t)(y + h)}, dr[4] = {0, 0, (int32_t)w, (int32_t)h};
        util_quad(d, e, 'K', 0, tmp.pixelFormat, level_view(src, t, face, level), d->samp_lin, sr, mip(t->w, level), mip(t->h, level),
                  dr, w, h, nil, 0, NULL);
        [e endEncoding];
        src = tmp; f = fmt_find(t->fmt); sl = 0; level = 0; x = y = z = 0;
    }
    MTLRegion r = MTLRegionMake3D(x, y, z, w, h, dd);
    if (src.storageMode != MTLStorageModePrivate) {
        if (t->last_write > done_serial(d)) wait_serial(d, t->last_write);
        [src getBytes:dst bytesPerRow:pitch bytesPerImage:t->volume ? slice : 0 fromRegion:r mipmapLevel:level slice:sl];
        return;
    }
    uint32_t rowb = fmt_pitch(f, w), rows = fmt_rows(f, h);
    uint64_t img = (uint64_t)rowb * rows, total = img * dd;
    id<MTLBuffer> b = [d->mtl newBufferWithLength:(NSUInteger)(total ? total : 1) options:MTLResourceStorageModeShared];
    if (!b) rt_fatal("[d3d9] out of memory reading back a texture (%llu bytes)", (unsigned long long)total);
    [get_blit(d) copyFromTexture:src sourceSlice:sl sourceLevel:level sourceOrigin:MTLOriginMake(x, y, z)
                      sourceSize:MTLSizeMake(w, h, dd) toBuffer:b destinationOffset:0 destinationBytesPerRow:rowb
         destinationBytesPerImage:(NSUInteger)img];
    t->last_use = cur_serial(d);
    wait_serial(d, d->serial);
    const uint8_t *s = b.contents;
    for (uint32_t k = 0; k < dd; k++)
        for (uint32_t row = 0; row < rows; row++) memcpy(dst + (size_t)k * slice + (size_t)row * pitch, s + k * img + row * rowb, rowb);
}

// a surface or volume object for a subresource of a texture (created on first use; freed with the texture)
static Surf *tex_sub(Tex *t, uint32_t face, uint32_t level) {
    uint32_t i = face * t->levels + level;
    if (!t->subs[i]) {
        Surf *s = calloc(1, sizeof *s);
        if (!s) return NULL;
        s->o.container = &t->o; s->o.dev = t->o.dev; s->o.rtype = t->volume ? RTYPE_VOLUME : RTYPE_SURFACE;
        s->tex = t; s->face = face; s->level = level;
        s->w = mip(t->w, level); s->h = mip(t->h, level); s->d = mip(t->d, level); s->volume = t->volume;
        com_wrap(&s->o.com, t->volume ? &c_volume : &c_surface);
        s->o.com.refs = 0;   // references count on the texture
        t->subs[i] = s;
    }
    return t->subs[i];
}
static void surf_destroy(Obj *o) {
    Surf *s = (Surf *)o;
    if (s->tex) { tex_free_storage(s->tex); free(s->tex); }
    free(s);
}
// a standalone surface (render target, depth stencil, offscreen plain, back buffer)
static Surf *surf_new(Device *d, uint32_t w, uint32_t h, uint32_t fmt, uint32_t usage, uint32_t pool, uint32_t ms,
                      uint32_t msq, int lockable, uint32_t *err) {
    Tex *t = tex_new(d, w, h, 1, 1, usage, fmt, pool, 0, 0, ms, msq, 1, lockable, err);
    if (!t) return NULL;
    t->lockable = lockable;
    t->o.dev = d; t->o.rtype = RTYPE_SURFACE;
    Surf *s = calloc(1, sizeof *s);
    if (!s) { tex_free_storage(t); free(t); *err = E_OUTOFMEMORY_; return NULL; }
    s->tex = t; s->w = w; s->h = h; s->d = 1;
    obj_wrap(&s->o, &c_surface, d, surf_destroy);
    s->o.rtype = RTYPE_SURFACE;
    return s;
}

// ---- locks ----
// rect: l, t, r, b (2D) or box: l, t, r, b, front, back (volumes); NULL: everything
static uint32_t sub_lock(Device *d, Tex *t, uint32_t face, uint32_t level, const int32_t *rect, const int32_t *box,
                         uint32_t flags, uint32_t out, int is_box) {
    if (face >= t->faces || level >= t->levels) return D3DERR_INVALIDCALL;
    uint32_t idx = face * t->levels + level;
    LockSt *L = &tex_locks(t)[idx];
    if (L->locked) return D3DERR_INVALIDCALL;
    if (t->f->kind) { LOG_ONCE("[d3d9] depth-stencil surfaces cannot be locked"); return D3DERR_INVALIDCALL; }
    if (t->ms > 1) return D3DERR_INVALIDCALL;
    if (t->pool == POOL_DEFAULT && !(t->usage & USAGE_DYNAMIC) && !t->lockable) return D3DERR_INVALIDCALL;
    const Fmt *f = t->f;
    uint32_t lw = mip(t->w, level), lh = mip(t->h, level), ld = mip(t->d, level);
    int64_t x0 = 0, y0 = 0, z0 = 0, x1 = lw, y1 = lh, z1 = ld;
    const int32_t *r = is_box ? box : rect;
    if (r) {
        x0 = r[0]; y0 = r[1]; x1 = r[2]; y1 = r[3];
        if (is_box) { z0 = r[4]; z1 = r[5]; }
        if (x0 < 0 || y0 < 0 || z0 < 0 || x1 > lw || y1 > lh || z1 > ld || x0 >= x1 || y0 >= y1 || z0 >= z1) return D3DERR_INVALIDCALL;
        if (f->block && ((x0 | y0) & 3)) return D3DERR_INVALIDCALL;
    }
    // As in Direct3D 9, the pointer addresses the whole level with the pitch of the level: a game can write
    // outside the locked rectangle, and those writes stay inside the surface. A texture without system memory
    // gets a staging copy of the whole level. The copy is read back (when the lock does not discard the
    // contents) and the whole level is uploaded at unlock, so the writes outside the rectangle also take effect.
    uint64_t pitch64 = fmt_pitch(f, lw), slice64 = pitch64 * fmt_rows(f, lh), total = slice64 * ld;
    if (total > 0x7FFFFFFFu) return E_OUTOFMEMORY_;
    uint32_t pitch = (uint32_t)pitch64, slice = (uint32_t)slice64, mem = 0, base;
    uint32_t xb = f->block ? (uint32_t)x0 / 4 * f->bpp : (uint32_t)x0 * f->bpp;
    uint32_t yb = f->block ? (uint32_t)y0 / 4 : (uint32_t)y0;
    if (t->sys) base = t->sys[idx];
    else {
        mem = gmalloc((uint32_t)total);
        if (!mem) return E_OUTOFMEMORY_;
        if (!(flags & LOCK_DISCARD) && t->init[idx])
            tex_read(d, t, face, level, 0, 0, 0, lw, lh, ld, G2H(mem), pitch, slice);
        else memset(G2H(mem), 0, (size_t)total);
        base = mem;
    }
    uint32_t ptr = base + (uint32_t)z0 * slice + yb * pitch + xb;
    if (is_box) { wr32(out, pitch); wr32(out + 4, slice); wr32(out + 8, ptr); }
    else { wr32(out, pitch); wr32(out + 4, ptr); }
    *L = (LockSt){1, flags, mem, pitch, slice, 0, 0, 0, lw, lh, ld};
    t->nlocked++;
    return D3D_OK;
}
static uint32_t sub_unlock(Device *d, Tex *t, uint32_t face, uint32_t level) {
    if (face >= t->faces || level >= t->levels) return D3DERR_INVALIDCALL;
    uint32_t idx = face * t->levels + level;
    LockSt *L = &tex_locks(t)[idx];
    if (!L->locked) return D3DERR_INVALIDCALL;
    if (!t->sys) {
        if (!(L->flags & LOCK_READONLY)) {
            tex_upload(d, t, face, level, L->x, L->y, L->z, L->w, L->h, L->d, G2H(L->mem), L->pitch, L->slice);
            t->init[idx] = 1;
            if ((t->usage & USAGE_AUTOGENMIPMAP) && level == 0) t->mips_dirty = 1;
        }
        gfree(L->mem);
    }
    memset(L, 0, sizeof *L);
    t->nlocked--;
    return D3D_OK;
}

// ---------------- vertex and index buffers ----------------
static void rta_forget(const VB *b);
static void gm_forget(const VB *b);
static void sm_forget(const Device *d, const void *o);
static void vb_destroy(Obj *o) {
    VB *b = (VB *)o;
    rta_forget(b);
    gm_forget(b);
    sm_forget(o->dev, b);
    store_free(o->dev, &b->st, b->last_use);
    free(b);
}

// ---------------- vertex declarations ----------------
enum { DT_FLOAT1, DT_FLOAT2, DT_FLOAT3, DT_FLOAT4, DT_D3DCOLOR, DT_UBYTE4, DT_SHORT2, DT_SHORT4, DT_UBYTE4N, DT_SHORT2N,
       DT_SHORT4N, DT_USHORT2N, DT_USHORT4N, DT_UDEC3, DT_DEC3N, DT_FLOAT16_2, DT_FLOAT16_4, DT_UNUSED };
enum { DU_POSITION, DU_BLENDWEIGHT, DU_BLENDINDICES, DU_NORMAL, DU_PSIZE, DU_TEXCOORD, DU_TANGENT, DU_BINORMAL,
       DU_TESSFACTOR, DU_POSITIONT, DU_COLOR, DU_FOG, DU_DEPTH, DU_SAMPLE };
static const uint8_t dt_size[17] = {4, 8, 12, 16, 4, 4, 4, 8, 4, 4, 8, 4, 8, 4, 4, 4, 8};
static const uint8_t dt_comps[17] = {1, 2, 3, 4, 4, 4, 2, 4, 4, 2, 4, 2, 4, 3, 3, 2, 4};
static const MTLVertexFormat dt_mtl[17] = {
    MTLVertexFormatFloat, MTLVertexFormatFloat2, MTLVertexFormatFloat3, MTLVertexFormatFloat4,
    MTLVertexFormatUChar4Normalized_BGRA, MTLVertexFormatUChar4, MTLVertexFormatShort2, MTLVertexFormatShort4,
    MTLVertexFormatUChar4Normalized, MTLVertexFormatShort2Normalized, MTLVertexFormatShort4Normalized,
    MTLVertexFormatUShort2Normalized, MTLVertexFormatUShort4Normalized, MTLVertexFormatInvalid,
    MTLVertexFormatInt1010102Normalized, MTLVertexFormatHalf2, MTLVertexFormatHalf4};
// the MSL type class of an element: 0 float, 1 int, 2 uint, 3 float with w = 1 (DEC3N)
static int dt_class(int t) { return t == DT_UBYTE4 ? 2 : (t == DT_SHORT2 || t == DT_SHORT4) ? 1 : t == DT_DEC3N ? 3 : 0; }
static void decl_destroy(Obj *o) { free(o); }

// D3DFVF -> declaration elements
static int fvf_to_decl(uint32_t fvf, Decl *dc) {
    uint32_t n = 0, off = 0;
#define EL(ty, us, ix) do { dc->el[n].stream = 0; dc->el[n].offset = (uint16_t)off; dc->el[n].type = (ty); \
    dc->el[n].method = 0; dc->el[n].usage = (us); dc->el[n].index = (ix); off += dt_size[ty]; n++; } while (0)
    uint32_t pos = fvf & 0x400E;
    switch (pos) {
    case 0: break;
    case 0x2: EL(DT_FLOAT3, DU_POSITION, 0); break;
    case 0x4: EL(DT_FLOAT4, DU_POSITIONT, 0); break;
    case 0x4002: EL(DT_FLOAT4, DU_POSITION, 0); break;
    case 0x6: case 0x8: case 0xA: case 0xC: case 0xE: {
        EL(DT_FLOAT3, DU_POSITION, 0);
        int betas = (int)(pos - 4) / 2, idx = (fvf & (0x1000 | 0x8000)) ? 1 : 0, wts = betas - idx;
        if (wts > 4) return 0;
        if (wts > 0) EL(DT_FLOAT1 + wts - 1, DU_BLENDWEIGHT, 0);
        if (idx) EL((fvf & 0x8000) ? DT_D3DCOLOR : DT_UBYTE4, DU_BLENDINDICES, 0);
        break;
    }
    default: return 0;
    }
    if (fvf & 0x10) EL(DT_FLOAT3, DU_NORMAL, 0);
    if (fvf & 0x20) EL(DT_FLOAT1, DU_PSIZE, 0);
    if (fvf & 0x40) EL(DT_D3DCOLOR, DU_COLOR, 0);
    if (fvf & 0x80) EL(DT_D3DCOLOR, DU_COLOR, 1);
    uint32_t ntex = (fvf >> 8) & 0xF;
    if (ntex > 8) return 0;
    for (uint32_t i = 0; i < ntex; i++) {
        static const uint8_t tt[4] = {DT_FLOAT2, DT_FLOAT3, DT_FLOAT4, DT_FLOAT1};
        EL(tt[(fvf >> (16 + 2 * i)) & 3], DU_TEXCOORD, (uint8_t)i);
    }
#undef EL
    dc->n = n; dc->fvf = fvf;
    return 1;
}

// ---------------- shaders ----------------
static void shader_destroy(Obj *o) {
    Shader *s = (Shader *)o;
    sm_forget(o->dev, s);
    free(s->tok);
    free(s->info.msl);
    if (s->var) {
        for (uint32_t i = 0; i < s->nvar; i++) {
            free(s->var[i].info.msl);
            for (int k = 0; k < 4; k++) s->var[i].fn[k] = nil;
            s->var[i].rtl = nil; s->var[i].rfl = nil;
        }
        free(s->var);
    }
    s->fns = nil; s->memo_vf = nil;
    free(s);
}

// ---------------- queries ----------------
enum { QUERY_EVENT = 8, QUERY_OCCLUSION = 9 };
static void query_destroy(Obj *o) {
    Query *q = (Query *)o;
    Device *d = o->dev;
    if (d && d->occl == q) d->occl = NULL;
    if (d) for (uint32_t k = 0; k < q->nslots; k++) d->vis_owner[q->slots[k]] = NULL;
    free(q->slots);
    free(q);
}
// ---------------- state ----------------
enum { RS_ZENABLE = 7, RS_FILLMODE = 8, RS_SHADEMODE = 9, RS_ZWRITEENABLE = 14, RS_ALPHATESTENABLE = 15,
       RS_LASTPIXEL = 16, RS_SRCBLEND = 19, RS_DESTBLEND = 20, RS_CULLMODE = 22, RS_ZFUNC = 23, RS_ALPHAREF = 24,
       RS_ALPHAFUNC = 25, RS_DITHERENABLE = 26, RS_ALPHABLENDENABLE = 27, RS_FOGENABLE = 28, RS_SPECULARENABLE = 29,
       RS_FOGCOLOR = 34, RS_FOGTABLEMODE = 35, RS_FOGSTART = 36, RS_FOGEND = 37, RS_FOGDENSITY = 38,
       RS_RANGEFOGENABLE = 48, RS_STENCILENABLE = 52, RS_STENCILFAIL = 53, RS_STENCILZFAIL = 54, RS_STENCILPASS = 55,
       RS_STENCILFUNC = 56, RS_STENCILREF = 57, RS_STENCILMASK = 58, RS_STENCILWRITEMASK = 59, RS_TEXTUREFACTOR = 60,
       RS_WRAP0 = 128, RS_CLIPPING = 136, RS_LIGHTING = 137, RS_AMBIENT = 139, RS_FOGVERTEXMODE = 140,
       RS_COLORVERTEX = 141, RS_LOCALVIEWER = 142, RS_NORMALIZENORMALS = 143, RS_DIFFUSEMATERIALSOURCE = 145,
       RS_SPECULARMATERIALSOURCE = 146, RS_AMBIENTMATERIALSOURCE = 147, RS_EMISSIVEMATERIALSOURCE = 148,
       RS_VERTEXBLEND = 151, RS_CLIPPLANEENABLE = 152, RS_POINTSIZE = 154, RS_POINTSIZE_MIN = 155,
       RS_POINTSPRITEENABLE = 156, RS_POINTSCALEENABLE = 157, RS_POINTSCALE_A = 158, RS_POINTSCALE_B = 159,
       RS_POINTSCALE_C = 160, RS_MULTISAMPLEANTIALIAS = 161, RS_MULTISAMPLEMASK = 162, RS_PATCHEDGESTYLE = 163,
       RS_DEBUGMONITORTOKEN = 165, RS_POINTSIZE_MAX = 166, RS_INDEXEDVERTEXBLENDENABLE = 167,
       RS_COLORWRITEENABLE = 168, RS_TWEENFACTOR = 170, RS_BLENDOP = 171, RS_POSITIONDEGREE = 172,
       RS_NORMALDEGREE = 173, RS_SCISSORTESTENABLE = 174, RS_SLOPESCALEDEPTHBIAS = 175,
       RS_ANTIALIASEDLINEENABLE = 176, RS_MINTESSELLATIONLEVEL = 178, RS_MAXTESSELLATIONLEVEL = 179,
       RS_ADAPTIVETESS_X = 180, RS_ADAPTIVETESS_Y = 181, RS_ADAPTIVETESS_Z = 182, RS_ADAPTIVETESS_W = 183,
       RS_ENABLEADAPTIVETESSELLATION = 184, RS_TWOSIDEDSTENCILMODE = 185, RS_CCW_STENCILFAIL = 186,
       RS_CCW_STENCILZFAIL = 187, RS_CCW_STENCILPASS = 188, RS_CCW_STENCILFUNC = 189, RS_COLORWRITEENABLE1 = 190,
       RS_COLORWRITEENABLE2 = 191, RS_COLORWRITEENABLE3 = 192, RS_BLENDFACTOR = 193, RS_SRGBWRITEENABLE = 194,
       RS_DEPTHBIAS = 195, RS_WRAP8 = 198, RS_SEPARATEALPHABLENDENABLE = 206, RS_SRCBLENDALPHA = 207,
       RS_DESTBLENDALPHA = 208, RS_BLENDOPALPHA = 209 };
enum { TSS_COLOROP = 1, TSS_COLORARG1, TSS_COLORARG2, TSS_ALPHAOP, TSS_ALPHAARG1, TSS_ALPHAARG2, TSS_BUMPENVMAT00,
       TSS_BUMPENVMAT01, TSS_BUMPENVMAT10, TSS_BUMPENVMAT11, TSS_TEXCOORDINDEX, TSS_BUMPENVLSCALE = 22,
       TSS_BUMPENVLOFFSET = 23, TSS_TEXTURETRANSFORMFLAGS = 24, TSS_COLORARG0 = 26, TSS_ALPHAARG0 = 27,
       TSS_RESULTARG = 28, TSS_CONSTANT = 32 };
enum { SAMP_ADDRESSU = 1, SAMP_ADDRESSV, SAMP_ADDRESSW, SAMP_BORDERCOLOR, SAMP_MAGFILTER, SAMP_MINFILTER,
       SAMP_MIPFILTER, SAMP_MIPMAPLODBIAS, SAMP_MAXMIPLEVEL, SAMP_MAXANISOTROPY, SAMP_SRGBTEXTURE, SAMP_ELEMENTINDEX,
       SAMP_DMAPOFFSET };
// D3DVERTEXTEXTURESAMPLER0-3 (257-260) are samplers 16-19; D3DDMAPSAMPLER (256) is not supported
static int sampler_index(uint32_t s) { return s < 16 ? (int)s : (s >= 257 && s <= 260) ? (int)(s - 257 + 16) : -1; }

static void set_identity(float *m) { memset(m, 0, 64); m[0] = m[5] = m[10] = m[15] = 1.0f; }
static void state_defaults(State *s, int autodepth, uint32_t w, uint32_t h) {
    free(s->lights);
    memset(s, 0, sizeof *s);
    static const uint32_t rs[][2] = {
        {RS_FILLMODE, 3}, {RS_SHADEMODE, 2}, {RS_ZWRITEENABLE, 1}, {RS_LASTPIXEL, 1}, {RS_SRCBLEND, 2},
        {RS_DESTBLEND, 1}, {RS_CULLMODE, 3}, {RS_ZFUNC, 4}, {RS_ALPHAFUNC, 8}, {RS_FOGEND, 0x3F800000},
        {RS_FOGDENSITY, 0x3F800000}, {RS_STENCILFAIL, 1}, {RS_STENCILZFAIL, 1}, {RS_STENCILPASS, 1},
        {RS_STENCILFUNC, 8}, {RS_STENCILMASK, 0xFFFFFFFF}, {RS_STENCILWRITEMASK, 0xFFFFFFFF},
        {RS_TEXTUREFACTOR, 0xFFFFFFFF}, {RS_CLIPPING, 1}, {RS_LIGHTING, 1}, {RS_COLORVERTEX, 1}, {RS_LOCALVIEWER, 1},
        {RS_DIFFUSEMATERIALSOURCE, 1}, {RS_SPECULARMATERIALSOURCE, 2}, {RS_POINTSIZE, 0x3F800000},
        {RS_POINTSIZE_MIN, 0x3F800000}, {RS_POINTSCALE_A, 0x3F800000}, {RS_MULTISAMPLEANTIALIAS, 1},
        {RS_MULTISAMPLEMASK, 0xFFFFFFFF}, {RS_DEBUGMONITORTOKEN, 0xBAADCAFE}, {RS_POINTSIZE_MAX, 0x43800000},
        {RS_COLORWRITEENABLE, 0xF}, {RS_BLENDOP, 1}, {RS_POSITIONDEGREE, 3}, {RS_NORMALDEGREE, 1},
        {RS_MINTESSELLATIONLEVEL, 0x3F800000}, {RS_MAXTESSELLATIONLEVEL, 0x3F800000}, {RS_ADAPTIVETESS_Z, 0x3F800000},
        {RS_CCW_STENCILFAIL, 1}, {RS_CCW_STENCILZFAIL, 1}, {RS_CCW_STENCILPASS, 1}, {RS_CCW_STENCILFUNC, 8},
        {RS_COLORWRITEENABLE1, 0xF}, {RS_COLORWRITEENABLE2, 0xF}, {RS_COLORWRITEENABLE3, 0xF},
        {RS_BLENDFACTOR, 0xFFFFFFFF}, {RS_SRCBLENDALPHA, 2}, {RS_DESTBLENDALPHA, 1}, {RS_BLENDOPALPHA, 1},
    };
    for (size_t i = 0; i < sizeof rs / sizeof rs[0]; i++) s->rs[rs[i][0]] = rs[i][1];
    s->rs[RS_ZENABLE] = autodepth ? 1 : 0;
    for (int i = 0; i < 8; i++) {
        uint32_t *t = s->tss[i];
        t[TSS_COLOROP] = i ? 1 : 4; t[TSS_ALPHAOP] = i ? 1 : 2;
        t[TSS_COLORARG1] = 2; t[TSS_COLORARG2] = 1; t[TSS_ALPHAARG1] = 2; t[TSS_ALPHAARG2] = 1;
        t[TSS_TEXCOORDINDEX] = (uint32_t)i; t[TSS_COLORARG0] = 1; t[TSS_ALPHAARG0] = 1; t[TSS_RESULTARG] = 1;
    }
    for (int i = 0; i < 20; i++) {
        uint32_t *t = s->samp[i];
        t[SAMP_ADDRESSU] = t[SAMP_ADDRESSV] = t[SAMP_ADDRESSW] = 1;
        t[SAMP_MAGFILTER] = t[SAMP_MINFILTER] = 1; t[SAMP_MAXANISOTROPY] = 1;
    }
    for (int i = 0; i < 512; i++) set_identity(s->xf[i]);
    s->vp[2] = w; s->vp[3] = h; s->vp[5] = ubits(1.0f);
    s->scissor[2] = (int32_t)w; s->scissor[3] = (int32_t)h;
    for (int i = 0; i < 16; i++) s->stream[i].freq = 1;
}
// drop the private references a state holds
static void state_unbind(State *s) {
    for (int i = 0; i < 20; i++) REBIND(s->tex[i], NULL);
    REBIND(s->vs, NULL); REBIND(s->ps, NULL); REBIND(s->decl, NULL); REBIND(s->ib, NULL);
    for (int i = 0; i < 16; i++) REBIND(s->stream[i].vb, NULL);
}
static void mark_dirty(Device *d) { d->vsc_dirty = d->psc_dirty = d->ffc_dirty = 1; }

static Light *light_find(State *s, uint32_t idx) {
    for (uint32_t i = 0; i < s->nlights; i++) if (s->lights[i].idx == idx) return &s->lights[i];
    return NULL;
}
#define MAX_LIGHTS 4096u
static Light *light_get(State *s, uint32_t idx) {
    Light *l = light_find(s, idx);
    if (l) return l;
    if (s->nlights >= MAX_LIGHTS) return NULL;
    if (s->nlights == s->caplights) {
        uint32_t cap = s->caplights ? s->caplights * 2 : 16;
        Light *q = realloc(s->lights, cap * sizeof *q);
        if (!q) return NULL;
        s->lights = q; s->caplights = cap;
    }
    l = &s->lights[s->nlights++];
    memset(l, 0, sizeof *l);
    l->idx = idx;
    // the default light: white directional light along +z
    l->data[0] = 3; l->data[1] = l->data[2] = l->data[3] = ubits(1.0f); l->data[18] = ubits(1.0f);
    return l;
}
static void light_enable(State *s, uint32_t idx, int on) {
    Light *l = light_get(s, idx);
    if (!l) return;
    uint32_t k = 0;
    for (; k < s->nactive; k++) if (s->active[k] == idx) break;
    if (on) {
        if (k == s->nactive) {
            if (s->nactive == 8) { LOG_ONCE("[d3d9] more than 8 lights enabled: the extra lights are ignored"); return; }
            s->active[s->nactive++] = idx;
        }
        l->enabled = 1;
    } else {
        if (k < s->nactive) { memmove(&s->active[k], &s->active[k + 1], (s->nactive - k - 1) * sizeof s->active[0]); s->nactive--; }
        l->enabled = 0;
    }
}

// ---------------- MSL generation and compilation ----------------
typedef struct { char *s; size_t n, cap; int oom; } SBuf;
static void sput(SBuf *b, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void sput(SBuf *b, const char *fmt, ...) {
    if (b->oom) return;
    va_list ap; va_start(ap, fmt);
    va_list ap2; va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap); va_end(ap);
    if (n < 0) { va_end(ap2); b->oom = 1; return; }
    size_t need = b->n + (size_t)n + 1;
    if (need > b->cap) {
        size_t cap = b->cap ? b->cap : 8192;
        while (cap < need) cap *= 2;
        char *p = realloc(b->s, cap);
        if (!p) { va_end(ap2); b->oom = 1; return; }
        b->s = p; b->cap = cap;
    }
    vsnprintf(b->s + b->n, (size_t)n + 1, fmt, ap2); va_end(ap2);
    b->n += (size_t)n;
}
static char *sdone(SBuf *b) { if (b->oom) { free(b->s); return NULL; } return b->s; }

static const char *tex_msl(int tt) { return tt == 3 ? "texturecube" : tt == 4 ? "texture3d" : "texture2d"; }
static void tex_params(SBuf *b, uint32_t samplers, const uint8_t *stype, int call) {
    for (int i = 0; i < 16; i++) if (samplers & (1u << i)) {
        if (call) sput(b, ", tex%d, smp%d", i, i);
        else sput(b, ", %s<float> tex%d [[texture(%d)]], sampler smp%d [[sampler(%d)]]", tex_msl(stype[i] ? stype[i] : 2), i, i, i, i);
    }
}
// the struct VSIn of the input classes (none without inputs)
static void vs_in_struct(SBuf *b, const uint8_t *cls, uint16_t present) {
    if (!present) return;
    sput(b, "struct VSIn {");
    static const char *ty[4] = {"float4", "int4", "uint4", "float4"};
    for (int r = 0; r < 16; r++) if (present >> r & 1) sput(b, " %s a%d [[attribute(%d)]];", ty[cls[r]], r, r);
    sput(b, " };\n");
}
// the input registers v[] filled from VSIn
static void vs_in_fetch(SBuf *b, const uint8_t *cls, uint16_t present) {
    sput(b, "    float4 v[16];\n    for (int i = 0; i < 16; i++) v[i] = float4(0.0, 0.0, 0.0, 1.0);\n");
    for (int r = 0; r < 16; r++) if (present >> r & 1) {
        if (cls[r] == 0) sput(b, "    v[%d] = in.a%d;\n", r, r);
        else if (cls[r] == 3) sput(b, "    v[%d] = float4(in.a%d.xyz, 1.0);\n", r, r);
        else sput(b, "    v[%d] = float4(in.a%d);\n", r, r);
    }
}
// vertex entry point: VSIn from the input classes, v[] filled from it, the body, the outputs
static char *vs_entry(const ShaderInfo *si, int ff, const uint8_t *cls, uint16_t present, int points) {
    SBuf b = {0};
    sput(&b, "%s%s", d3d9_msl_prelude, si->msl);
    vs_in_struct(&b, cls, present);
    sput(&b, "vertex %s vs_main(%sconstant %s &k [[buffer(0)]]", points ? "VSOutP" : "VSOut", present ? "VSIn in [[stage_in]], " : "",
         ff ? "FFVSConsts" : "VSConsts");
    tex_params(&b, si->samplers, si->sampler_type, 0);
    sput(&b, ") {\n");
    vs_in_fetch(&b, cls, present);
    sput(&b, "    VSRegs o; vs_regs_init(o);\n");
    if (ff) sput(&b, "    vs_ff(v, o, k);\n");
    else {
        sput(&b, "    vs_%08x(v, o, k", si->hash);
        tex_params(&b, si->samplers, si->sampler_type, 1);
        sput(&b, ");\n");
    }
    sput(&b, "    VSOut r = vs_out_from(o, k.pos_fixup);\n");
    if (points) sput(&b, "    return vs_outp_from(r, max(%s, 1.0));\n", ff || si->writes_psize ? "o.psize4.x" : "k.pos_fixup.w");
    else sput(&b, "    return r;\n");
    sput(&b, "}\n");
    return sdone(&b);
}
// Motion vectors of the foreground (gm_replay): the vertex shader of a draw runs with the constants of this frame (k)
// and with those of the same draw in the previous frame (kp, buffer GM_PREV_BUF). The position is the position of the
// draw (the same jitter and half-pixel offset), moved GM_ZBIAS of the depth range towards the camera so that the depth
// test "less or equal" against the depth of the draw passes on its own pixels. The fragment shader (gm_fs) gives the
// offset in pixels from the position in this frame to the position in the previous frame (x right, y down), from the
// clip positions of the two frames without the offsets.
#define GM_PREV_BUF 17
#define GM_ZBIAS "1e-5"
#define GM_VARYINGS \
    "struct GMOut { float4 position [[position]]; float4 cur [[user(gm_cur)]]; float4 prev [[user(gm_prev)]]; };\n"
static char *gm_vs_entry(const ShaderInfo *si, const uint8_t *cls, uint16_t present) {
    SBuf b = {0};
    sput(&b, "%s%s", d3d9_msl_prelude, si->msl);
    vs_in_struct(&b, cls, present);
    sput(&b, "%s", GM_VARYINGS);
    sput(&b, "vertex GMOut vs_main(%sconstant VSConsts &k [[buffer(0)]], constant VSConsts &kp [[buffer(%d)]]) {\n",
         present ? "VSIn in [[stage_in]], " : "", GM_PREV_BUF);
    vs_in_fetch(&b, cls, present);
    sput(&b, "    float4 w[16];\n    for (int i = 0; i < 16; i++) w[i] = v[i];\n");
    sput(&b, "    VSRegs o; vs_regs_init(o);\n    vs_%08x(v, o, k);\n", si->hash);
    sput(&b, "    VSRegs q; vs_regs_init(q);\n    vs_%08x(w, q, kp);\n", si->hash);
    sput(&b, "    VSOut r = vs_out_from(o, k.pos_fixup);\n"
             "    GMOut m; m.position = r.position; m.position.z -= " GM_ZBIAS " * r.position.w;\n"
             "    m.cur = o.position; m.prev = q.position;\n    return m;\n}\n");
    return sdone(&b);
}
// half: half the viewport size in pixels. A clip position with w <= 0 (behind the camera) has no screen position: its
// pixel gets the motion 0.
static const char gm_fs_src[] =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    GM_VARYINGS
    "fragment float4 gm_fs(GMOut in [[stage_in]], constant float2 &hs [[buffer(0)]]) {\n"
    "    if (!(in.cur.w > 0.0) || !(in.prev.w > 0.0)) return float4(0.0);\n"
    "    float2 c = in.cur.xy / in.cur.w, p = in.prev.xy / in.prev.w;\n"
    "    return float4((p - c) * float2(hs.x, -hs.y), 0.0, 0.0);\n}\n";
// fragment entry point: flat colors, point sprite coordinates, fog and alpha test around the body
// Ray-traced light shadows (rt_enh.h contact 2) in the light pass of a point or spot light (Shader.enh_rtl). The pass
// adds the light of one light to the scene; RtlConsts (buffer 2) has the light, the camera and the inverse of the
// view-projection matrix of the draw. The world position of the fragment comes from its window position and depth.
// RTL_RAYS rays go from the surface (moved off it along the geometric normal) to points on a disc of radius src around
// the light, at right angles to the light direction: the shadow is sharp at the occluder and softer farther from it.
// The ray stops `nearm` before the light (the geometry that holds the light: a lamp, a hand). Only instances with mask
// bit 0x1 (static and rigid meshes) occlude: the game's modulated shadows give the shadows of the characters. The
// rays run only where the light pass gives light. The game's baked shadow of the light (ShadowTexture) reads white
// (prepare), so the rays replace it.
#define RTL_RAYS 2
#define RTL_SRC 0.1f       // m: the radius of the light (the disc of the rays)
#define RTL_NEAR 0.3f      // m: the rays end this far before the light (at most half the distance)
#define RTL_BIAS 0.02f     // m: the offset of the ray origin off the surface (plus 0.2 % of the distance to the camera)
#define RTL_STR_(x) #x
#define RTL_STR(x) RTL_STR_(x)
typedef struct {
    float ivp[16];      // clip -> world (row-vector matrix: the inverse of the ViewProjectionMatrix of the draw)
    float vp[4];        // the viewport in storage pixels: x, y, 1 / width, 1 / height
    float fix[4];       // the clip-space offset of pos_fixup (x, y), the depth range of the viewport: znear, 1 / (zfar - znear)
    float light[4];     // the world position of the light, its radius
    float cam[4];       // the world position of the camera
    float src, nearm, bias0, bias1;   // world units: disc radius, the end before the light, the offset off the surface
                        // (bias0 + bias1 x the distance to the camera)
    uint32_t frame, mask, pad0, pad1;
} RtlConsts;
static const char rtl_msl[] =
    "#include <metal_raytracing>\n"
    "#define RTL_RAYS " RTL_STR(RTL_RAYS) "\n"
    "struct RtlConsts { float4x4 ivp; float4 vp; float4 fix; float4 light; float4 cam; float src, nearm, bias0, bias1;\n"
    "  uint frame, mask, pad0, pad1; };\n"
    "static float rtl_vis(float3 P, float3 N, float2 px, constant RtlConsts &l,\n"
    "                     raytracing::instance_acceleration_structure as) {\n"
    "  float3 Lv = l.light.xyz - P;\n"
    "  float ld = length(Lv);\n"
    "  if (!(ld > 0.0) || ld >= l.light.w) return 1.0;\n"
    "  float3 Ld = Lv / ld;\n"
    "  if (dot(N, Ld) < 0.0) N = -N;\n"
    "  float3 org = P + (N + Ld) * (l.bias0 + l.bias1 * length(l.cam.xyz - P));\n"
    "  float3 T = normalize(abs(Ld.z) < 0.9 ? cross(Ld, float3(0.0, 0.0, 1.0)) : cross(Ld, float3(1.0, 0.0, 0.0))), B = cross(Ld, T);\n"
    // interleaved gradient noise (J. Jimenez, 2014), a new pattern in each frame
    "  float2 q = px + 5.588238 * float(l.frame & 63u);\n"
    "  float ign = fract(52.9829189 * fract(dot(q, float2(0.06711056, 0.00583715))));\n"
    "  raytracing::intersector<raytracing::instancing> it;\n"
    "  it.assume_geometry_type(raytracing::geometry_type::triangle);\n"
    "  it.force_opacity(raytracing::forced_opacity::opaque);\n"
    "  it.accept_any_intersection(true);\n"
    "  float vis = 0.0;\n"
    "  for (uint i = 0; i < RTL_RAYS; i++) {\n"
    "    float2 u = fract(float2(ign, ign * 1.6180339887) + float(i) * float2(0.7548776662, 0.5698402910));\n"
    "    float r = sqrt(u.x) * l.src, ph = 6.2831853 * u.y;\n"
    "    float3 S = l.light.xyz + T * (r * cos(ph)) + B * (r * sin(ph));\n"
    "    float3 dv = S - org;\n"
    "    float dl = length(dv);\n"
    "    float tmax = dl - min(l.nearm, 0.5 * dl);\n"
    "    if (!(tmax > 0.0)) { vis += 1.0; continue; }\n"
    "    raytracing::ray ry(org, dv / dl, 0.0, tmax);\n"
    "    raytracing::intersection_result<raytracing::instancing> h = it.intersect(ry, as, l.mask);\n"
    "    vis += h.type == raytracing::intersection_type::none ? 1.0 : 0.0;\n"
    "  }\n"
    "  return vis / float(RTL_RAYS);\n"
    "}\n";
// rfl >= 0: the sampler of the cube map of the material (Shader.enh_cube). The entry runs the body three times: with
// the bound cube map (the output), with a black cube map (rfl_k0) and with a white one (rfl_k1). White minus black is
// the weight of the cube map in the color of the material (its reflectance, 0 .. 1 per channel); the output minus
// black is the game's own reflection. The nearest such fragment of each pixel (raster order group 0, rfl_z: its depth)
// writes them to rfl_w (rgb: the weight; a: 1) and rfl_g (rgb: the game's reflection). The scene passes use them where
// rfl_z equals the scene depth (d3d9_enh_scene). The entry has early depth tests and no alpha test (rfl_want: no alpha
// test; ps_fn: no texkill): a fragment function with texture writes otherwise has its depth test after the function,
// and the depth-equal test of the base pass then failed on single pixels (dots on the floors).
static void rfl_call(SBuf *b, const ShaderInfo *si, int rfl, const char *cube) {
    for (int i = 0; i < 16; i++) if (si->samplers & (1u << i)) {
        if (i == rfl) sput(b, ", %s, smp%d", cube, i);
        else sput(b, ", tex%d, smp%d", i, i);
    }
}
static char *ps_entry(const ShaderInfo *si, int ff, int flat, int sprite, int rtl, int rfl) {
    SBuf b = {0};
    sput(&b, "%s%s", d3d9_msl_prelude, si->msl);
    if (rtl) sput(&b, "%s", rtl_msl);
    sput(&b, "struct PSOutC {");
    for (int i = 0; i < 4; i++) if (si->color_mask & (1 << i)) sput(&b, " float4 c%d [[color(%d)]];", i, i);
    if (si->writes_depth) sput(&b, " float depth [[depth(any)]];");
    if (!si->color_mask && !si->writes_depth) sput(&b, " float4 c0 [[color(0)]];");
    sput(&b, " };\n");
    sput(&b, "%sfragment PSOutC ps_main(%s in [[stage_in]], bool face [[front_facing]], %sconstant PSConsts &k [[buffer(0)]]", rfl >= 0 ? "[[early_fragment_tests]] " : "",
         flat ? "PSInFlat" : "PSIn", sprite ? "float2 pc [[point_coord]], " : "");
    tex_params(&b, si->samplers, si->sampler_type, 0);
    if (rtl) sput(&b, ", constant RtlConsts &rl [[buffer(2)]], raytracing::instance_acceleration_structure ras [[buffer(3)]]");
    if (rfl >= 0)
        sput(&b, ", texturecube<float> rfl_k0 [[texture(16)]], texturecube<float> rfl_k1 [[texture(17)]]"
                 ", texture2d<float, access::read_write> rfl_z [[texture(18), raster_order_group(0)]]"
                 ", texture2d<float, access::write> rfl_w [[texture(19), raster_order_group(0)]]"
                 ", texture2d<float, access::write> rfl_g [[texture(20), raster_order_group(0)]]");
    sput(&b, ") {\n    PSRegs r; ps_regs_from(r, in, face, k);\n");
    if (sprite) for (int i = 0; i < 8; i++) sput(&b, "    r.TEXCOORD%d = float4(pc, 0.0, 1.0);\n", i);
    if (rtl) {
        // the world position and the geometric normal (the derivatives: before any branch)
        sput(&b, "    float2 rn = float2((in.position.x - rl.vp.x) * rl.vp.z * 2.0 - 1.0, 1.0 - (in.position.y - rl.vp.y) * rl.vp.w * 2.0) - rl.fix.xy;\n"
                 "    float4 rh = rl.ivp * float4(rn, (in.position.z - rl.fix.z) * rl.fix.w, 1.0);\n"
                 "    float3 rP = rh.xyz / rh.w, rN = cross(dfdx(rP), dfdy(rP));\n"
                 "    float rnl = length(rN);\n"
                 "    rN = rnl > 0.0 ? rN / rnl : normalize(rl.cam.xyz - rP);\n");
    }
    sput(&b, "    PSORegs o = {};\n");
    if (rfl >= 0) sput(&b, "    PSRegs rr0 = r, rr1 = r; PSORegs o0 = {}, o1 = {};\n");
    if (ff) sput(&b, "    ps_ff(r, o, k");
    else sput(&b, "    ps_%08x(r, o, k", si->hash);
    tex_params(&b, si->samplers, si->sampler_type, 1);
    sput(&b, ");\n");
    if (rfl >= 0) {
        sput(&b, "    ps_%08x(rr0, o0, k", si->hash); rfl_call(&b, si, rfl, "rfl_k0"); sput(&b, ");\n");
        sput(&b, "    ps_%08x(rr1, o1, k", si->hash); rfl_call(&b, si, rfl, "rfl_k1"); sput(&b, ");\n");
    }
    if (rtl) sput(&b, "    if (any(o.color0.rgb > 0.0)) o.color0.rgb *= rtl_vis(rP, rN, in.position.xy, rl, ras);\n");
    if (ff || ((si->version >> 8) & 0xFF) < 3) sput(&b, "    o.color0 = d3d_fog(o.color0, in, k);\n");
    if (rfl < 0) sput(&b, "    if (!d3d_alpha_pass(o.color0.w, k)) discard_fragment();\n");
    if (rfl >= 0)
        sput(&b, "    {\n"
                 "      uint2 rq = uint2(in.position.xy);\n"
                 "      if (rq.x < rfl_z.get_width() && rq.y < rfl_z.get_height() && in.position.z <= rfl_z.read(rq).r) {\n"
                 "        float3 rw = saturate(o1.color0.rgb - o0.color0.rgb);\n"
                 "        rfl_z.write(float4(in.position.z), rq);\n"
                 "        rfl_w.write(float4(rw, 1.0), rq);\n"
                 "        rfl_g.write(float4(o.color0.rgb - o0.color0.rgb, 0.0), rq);\n"
                 "      }\n"
                 "    }\n");
    sput(&b, "    PSOutC res;\n");
    for (int i = 0; i < 4; i++) if (si->color_mask & (1 << i)) sput(&b, "    res.c%d = o.color%d;\n", i, i);
    if (si->writes_depth) sput(&b, "    res.depth = o.depth4.x;\n");
    if (!si->color_mask && !si->writes_depth) sput(&b, "    res.c0 = float4(0.0);\n");
    sput(&b, "    return res;\n}\n");
    return sdone(&b);
}
// GT7 tone mapping (MSL), shared by the presentation shaders and the replaced post-processing shader of
// d3d9_enh_scene_target (rt_enh.h). The TM parameters are by value, so that a constant or a local TM can be given.
#define ENH_GT7_MSL \
    "struct TM { uint mode; float paper, target, target_i; float kA, kB, kC, mid; float lin, toe, blend, fade0; float fade1, rel, w, h; };\n" \
    "static float pq_enc(float n) {\n" \
    "  float ym = pow(max(n, 0.0) / 10000.0, 0.1593017578125);\n" \
    "  return pow((0.8359375 + 18.8515625 * ym) / (1.0 + 18.6875 * ym), 78.84375); }\n" \
    "static float pq_dec(float v) {\n" \
    "  float np = pow(saturate(v), 1.0 / 78.84375);\n" \
    "  float l = max(np - 0.8359375, 0.0) / (18.8515625 - 18.6875 * np);\n" \
    "  return pow(l, 1.0 / 0.1593017578125) * 10000.0; }\n" \
    "static float3 rgb_to_ucs(float3 c) {\n" \
    "  float3 lms = float3(1688.0 * c.r + 2146.0 * c.g + 262.0 * c.b, 683.0 * c.r + 2951.0 * c.g + 462.0 * c.b,\n" \
    "                      99.0 * c.r + 309.0 * c.g + 3688.0 * c.b) / 4096.0;\n" \
    "  float3 p = float3(pq_enc(lms.x * 100.0), pq_enc(lms.y * 100.0), pq_enc(lms.z * 100.0));\n" \
    "  return float3(2048.0 * p.x + 2048.0 * p.y, 6610.0 * p.x - 13613.0 * p.y + 7003.0 * p.z,\n" \
    "                17933.0 * p.x - 17390.0 * p.y - 543.0 * p.z) / 4096.0; }\n" \
    "static float3 ucs_to_rgb(float3 u) {\n" \
    "  float l = u.x + 0.00860904 * u.y + 0.11103 * u.z, m = u.x - 0.00860904 * u.y - 0.11103 * u.z;\n" \
    "  float s = u.x + 0.560031 * u.y - 0.320627 * u.z;\n" \
    "  float3 q = float3(pq_dec(l), pq_dec(m), pq_dec(s)) / 100.0;\n" \
    "  return max(float3(3.43661 * q.x - 2.50645 * q.y + 0.0698454 * q.z, -0.79133 * q.x + 1.9836 * q.y - 0.192271 * q.z,\n" \
    "                    -0.0259499 * q.x - 0.0989137 * q.y + 1.12486 * q.z), 0.0); }\n" \
    "static float gt7_curve(float x, TM k) {\n" \
    "  if (x < 0.0) return 0.0;\n" \
    "  float wl = smoothstep(0.0, k.mid, x), wt = 1.0 - wl;\n" \
    "  if (x < k.lin * k.target) return wt * (k.mid * pow(x / k.mid, k.toe)) + wl * x;\n" \
    "  return k.kA + k.kB * exp(x * k.kC); }\n" \
    "static float3 gt7(float3 c, TM k) {\n" \
    "  float3 u = rgb_to_ucs(c);\n" \
    "  float3 sk = float3(gt7_curve(c.r, k), gt7_curve(c.g, k), gt7_curve(c.b, k));\n" \
    "  float3 su = rgb_to_ucs(sk);\n" \
    "  float cs = 1.0 - smoothstep(k.fade0, k.fade1, u.x / k.target_i);\n" \
    "  float3 sc = ucs_to_rgb(float3(su.x, u.y * cs, u.z * cs));\n" \
    "  return min((1.0 - k.blend) * sk + k.blend * sc, float3(k.target)); }\n"
// ---- d3d9_enh_scene_target: the constant table (CTAB comment) of a shader ----
// The comments after the version token; the CTAB comment holds D3DXSHADER_CONSTANTTABLE (Size, Creator, Version,
// Constants, ConstantInfo, Flags, Target) and Constants D3DXSHADER_CONSTANTINFO entries of 20 bytes (Name,
// RegisterSet, RegisterIndex, RegisterCount, Reserved, TypeInfo, DefaultValue); offsets are from the start of the table.
typedef struct { const uint8_t *b; size_t len; uint32_t n, info; } Ctab;
static int ctab_of(const uint32_t *tok, uint32_t ntok, Ctab *c) {
    for (uint32_t i = 1; i < ntok;) {
        uint32_t t = tok[i];
        if ((t & 0xFFFFu) != 0xFFFEu) return 0;
        uint32_t len = t >> 16;
        if (len > ntok - i - 1) return 0;
        if (len >= 8 && tok[i + 1] == 0x42415443u) {   // 'CTAB'
            c->b = (const uint8_t *)&tok[i + 2];
            c->len = (size_t)(len - 1) * 4;
            memcpy(&c->n, c->b + 12, 4);
            memcpy(&c->info, c->b + 16, 4);
            if (c->info > c->len || c->n > (c->len - c->info) / 20) return 0;
            return 1;
        }
        i += 1 + len;
    }
    return 0;
}
// the register of the constant `name` in register set `set` (2 float4, 3 sampler), or -1
static int ctab_reg(const Ctab *c, const char *name, int set) {
    for (uint32_t k = 0; k < c->n; k++) {
        const uint8_t *e = c->b + c->info + 20 * (size_t)k;
        uint32_t no; uint16_t rs, ri;
        memcpy(&no, e, 4); memcpy(&rs, e + 4, 2); memcpy(&ri, e + 6, 2);
        if (no >= c->len) continue;
        size_t ml = c->len - no;
        if (strnlen((const char *)c->b + no, ml) == ml) continue;
        if (!strcmp((const char *)c->b + no, name) && rs == set) return ri;
    }
    return -1;
}
// the sampler registers (a mask) of the constant `name`, all elements of an array
static uint32_t ctab_samplers(const Ctab *c, const char *name) {
    uint32_t m = 0;
    for (uint32_t k = 0; k < c->n; k++) {
        const uint8_t *e = c->b + c->info + 20 * (size_t)k;
        uint32_t no; uint16_t rs, ri, rc;
        memcpy(&no, e, 4); memcpy(&rs, e + 4, 2); memcpy(&ri, e + 6, 2); memcpy(&rc, e + 8, 2);
        if (no >= c->len || rs != 3) continue;
        size_t ml = c->len - no;
        if (strnlen((const char *)c->b + no, ml) == ml || strcmp((const char *)c->b + no, name)) continue;
        for (uint32_t r = ri; r < (uint32_t)ri + rc && r < 16; r++) m |= 1u << r;
    }
    return m;
}
// the constants of the modulated shadow projection with an exponential shadow map and a point light (Shader.enh_esm)
enum { ESM_SMC, ESM_SPSB, ESM_MZ, ESM_STW, ESM_STS, ESM_LP, ESM_FP, ESM_SBS, ESM_OD, ESM_SC, ESM_SD, ESM_NCONST };
static const struct { const char *n; int set; } esm_const[ESM_NCONST] = {
    {"ShadowModulateColor", 2}, {"ScreenPositionScaleBias", 2}, {"MinZ_MaxZRatio", 2}, {"ScreenToWorld", 2},
    {"ScreenToShadowMatrix", 2}, {"LightPosition", 2}, {"FalloffParameters", 2}, {"ShadowBufferSize", 2},
    {"OverDarkeningFactor", 2}, {"SceneColorTexture", 3}, {"ShadowDepthTexture", 3}};
static void shader_roles(Shader *s) {
    s->enh_post = 0; s->enh_bloomscale = s->enh_lightcolor = s->enh_lightdir = s->enh_vel = s->enh_l2w = -1; s->enh_bones = -1;
    s->enh_light = s->enh_fog = s->enh_video = s->enh_esm = 0;
    s->enh_bicubic = 0;
    s->enh_rtl = 0; s->enh_rtl_shadow = s->enh_lightpos = s->enh_campos = s->enh_vpm = -1;
    s->enh_cube = -1;
    Ctab c;
    if (!enh_st.on || !ctab_of(s->tok, s->ntok, &c)) return;
    if (s->ps) {
        static const struct { const char *n; int set, reg; } uber[] = {
            {"SceneColorTexture", 3, 0}, {"BlurredImage", 3, 1}, {"PackedParameters", 2, 0}, {"MinZ_MaxZRatio", 2, 2},
            {"MinMaxBlurClamp", 2, 3}, {"SceneShadowsAndDesaturation", 2, 4}, {"SceneInverseHighLights", 2, 5},
            {"SceneMidTones", 2, 6}, {"SceneScaledLuminanceWeights", 2, 7}, {"GammaColorScaleAndInverse", 2, 8},
            {"GammaOverlayColor", 2, 9}};
        int ok = c.n == sizeof uber / sizeof uber[0] && s->tok[0] == 0xFFFF0300u;
        for (size_t i = 0; ok && i < sizeof uber / sizeof uber[0]; i++) ok = ctab_reg(&c, uber[i].n, uber[i].set) == uber[i].reg;
        s->enh_post = ok;
        // the post-processing shaders of Singularity: the scene (SceneColorTexture, s0), optionally the depth of field
        // blur (BlurredImage), the color grade (optionally with color look-up tables) and the HUD (HUDTexture, s1)
        if (!ok && s->tok[0] == 0xFFFF0300u && ctab_reg(&c, "SceneColorTexture", 3) == 0 && ctab_reg(&c, "HUDTexture", 3) == 1 &&
            ctab_reg(&c, "GammaColorScaleAndInverse", 2) >= 0 && ctab_reg(&c, "GammaOverlayColor", 2) >= 0) {
            s->enh_post = 2;
        }
        s->enh_bloomscale = ctab_reg(&c, "BloomScale", 2);
        s->enh_lightcolor = ctab_reg(&c, "LightColor", 2);
        s->enh_vel = ctab_reg(&c, "IndividualVelocityScale", 2);
        // the light passes sample the light attenuation buffer or have the light color; the modulated shadows have
        // OverDarkeningFactor
        s->enh_light = ctab_reg(&c, "LightAttenuationTexture", 3) >= 0 || ctab_reg(&c, "LightColorAndFalloffExponent", 2) >= 0 ||
                       ctab_reg(&c, "LightColor", 2) >= 0 || ctab_reg(&c, "OverDarkeningFactor", 2) >= 0;
        s->enh_fog = ctab_reg(&c, "FogInScattering", 2) >= 0 && ctab_reg(&c, "FogDistanceScale", 2) >= 0;
        // the Bink movie shaders: the planes of the movie (tex0 .. tex2, tex3 alpha) and the YCrCb to RGB constants
        s->enh_video = ctab_reg(&c, "tex0", 3) == 0 && ctab_reg(&c, "tor", 2) >= 0 && ctab_reg(&c, "tog", 2) >= 0 &&
                       ctab_reg(&c, "tob", 2) >= 0 && ctab_reg(&c, "consts", 2) >= 0;
        s->enh_bicubic = (uint16_t)(ctab_samplers(&c, "LightMapTextures") | ctab_samplers(&c, "ShadowTexture"));
        // the modulated shadow projection with an exponential shadow map and a point light: exactly these constants
        // (esm_msl reads their registers)
        s->enh_esm = s->tok[0] == 0xFFFF0300u && c.n == ESM_NCONST;
        for (size_t i = 0; s->enh_esm && i < ESM_NCONST; i++) s->enh_esm = ctab_reg(&c, esm_const[i].n, esm_const[i].set) >= 0;
        s->enh_rtl = s->tok[0] == 0xFFFF0300u && ctab_reg(&c, "LightAttenuationTexture", 3) >= 0 &&
                     ctab_reg(&c, "LightColorAndFalloffExponent", 2) >= 0;
        s->enh_rtl_shadow = ctab_reg(&c, "ShadowTexture", 3);
        if (s->enh_rtl_shadow >= 16) s->enh_rtl_shadow = -1;
        s->enh_cube = ctab_reg(&c, "TextureCube_0", 3);
        if (s->enh_cube >= 16 || s->tok[0] != 0xFFFF0300u || ctab_reg(&c, "LightAttenuationTexture", 3) >= 0 ||
            ctab_reg(&c, "SceneColorTexture", 3) >= 0) s->enh_cube = -1;
        if (s->enh_vel >= PS_CONST_F) s->enh_vel = -1;
        if (s->enh_bloomscale >= PS_CONST_F) s->enh_bloomscale = -1;
        if (s->enh_lightcolor >= PS_CONST_F) s->enh_lightcolor = -1;
    } else {
        s->enh_l2w = ctab_reg(&c, "LocalToWorld", 2);
        if (s->enh_l2w > VS_CONST_F - 4) s->enh_l2w = -1;
        s->enh_bones = ctab_reg(&c, "BoneMatrices", 2);
        if (s->enh_bones >= VS_CONST_F - 3) s->enh_bones = -1;
        s->enh_lightpos = ctab_reg(&c, "LightPositionAndInvRadius", 2);
        s->enh_campos = ctab_reg(&c, "CameraPosition", 2);
        s->enh_vpm = ctab_reg(&c, "ViewProjectionMatrix", 2);
        if (s->enh_lightpos >= VS_CONST_F) s->enh_lightpos = -1;
        if (s->enh_campos >= VS_CONST_F) s->enh_campos = -1;
        if (s->enh_vpm > VS_CONST_F - 4) s->enh_vpm = -1;
        if (ctab_reg(&c, "LightPositionAndInvRadius", 2) < 0) {
            s->enh_lightdir = ctab_reg(&c, "LightDirection", 2);
            if (s->enh_lightdir >= VS_CONST_F) s->enh_lightdir = -1;
        }
    }
}
// The replaced code of the UberPostProcess pixel shader: the computation of the game's shader (depth of field
// blend of the scene and of BlurredImage, then the color grade: shadows, highlights, midtones, desaturation, overlay,
// color scale and gamma) with the tone constants of post_consts in c216 .. c219 (TM, 16 values). With tone mapping
// and HDR output off (TM mode 0) the result is that of the game's shader. With GT7 tone mapping (mode 1) or HDR output
// (mode 8), the grade does not clamp the scene at 1.0: the graded linear color times TM.paper (the curve units of
// post_consts) goes through the GT7 curve (or, HDR output without tone mapping, a clip at the peak that keeps the
// hue) in BT.2020, and the result is stored in units of paper white (divided by TM.paper): up to 1.0 with the game's
// gamma (GammaColorScaleAndInverse.w), above 1.0 sRGB-encoded (present_enh_fs, mode 64, decodes it).
static const char post_body[] =
    "static float3 enh_post_out(float3 x, TM tm) {\n"
    "  float3 v = x * tm.paper;\n"
    "  v = float3(0.6274040 * v.r + 0.3292820 * v.g + 0.0433136 * v.b, 0.0690970 * v.r + 0.9195400 * v.g + 0.0113612 * v.b,\n"
    "             0.0163916 * v.r + 0.0880132 * v.g + 0.8955950 * v.b);\n"
    "  float vm = max(v.r, max(v.g, v.b));\n"
    "  float3 o = (tm.mode & 1u) != 0u ? gt7(v, tm) : (vm > tm.target ? v * (tm.target / vm) : v);\n"
    "  o = float3(1.6604910 * o.r - 0.5876411 * o.g - 0.0728499 * o.b, -0.1245505 * o.r + 1.1328999 * o.g - 0.0083494 * o.b,\n"
    "             -0.0181508 * o.r - 0.1005789 * o.g + 1.1187297 * o.b);\n"
    "  return max(o, 0.0) / tm.paper; }\n"
    "%s\n"
    "  TM tm;\n"
    "  tm.mode = as_type<uint>(k.c[216].x); tm.paper = k.c[216].y; tm.target = k.c[216].z; tm.target_i = k.c[216].w;\n"
    "  tm.kA = k.c[217].x; tm.kB = k.c[217].y; tm.kC = k.c[217].z; tm.mid = k.c[217].w;\n"
    "  tm.lin = k.c[218].x; tm.toe = k.c[218].y; tm.blend = k.c[218].z; tm.fade0 = k.c[218].w;\n"
    "  tm.fade1 = k.c[219].x; tm.rel = k.c[219].y; tm.w = k.c[219].z; tm.h = k.c[219].w;\n"
    "  bool ext = (tm.mode & 9u) != 0u;\n"
    "  float4 sc = tex0.sample(smp0, in.TEXCOORD0.zw, bias(k.lod_bias[0][0]));\n"
    "  float z = d3d_rcp(fma(sc.w, k.c[2].z, -k.c[2].w)).x;\n"
    "  float dz = z - k.c[0].x;\n"
    "  float a = saturate(abs(dz) * k.c[0].y);\n"
    "  float la = a + (-9.99999997e-07) >= 0.0 ? d3d_log(a).x : -19.9315681;\n"
    "  float blur = min(exp2(la * k.c[0].z), dz >= 0.0 ? k.c[3].y : k.c[3].x);\n"
    "  float w0 = saturate(1.0 - blur);\n"
    "  float4 b = tex1.sample(smp1, in.TEXCOORD1.xy, bias(k.lod_bias[0][1]));\n"
    "  float3 num = fma(sc.rgb, float3(w0), b.rgb * 4.0);\n"
    "  float rd = d3d_rcp(fma(b.w, 4.0, w0)).x;\n"
    "  float3 g = fma(num, float3(rd), -k.c[4].xyz);\n"
    "  g = (ext ? max(g, 0.0) : saturate(g)) * k.c[5].xyz;\n"
    "  float3 m = max(abs(g), float3(9.99999997e-07));\n"
    "  g = exp2(float3(d3d_log(m.x).x, d3d_log(m.y).x, d3d_log(m.z).x) * k.c[6].xyz);\n"
    "  float lum = dot(g, k.c[7].xyz);\n"
    "  g = lum + fma(g, float3(k.c[4].w), k.c[9].xyz);\n"
    "  g = g * k.c[8].xyz;\n"
    "  float3 y = ext ? enh_post_out(max(g, 0.0), tm) : saturate(g);\n"
    "  float3 ym = max(y, float3(9.99999997e-07));\n"
    "  float3 e = exp2(float3(d3d_log(ym.x).x, d3d_log(ym.y).x, d3d_log(ym.z).x) * k.c[8].w);\n"
    "  e = select(e, 1.055 * pow(y, 1.0 / 2.4) - 0.055, y > 1.0);\n"
    "  o.color0 = float4(e, 0.0);\n"
    "}\n";
// HDR output of the Bink movies (Shader.enh_video): the SDR to HDR conversion of Report ITU-R BT.2446-1, Method A
// (section 4.2, Table 4). The movie color of the shader (BT.709 primaries, gamma 2.4 of BT.1886) goes to BT.2020
// R'G'B' (the input of the method), then to Y'CbCr (Recommendation ITU-R BT.2020, Table 4). The method expands Y' to
// Y'HDR = (255 Y')^E, scales the chroma by 1.075 Y'HDR / Y', and gives the display light in nits up to Lmax =
// 1000 cd/m2 (SDR white: 1000 nits; sRGB 0.5: about 76 nits). The result goes back to BT.709 primaries. A color above
// the peak of the calibration is scaled down as a whole, so that its hue stays. The output is in units of paper white,
// sRGB-encoded (above 1.0: extended), the form of the back buffer of the replaced post-processing shader
// (present_enh_fs, mode 64). Constants (video_consts): c216.x 1 with HDR output, else 0 (the output does not change);
// c216.y paper white in nits; c216.z the peak in nits.
static const char video_lib[] =
    "static float3 enh_video_out(float3 e, constant PSConsts &k) {\n"
    "  if (k.c[216].x == 0.0) return e;\n"
    "  float3 l = pow(saturate(e), 2.4);\n"
    "  l = float3(0.6274040 * l.r + 0.3292820 * l.g + 0.0433136 * l.b, 0.0690970 * l.r + 0.9195400 * l.g + 0.0113612 * l.b,\n"
    "             0.0163916 * l.r + 0.0880132 * l.g + 0.8955950 * l.b);\n"
    "  float3 p = pow(max(l, 0.0), 1.0 / 2.4);\n"
    "  float y = dot(p, float3(0.2627, 0.6780, 0.0593));\n"
    "  float cb = (p.b - y) / 1.8814, cr = (p.r - y) / 1.4746;\n"
    "  float y2 = 255.0 * y;\n"
    "  float ex = y2 <= 70.0 ? (1.8712e-5 * y2 - 2.7334e-3) * y2 + 1.3141 : (2.8305e-6 * y2 - 7.4622e-4) * y2 + 1.2528;\n"
    "  float yh = y2 > 0.0 ? pow(y2, ex) : 0.0;\n"
    "  float sc = y > 0.0 ? 1.075 * yh / y : 1.0;\n"
    "  cb *= sc; cr *= sc;\n"
    "  float3 h = float3(yh + 1.4746 * cr, yh - 0.16455 * cb - 0.57135 * cr, yh + 1.8814 * cb);\n"
    "  float3 n = pow(clamp(h, 0.0, 1000.0) / 1000.0, 2.4) * 1000.0;\n"
    "  n = max(float3(1.6604910 * n.r - 0.5876411 * n.g - 0.0728499 * n.b, -0.1245505 * n.r + 1.1328999 * n.g - 0.0083494 * n.b,\n"
    "                 -0.0181508 * n.r - 0.1005789 * n.g + 1.1187297 * n.b), 0.0);\n"
    "  float m = max(n.r, max(n.g, n.b));\n"
    "  if (m > k.c[216].z) n *= k.c[216].z / m;\n"
    "  float3 v = n / k.c[216].y;\n"
    "  return select(1.055 * pow(v, 1.0 / 2.4) - 0.055, v * 12.92, v <= 0.0031308); }\n";
// renames the translated Bink shader function ps_<hash> to ps_<hash>_movie and adds a function ps_<hash> with the same
// parameters that calls it and gives its color to enh_video_out; the program stops when the translation does not
// have the expected form
static void video_msl(ShaderInfo *si) {
    char sig[64];
    snprintf(sig, sizeof sig, "static void ps_%08x(", si->hash);
    const char *src = si->msl;
    const char *pe = src && !strncmp(src, sig, strlen(sig)) ? strstr(src, ") {\n") : NULL;
    if (!pe) rt_fatal("[d3d9] the Bink movie pixel shader %08x does not have the expected form; HDR output cannot change it", si->hash);
    const char *params = src + strlen(sig);
    size_t plen = (size_t)(pe - params);
    // the arguments of the call: the last word of each parameter
    char args[1024];
    size_t an = 0;
    for (const char *p = params; p < pe;) {
        const char *q = memchr(p, ',', (size_t)(pe - p));
        if (!q) q = pe;
        const char *w = q;
        while (w > p && (w[-1] == ' ')) w--;
        const char *ws = w;
        while (ws > p && ws[-1] != ' ' && ws[-1] != '&' && ws[-1] != '*') ws--;
        if (ws == w) rt_fatal("[d3d9] the Bink movie pixel shader %08x: a parameter has no name", si->hash);
        int k = snprintf(args + an, sizeof args - an, "%s%.*s", an ? ", " : "", (int)(w - ws), ws);
        if (k < 0 || (size_t)k >= sizeof args - an) rt_fatal("[d3d9] the Bink movie pixel shader %08x: too many parameters", si->hash);
        an += (size_t)k;
        p = q < pe ? q + 1 : pe;
        while (p < pe && *p == ' ') p++;
    }
    size_t cap = strlen(src) + sizeof video_lib + 2 * plen + an + 256;
    char *m = malloc(cap);
    if (!m) rt_fatal("[d3d9] out of memory for the Bink movie pixel shader");
    int w = snprintf(m, cap, "%sstatic void ps_%08x_movie(%s\n"
                             "static void ps_%08x(%.*s) {\n  ps_%08x_movie(%s);\n  o.color0.rgb = enh_video_out(o.color0.rgb, k);\n}\n",
                     video_lib, si->hash, params, si->hash, (int)plen, params, si->hash, args);
    if (w < 0 || (size_t)w >= cap) rt_fatal("[d3d9] the Bink movie pixel shader %08x source does not fit", si->hash);
    free(si->msl);
    si->msl = m;
}
// Soft shadows of the modulated shadow projection with an exponential shadow map (Shader.enh_esm). The game's shader
// (TModShadowProjectionPixelShader, point light, F4SampleESM; the translation of its bytecode was read): the scene
// depth (SceneColorTexture.w, MinZ_MaxZRatio) gives the position of the pixel; ScreenToShadowMatrix gives the shadow
// map position st (texels: x ShadowBufferSize.xy) and the receiver depth zr; the shadow map stores exp(d) of the
// occluder depth d; a bilinear mix of 4 texels (enh_esm_bl) gives occ; the shadow is
// saturate(max((occ x exp(-min(zr, 0.999)))^OverDarkeningFactor.x, OverDarkeningFactor.y))^2, the light falloff
// (LightPosition, FalloffParameters) mixes ShadowModulateColor in, and the shadow mixes the result toward 1.
// The replacement keeps all of this and changes occ only (enh_esm_soft), as percentage-closer soft shadows (PCSS):
// 1. A blocker search: ESM_TAPS texels in a disc of ESM_SEARCH texels around st; the mean depth zb of the texels in
//    front of the receiver (d < zr - ESM_BIAS).
// 2. The penumbra width w = ESM_LIGHT x (zr - zb) / zb texels (at most ESM_WMAX): wide far from the occluder, narrow
//    at contact.
// 3. occ is the mean of enh_esm_bl at st and at ESM_TAPS points of a disc of radius w (an exponential shadow map
//    filters linearly). A pixel with no blocker, or w < 1 texel, keeps the game's occ.
// The disc turns by a noise angle of the pixel (and of the MetalFX jitter phase, PSConsts.vpos_k.z), so that MetalFX
// mixes the taps of several frames. UNCONFIRMED tuning (ESM_LIGHT, ESM_WMAX, ESM_SEARCH): no screen capture was compared.
#define ESM_TAPS 12
#define ESM_SEARCH 8.0f
#define ESM_LIGHT 24.0f
#define ESM_WMAX 8.0f
#define ESM_BIAS 0.002f
static const char esm_lib[] =
    "constant float2 enh_esm_disc[12] = {float2(-0.326, -0.406), float2(-0.840, -0.074), float2(-0.696, 0.457),\n"
    "  float2(-0.203, 0.621), float2(0.962, -0.195), float2(0.473, -0.480), float2(0.519, 0.767), float2(0.185, -0.893),\n"
    "  float2(0.507, 0.064), float2(0.896, 0.412), float2(-0.322, -0.933), float2(-0.792, -0.598)};\n"
    "static float enh_esm_tap(texture2d<float> t, sampler s, float2 q, float2 inv) { return t.sample(s, q * inv, level(0.0)).x; }\n"
    // the bilinear mix of the game's shader: the texels at floor(st) +- 0.5, the weights fract(st)
    "static float enh_esm_bl(texture2d<float> t, sampler s, float2 st, float2 inv) {\n"
    "  float2 f = fract(st), b = st - f;\n"
    "  float a = mix(enh_esm_tap(t, s, b + float2(-0.5, -0.5), inv), enh_esm_tap(t, s, b + float2(-0.5, 0.5), inv), f.y);\n"
    "  float c = mix(enh_esm_tap(t, s, b + float2(0.5, -0.5), inv), enh_esm_tap(t, s, b + float2(0.5, 0.5), inv), f.y);\n"
    "  return mix(a, c, f.x); }\n"
    "static float enh_esm_soft(texture2d<float> t, sampler s, float2 st, float zr, float2 inv, float2 vp, float ph,\n"
    "                          float search, float light, float wmax, float bias) {\n"
    "  float n = fract(52.9829189 * fract(dot(vp + 5.588238 * ph, float2(0.06711056, 0.00583715))));\n"
    "  float an = 6.2831853 * n, ca = cos(an), sa = sin(an);\n"
    "  float2x2 rot = float2x2(float2(ca, sa), float2(-sa, ca));\n"
    "  float zs = 0.0, nb = 0.0;\n"
    "  for (int i = 0; i < 12; i++) {\n"
    "    float d = log(max(enh_esm_tap(t, s, st + rot * enh_esm_disc[i] * search, inv), 1e-30));\n"
    "    if (d < zr - bias) { zs += d; nb += 1.0; }\n"
    "  }\n"
    "  float occ = enh_esm_bl(t, s, st, inv);\n"
    "  if (nb == 0.0) return occ;\n"
    "  float zb = zs / nb;\n"
    "  float w = min(light * (zr - zb) / max(zb, 1e-3), wmax);\n"
    "  if (!(w >= 1.0)) return occ;\n"
    "  for (int i = 0; i < 12; i++) occ += enh_esm_bl(t, s, st + rot * enh_esm_disc[i] * w, inv);\n"
    "  return occ / 13.0; }\n";
// renames the translated shader function ps_<hash> to ps_<hash>_esm_hard and adds a function ps_<hash> with the same
// parameters that computes the game's result with enh_esm_soft; the program stops when the shader does not have the
// expected form
static void esm_msl(const Shader *s, ShaderInfo *si) {
    Ctab c;
    int r[ESM_NCONST];
    if (!ctab_of(s->tok, s->ntok, &c)) rt_fatal("[d3d9] the modulated shadow pixel shader %08x has no constant table", si->hash);
    for (int i = 0; i < ESM_NCONST; i++) {
        r[i] = ctab_reg(&c, esm_const[i].n, esm_const[i].set);
        int span = (i == ESM_STW || i == ESM_STS) ? 4 : 1;
        if (r[i] < 0 || (esm_const[i].set == 2 && r[i] + span > PS_CONST_F) || (esm_const[i].set == 3 && r[i] > 15))
            rt_fatal("[d3d9] the modulated shadow pixel shader %08x: %s is not in its constant table", si->hash, esm_const[i].n);
    }
    char sig[64], tsc[48], tsd[48];
    snprintf(sig, sizeof sig, "static void ps_%08x(", si->hash);
    snprintf(tsc, sizeof tsc, "texture2d<float> tex%d, sampler smp%d", r[ESM_SC], r[ESM_SC]);
    snprintf(tsd, sizeof tsd, "texture2d<float> tex%d, sampler smp%d", r[ESM_SD], r[ESM_SD]);
    const char *src = si->msl;
    const char *pe = src && !strncmp(src, sig, strlen(sig)) ? strstr(src, ") {\n") : NULL;
    if (!pe || !strstr(src, tsc) || !strstr(src, tsd) || strstr(src, tsc) > pe || strstr(src, tsd) > pe || !strstr(src, "in.TEXCOORD0"))
        rt_fatal("[d3d9] the modulated shadow pixel shader %08x does not have the expected form; soft shadows cannot change it", si->hash);
    const char *params = src + strlen(sig);
    size_t plen = (size_t)(pe - params);
    char body[4096];
    int bn = snprintf(body, sizeof body,
        "  float2 sp = in.TEXCOORD0.xy * d3d_rcp(in.TEXCOORD0.w).x;\n"
        "  float2 uv = fma(sp, k.c[%d].xy, k.c[%d].wz);\n"
        "  float sw = tex%d.sample(smp%d, uv, bias(k.lod_bias[%d][%d])).w;\n"
        "  float z = d3d_rcp(fma(sw, k.c[%d].z, -k.c[%d].w)).x;\n"
        "  float3 p = float3(sp * z, z);\n"
        "  float4 P = k.c[%d] * p.x + k.c[%d] * p.y + k.c[%d] * p.z + k.c[%d];\n"
        "  float2 st = P.xy * d3d_rcp(P.w).x * k.c[%d].xy;\n"
        "  float occ = enh_esm_soft(tex%d, smp%d, st, min(P.z, 0.999), 1.0 / k.c[%d].xy, in.vpos.xy, k.vpos_k.z,\n"
        "                           %.1f, %.1f, %.1f, %.4f);\n"
        "  float e = P.z - 0.999 >= 0.0 ? 0.368247509 : exp2(P.z * -1.44269502);\n"
        "  float s0 = occ * e;\n"
        "  float ls = abs(s0) + -9.99999997e-07 >= 0.0 ? d3d_log(abs(s0)).x : -19.9315681;\n"
        "  float sh = saturate(max(exp2(ls * k.c[%d].x), k.c[%d].y));\n"
        "  sh *= sh;\n"
        "  float3 wp = k.c[%d].xyz * p.x + k.c[%d].xyz * p.y + k.c[%d].xyz * p.z + k.c[%d].xyz;\n"
        "  float3 dl = (k.c[%d].xyz - wp) * k.c[%d].w;\n"
        "  float x = max(fma(sqrt(dot(dl, dl)), k.c[%d].y, k.c[%d].z), 0.0);\n"
        "  float lf = 0.999999 - x * x >= 0.0 ? d3d_log(1.0 - x * x).x : -19.9315681;\n"
        "  float fall = exp2(lf * k.c[%d].x);\n"
        "  float4 m = fma(float4(fall), k.c[%d] - 1.0, float4(1.0));\n"
        "  o.color0 = fma(float4(sh), 1.0 - m, m);\n",
        r[ESM_SPSB], r[ESM_SPSB], r[ESM_SC], r[ESM_SC], r[ESM_SC] >> 2, r[ESM_SC] & 3, r[ESM_MZ], r[ESM_MZ],
        r[ESM_STS], r[ESM_STS] + 1, r[ESM_STS] + 2, r[ESM_STS] + 3, r[ESM_SBS],
        r[ESM_SD], r[ESM_SD], r[ESM_SBS], (double)ESM_SEARCH, (double)ESM_LIGHT, (double)ESM_WMAX, (double)ESM_BIAS,
        r[ESM_OD], r[ESM_OD], r[ESM_STW], r[ESM_STW] + 1, r[ESM_STW] + 2, r[ESM_STW] + 3, r[ESM_LP], r[ESM_LP],
        r[ESM_FP], r[ESM_FP], r[ESM_FP], r[ESM_SMC]);
    if (bn < 0 || (size_t)bn >= sizeof body) rt_fatal("[d3d9] the modulated shadow pixel shader %08x: the code does not fit", si->hash);
    size_t cap = strlen(src) + sizeof esm_lib + 2 * plen + (size_t)bn + 256;
    char *m = malloc(cap);
    if (!m) rt_fatal("[d3d9] out of memory for the modulated shadow pixel shader");
    int w = snprintf(m, cap, "%sstatic void ps_%08x_esm_hard(%s\nstatic void ps_%08x(%.*s) {\n%s}\n",
                     esm_lib, si->hash, params, si->hash, (int)plen, params, body);
    if (w < 0 || (size_t)w >= cap) rt_fatal("[d3d9] the modulated shadow pixel shader %08x source does not fit", si->hash);
    free(si->msl);
    si->msl = m;
    LOG_ONCE("[d3d9] modulated shadows (exponential shadow map, pixel shader %08x): soft shadows, %d blocker search texels "
             "in %.0f texels, penumbra up to %.0f texels", si->hash, ESM_TAPS, (double)ESM_SEARCH, (double)ESM_WMAX);
}
// replaces the body function of a translated UberPostProcess shader (Shader.enh_post); the program stops when the
// translation does not have the expected form
static void post_rv_msl(ShaderInfo *si);
static void post_msl(const Shader *s, ShaderInfo *si) {
    if (s->enh_post == 2) { post_rv_msl(si); return; }
    char sig[256];
    snprintf(sig, sizeof sig, "static void ps_%08x(thread PSRegs &in, thread PSORegs &o, constant PSConsts &k, "
             "texture2d<float> tex0, sampler smp0, texture2d<float> tex1, sampler smp1) {", si->hash);
    if (!si->msl || strncmp(si->msl, sig, strlen(sig)) != 0 || si->samplers != 3u || si->max_const_f > 10)
        rt_fatal("[d3d9] the UberPostProcess pixel shader %08x does not have the expected form (samplers 0x%x, constants %d); "
                 "GT7 tone mapping and HDR output cannot replace it", si->hash, si->samplers, si->max_const_f);
    static const char gt7[] = ENH_GT7_MSL;
    size_t n = sizeof gt7 + sizeof post_body + strlen(sig) + 16;
    char *m = malloc(n);
    if (!m) rt_fatal("[d3d9] out of memory for the UberPostProcess shader");
    int w = snprintf(m, n, "%s", gt7);
    if (w < 0 || (size_t)w >= n) rt_fatal("[d3d9] the UberPostProcess shader source does not fit");
    int w2 = snprintf(m + w, n - (size_t)w, post_body, sig);
    if (w2 < 0 || (size_t)w2 >= n - (size_t)w) rt_fatal("[d3d9] the UberPostProcess shader source does not fit");
    free(si->msl);
    si->msl = m;
    si->max_const_f = 10;
}
// The changes to a post-processing shader of Singularity (Shader.enh_post 2), with the tone constants of post_consts
// (TM in c216 .. c219: the output curve; c220 .. c223: the curve with the target at paper white). With tone mapping
// and HDR output off (TM mode 0) the shader does not change its result. Else the tone curve replaces the clip of the
// game to 0 .. 1. The final clip is the statement "rA.xyz = (saturate(float4(...))).xyz;" that comes before the gamma
// of GammaColorScaleAndInverse (the next statement reads rA through "max(rA, ...)", the statement after it is a
// d3d_log). The changes:
// - The color clips (three components) between the scene sample and the final clip keep values above 1.0
//   (enh_open). The color grade of the game (black level, contrast, desaturation, vignette, color scale and overlay)
//   thus works on the HDR range of the scene.
// - The final clip gives the value of the curve with the target at paper white (GT7 tone mapping, mode 1), or the
//   clip of the game without GT7 tone mapping. The value is from 0 to 1 (1 = paper white) and goes to the gamma and
//   the color look-up tables of the game.
// - HDR output (mode 8): the same graded value gives the gain Y(output curve) / Y(SDR value). The color of the scene
//   before the HUD gets this gain (in linear light), and above 1.0 it is sRGB-encoded (present_enh_fs, mode 64,
//   decodes it). The HUD stays at paper white.
static const char post_rv_lib[] =
    "static float3 enh_post_out(float3 x, TM tm) {\n"
    "  float3 v = x * tm.paper;\n"
    "  v = float3(0.6274040 * v.r + 0.3292820 * v.g + 0.0433136 * v.b, 0.0690970 * v.r + 0.9195400 * v.g + 0.0113612 * v.b,\n"
    "             0.0163916 * v.r + 0.0880132 * v.g + 0.8955950 * v.b);\n"
    "  float vm = max(v.r, max(v.g, v.b));\n"
    "  float3 o = (tm.mode & 1u) != 0u ? gt7(v, tm) : (vm > tm.target ? v * (tm.target / vm) : v);\n"
    "  o = float3(1.6604910 * o.r - 0.5876411 * o.g - 0.0728499 * o.b, -0.1245505 * o.r + 1.1328999 * o.g - 0.0083494 * o.b,\n"
    "             -0.0181508 * o.r - 0.1005789 * o.g + 1.1187297 * o.b);\n"
    "  return max(o, 0.0) / tm.paper; }\n"
    "static TM enh_tm_at(constant PSConsts &k, int i) {\n"
    "  TM tm;\n"
    "  tm.mode = as_type<uint>(k.c[i].x); tm.paper = k.c[i].y; tm.target = k.c[i].z; tm.target_i = k.c[i].w;\n"
    "  tm.kA = k.c[i + 1].x; tm.kB = k.c[i + 1].y; tm.kC = k.c[i + 1].z; tm.mid = k.c[i + 1].w;\n"
    "  tm.lin = k.c[i + 2].x; tm.toe = k.c[i + 2].y; tm.blend = k.c[i + 2].z; tm.fade0 = k.c[i + 2].w;\n"
    "  tm.fade1 = k.c[i + 3].x; tm.rel = k.c[i + 3].y; tm.w = k.c[i + 3].z; tm.h = k.c[i + 3].w;\n"
    "  return tm; }\n"
    "static float enh_y(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }\n"
    // a color clip before the final clip: no clip at 1.0 with tone mapping or HDR output, else the clip of the game
    "static float4 enh_open(float4 v, TM tm) { return (tm.mode & 9u) != 0u ? max(v, 0.0) : saturate(v); }\n"
    // the final clip: the SDR value (0 .. 1); *gain = the HDR gain of the pixel (1.0 without HDR output)
    "static float4 enh_tonemap(float4 v, TM tm, TM tms, thread float &gain) {\n"
    "  if ((tm.mode & 9u) == 0u) return saturate(v);\n"
    "  float3 g = max(v.rgb, 0.0);\n"
    "  float3 sv = saturate((tms.mode & 1u) != 0u ? enh_post_out(g, tms) : g);\n"
    "  if ((tm.mode & 8u) != 0u) {\n"
    "    float ys = enh_y(sv);\n"
    "    gain = ys > 1e-6 ? max(enh_y(enh_post_out(g, tm)) / ys, 0.0) : 1.0;\n"
    "  }\n"
    "  return float4(sv, saturate(v.w)); }\n"
    // the gamma-encoded color of the scene before the HUD with the HDR gain
    "static float4 enh_up(float4 e, float gain) {\n"
    "  if (gain == 1.0) return e;\n"
    "  float3 c = saturate(e.rgb);\n"
    "  float3 l = select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045) * gain;\n"
    "  return float4(select(1.055 * pow(l, 1.0 / 2.4) - 0.055, l * 12.92, l <= 0.0031308), e.w); }\n";
// the end of the statement that starts at p (a translated statement is one line)
static const char *stmt_end(const char *p) { const char *e = strstr(p, ";\n"); return e ? e + 2 : NULL; }
// needle in the statement [p, e), or NULL
static const char *in_stmt(const char *p, const char *e, const char *needle) {
    size_t n = strlen(needle);
    for (const char *q = p; q + n <= e; q++) if (!memcmp(q, needle, n)) return q;
    return NULL;
}
// A color clip: the statement [p, e) is "    rN.MMM = (saturate(float4(X))).MMM;\n" with a mask MMM of three
// components. The result is 1 with *dest = the end of "    rN.MMM", *x and *xe = the expression X and *reg = "rN"; else 0.
static int clip3(const char *p, const char *e, const char **dest, const char **x, const char **xe, char reg[16]) {
    static const char mid[] = " = (saturate(float4(";
    const size_t ml = sizeof mid - 1;
    const char *q = p;
    while (q < e && *q == ' ') q++;
    if (q >= e || *q != 'r') return 0;
    const char *r = q + 1;
    while (r < e && *r >= '0' && *r <= '9') r++;
    if (r == q + 1 || r - q > 5 || e - r < 4 || *r != '.') return 0;
    for (int i = 1; i <= 3; i++) if (r[i] != 'x' && r[i] != 'y' && r[i] != 'z' && r[i] != 'w') return 0;
    const char *d = r + 4;
    if ((size_t)(e - d) < ml + 9 || memcmp(d, mid, ml)) return 0;
    const char *t = e - 9;   // ")))." MMM ";\n"
    if (memcmp(t, "))).", 4) || memcmp(t + 4, r + 1, 3) || memcmp(t + 7, ";\n", 2) || t <= d + ml) return 0;
    *dest = d; *x = d + ml; *xe = t;
    snprintf(reg, 16, "%.*s", (int)(r - q), q);
    return 1;
}
static void post_rv_msl(ShaderInfo *si) {
    char sig[64];
    snprintf(sig, sizeof sig, "static void ps_%08x(", si->hash);
    const char *src = si->msl;
    const char *body = src && !strncmp(src, sig, strlen(sig)) ? strstr(src, ") {\n") : NULL;
    if (!body) rt_fatal("[d3d9] the post-processing pixel shader %08x does not have the expected form; GT7 tone mapping and "
                        "HDR output cannot change it", si->hash);
    body += 4;
    // the statements to change: one sample of the scene, the color clips after it, one final clip, one output of the color
    const char *scene = NULL, *fin = NULL, *out = NULL;
    size_t nscene = 0, nfin = 0, nout = 0;
    for (const char *p = body; *p;) {
        const char *e = stmt_end(p);
        if (!e) break;
        if (in_stmt(p, e, " = float4(") && in_stmt(p, e, "(tex0.sample(smp0, ")) { scene = p; nscene++; }
        if (!strncmp(p, "    o.color0.xyz = (float4(fma(r", 32)) { out = p; nout++; }
        const char *dest, *x, *xe; char reg[16];
        const char *e1 = clip3(p, e, &dest, &x, &xe, reg) ? stmt_end(e) : NULL;
        const char *e2 = e1 ? stmt_end(e1) : NULL;
        if (e2) {
            char use[24];
            snprintf(use, sizeof use, "(float4(max(%s, ", reg);
            if (in_stmt(e, e1, use) && in_stmt(e1, e2, " = (float4(d3d_log(")) { fin = p; nfin++; }
        }
        p = e;
    }
    if (nscene != 1 || nfin != 1 || nout != 1 || !(scene < fin && fin < out))
        rt_fatal("[d3d9] the post-processing pixel shader %08x does not have the expected form (%zu scene samples, %zu final "
                 "clips, %zu outputs); GT7 tone mapping and HDR output cannot change it", si->hash, nscene, nfin, nout);
    // the output: "    o.color0.xyz = (float4(fma(rN, ..." -> "fma(enh_up(rN, enh_gain), ..."
    const char *oreg = out + 31, *oend = oreg;
    while (*oend == 'r' || (*oend >= '0' && *oend <= '9')) oend++;
    if (*oend != ',' || oend - oreg < 2)
        rt_fatal("[d3d9] the post-processing pixel shader %08x: the output does not have the expected form", si->hash);
    static const char gt7[] = ENH_GT7_MSL;
    size_t cap = sizeof gt7 + sizeof post_rv_lib + strlen(src) * 2 + 4096;
    char *m = malloc(cap);
    if (!m) rt_fatal("[d3d9] out of memory for the post-processing shader %08x", si->hash);
    size_t w = 0;
#define PUT(str, len) do { size_t l_ = (len); if (l_ >= cap - w) rt_fatal("[d3d9] the post-processing shader %08x source does not fit", si->hash); memcpy(m + w, (str), l_); w += l_; m[w] = 0; } while (0)
    PUT(gt7, sizeof gt7 - 1);
    PUT(post_rv_lib, sizeof post_rv_lib - 1);
    PUT(src, (size_t)(body - src));
    static const char init[] = "    TM enh_tm = enh_tm_at(k, 216), enh_tms = enh_tm_at(k, 220);\n    float enh_gain = 1.0;\n";
    PUT(init, sizeof init - 1);
    for (const char *p = body; *p;) {
        const char *e = stmt_end(p);
        if (!e) { PUT(p, strlen(p)); break; }
        const char *dest, *x, *xe; char reg[16];
        if (p == out) {
            PUT(p, (size_t)(oreg - p));
            PUT("enh_up(", 7);
            PUT(oreg, (size_t)(oend - oreg));
            PUT(", enh_gain)", 11);
            PUT(oend, (size_t)(e - oend));
        } else if (p > scene && p <= fin && clip3(p, e, &dest, &x, &xe, reg)) {
            // "    rN.MMM = (saturate(float4(X))).MMM;\n" -> "    rN.MMM = (enh_open(float4(X), enh_tm)).MMM;\n" or,
            // for the final clip, "    rN.MMM = (enh_tonemap(float4(X), enh_tm, enh_tms, enh_gain)).MMM;\n"
            static const char op[] = " = (enh_open(float4(", tp[] = " = (enh_tonemap(float4(";
            static const char oc[] = "), enh_tm)).", tc[] = "), enh_tm, enh_tms, enh_gain)).";
            int f = p == fin;
            PUT(p, (size_t)(dest - p));
            PUT(f ? tp : op, f ? sizeof tp - 1 : sizeof op - 1);
            PUT(x, (size_t)(xe - x));
            PUT(f ? tc : oc, f ? sizeof tc - 1 : sizeof oc - 1);
            PUT(xe + 4, (size_t)(e - (xe + 4)));
        } else PUT(p, (size_t)(e - p));
        p = e;
    }
#undef PUT
    free(si->msl);
    si->msl = m;
}
// the options of each compilation of a game shader (the shader list compiles with the same options, so that its
// results are in the Metal shader cache for the compilations of the game)
static MTLCompileOptions *fn_options(void) {
    MTLCompileOptions *o = [MTLCompileOptions new];
    o.mathMode = MTLMathModeSafe;
    return o;
}
// The compilation runs in the background (Metal compiles on its own threads). The function is ready after
// fn_wait. A pixel shader starts its compilation when the game creates it, so the compilation runs during the
// load and not at the first draw. The vertex and pixel stages of one draw compile at the same time.
static D3D9Fn *compile_fn(Device *d, char *src, const char *entry, const char *what, uint32_t hash, const ShaderInfo *si) {
    D3D9Fn *e = [D3D9Fn new];
    e->fid = ++d->next_fid;
    e->what = what; e->hash = hash;
    if (si) { e->samplers = si->samplers; memcpy(e->stype, si->sampler_type, 16); }
    if (!src) { rt_log("[d3d9] out of memory generating %s %08x", what, hash); return e; }
    NSString *s = [[NSString alloc] initWithBytesNoCopy:src length:strlen(src) encoding:NSUTF8StringEncoding freeWhenDone:YES];
    if (!s) { free(src); rt_log("[d3d9] %s %08x: generated source is not UTF-8", what, hash); return e; }
    MTLCompileOptions *o = fn_options();
    const char *dump = getenv("D3D9_MSL_DIR");
    if (dump && *dump) {
        char path[1024]; snprintf(path, sizeof path, "%s/%s_%08x_%llu.metal", dump, what, hash, (unsigned long long)e->fid);
        NSError *werr = nil;
        if (![s writeToFile:@(path) atomically:NO encoding:NSUTF8StringEncoding error:&werr])
            LOG_ONCE("[d3d9] D3D9_MSL_DIR: cannot write %s: %s", path, werr.localizedDescription.UTF8String);
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    if (!done) rt_fatal("[d3d9] cannot create a semaphore for a shader compilation");
    e->pending = done;
    D3D9Fn *strong_e = e;   // the block keeps the object alive until the compilation is complete
    NSString *ename = @(entry);
    [d->mtl newLibraryWithSource:s options:o completionHandler:^(id<MTLLibrary> lib, NSError *err) {
        if (!lib) rt_log("[d3d9] %s %08x did not compile: %s", what, hash, err.localizedDescription.UTF8String);
        else {
            if (err) rt_log("[d3d9] %s %08x compiled with warnings: %s", what, hash, err.localizedDescription.UTF8String);
            strong_e->fn = [lib newFunctionWithName:ename];
            if (!strong_e->fn) rt_log("[d3d9] %s %08x has no entry point %s", what, hash, ename.UTF8String);
        }
        dispatch_semaphore_signal(done);   // publishes fn to the thread in fn_wait
    }];
    d->stat_cc++;
    return e;
}
// wait until the compilation of f is complete; the time that the render thread waits counts as compile time
static void fn_wait(Device *d, D3D9Fn *f) {
    if (!f || !f->pending) return;
    uint64_t t0 = now_ns();
    dispatch_semaphore_wait(f->pending, DISPATCH_TIME_FOREVER);
    f->pending = nil;
    uint64_t dt = now_ns() - t0;
    d->stat_cc_ns += dt; if (dt > d->stat_cc_max) d->stat_cc_max = dt;
    d->fr_cc++; d->fr_cc_ns += dt;
    if (rt_verbose && dt > 5000000ull) rt_log("[d3d9] frame %u waited %.1f ms for the compilation of %s %08x", d->frame, dt / 1e6, f->what, f->hash);
}
// ---------------- shader list ----------------
// Metal keeps the result of each compilation from source in its shader cache on disk (one cache for the app), and a
// compilation of the same source in a later run then takes less than 1 ms. In the first run, and in the first run
// after a change of the generated source, the cache does not have the result. The game creates some shaders at their
// first use (Singularity creates the shaders of the main menu when the start menu changes to the main menu), and
// vertex shaders compile at their first draw (the input layout is part of the source). The frame of that first use
// then waits 50 to 180 ms for each compilation.
//
// The shader list (<data root>/ShaderList.bin) records the bytecode and the variant of each vertex and pixel shader
// that the game compiles. At the first device of the process, a background queue translates each entry of the list
// and compiles it with the options of the game's compilations. The results go only into the Metal shader cache. When
// the game then creates the shader, its compilation gets the result from the cache.
//
// The pipeline states have the same problem: without a result in the Metal shader cache, a pipeline state takes 40
// to 60 ms at its first draw. The list therefore also records each pipeline state that the game creates (its key,
// with the two stages as identifiers of their list entries). When both stages of a pipeline state are compiled, the
// background queue creates it, and the result also goes into the Metal shader cache. The list keeps the order of the
// first use, so the shaders and pipeline states of the start screen come first.
//
// File: the header (SL_MAGIC, SL_VERSION, sizeof(SLHead)), then for each entry an SLHead followed by ntok 32-bit
// words. The words are the bytecode tokens (kinds 0 and 1), the FFVSKey or FFPSKey (kinds 2 and 3), or the PSOKey
// (kind 4). At the first device, the valid entries are written to a new file (a temporary file, then rename), so
// that an entry that a stopped process did not complete is removed. New entries are added at the end.
#define SL_MAGIC 0x54534C53u            // "SLST"
#define SL_VERSION 2u
#define SL_MAX_TOK (1u << 18)           // tokens of one shader (the bytecode limit of create_shader is 1 << 20 bytes)
#define SL_MAX_ENTRIES 8192u
#define SL_MAX_FILE (256ull << 20)
#define SL_WORDS(t) ((uint32_t)((sizeof(t) + 3) / 4))
typedef struct {
    // kind 0: vertex shader (vs_fn), 1: pixel shader (ps_fn), 2: fixed-function vertex stage (ff_vs_fn),
    // 3: fixed-function pixel stage (ff_ps_fn), 4: pipeline state (pso_get; PSOKey.vid and pid: the sl_rec_id of
    // the entries of its vertex and pixel stage)
    uint8_t kind, points, flat, sprite;
    uint16_t present, pad;
    uint8_t cls[16];
    ShaderVariant var;
    uint32_t ntok;
} SLHead;
// the number of words of an entry of this kind; 0: any number from 1 to SL_MAX_TOK (bytecode)
static uint32_t sl_words(uint8_t kind) {
    return kind == 2 ? SL_WORDS(FFVSKey) : kind == 3 ? SL_WORDS(FFPSKey) : kind == 4 ? SL_WORDS(PSOKey) : 0;
}
// the identifier of an entry: FNV-1a over its bytes (never 0)
static uint64_t sl_rec_id(const void *rec, size_t len) {
    const uint8_t *b = rec;
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < len; i++) { h ^= b[i]; h *= 0x100000001b3ull; }
    return h ? h : 1;
}
const char *rt_data_root(void);   // handles.h: the folder of the settings
static struct {
    pthread_mutex_t mu;
    int started;
    FILE *f;                       // NULL: no entries are added (no list, or a write failed; logged)
    NSMutableSet *seen;            // the entries of the file (SLHead and tokens)
    char path[1024];
} sl = {PTHREAD_MUTEX_INITIALIZER};
// adds an entry (h and the words: all bytes set, also the padding) when the list does not have it; returns the
// identifier of the entry
static uint64_t sl_add(const SLHead *h, const uint32_t *tok) {
    NSMutableData *rec = [NSMutableData dataWithBytes:h length:sizeof *h];
    [rec appendBytes:tok length:(size_t)h->ntok * 4];
    uint64_t id = sl_rec_id(rec.bytes, rec.length);
    pthread_mutex_lock(&sl.mu);
    if (sl.f) {
        if (![sl.seen containsObject:rec] && sl.seen.count < SL_MAX_ENTRIES) {
            [sl.seen addObject:rec];
            if (fwrite(rec.bytes, 1, rec.length, sl.f) != rec.length || fflush(sl.f) != 0) {
                rt_log("[d3d9] shader list %s: write failed (%s); no more entries are added", sl.path, strerror(errno));
                fclose(sl.f); sl.f = NULL;
            }
        }
    }
    pthread_mutex_unlock(&sl.mu);
    return id;
}
static uint64_t sl_add_vs(const Shader *vs, const uint8_t *cls, uint16_t present, int points) {
    if (vs->ntok > SL_MAX_TOK) return 0;
    SLHead h; memset(&h, 0, sizeof h);
    h.kind = 0; h.points = (uint8_t)points; h.present = present; memcpy(h.cls, cls, 16); h.ntok = vs->ntok;
    return sl_add(&h, vs->tok);
}
static uint64_t sl_add_ps(const Shader *ps, const ShaderVariant *v, int flat, int sprite) {
    if (ps->ntok > SL_MAX_TOK) return 0;
    SLHead h; memset(&h, 0, sizeof h);
    h.kind = 1; h.flat = (uint8_t)flat; h.sprite = (uint8_t)sprite; h.var = *v; h.ntok = ps->ntok;
    return sl_add(&h, ps->tok);
}
static uint64_t sl_add_ffvs(const FFVSKey *k, const uint8_t *cls, uint16_t present, int points) {
    uint32_t w[SL_WORDS(FFVSKey)] = {0};
    memcpy(w, k, sizeof *k);
    SLHead h; memset(&h, 0, sizeof h);
    h.kind = 2; h.points = (uint8_t)points; h.present = present; memcpy(h.cls, cls, 16); h.ntok = SL_WORDS(FFVSKey);
    return sl_add(&h, w);
}
static uint64_t sl_add_ffps(const FFPSKey *k, int flat, int sprite) {
    uint32_t w[SL_WORDS(FFPSKey)] = {0};
    memcpy(w, k, sizeof *k);
    SLHead h; memset(&h, 0, sizeof h);
    h.kind = 3; h.flat = (uint8_t)flat; h.sprite = (uint8_t)sprite; h.ntok = SL_WORDS(FFPSKey);
    return sl_add(&h, w);
}
// k: the key of pso_get (zeroed with memset, padding included); vid and pid: the entries of its stages
static void sl_add_pso(const PSOKey *k, uint64_t vid, uint64_t pid) {
    uint32_t w[SL_WORDS(PSOKey)] = {0};
    PSOKey e = *k;
    e.vid = vid; e.pid = pid;
    memcpy(w, &e, sizeof e);
    SLHead h; memset(&h, 0, sizeof h);
    h.kind = 4; h.ntok = SL_WORDS(PSOKey);
    sl_add(&h, w);
}
// the source of an entry of kind 0 to 3, the same as the source of vs_fn, ps_fn, ff_vs_fn or ff_ps_fn for that stage;
// NULL when it does not translate
static char *sl_source(const SLHead *h, const uint32_t *tok) {
    ShaderInfo si;
    memset(&si, 0, sizeof si);
    char *src = NULL;
    if (h->kind == 0) {
        if (d3d9_translate_shader(tok, h->ntok, NULL, &si)) src = vs_entry(&si, 0, h->cls, h->present, h->points);
    } else if (h->kind == 2) {
        FFVSKey k; memcpy(&k, tok, sizeof k);
        if (d3d9_ffvs(&k, &si)) src = vs_entry(&si, 1, h->cls, h->present, h->points);
    } else if (h->kind == 3) {
        FFPSKey k; memcpy(&k, tok, sizeof k);
        if (d3d9_ffps(&k, &si)) src = ps_entry(&si, 1, h->flat, h->sprite, 0, -1);
    } else {
        Shader s = {0};
        s.ps = 1; s.tok = (uint32_t *)tok; s.ntok = h->ntok;
        shader_roles(&s);
        if (d3d9_translate_shader(tok, h->ntok, &h->var, &si)) {
            if (s.enh_post) post_msl(&s, &si);
            else if (s.enh_video) video_msl(&si);
            else if (s.enh_esm) esm_msl(&s, &si);
            src = ps_entry(&si, 0, h->flat, h->sprite, 0, -1);
        }
    }
    free(si.msl);
    return src;
}
// reads the list, writes its valid entries to a new file that stays open for new entries, and starts the background
// compilations (at most half of the compilation threads of Metal, so that the game's own compilations also run)
static MTLRenderPipelineDescriptor *pso_desc(const PSOKey *k, id<MTLFunction> vfn, id<MTLFunction> pfn);
static void sl_start(id<MTLDevice> dev) {
    pthread_mutex_lock(&sl.mu);
    if (sl.started) { pthread_mutex_unlock(&sl.mu); return; }
    sl.started = 1;
    sl.seen = [NSMutableSet new];
    NSMutableArray<NSData *> *recs = [NSMutableArray new];
    snprintf(sl.path, sizeof sl.path, "%s/ShaderList.bin", rt_data_root());
    FILE *f = fopen(sl.path, "rb");
    if (!f && errno != ENOENT) rt_log("[d3d9] shader list %s: cannot open (%s); a new list starts", sl.path, strerror(errno));
    if (f) {
        struct stat st;
        uint32_t fh[3];
        if (fstat(fileno(f), &st) != 0 || (unsigned long long)st.st_size > SL_MAX_FILE)
            rt_log("[d3d9] shader list %s: larger than %llu bytes or unreadable; a new list starts", sl.path, SL_MAX_FILE);
        else if (fread(fh, 4, 3, f) != 3 || fh[0] != SL_MAGIC || fh[1] != SL_VERSION || fh[2] != sizeof(SLHead))
            rt_log("[d3d9] shader list %s: not a list of this runtime version; a new list starts", sl.path);
        else for (;;) {
            SLHead h;
            size_t r = fread(&h, 1, sizeof h, f);
            if (r == 0 && feof(f)) break;
            if (r != sizeof h || h.kind > 4 || !h.ntok || h.ntok > SL_MAX_TOK ||
                (sl_words(h.kind) && h.ntok != sl_words(h.kind)) || recs.count >= SL_MAX_ENTRIES) {
                rt_log("[d3d9] shader list %s: entry %lu is not complete or not valid; the entries after it are removed",
                       sl.path, (unsigned long)recs.count);
                break;
            }
            NSMutableData *rec = [NSMutableData dataWithLength:sizeof h + (size_t)h.ntok * 4];
            memcpy(rec.mutableBytes, &h, sizeof h);
            if (fread((uint8_t *)rec.mutableBytes + sizeof h, 4, h.ntok, f) != h.ntok) {
                rt_log("[d3d9] shader list %s: entry %lu is not complete; it is removed", sl.path, (unsigned long)recs.count);
                break;
            }
            if (![sl.seen containsObject:rec]) { [sl.seen addObject:rec]; [recs addObject:rec]; }
        }
        fclose(f);
    }
    char tmp[1040];
    snprintf(tmp, sizeof tmp, "%s.tmp", sl.path);
    FILE *w = fopen(tmp, "wb");
    const uint32_t fh[3] = {SL_MAGIC, SL_VERSION, (uint32_t)sizeof(SLHead)};
    int ok = w && fwrite(fh, 4, 3, w) == 3;
    for (NSData *rec in recs) if (ok) ok = fwrite(rec.bytes, 1, rec.length, w) == rec.length;
    if (ok) ok = fflush(w) == 0;
    if (ok && rename(tmp, sl.path) == 0) sl.f = w;
    else {
        rt_log("[d3d9] shader list %s: cannot write (%s); the shaders of this run are not recorded", sl.path, strerror(errno));
        if (w) fclose(w);
        unlink(tmp);
    }
    pthread_mutex_unlock(&sl.mu);
    NSMutableArray<NSData *> *stages = [NSMutableArray new], *psos = [NSMutableArray new];
    for (NSData *rec in recs) [(((const SLHead *)rec.bytes)->kind == 4 ? psos : stages) addObject:rec];
    if (!stages.count) return;
    NSUInteger max = dev.maximumConcurrentCompilationTaskCount, lanes = max > 2 ? max / 2 : 1;
    rt_log("[d3d9] shader list: %lu shaders and %lu pipeline states compile in the background (%lu at a time)",
           (unsigned long)stages.count, (unsigned long)psos.count, (unsigned long)lanes);
    dispatch_semaphore_t lane = dispatch_semaphore_create((long)lanes);
    if (!lane) rt_fatal("[d3d9] cannot create a semaphore for the shader list");
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    // the pipeline states wait for a free compilation on this queue, one at a time (no thread for each waiting state)
    dispatch_queue_attr_t pa = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    dispatch_queue_t pq = dispatch_queue_create("d3d9.shader-list.pipelines", pa);
    if (!pq) rt_fatal("[d3d9] cannot create a queue for the shader list");
    dispatch_async(q, ^{
        uint64_t t0 = now_ns();
        uint32_t np = (uint32_t)psos.count;
        __block _Atomic uint32_t left = (uint32_t)stages.count, failed = 0, pdone = 0, pfailed = 0;
        // The state of the pipeline step, under @synchronized (fns): the compiled stages by the identifier of their
        // entry; for each pipeline state, its key and the number of its stages that are not compiled (need); for each
        // stage that is not compiled, the pipeline states that wait for it (waits).
        NSMutableDictionary<NSNumber *, id<MTLFunction>> *fns = [NSMutableDictionary new];
        NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *waits = [NSMutableDictionary new];
        NSMutableData *keyd = [NSMutableData dataWithLength:(NSUInteger)np * sizeof(PSOKey)];
        NSMutableData *needd = [NSMutableData dataWithLength:np];
        PSOKey *keys = keyd.mutableBytes;
        uint8_t *need = needd.mutableBytes;
        for (uint32_t i = 0; i < np; i++) {
            memcpy(&keys[i], (const SLHead *)psos[i].bytes + 1, sizeof keys[i]);
            uint64_t sid[2] = {keys[i].vid, keys[i].pid};
            for (int j = 0; j < (sid[0] == sid[1] ? 1 : 2); j++) {
                NSNumber *n = @(sid[j]);
                if (!waits[n]) waits[n] = [NSMutableArray new];
                [waits[n] addObject:@(i)];
                need[i]++;
            }
        }
        // n more pipeline states are complete (created, failed, or not possible)
        void (^pso_done)(uint32_t) = ^(uint32_t n) {
            if (atomic_fetch_add(&pdone, n) + n == np && rt_verbose)
                rt_log("[d3d9] shader list: background pipeline states complete %.1f ms after the start, %u not created",
                       (now_ns() - t0) / 1e6, pfailed);
        };
        void (^make_pso)(uint32_t) = ^(uint32_t i) {
            id<MTLFunction> vf, pf;
            @synchronized (fns) { vf = fns[@(keys[i].vid)]; pf = fns[@(keys[i].pid)]; (void)keyd; (void)needd; }
            MTLRenderPipelineDescriptor *pd = pso_desc(&keys[i], vf, pf);
            dispatch_semaphore_wait(lane, DISPATCH_TIME_FOREVER);
            [dev newRenderPipelineStateWithDescriptor:pd completionHandler:^(id<MTLRenderPipelineState> p, NSError *err) {
                if (!p) atomic_fetch_add(&pfailed, 1);
                dispatch_semaphore_signal(lane);
                pso_done(1);
            }];
        };
        // a stage compilation is complete (f nil: it failed); the pipeline states that have all their stages start
        void (^stage_done)(NSNumber *, id<MTLFunction>) = ^(NSNumber *rid, id<MTLFunction> f) {
            NSMutableArray<NSNumber *> *ready = [NSMutableArray new];
            @synchronized (fns) {
                if (f) {
                    fns[rid] = f;
                    for (NSNumber *i in waits[rid]) if (--need[i.unsignedIntValue] == 0) [ready addObject:i];
                }
                [waits removeObjectForKey:rid];
            }
            for (NSNumber *i in ready) { uint32_t pi = i.unsignedIntValue; dispatch_async(pq, ^{ @autoreleasepool { make_pso(pi); } }); }
            if (atomic_fetch_sub(&left, 1) != 1) return;
            if (rt_verbose)
                rt_log("[d3d9] shader list: background compilations complete in %.1f ms, %u not compiled", (now_ns() - t0) / 1e6, failed);
            // the pipeline states with a stage that did not compile, or that is not in the list
            uint32_t stuck = 0;
            @synchronized (fns) { for (uint32_t i = 0; i < np; i++) if (need[i]) stuck++; }
            if (stuck) { atomic_fetch_add(&pfailed, stuck); pso_done(stuck); }
        };
        MTLCompileOptions *o = fn_options();
        for (NSData *rec in stages) @autoreleasepool {
            const SLHead *h = rec.bytes;
            NSNumber *rid = @(sl_rec_id(rec.bytes, rec.length));
            NSString *entry = h->kind == 0 || h->kind == 2 ? @"vs_main" : @"ps_main";
            char *src = sl_source(h, (const uint32_t *)(h + 1));
            NSString *s = src ? [[NSString alloc] initWithBytesNoCopy:src length:strlen(src) encoding:NSUTF8StringEncoding
                                                          freeWhenDone:YES] : nil;
            if (!s) {
                free(src);
                atomic_fetch_add(&failed, 1);
                stage_done(rid, nil);
                continue;
            }
            dispatch_semaphore_wait(lane, DISPATCH_TIME_FOREVER);
            [dev newLibraryWithSource:s options:o completionHandler:^(id<MTLLibrary> lib, NSError *err) {
                id<MTLFunction> f = lib ? [lib newFunctionWithName:entry] : nil;
                if (!f) atomic_fetch_add(&failed, 1);
                dispatch_semaphore_signal(lane);
                stage_done(rid, f);
            }];
        }
    });
}
#define FN_CACHE_CAP 4096u
static void cache_put(NSMutableDictionary *c, id key, id val, const char *what) {
    if (c.count >= FN_CACHE_CAP) { rt_log("[d3d9] %s cache full (%u entries): cleared", what, FN_CACHE_CAP); [c removeAllObjects]; }
    c[key] = val;
}
typedef struct { uint8_t cls[16]; uint16_t present; uint8_t points; } VSFnKey;
static D3D9Fn *vs_fn(Device *d, Shader *vs, const uint8_t *cls, uint16_t present, int points) {
    if (vs->memo_vf && vs->memo_present == present && vs->memo_points == (uint8_t)points && !memcmp(vs->memo_cls, cls, 16))
        return vs->memo_vf;
    VSFnKey k; memset(&k, 0, sizeof k);
    memcpy(k.cls, cls, 16); k.present = present; k.points = (uint8_t)points;
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    D3D9Fn *f = vs->fns[key];
    if (!f) {
        f = compile_fn(d, vs_entry(&vs->info, 0, cls, present, points), "vs_main", "vertex shader", vs->info.hash, &vs->info);
        f->sl_id = sl_add_vs(vs, cls, present, points);
        if (vs->fns.count >= 256) [vs->fns removeAllObjects];
        vs->fns[key] = f;
    }
    memcpy(vs->memo_cls, cls, 16); vs->memo_present = present; vs->memo_points = (uint8_t)points; vs->memo_vf = f;
    return f;
}
typedef struct { char tag; FFVSKey k; uint8_t cls[16]; uint16_t present; uint8_t points; } FFVSFnKey;
static D3D9Fn *ff_vs_fn(Device *d, const FFVSKey *fk, const uint8_t *cls, uint16_t present, int points) {
    FFVSFnKey k; memset(&k, 0, sizeof k);
    k.tag = 'V'; k.k = *fk; memcpy(k.cls, cls, 16); k.present = present; k.points = (uint8_t)points;
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    D3D9Fn *f = d->ff_fns[key];
    if (f) return f;
    ShaderInfo si;
    if (!d3d9_ffvs(fk, &si)) {
        rt_log("[d3d9] fixed-function vertex stage: %s", si.error);
        f = [D3D9Fn new]; f->fid = ++d->next_fid;
    } else {
        f = compile_fn(d, vs_entry(&si, 1, cls, present, points), "vs_main", "fixed-function vertex stage", si.hash, &si);
        free(si.msl);
        f->sl_id = sl_add_ffvs(fk, cls, present, points);
    }
    cache_put(d->ff_fns, key, f, "fixed-function shader");
    return f;
}
typedef struct { char tag; FFPSKey k; uint8_t flat, sprite; } FFPSFnKey;
static D3D9Fn *ff_ps_fn(Device *d, const FFPSKey *pk, int flat, int sprite) {
    FFPSFnKey k; memset(&k, 0, sizeof k);
    k.tag = 'P'; k.k = *pk; k.flat = (uint8_t)flat; k.sprite = (uint8_t)sprite;
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    D3D9Fn *f = d->ff_fns[key];
    if (f) return f;
    ShaderInfo si;
    if (!d3d9_ffps(pk, &si)) {
        rt_log("[d3d9] fixed-function pixel stage: %s", si.error);
        f = [D3D9Fn new]; f->fid = ++d->next_fid;
    } else {
        f = compile_fn(d, ps_entry(&si, 1, flat, sprite, 0, -1), "ps_main", "fixed-function pixel stage", si.hash, &si);
        free(si.msl);
        f->sl_id = sl_add_ffps(pk, flat, sprite);
    }
    cache_put(d->ff_fns, key, f, "fixed-function shader");
    return f;
}
static int tex_type_of(Obj *o) {
    if (!o) return 0;
    Tex *t = (Tex *)o;
    return t->cube ? 3 : t->volume ? 4 : 2;
}
static Tex *bound_tex(Device *d, int s);
// rtl: the entry with ray-traced light shadows (only for a shader with enh_rtl, not flat, no point sprite). rfl (NULL or
// *rfl 0: no): the entry with the material reflection (a shader with enh_cube, not flat, no point sprite); *rfl becomes
// 0 when the shader cannot have it.
static D3D9Fn *ps_fn(Device *d, Shader *ps, int flat, int sprite, int rtl, int *rfl) {
    ShaderVariant v; memset(&v, 0, sizeof v);
    int major = (int)((ps->info.version >> 8) & 0xFF), minor = (int)(ps->info.version & 0xFF);
    if (major < 2) {
        for (int s = 0; s < 16; s++) v.sampler_type[s] = (uint8_t)tex_type_of(d->st.tex[s]);
        if (major == 1 && minor <= 3)
            for (int s = 0; s < 8; s++) {
                uint32_t f = d->st.tss[s][TSS_TEXTURETRANSFORMFLAGS];
                if (f & 0x100) { uint32_t n = f & 0xFF; v.projected[s] = (uint8_t)(n >= 2 && n <= 4 ? n : 4); }
            }
    }
    for (int s = 0; s < 16; s++) {
        Tex *t = bound_tex(d, s);
        if (t && d->st.samp[s][SAMP_SRGBTEXTURE] && srgb_in_shader(t)) v.srgb_dec |= (uint16_t)(1u << s);
        // bicubic filtering of the baked lighting: a 2D texture with a filtered magnification (not D3DTEXF_POINT)
        if (rt_enh && (ps->enh_bicubic >> s & 1) && t && !t->cube && !t->volume &&
            d->st.samp[s][SAMP_MAGFILTER] >= 2)
            v.bicubic |= (uint16_t)(1u << s);
    }
    if (v.bicubic) LOG_ONCE("[d3d9] bicubic filtering of the baked lighting samplers (first shader %08x, "
                            "samplers 0x%x)", ps->info.hash, v.bicubic);
    if (v.srgb_dec) LOG_ONCE("[d3d9] pixel shader %08x: sRGB decode in the shader for samplers 0x%x (render targets stored "
                             "with 16 bits per channel)", ps->info.hash, v.srgb_dec);
    PVar *pv = NULL;
    for (uint32_t i = 0; i < ps->nvar; i++) if (!memcmp(&ps->var[i].key, &v, sizeof v)) { pv = &ps->var[i]; break; }
    if (!pv) {
        if (ps->nvar == MAX_PVAR) {
            for (uint32_t i = 0; i < ps->nvar; i++) { free(ps->var[i].info.msl); for (int k = 0; k < 4; k++) ps->var[i].fn[k] = nil; ps->var[i].rtl = nil; ps->var[i].rfl = nil; }
            for (uint32_t i = 0; i < MAX_PVAR; i++) { memset(&ps->var[i].key, 0, sizeof ps->var[i].key); memset(&ps->var[i].info, 0, sizeof ps->var[i].info); ps->var[i].ok = 0; }
            ps->nvar = 0;
        }
        pv = &ps->var[ps->nvar++];
        pv->key = v;
        pv->ok = d3d9_translate_shader(ps->tok, ps->ntok, &v, &pv->info);
        if (!pv->ok) rt_log("[d3d9] pixel shader %08x: %s", ps->info.hash, pv->info.error);
        else if (ps->enh_post) post_msl(ps, &pv->info);
        else if (ps->enh_video) video_msl(&pv->info);
        else if (ps->enh_esm) esm_msl(ps, &pv->info);
    }
    if (!pv->ok) return nil;
    if (rtl) {
        if (!pv->rtl) pv->rtl = compile_fn(d, ps_entry(&pv->info, 0, 0, 0, 1, -1), "ps_main", "pixel shader with ray-traced light shadows",
                                           pv->info.hash, &pv->info);
        return pv->rtl;
    }
    if (rfl && *rfl) {
        // the sampler is a cube map of the shader, which writes no depth and has no texkill (the entry has early depth
        // tests): else the entry without the material reflection
        int cr = ps->enh_cube;
        if (cr < 0 || !(pv->info.samplers >> cr & 1) || pv->info.sampler_type[cr] != 3 || pv->info.writes_depth || !(pv->info.color_mask & 1) ||
            strstr(pv->info.msl, "discard_fragment"))
            *rfl = 0;
        else {
            if (!pv->rfl) pv->rfl = compile_fn(d, ps_entry(&pv->info, 0, 0, 0, 0, cr), "ps_main", "pixel shader with the material reflection",
                                               pv->info.hash, &pv->info);
            return pv->rfl;
        }
    }
    int k = (flat << 1) | sprite;
    if (!pv->fn[k]) {
        pv->fn[k] = compile_fn(d, ps_entry(&pv->info, 0, flat, sprite, 0, -1), "ps_main", "pixel shader", pv->info.hash, &pv->info);
        pv->fn[k]->sl_id = sl_add_ps(ps, &pv->key, flat, sprite);
    }
    return pv->fn[k];
}

// ---------------- pipeline, depth-stencil and sampler states ----------------
static MTLBlendFactor blend_factor(uint32_t b, int dst_alpha) {
    switch (b) {
    case 1: return MTLBlendFactorZero;
    case 2: return MTLBlendFactorOne;
    case 3: return MTLBlendFactorSourceColor;
    case 4: return MTLBlendFactorOneMinusSourceColor;
    case 5: return MTLBlendFactorSourceAlpha;
    case 6: return MTLBlendFactorOneMinusSourceAlpha;
    case 7: return dst_alpha ? MTLBlendFactorDestinationAlpha : MTLBlendFactorOne;
    case 8: return dst_alpha ? MTLBlendFactorOneMinusDestinationAlpha : MTLBlendFactorZero;
    case 9: return MTLBlendFactorDestinationColor;
    case 10: return MTLBlendFactorOneMinusDestinationColor;
    case 11: return MTLBlendFactorSourceAlphaSaturated;
    case 14: return MTLBlendFactorBlendColor;
    case 15: return MTLBlendFactorOneMinusBlendColor;
    default: return MTLBlendFactorOne;
    }
}
static MTLBlendOperation blend_op(uint32_t o) {
    switch (o) {
    case 2: return MTLBlendOperationSubtract;
    case 3: return MTLBlendOperationReverseSubtract;
    case 4: return MTLBlendOperationMin;
    case 5: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}
// FNV-1a over the bytes of a pipeline key (the keys are zeroed with memset, padding included)
static uint32_t pso_hash(const PSOKey *k) {
    const uint8_t *b = (const uint8_t *)k;
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < sizeof *k; i++) { h ^= b[i]; h *= 0x100000001b3ull; }
    return (uint32_t)(h ^ (h >> 32));
}
// wait 1: the pipeline state is created now (or pso_get waits for its creation in the background). wait 0: a pipeline
// state that is not ready is created in the background (Metal compiles it on its own threads), and pso_get returns nil
// with *pending 1; a later call finds it in Device.pso_cache
static id<MTLRenderPipelineState> pso_get(Device *d, const PSOKey *k, D3D9Fn *vf, D3D9Fn *pf, int wait, int *pending) {
    *pending = 0;
    // the same key as the last lookup (memcpy and memcmp: the keys are zeroed with memset, padding included); the
    // memos hold only complete entries
    if (d->memo_pso && !memcmp(&d->memo_pk, k, sizeof *k)) return d->memo_pso == (id)[NSNull null] ? nil : d->memo_pso;
    // an earlier key with the same hash
    uint32_t mh = pso_hash(k) & (PSO_MEMO - 1);
    if (d->memo_psos[mh] && !memcmp(&d->memo_pks[mh], k, sizeof *k)) {
        memcpy(&d->memo_pk, k, sizeof *k); d->memo_pso = d->memo_psos[mh];
        return d->memo_pso == (id)[NSNull null] ? nil : d->memo_pso;
    }
    NSData *key = [NSData dataWithBytes:k length:sizeof *k];
    id p = d->pso_cache[key];
    if ([p isKindOfClass:[D3D9PSOPend class]]) {
        D3D9PSOPend *q = p;
        if (dispatch_semaphore_wait(q->done, DISPATCH_TIME_NOW) != 0) {
            if (!wait) { *pending = 1; return nil; }
            uint64_t t0 = now_ns();
            dispatch_semaphore_wait(q->done, DISPATCH_TIME_FOREVER);
            uint64_t dt = now_ns() - t0;
            d->stat_pso_ns += dt; if (dt > d->stat_pso_max) d->stat_pso_max = dt;
            d->fr_pso++; d->fr_pso_ns += dt;
        }
        if (!q->p) rt_log("[d3d9] pipeline state not created: %s", q->err.UTF8String);
        else if (q->vsl && q->psl) sl_add_pso(k, q->vsl, q->psl);
        p = q->p ? (id)q->p : (id)[NSNull null];
        d->pso_cache[key] = p;   // replaces the entry (the count of the cache does not change)
    }
    if (p) { memcpy(&d->memo_pk, k, sizeof *k); d->memo_pso = p; memcpy(&d->memo_pks[mh], k, sizeof *k); d->memo_psos[mh] = p; return p == (id)[NSNull null] ? nil : p; }
    MTLRenderPipelineDescriptor *pd = pso_desc(k, vf->fn, pf->fn);
    if (!wait) {
        D3D9PSOPend *q = [D3D9PSOPend new];
        q->done = dispatch_semaphore_create(0);
        if (!q->done) rt_fatal("[d3d9] cannot create a semaphore for a pipeline state");
        q->vsl = vf->sl_id; q->psl = pf->sl_id;
        d->stat_pso++;
        [d->mtl newRenderPipelineStateWithDescriptor:pd completionHandler:^(id<MTLRenderPipelineState> np, NSError *err) {
            q->p = np;
            if (!np) q->err = err.localizedDescription ? err.localizedDescription : @"no error description";
            dispatch_semaphore_signal(q->done);   // publishes p and err to the render thread (pso_get)
        }];
        cache_put(d->pso_cache, key, q, "pipeline state");
        *pending = 1;
        return nil;
    }
    NSError *err = nil;
    uint64_t t0 = now_ns();
    p = [d->mtl newRenderPipelineStateWithDescriptor:pd error:&err];
    uint64_t dt = now_ns() - t0;
    d->stat_pso++; d->stat_pso_ns += dt; if (dt > d->stat_pso_max) d->stat_pso_max = dt;
    d->fr_pso++; d->fr_pso_ns += dt;
    if (!p) rt_log("[d3d9] pipeline state not created: %s", err.localizedDescription.UTF8String);
    else if (vf->sl_id && pf->sl_id) sl_add_pso(k, vf->sl_id, pf->sl_id);
    cache_put(d->pso_cache, key, p ? p : [NSNull null], "pipeline state");
    memcpy(&d->memo_pk, k, sizeof *k); d->memo_pso = p ? p : [NSNull null];
    memcpy(&d->memo_pks[mh], k, sizeof *k); d->memo_psos[mh] = d->memo_pso;
    return p;
}
// the descriptor of the pipeline state of key k (k.vid and k.pid are not read); pso_get and the shader list use it
static MTLRenderPipelineDescriptor *pso_desc(const PSOKey *k, id<MTLFunction> vfn, id<MTLFunction> pfn) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vfn;
    pd.fragmentFunction = pfn;
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    int any = 0;
    for (int r = 0; r < 16; r++) if (k->vl.attr[r].fmt) {
        vd.attributes[r].format = (MTLVertexFormat)k->vl.attr[r].fmt;
        vd.attributes[r].offset = k->vl.attr[r].off;
        vd.attributes[r].bufferIndex = k->vl.attr[r].buf;
        any = 1;
    }
    for (int s = 1; s < 17; s++) if (k->vl.lay[s].stride) {
        vd.layouts[s].stride = k->vl.lay[s].stride;
        vd.layouts[s].stepFunction = (MTLVertexStepFunction)k->vl.lay[s].step;
        vd.layouts[s].stepRate = k->vl.lay[s].step == MTLVertexStepFunctionConstant ? 0 : k->vl.lay[s].rate ? k->vl.lay[s].rate : 1;
    }
    if (any) pd.vertexDescriptor = vd;
    for (int i = 0; i < 4; i++) if (k->c[i].fmt) {
        MTLRenderPipelineColorAttachmentDescriptor *a = pd.colorAttachments[i];
        a.pixelFormat = (MTLPixelFormat)k->c[i].fmt;
        a.writeMask = k->c[i].mask;
        if (k->c[i].en) {
            a.blendingEnabled = YES;
            a.sourceRGBBlendFactor = (MTLBlendFactor)k->c[i].sb; a.destinationRGBBlendFactor = (MTLBlendFactor)k->c[i].db;
            a.rgbBlendOperation = (MTLBlendOperation)k->c[i].op;
            a.sourceAlphaBlendFactor = (MTLBlendFactor)k->c[i].sba; a.destinationAlphaBlendFactor = (MTLBlendFactor)k->c[i].dba;
            a.alphaBlendOperation = (MTLBlendOperation)k->c[i].opa;
        }
    }
    pd.depthAttachmentPixelFormat = (MTLPixelFormat)k->dfmt;
    pd.stencilAttachmentPixelFormat = (MTLPixelFormat)k->sfmt;
    pd.rasterSampleCount = k->samples ? k->samples : 1;
    return pd;
}
static id<MTLDepthStencilState> dss_get(Device *d) {
    State *S = &d->st;
    DSSKey k; memset(&k, 0, sizeof k);
    const Fmt *df = d->ds && !d->pass_nods ? d->ds->tex->f : NULL;
    if (d->ds && d->pass_nods && (S->rs[RS_ZENABLE] || S->rs[RS_STENCILENABLE]))
        LOG_ONCE("[d3d9] MetalFX upscaling: a draw with a depth or stencil test goes into a render pass without its depth "
                 "buffer (the depth buffer is at the render size); it draws without the test");
    if (df && S->rs[RS_ZENABLE]) {
        uint32_t zf = S->rs[RS_ZFUNC];
        k.zf = (uint8_t)(zf >= 1 && zf <= 8 ? zf - 1 : MTLCompareFunctionAlways);
        k.zw = S->rs[RS_ZWRITEENABLE] ? 1 : 0;
    } else k.zf = MTLCompareFunctionAlways;
    if (df && df->kind == 2 && S->rs[RS_STENCILENABLE]) {
        k.sen = 1;
#define SOP(v) (uint8_t)((v) >= 1 && (v) <= 8 ? (v) - 1 : 0)
#define SFN(v) (uint8_t)((v) >= 1 && (v) <= 8 ? (v) - 1 : MTLCompareFunctionAlways)
        k.f[0] = SOP(S->rs[RS_STENCILFAIL]); k.f[1] = SOP(S->rs[RS_STENCILZFAIL]); k.f[2] = SOP(S->rs[RS_STENCILPASS]);
        k.f[3] = SFN(S->rs[RS_STENCILFUNC]);
        if (S->rs[RS_TWOSIDEDSTENCILMODE]) {
            k.b[0] = SOP(S->rs[RS_CCW_STENCILFAIL]); k.b[1] = SOP(S->rs[RS_CCW_STENCILZFAIL]); k.b[2] = SOP(S->rs[RS_CCW_STENCILPASS]);
            k.b[3] = SFN(S->rs[RS_CCW_STENCILFUNC]);
        } else memcpy(k.b, k.f, 4);
#undef SOP
#undef SFN
        k.rmask = (uint8_t)S->rs[RS_STENCILMASK]; k.wmask = (uint8_t)S->rs[RS_STENCILWRITEMASK];
    }
    if (d->memo_dss && !memcmp(&d->memo_dk, &k, sizeof k)) return d->memo_dss;
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    id<MTLDepthStencilState> s = d->dss_cache[key];
    if (s) { memcpy(&d->memo_dk, &k, sizeof k); d->memo_dss = s; return s; }
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = (MTLCompareFunction)k.zf;
    dd.depthWriteEnabled = k.zw;
    if (k.sen) {
        // front faces are clockwise (D3D9), back faces use the D3DRS_CCW_* operations in two-sided mode
        MTLStencilDescriptor *f = [MTLStencilDescriptor new], *b = [MTLStencilDescriptor new];
        f.stencilFailureOperation = (MTLStencilOperation)k.f[0]; f.depthFailureOperation = (MTLStencilOperation)k.f[1];
        f.depthStencilPassOperation = (MTLStencilOperation)k.f[2]; f.stencilCompareFunction = (MTLCompareFunction)k.f[3];
        b.stencilFailureOperation = (MTLStencilOperation)k.b[0]; b.depthFailureOperation = (MTLStencilOperation)k.b[1];
        b.depthStencilPassOperation = (MTLStencilOperation)k.b[2]; b.stencilCompareFunction = (MTLCompareFunction)k.b[3];
        f.readMask = b.readMask = k.rmask; f.writeMask = b.writeMask = k.wmask;
        dd.frontFaceStencil = f; dd.backFaceStencil = b;
    }
    s = [d->mtl newDepthStencilStateWithDescriptor:dd];
    if (!s) rt_fatal("[d3d9] Metal did not create a depth-stencil state");
    cache_put(d->dss_cache, key, s, "depth-stencil state");
    memcpy(&d->memo_dk, &k, sizeof k); d->memo_dss = s;
    return s;
}
static MTLSamplerAddressMode addr_mode(uint32_t a) {
    switch (a) {
    case 2: return MTLSamplerAddressModeMirrorRepeat;
    case 3: return MTLSamplerAddressModeClampToEdge;
    case 4: return MTLSamplerAddressModeClampToBorderColor;
    case 5: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}
static id<MTLSamplerState> samp_get(Device *d, int s, Tex *t) {
    const uint32_t *v = d->st.samp[s];
    uint32_t mag = v[SAMP_MAGFILTER], min = v[SAMP_MINFILTER], mipf = v[SAMP_MIPFILTER];
    uint32_t aniso = (mag == 3 || min == 3) ? (v[SAMP_MAXANISOTROPY] < 1 ? 1 : v[SAMP_MAXANISOTROPY] > 16 ? 16 : v[SAMP_MAXANISOTROPY]) : 1;
    // enhancement: anisotropic filtering forced on every mipmapped texture with linear or anisotropic minification
    // (point-sampled textures, such as fonts and the interface, keep their own filtering)
    if (rt_enh && rt_enh->aniso >= 1 && rt_enh->aniso <= 4 && mipf != 0 && min >= 2) {
        uint32_t fa = 1u << rt_enh->aniso;
        if (fa > aniso) aniso = fa;
        if (mag == 1) mag = 2;
        min = 2;
    }
    uint32_t maxmip = v[SAMP_MAXMIPLEVEL], lod = t ? t->lod : 0;
    if (lod > maxmip) maxmip = lod;
    if (maxmip > 15) maxmip = 15;
    // Metal border colors: transparent black, opaque black, opaque white (the closest one)
    uint32_t bc = v[SAMP_BORDERCOLOR], border;
    if ((bc >> 24) < 0x80) border = 0;
    else border = (((bc >> 16) & 0xFF) + ((bc >> 8) & 0xFF) + (bc & 0xFF)) >= 3 * 0x80 ? 2 : 1;
    uint64_t key = (uint64_t)(v[SAMP_ADDRESSU] & 7) | (uint64_t)(v[SAMP_ADDRESSV] & 7) << 3 | (uint64_t)(v[SAMP_ADDRESSW] & 7) << 6 |
                   (uint64_t)(mag == 1 || mag == 0 ? 0 : 1) << 9 | (uint64_t)(min == 1 || min == 0 ? 0 : 1) << 10 |
                   (uint64_t)(mipf > 2 ? 2 : mipf) << 11 | (uint64_t)aniso << 13 | (uint64_t)maxmip << 18 | (uint64_t)border << 22;
    // the last sampler state of this slot (aniso >= 1: a key is never 0)
    if (d->memo_sk[s] == key && d->memo_samp[s]) return d->memo_samp[s];
    // an earlier key with the same hash (the sampler states of the other slots)
    uint32_t mh = (uint32_t)((key * 0x9E3779B97F4A7C15ull) >> 32) & (SAMP_MEMO - 1);
    if (d->memo_sks[mh] == key && d->memo_samps[mh]) { d->memo_sk[s] = key; d->memo_samp[s] = d->memo_samps[mh]; return d->memo_samps[mh]; }
    NSNumber *kn = @(key);
    id<MTLSamplerState> st = d->samp_cache[kn];
    if (st) { d->memo_sk[s] = key; d->memo_samp[s] = st; d->memo_sks[mh] = key; d->memo_samps[mh] = st; return st; }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.supportArgumentBuffers = YES;   // bound through argument tables (mtl4.h)
    sd.sAddressMode = addr_mode(v[SAMP_ADDRESSU]); sd.tAddressMode = addr_mode(v[SAMP_ADDRESSV]); sd.rAddressMode = addr_mode(v[SAMP_ADDRESSW]);
    sd.magFilter = (key >> 9 & 1) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.minFilter = (key >> 10 & 1) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.mipFilter = mipf == 0 ? MTLSamplerMipFilterNotMipmapped : mipf == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
    sd.maxAnisotropy = aniso;
    sd.lodMinClamp = (float)maxmip;
    sd.borderColor = border == 0 ? MTLSamplerBorderColorTransparentBlack : border == 1 ? MTLSamplerBorderColorOpaqueBlack : MTLSamplerBorderColorOpaqueWhite;
    st = [d->mtl newSamplerStateWithDescriptor:sd];
    if (!st) rt_fatal("[d3d9] Metal did not create a sampler state");
    if (d->samp_cache.count >= 1024) [d->samp_cache removeAllObjects];
    d->samp_cache[kn] = st;
    d->memo_sk[s] = key; d->memo_samp[s] = st;
    d->memo_sks[mh] = key; d->memo_samps[mh] = st;
    return st;
}

// ---------------- render passes ----------------
// a visibility result slot for an occlusion query segment (one per render pass while the query is active)
static uint32_t vis_slot(Device *d) {
    uint32_t i = d->vis_next;
    if (d->vis_serial[i] > done_serial(d)) wait_serial(d, d->vis_serial[i]);
    d->vis_next = (i + 1) % VIS_SLOTS;
    Query *ow = d->vis_owner[i];
    if (ow) {
        // the slot's command buffer completed: its count moves into the query that owned it
        ow->acc += ((uint64_t *)d->vis.contents)[i];
        for (uint32_t k = 0; k < ow->nslots; k++) if (ow->slots[k] == i) { ow->slots[k] = ow->slots[--ow->nslots]; break; }
        d->vis_owner[i] = NULL;
    }
    ((uint64_t *)d->vis.contents)[i] = 0;
    return i;
}
static void query_add_slot(Device *d, Query *q, uint32_t slot) {
    if (q->nslots == q->capslots) {
        uint32_t cap = q->capslots ? q->capslots * 2 : 8;
        uint32_t *p = realloc(q->slots, cap * sizeof *p);
        if (!p) rt_fatal("[d3d9] out of memory for an occlusion query");
        q->slots = p; q->capslots = cap;
    }
    q->slots[q->nslots++] = slot;
    d->vis_owner[slot] = q;
    d->vis_serial[slot] = d->serial;
}
static id<MTLTexture> rt_view(Tex *t, int srgb) {
    if (srgb && t->f->srgb == MTLPixelFormatInvalid && fmt_find(t->fmt)->srgb != MTLPixelFormatInvalid)
        LOG_ONCE("[d3d9] sRGB write to a render target stored with 16 bits per channel (Reduced Banding): no sRGB conversion");
    if (srgb && t->f->srgb != MTLPixelFormatInvalid) {
        if (!t->rtsrgb) t->rtsrgb = [t->mtl newTextureViewWithPixelFormat:t->f->srgb];
        return t->rtsrgb;
    }
    return t->mtl;
}
// the render encoder for the current render targets (pending full clears become load actions)
static M4Render *begin_pass(Device *d) {
    if (d->enc) return d->enc;
    uint32_t slot = UINT32_MAX;
    if (d->occl && d->occl->active) slot = vis_slot(d);
    ensure_cmd(d);
    if (d->blit) { [d->blit endEncoding]; d->blit = nil; }
    MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
    int srgb = d->st.rs[RS_SRGBWRITEENABLE] != 0, pc = d->pend.active ? (int)d->pend.flags : 0;
    uint32_t W = 0, H = 0, ms = 1, sn = 1, sd = 1;
    int nods = 0;
    for (int i = 0; i < 4; i++) {
        Surf *s = d->rt[i];
        if (!s) continue;
        Tex *t = s->tex;
        MTLRenderPassColorAttachmentDescriptor *a = p.colorAttachments[i];
        a.texture = rt_view(t, srgb);
        a.level = s->level; a.slice = t->cube ? s->face : 0;
        if (pc & 1) {
            a.loadAction = MTLLoadActionClear;
            a.clearColor = MTLClearColorMake(d->pend.color[0], d->pend.color[1], d->pend.color[2], t->f->alpha ? d->pend.color[3] : 1.0);
        } else a.loadAction = MTLLoadActionLoad;
        a.storeAction = MTLStoreActionStore;
        if (!W) { W = (uint32_t)st_c(t, s->w); H = (uint32_t)st_c(t, s->h); ms = t->ms; sn = t->sn; sd = t->sd; }
        t->last_use = t->last_write = d->serial;
        t->init[s->face * t->levels + s->level] = 1;
        if (t->usage & USAGE_AUTOGENMIPMAP) t->mips_dirty = 1;
    }
    if (d->ds) {
        Tex *t = d->ds->tex;
        if (d->rt[0] && d->rt[0]->tex->sd == 1 && d->rt[0]->tex->sn != 1 && (d->ds->w != W || d->ds->h != H))
            rt_fatal("[d3d9] the %ux%u shadow target (stored %ux larger, Sharp Character Shadows) is drawn with a %ux%u depth "
                     "buffer; turn off Sharp Character Shadows", d->rt[0]->w, d->rt[0]->h, d->rt[0]->tex->sn, d->ds->w, d->ds->h);
        uint32_t DW = (uint32_t)st_c(t, d->ds->w), DH = (uint32_t)st_c(t, d->ds->h);
        if (d->rt[0] && (DW < W || DH < H)) {
            // MetalFX upscaling: a depth buffer at the render size with a color target at the output size (the back
            // buffer). Metal would limit the pass to the depth buffer size, so the pass has no depth buffer; a clear of
            // the depth buffer goes into a pass of its own.
            nods = 1;
            LOG_ONCE("[d3d9] MetalFX upscaling: a %ux%u render target stored at %ux%u is drawn with a depth buffer stored at "
                     "%ux%u; such render passes have no depth buffer", d->rt[0]->w, d->rt[0]->h, W, H, DW, DH);
            if (pc & 6) {
                MTL4RenderPassDescriptor *q = [MTL4RenderPassDescriptor new];
                q.depthAttachment.texture = t->mtl;
                q.depthAttachment.loadAction = (pc & 2) ? MTLLoadActionClear : MTLLoadActionLoad;
                q.depthAttachment.clearDepth = d->pend.z;
                q.depthAttachment.storeAction = MTLStoreActionStore;
                if (t->f->kind == 2) {
                    q.stencilAttachment.texture = t->mtl;
                    q.stencilAttachment.loadAction = (pc & 4) ? MTLLoadActionClear : MTLLoadActionLoad;
                    q.stencilAttachment.clearStencil = d->pend.stencil & 0xFF;
                    q.stencilAttachment.storeAction = MTLStoreActionStore;
                }
                M4Render *qe = [d->cmd renderCommandEncoderWithDescriptor:q];
                if (!qe) rt_fatal("[d3d9] Metal did not create the encoder of a depth buffer clear (%ux%u)", DW, DH);
                qe.label = @"depth clear (MetalFX upscaling)";
                [qe endEncoding];
            }
            t->last_use = t->last_write = d->serial;
        } else {
            p.depthAttachment.texture = t->mtl;
            p.depthAttachment.loadAction = (pc & 2) ? MTLLoadActionClear : MTLLoadActionLoad;
            p.depthAttachment.clearDepth = d->pend.z;
            p.depthAttachment.storeAction = MTLStoreActionStore;
            if (t->f->kind == 2) {
                p.stencilAttachment.texture = t->mtl;
                p.stencilAttachment.loadAction = (pc & 4) ? MTLLoadActionClear : MTLLoadActionLoad;
                p.stencilAttachment.clearStencil = d->pend.stencil & 0xFF;
                p.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }
        if (!W) { W = DW; H = DH; ms = t->ms; sn = t->sn; sd = t->sd; }
        t->last_use = t->last_write = d->serial;
    }
    p.visibilityResultBuffer = d->vis;
    d->enc = [d->cmd renderCommandEncoderWithDescriptor:p];
    if (!d->enc) rt_fatal("[d3d9] Metal did not create a render encoder (%ux%u, %u samples)", W, H, ms);
    d->pend.active = 0;
    d->pass_w = W; d->pass_h = H; d->pass_ms = ms; d->pass_nods = nods;
    if (d->pass_sn != sn || d->pass_sd != sd) {   // the jitter, VPOS and the mip bias depend on the scale (pos_fixup, ps_consts_header)
        d->pass_sn = sn; d->pass_sd = sd;
        d->vsc_dirty = d->ffc_dirty = d->psc_dirty = 1;
    }
    d->cur_pso = nil; d->cur_dss = nil; d->enc_ok = 0;
    if (slot != UINT32_MAX) {
        [d->enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:slot * 8];
        query_add_slot(d, d->occl, slot);
    }
    return d->enc;
}
static void begin_pass_flush_clear(Device *d) {
    if (!d->pend.active) return;
    if (d->enc) { d->pend.active = 0; return; }
    begin_pass(d);
    end_pass(d);
}
// render target or depth-stencil changes: finish the pass of the old targets
static void targets_changing(Device *d) {
    @autoreleasepool {   // also from METHOD_NP methods (dev_SetRenderState)
        if (d->pend.active) begin_pass_flush_clear(d);
        end_pass(d);
    }
}

// ---------------- utility pipelines (clears, copies, presentation) ----------------
static const char util_msl[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct QV { float4 pos [[position]]; float2 uv; };\n"
    // r[0]: destination rectangle in clip space (x0, y0, x1, y1); r[1]: source coordinates; r[2].x: depth
    "vertex QV quad_vs(uint vid [[vertex_id]], constant float4 *r [[buffer(0)]]) {\n"
    "  float2 t = float2(float(vid & 1), float(vid >> 1));\n"
    "  QV o; o.pos = float4(mix(r[0].xy, r[0].zw, t), r[2].x, 1.0); o.uv = mix(r[1].xy, r[1].zw, t); return o; }\n"
    "struct C4 { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; float4 c2 [[color(2)]]; float4 c3 [[color(3)]]; };\n"
    "fragment C4 clear_fs(QV in [[stage_in]], constant float4 *c [[buffer(0)]]) {\n"
    "  C4 o; o.c0 = c[0]; o.c1 = c[1]; o.c2 = c[2]; o.c3 = c[3]; return o; }\n"
    "fragment float4 copy_fs(QV in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  return t.sample(s, in.uv); }\n"
    "fragment float4 copy_opaque_fs(QV in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  return float4(t.sample(s, in.uv).rgb, 1.0); }\n"
    // presentation: the gamma ramp (D3DGAMMARAMP, 256 entries per channel, interpolated) in full-screen mode.
    // gamma: bit 0 the ramp applies; bit 1 dither (rt_enh.h reduced banding): a triangular noise of +-1 step of the
    // output, from a hash of the pixel position; bit 2: the output has 10 bits per channel (one step 1/1023, else 1/255)
    "static float3 dither(float2 p, uint gamma) {\n"
    "  uint2 q = uint2(p);\n"
    "  uint h = q.x * 0x8da6b343u ^ q.y * 0xd8163841u; h ^= h >> 15; h *= 0x2c1b3c6du; h ^= h >> 12;\n"
    "  uint h2 = h * 0x297a2d39u; h2 ^= h2 >> 15;\n"
    "  float3 a = float3(float(h & 0xFFFu), float((h >> 12) & 0xFFFu), float((h >> 20) & 0xFFFu)) / 4096.0;\n"
    "  float3 b = float3(float(h2 & 0xFFFu), float((h2 >> 12) & 0xFFFu), float((h2 >> 20) & 0xFFFu)) / 4096.0;\n"
    "  return (a - b) / ((gamma & 4u) != 0u ? 1023.0 : 255.0); }\n"
    "fragment float4 present_fs(QV in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],\n"
    "                           constant float4 *ramp [[buffer(0)]], constant uint &gamma [[buffer(1)]]) {\n"
    "  float3 c = saturate(t.sample(s, in.uv).rgb);\n"
    "  if ((gamma & 1u) != 0u) {\n"
    "    float3 r;\n"
    "    for (int k = 0; k < 3; k++) { float f = c[k] * 255.0; int i = min(int(floor(f)), 255); int j = min(i + 1, 255);\n"
    "      r[k] = mix(ramp[i][k], ramp[j][k], f - float(i)); }\n"
    "    c = r;\n"
    "  }\n"
    "  if ((gamma & 2u) != 0u) c = saturate(c + dither(in.pos.xy, gamma));\n"
    "  return float4(c, 1.0); }\n"
    // enhanced presentation (rt_enh.h): HDR expansion and GT7 tone mapping. The GT7 functions are a port of
    // gt7_tone_mapping.cpp v1.0 (Polyphony Digital Inc., MIT License; the notice is at present_tm_consts).
    // Units: 1.0 = SDR white, the EDR unit of macOS. k.paper is paper white and k.target the peak in these units (both
    // 1 for SDR output; present_tm_consts).
    // rel: the peak of the expansion as a factor of paper white (1 or more); w, h: the size of the drawable in pixels
    ENH_GT7_MSL
    "static float3 tm_ramp(float3 c, constant float4 *ramp, uint gamma) {\n"
    "  if ((gamma & 1u) == 0u) return c;\n"
    "  float3 r;\n"
    "  for (int j = 0; j < 3; j++) { float f = c[j] * 255.0; int i = min(int(floor(f)), 255); int i1 = min(i + 1, 255);\n"
    "    r[j] = mix(ramp[i][j], ramp[i1][j], f - float(i)); }\n"
    "  return r; }\n"
    "static float3 tm_lin(float3 c) { return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }\n"
    "static float tm_luma(float3 l) { return dot(l, float3(0.2126, 0.7152, 0.0722)); }\n"
    // the scene: a linear SDR color -> the output color (EDR units for HDR output: 1.0 = SDR white; linear SDR
    // otherwise). The game's image is SDR: its highlights get back a range above paper white. The expansion acts on
    // luminance and scales the three channels by the same factor, so the hue and the saturation stay those of the
    // game. Below the knee (0.25, sRGB 0.54) the luminance does not change. Units of the curve: 1.0 = paper white.
    //   HDR output without tone mapping: above the knee the curve
    //     knee + (rel - knee) * (a u + (1 - a) u^3), u = (Y - knee) / (1 - knee), a = (1 - knee) / (rel - knee)
    //   has slope 1 at the knee and gives SDR white the peak (rel = peak / paper white).
    //   With tone mapping: an inverse Reinhard curve with slope 1 at the knee gives SDR white 1 + 19 (1 - knee) times
    //   paper white, and the GT7 curve then fits it to the peak (SDR white for SDR output).
    "static float3 scene_tm(float3 l, constant TM &k) {\n"
    "  float knee = 0.25;\n"
    "  float Y = tm_luma(l);\n"
    "  float Ye;\n"
    "  if ((k.mode & 8u) != 0u && (k.mode & 1u) == 0u) {\n"
    "    float u = saturate((Y - knee) / (1.0 - knee));\n"
    "    float a = min((1.0 - knee) / max(k.rel - knee, 1e-3), 1.0);\n"
    "    Ye = Y <= knee ? Y : knee + (k.rel - knee) * (a * u + (1.0 - a) * u * u * u);\n"
    "  } else {\n"
    "    float t = min(max(Y - knee, 0.0) / (1.0 - knee), 0.95);\n"
    "    Ye = Y <= knee ? Y : knee + (1.0 - knee) * t / (1.0 - t);\n"
    "  }\n"
    "  float3 x = l * (Y > 1e-6 ? Ye / Y : 1.0) * k.paper;\n"
    "  x = float3(0.6274040 * x.r + 0.3292820 * x.g + 0.0433136 * x.b, 0.0690970 * x.r + 0.9195400 * x.g + 0.0113612 * x.b,\n"
    "             0.0163916 * x.r + 0.0880132 * x.g + 0.8955950 * x.b);\n"
    // without tone mapping a color above the peak is scaled down as a whole, so that its hue stays
    "  float xm = max(x.r, max(x.g, x.b));\n"
    "  float3 o = (k.mode & 1u) != 0u ? gt7(x, k) : (xm > k.target ? x * (k.target / xm) : x);\n"
    "  return float3(1.6604910 * o.r - 0.5876411 * o.g - 0.0728499 * o.b, -0.1245505 * o.r + 1.1328999 * o.g - 0.0083494 * o.b,\n"
    "                -0.0181508 * o.r - 0.1005789 * o.g + 1.1187297 * o.b); }\n"
    // the HDR calibration test image (EDR units): a panel on the right half of the screen, next to the rows of the
    // calibration page of the menu (x 53 % to 77 %, y 33 % to 61 % of the back buffer, the empty area of the page in
    // the main menu and in the pause menu). p is the position in back buffer pixels. The panel is black with a gray
    // frame. Left: a square at the maximum of the screen (64 x SDR white; macOS clips it to the peak of the screen)
    // with a disc at the chosen peak and a ring at 0.75 x the chosen peak. At the right setting the disc disappears
    // and the ring stays visible; with the peak set too high both disappear, with the peak too low both are visible.
    // Right: a bar at paper white (the white of the menus) above eight steps of the game's gray scale (sRGB 0.125 to
    // 1.0) through the scene curve.
    "static float3 calib(float2 p, float3 c, constant TM &k) {\n"
    "  float x0 = 0.53 * k.w, x1 = 0.77 * k.w, y0 = 0.33 * k.h, y1 = 0.61 * k.h;\n"
    "  if (p.x < x0 || p.x >= x1 || p.y < y0 || p.y >= y1) return c;\n"
    "  float bw = max(1.0, floor(k.h / 360.0));\n"
    "  if (p.x < x0 + bw || p.x >= x1 - bw || p.y < y0 + bw || p.y >= y1 - bw) return float3(0.35 * k.paper);\n"
    "  float m = 0.07 * (y1 - y0), sd = (y1 - y0) - 2.0 * m;\n"
    "  float sx = x0 + m, sy = y0 + m;\n"
    "  if (p.x >= sx && p.x < sx + sd && p.y >= sy && p.y < sy + sd) {\n"
    "    float r = length(p - float2(sx + 0.5 * sd, sy + 0.5 * sd)) / sd;\n"
    "    if (r < 0.11) return float3(k.target);\n"
    "    if (abs(r - 0.30) < 0.035) return float3(0.75 * k.target);\n"
    "    return float3(64.0);\n"
    "  }\n"
    "  float rx = sx + sd + m, rw = x1 - m - rx;\n"
    "  if (rw <= 0.0 || p.x < rx || p.x >= rx + rw || p.y < sy || p.y >= sy + sd) return float3(0.0);\n"
    "  float v = (p.y - sy) / sd;\n"
    "  if (v < 0.38) return float3(k.paper);\n"
    "  if (v < 0.46) return float3(0.0);\n"
    "  float q = (p.x - rx) / rw * 8.0;\n"
    "  if (fract(q) * rw / 8.0 < bw) return float3(0.0);\n"
    "  return scene_tm(tm_lin(float3(float(min(int(q), 7) + 1) / 8.0)), k); }\n"
    // mode: 1 GT7 tone mapping, 2 the drawable is an EDR layer (extended linear, the screen's primaries), 8 HDR output,
    // 16 the frame has a scene, 32 the HDR calibration test image, 64 the replaced post-processing shader of
    // d3d9_enh_scene_target made the scene of this frame: tone mapping and HDR output are already in the back buffer,
    // which holds gamma-encoded values with 1.0 = paper white (above 1.0: the HDR range, sRGB-encoded). Such a frame
    // gets no scene curve here: the back buffer is decoded and scaled to paper white.
    // t is the back buffer; rt is the back buffer at the end of the scene, before the UI of the frame (t itself when
    // the frame has no UI after the scene). The scene gets the scene curve; the UI stays at paper white. A pixel that
    // the UI changed: final + (scene output - paper white x scene) x min(Y final / Y scene, 1). This keeps the curve
    // for an unchanged pixel, scales it with a fade or a dark panel over the scene, and adds UI light at paper white.
    "fragment float4 present_enh_fs(QV in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]],\n"
    "                               constant float4 *ramp [[buffer(0)]], constant uint &gamma [[buffer(1)]],\n"
    "                               constant TM &k [[buffer(2)]], texture2d<float> rt [[texture(1)]]) {\n"
    "  float3 l, disp;\n"
    "  if ((k.mode & 64u) != 0u) {\n"
    "    float3 e = max(t.sample(s, in.uv).rgb, 0.0);\n"
    "    disp = tm_lin(select(e, tm_ramp(saturate(e), ramp, gamma), e <= 1.0)) * k.paper;\n"
    "  } else {\n"
    "  l = tm_lin(tm_ramp(saturate(t.sample(s, in.uv).rgb), ramp, gamma));\n"
    "  disp = l;\n"
    "  if ((k.mode & 9u) != 0u) {\n"
    "    if ((k.mode & 16u) != 0u) {\n"
    "      float3 r = tm_lin(tm_ramp(saturate(rt.sample(s, in.uv).rgb), ramp, gamma));\n"
    "      float yr = tm_luma(r);\n"
    "      float w = yr > 1e-6 ? min(tm_luma(l) / yr, 1.0) : 0.0;\n"
    "      disp = max(l * k.paper + (scene_tm(r, k) - r * k.paper) * w, 0.0);\n"
    "    } else {\n"
    "      disp = l * k.paper;\n"
    "    }\n"
    "  }\n"
    "  }\n"
    "  if ((k.mode & 32u) != 0u) disp = calib(in.uv * float2(k.w, k.h), disp, k);\n"
    "  if ((k.mode & 2u) != 0u) return float4(disp, 1.0);\n"
    "  disp = saturate(disp);\n"
    "  float3 e = select(1.055 * pow(disp, 1.0 / 2.4) - 0.055, disp * 12.92, disp <= 0.0031308);\n"
    "  if ((gamma & 2u) != 0u) e = saturate(e + dither(in.pos.xy, gamma));\n"
    "  return float4(e, 1.0); }\n"
    // the ray tracing geometry of a GPU-skinned draw (rta_capture_skin): the positions in the local space of the mesh,
    // as in the vertex shaders of the game: a0 = 3 x the blend indices (UBYTE4); each row j of the bone matrix is the
    // sum of the 4 weights (UBYTE4N, or D3DCOLOR with its BGRA order) x the register bone + a0 + j (0 beyond the copied
    // registers); the position is dot(float4(position.xyz, 1), row j)
    "struct RtaSkinJob { uint vstart, stride, pos, idx, w, wbgra, nv, bone, nb, out; };\n"
    "kernel void rta_skin(device const uchar *vb [[buffer(0)]], constant RtaSkinJob &j [[buffer(1)]],\n"
    "  device const float4 *bones [[buffer(2)]], device float *out [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
    "  if (i >= j.nv) return;\n"
    "  device const uchar *v = vb + j.vstart + i * j.stride;\n"
    "  float4 p = float4(*(device const packed_float3 *)(v + j.pos), 1.0);\n"
    "  uint ib = *(device const uint *)(v + j.idx), wb = *(device const uint *)(v + j.w);\n"
    "  uint4 ix = uint4(ib & 255u, (ib >> 8) & 255u, (ib >> 16) & 255u, ib >> 24) * 3u;\n"
    "  float4 w = float4(float(wb & 255u), float((wb >> 8) & 255u), float((wb >> 16) & 255u), float(wb >> 24)) / 255.0;\n"
    "  if (j.wbgra != 0u) w = w.zyxw;\n"
    "  float3 q = float3(0.0);\n"
    "  for (uint r = 0u; r < 3u; r++) {\n"
    "    float4 b = float4(0.0);\n"
    "    for (uint k = 0u; k < 4u; k++) if (ix[k] + r < j.nb) b += w[k] * bones[j.bone + ix[k] + r];\n"
    "    q[r] = dot(p, b);\n"
    "  }\n"
    "  device float *o = out + j.out / 4u + i * 3u;\n"
    "  o[0] = q.x; o[1] = q.y; o[2] = q.z;\n"
    "}\n";

typedef struct { char tag; uint8_t mask, blend, samples; uint16_t fmt[4]; uint16_t dfmt, sfmt; } UtilKey;
// tag 'C': clear quad (mask: color written); 'K': copy; 'O': opaque copy; 'P': present; 'H': enhanced present
// (tone mapping, HDR); blend: alpha blending
static id<MTLRenderPipelineState> util_pso(Device *d, const UtilKey *k) {
    NSData *key = [NSData dataWithBytes:k length:sizeof *k];
    id<MTLRenderPipelineState> p = d->util[key];
    if (p) return p;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [d->util_lib newFunctionWithName:@"quad_vs"];
    NSString *fs = k->tag == 'C' ? @"clear_fs" : k->tag == 'K' ? @"copy_fs" : k->tag == 'O' ? @"copy_opaque_fs" :
                   k->tag == 'H' ? @"present_enh_fs" : @"present_fs";
    pd.fragmentFunction = [d->util_lib newFunctionWithName:fs];
    for (int i = 0; i < 4; i++) if (k->fmt[i]) {
        pd.colorAttachments[i].pixelFormat = (MTLPixelFormat)k->fmt[i];
        pd.colorAttachments[i].writeMask = k->mask ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        if (k->blend) {
            pd.colorAttachments[i].blendingEnabled = YES;
            pd.colorAttachments[i].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            pd.colorAttachments[i].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            pd.colorAttachments[i].sourceAlphaBlendFactor = MTLBlendFactorOne;
            pd.colorAttachments[i].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        }
    }
    pd.depthAttachmentPixelFormat = (MTLPixelFormat)k->dfmt;
    pd.stencilAttachmentPixelFormat = (MTLPixelFormat)k->sfmt;
    pd.rasterSampleCount = k->samples ? k->samples : 1;
    NSError *err = nil;
    p = [d->mtl newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!p) rt_fatal("[d3d9] utility pipeline '%c' not created: %s", k->tag, err.localizedDescription.UTF8String);
    if (d->util.count >= 256) [d->util removeAllObjects];
    d->util[key] = p;
    return p;
}
static id<MTLDepthStencilState> clear_dss(Device *d, uint32_t flags) {
    NSNumber *key = @(0x100 | (flags & 6));
    id<MTLDepthStencilState> s = d->dss_cache[key];
    if (s) return s;
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = (flags & 2) != 0;
    if (flags & 4) {
        MTLStencilDescriptor *st = [MTLStencilDescriptor new];
        st.stencilCompareFunction = MTLCompareFunctionAlways;
        st.depthStencilPassOperation = MTLStencilOperationReplace;
        st.readMask = st.writeMask = 0xFF;
        dd.frontFaceStencil = st; dd.backFaceStencil = st;
    }
    s = [d->mtl newDepthStencilStateWithDescriptor:dd];
    if (!s) rt_fatal("[d3d9] Metal did not create a depth-stencil state");
    d->dss_cache[key] = s;
    return s;
}
// clear a rectangle of the current targets with a quad (partial clears)
static void clear_quad(Device *d, uint32_t flags, const float *col, float z, uint32_t stencil, int32_t x0, int32_t y0, int32_t x1, int32_t y1) {
    M4Render *e = begin_pass(d);
    UtilKey k; memset(&k, 0, sizeof k);
    k.tag = 'C'; k.mask = (flags & 1) ? 1 : 0; k.samples = (uint8_t)d->pass_ms;
    float cols[4][4];
    int srgb = d->st.rs[RS_SRGBWRITEENABLE] != 0;
    for (int i = 0; i < 4; i++) {
        memcpy(cols[i], col, 16);
        if (!d->rt[i]) continue;
        Tex *t = d->rt[i]->tex;
        k.fmt[i] = (uint16_t)((srgb && t->f->srgb != MTLPixelFormatInvalid) ? t->f->srgb : t->f->mtl);
        if (!t->f->alpha) cols[i][3] = 1.0f;
    }
    if (d->ds && !d->pass_nods) { k.dfmt = (uint16_t)d->ds->tex->f->mtl; if (d->ds->tex->f->kind == 2) k.sfmt = k.dfmt; }
    id<MTLRenderPipelineState> p = util_pso(d, &k);
    [e setRenderPipelineState:p]; d->cur_pso = p; d->enc_ok = 0;
    id<MTLDepthStencilState> ds = clear_dss(d, flags);
    [e setDepthStencilState:ds]; d->cur_dss = ds;
    [e setStencilReferenceValue:stencil & 0xFF];
    [e setViewport:(MTLViewport){0, 0, d->pass_w, d->pass_h, 0, 1}];
    [e setScissorRect:(MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)}];
    [e setCullMode:MTLCullModeNone];
    [e setTriangleFillMode:MTLTriangleFillModeFill];
    [e setDepthBias:0 slopeScale:0 clamp:0];
    float W = (float)d->pass_w, H = (float)d->pass_h;
    float r[12] = {2.0f * x0 / W - 1.0f, 1.0f - 2.0f * y0 / H, 2.0f * x1 / W - 1.0f, 1.0f - 2.0f * y1 / H, 0, 0, 1, 1, z, 0, 0, 0};
    [e setVertexBytes:r length:sizeof r atIndex:0];
    [e setFragmentBytes:cols length:sizeof cols atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

// ---------------- constants ----------------
// temporal anti-aliasing (rt_enh.h aa): a draw that tests against the depth buffer of the scene target gets the
// sub-pixel jitter of the frame (also the passes of the game that test against that depth, so that they agree with
// the jittered depth). The jitter starts in the frame after a frame with MetalFX, so a frame without the MetalFX pass
// stops it at the next frame. A draw whose viewport does not cover the whole depth buffer (the planar reflection of
// the game, a 512 x 512 view) gets no jitter: MetalFX does not process that view. Returns the phase (1 .. the number of
// phases of the render size, taa_phases), or 0 for no jitter.
static int taa_jitter_phase(const Device *d) {
    uint32_t f = d->frame + 1;
    if (!rt_enh || rt_enh->aa < 1 || !enh_st.on || !d->taa_last || d->taa_last + 1 != f) return 0;
    if (!d->ds || !d->taa_ds || d->ds->tex->mtl != d->taa_ds || !d->st.rs[RS_ZENABLE]) return 0;
    if (d->st.vp[0] || d->st.vp[1] || d->st.vp[2] != d->ds->w || d->st.vp[3] != d->ds->h) return 0;
    return (int)(f % taa_phases(d->ds->tex)) + 1;
}
static void pos_fixup(Device *d, float *f) {
    State *S = &d->st;
    float w = (float)S->vp[2], h = (float)S->vp[3], zr = fbits(S->vp[5]) - fbits(S->vp[4]);
    f[0] = w > 0 ? (63.0f / 64.0f) / w : 0.0f;
    f[1] = h > 0 ? -(63.0f / 64.0f) / h : 0.0f;
    if (taa_jitter_phase(d)) {
        // the jitter in storage pixels (x right, y down) as a clip-space offset; the storage can be smaller (upscaling)
        float jx, jy, k = (float)d->pass_sn / (float)d->pass_sd;
        d3d9_enh_taa_jitter(d->frame + 1, taa_phases(d->ds->tex), (uint32_t)d->ds->tex->mtl.width, d->ds->tex->w, &jx, &jy);
        if (w > 0) f[0] += 2.0f * jx / (w * k);
        if (h > 0) f[1] -= 2.0f * jy / (h * k);
    }
    f[2] = fbits(S->rs[RS_DEPTHBIAS]) / (zr != 0.0f ? zr : 1.0f);
    f[3] = fbits(S->rs[RS_POINTSIZE]);
}
static void mat_mul(const float *a, const float *b, float *o) {   // row-vector D3D matrices: o = a * b
    float t[16];
    for (int i = 0; i < 4; i++) for (int j = 0; j < 4; j++)
        t[i * 4 + j] = a[i * 4] * b[j] + a[i * 4 + 1] * b[4 + j] + a[i * 4 + 2] * b[8 + j] + a[i * 4 + 3] * b[12 + j];
    memcpy(o, t, sizeof t);
}
// the normal matrix: inverse transpose of the upper 3x3
static void normal_mat(const float *m, float *o) {
    float a = m[0], b = m[1], c3 = m[2], dd = m[4], e = m[5], f = m[6], g = m[8], h = m[9], i = m[10];
    float k00 = e * i - f * h, k01 = -(dd * i - f * g), k02 = dd * h - e * g;
    float k10 = -(b * i - c3 * h), k11 = a * i - c3 * g, k12 = -(a * h - b * g);
    float k20 = b * f - c3 * e, k21 = -(a * f - c3 * dd), k22 = a * e - b * dd;
    float det = a * k00 + b * k01 + c3 * k02;
    float s = det != 0.0f ? 1.0f / det : 0.0f;
    memset(o, 0, 64);
    // (M^-1)^T = cofactor matrix / det
    o[0] = k00 * s; o[1] = k01 * s; o[2] = k02 * s;
    o[4] = k10 * s; o[5] = k11 * s; o[6] = k12 * s;
    o[8] = k20 * s; o[9] = k21 * s; o[10] = k22 * s;
    o[15] = 1.0f;
}
static void ff_consts(Device *d, FFVSConsts *k) {
    State *S = &d->st;
    memset(k, 0, sizeof *k);
    pos_fixup(d, k->pos_fixup);
    memcpy(k->proj, S->xf[3], 64);
    for (int i = 0; i < 4; i++) { mat_mul(S->xf[256 + i], S->xf[2], k->wv[i]); normal_mat(k->wv[i], k->wvn[i]); }
    for (int i = 0; i < 8; i++) memcpy(k->tex[i], S->xf[16 + i], 64);
    float w = (float)S->vp[2], h = (float)S->vp[3];
    k->vp[0] = (float)S->vp[0]; k->vp[1] = (float)S->vp[1]; k->vp[2] = w > 0 ? 2.0f / w : 0.0f; k->vp[3] = h > 0 ? 2.0f / h : 0.0f;
    k->zr[0] = fbits(S->vp[4]); k->zr[1] = fbits(S->vp[5]) - fbits(S->vp[4]);
    memcpy(k->mat_diffuse, &S->material[0], 16); memcpy(k->mat_ambient, &S->material[4], 16);
    memcpy(k->mat_specular, &S->material[8], 16); memcpy(k->mat_emissive, &S->material[12], 16);
    k->mat_power[0] = S->material[16];
    color4(S->rs[RS_AMBIENT], k->ambient);
    k->fog[0] = fbits(S->rs[RS_FOGSTART]); k->fog[1] = fbits(S->rs[RS_FOGEND]); k->fog[2] = fbits(S->rs[RS_FOGDENSITY]);
    k->point[0] = fbits(S->rs[RS_POINTSIZE]); k->point[1] = fbits(S->rs[RS_POINTSIZE_MIN]);
    k->point[2] = fbits(S->rs[RS_POINTSIZE_MAX]); k->point[3] = h;
    k->point_abc[0] = fbits(S->rs[RS_POINTSCALE_A]); k->point_abc[1] = fbits(S->rs[RS_POINTSCALE_B]); k->point_abc[2] = fbits(S->rs[RS_POINTSCALE_C]);
    const float *V = S->xf[2];
    for (uint32_t i = 0; i < S->nactive; i++) {
        Light *l = light_find(S, S->active[i]);
        if (!l) continue;
        FFLight *o = &k->light[i];
        float L[26]; memcpy(L, l->data, sizeof L);
        memcpy(o->diffuse, &L[1], 16); memcpy(o->specular, &L[5], 16); memcpy(o->ambient, &L[9], 16);
        float px = L[13], py = L[14], pz = L[15], dx = L[16], dy = L[17], dz = L[18];
        o->position[0] = px * V[0] + py * V[4] + pz * V[8] + V[12];
        o->position[1] = px * V[1] + py * V[5] + pz * V[9] + V[13];
        o->position[2] = px * V[2] + py * V[6] + pz * V[10] + V[14];
        o->position[3] = 1.0f;
        o->direction[0] = dx * V[0] + dy * V[4] + dz * V[8];
        o->direction[1] = dx * V[1] + dy * V[5] + dz * V[9];
        o->direction[2] = dx * V[2] + dy * V[6] + dz * V[10];
        o->att[0] = L[19]; o->att[1] = L[20]; o->att[2] = L[21]; o->att[3] = L[22];
        o->spot[0] = L[23]; o->spot[1] = cosf(L[24] * 0.5f); o->spot[2] = cosf(L[25] * 0.5f);
    }
}
static void ps_consts_header(Device *d, PSConsts *k) {
    State *S = &d->st;
    k->alpha_ref[0] = (float)(S->rs[RS_ALPHAREF] & 0xFF);
    k->alpha_ref[1] = S->rs[RS_ALPHATESTENABLE] ? 1.0f : 0.0f;
    k->alpha_ref[2] = (float)S->rs[RS_ALPHAFUNC];
    k->fog[0] = fbits(S->rs[RS_FOGSTART]); k->fog[1] = fbits(S->rs[RS_FOGEND]); k->fog[2] = fbits(S->rs[RS_FOGDENSITY]);
    color4(S->rs[RS_FOGCOLOR], k->fog_color);
    memset(k->fog_mode, 0, sizeof k->fog_mode);
    if (S->rs[RS_FOGENABLE]) {
        uint32_t table = S->rs[RS_FOGTABLEMODE];
        if (table >= 1 && table <= 3) {
            const float *P = S->xf[3];
            // pixel fog uses the eye distance (w) with a perspective projection and fixed-function vertices
            int wfog = !S->vs && !(P[3] == 0.0f && P[7] == 0.0f && P[11] == 0.0f && P[15] == 1.0f);
            k->fog_mode[0] = (float)table; k->fog_mode[1] = wfog ? 2.0f : 1.0f;
        } else { k->fog_mode[0] = 1.0f; k->fog_mode[1] = 0.0f; }   // the vertex fog factor
    }
    color4(S->rs[RS_TEXTUREFACTOR], k->tfactor);
    for (int i = 0; i < 8; i++) {
        color4(S->tss[i][TSS_CONSTANT], k->tss_const[i]);
        k->bumpenv[i][0] = fbits(S->tss[i][TSS_BUMPENVMAT00]); k->bumpenv[i][1] = fbits(S->tss[i][TSS_BUMPENVMAT01]);
        k->bumpenv[i][2] = fbits(S->tss[i][TSS_BUMPENVMAT10]); k->bumpenv[i][3] = fbits(S->tss[i][TSS_BUMPENVMAT11]);
        k->bumplum[i][0] = fbits(S->tss[i][TSS_BUMPENVLSCALE]); k->bumplum[i][1] = fbits(S->tss[i][TSS_BUMPENVLOFFSET]);
        k->bumplum[i][2] = k->bumplum[i][3] = 0.0f;
    }
    // MetalFX upscaling (a render pass at the render size, Tex.sd > 1): VPOS in Direct3D pixels, and a mip bias of
    // log2(render size / output size) so that textures keep the detail of the output size
    float vk = 1.0f, mb = 0.0f;
    if (d->pass_sd > 1 && d->pass_sn) { vk = (float)d->pass_sd / (float)d->pass_sn; mb = -log2f(vk); }
    // z: the jitter phase of the draw for texkill (d3d_kill_ref; 0: no jitter, the Direct3D limit)
    k->vpos_k[0] = k->vpos_k[1] = vk; k->vpos_k[2] = (float)taa_jitter_phase(d); k->vpos_k[3] = 0.0f;
    for (int s = 0; s < 16; s++) k->lod_bias[s >> 2][s & 3] = fbits(S->samp[s][SAMP_MIPMAPLODBIAS]) + mb;
    memcpy(k->i, S->psi, sizeof k->i);
    memcpy(k->b, S->psb, sizeof k->b);
}

// ---------------- drawing ----------------
static int ff_reg(int usage, int index) {
    switch (usage) {
    case DU_POSITION: case DU_POSITIONT: return index == 0 ? FF_IN_POSITION : -1;
    case DU_BLENDWEIGHT: return index == 0 ? FF_IN_BLENDWEIGHT : -1;
    case DU_BLENDINDICES: return index == 0 ? FF_IN_BLENDINDICES : -1;
    case DU_NORMAL: return index == 0 ? FF_IN_NORMAL : -1;
    case DU_PSIZE: return index == 0 ? FF_IN_PSIZE : -1;
    case DU_COLOR: return index == 0 ? FF_IN_COLOR0 : index == 1 ? FF_IN_COLOR1 : -1;
    case DU_TEXCOORD: return index < 8 ? FF_IN_TEXCOORD0 + index : -1;
    default: return -1;
    }
}
static void ff_vs_key(Device *d, FFVSKey *k, int points) {
    State *S = &d->st;
    switch (S->rs[RS_VERTEXBLEND]) {
    case 1: k->blend = 1; break;
    case 2: k->blend = 2; break;
    case 3: k->blend = 3; break;
    case 255: LOG_ONCE("[d3d9] D3DVBF_TWEENING is not supported: vertices are not blended"); break;
    default: break;
    }
    if (S->rs[RS_INDEXEDVERTEXBLENDENABLE]) LOG_ONCE("[d3d9] indexed vertex blending is not offered (MaxVertexBlendMatrixIndex 0)");
    k->lighting = S->rs[RS_LIGHTING] && !k->pretransformed;
    k->normalize = S->rs[RS_NORMALIZENORMALS] != 0;
    k->localviewer = S->rs[RS_LOCALVIEWER] != 0;
    k->specular = S->rs[RS_SPECULARENABLE] != 0;
    static const int src_rs[4] = {RS_DIFFUSEMATERIALSOURCE, RS_SPECULARMATERIALSOURCE, RS_AMBIENTMATERIALSOURCE, RS_EMISSIVEMATERIALSOURCE};
    for (int i = 0; i < 4; i++) {
        uint32_t v = S->rs[RS_COLORVERTEX] ? S->rs[src_rs[i]] : 0;
        if ((v == 1 && !k->has_color0) || (v == 2 && !k->has_color1) || v > 2) v = 0;
        k->mat_src[i] = (uint8_t)v;
    }
    if (k->lighting)
        for (uint32_t i = 0; i < S->nactive; i++) { Light *l = light_find(S, S->active[i]); k->light[i] = (uint8_t)(l ? l->data[0] : 0); }
    uint32_t table = S->rs[RS_FOGTABLEMODE], vmode = S->rs[RS_FOGVERTEXMODE];
    k->fog_mode = (uint8_t)(S->rs[RS_FOGENABLE] && (table == 0 || table > 3) && vmode <= 3 ? vmode : 0);
    k->range_fog = S->rs[RS_RANGEFOGENABLE] != 0;
    for (int i = 0; i < 8; i++) {
        uint32_t tci = S->tss[i][TSS_TEXCOORDINDEX];
        k->tci[i] = (uint8_t)((((tci >> 16) & 0xF) << 4) | (tci & 7));
        uint32_t n = S->tss[i][TSS_TEXTURETRANSFORMFLAGS] & 0xFF;
        k->ttff[i] = (uint8_t)(n > 4 ? 4 : n);
    }
    k->points = (uint8_t)points;
    k->point_scale = points && S->rs[RS_POINTSCALEENABLE];
}
static void ff_ps_key(Device *d, FFPSKey *k) {
    State *S = &d->st;
    for (int i = 0; i < 8; i++) {
        const uint32_t *t = S->tss[i];
        k->st[i].cop = (uint8_t)t[TSS_COLOROP]; k->st[i].aop = (uint8_t)t[TSS_ALPHAOP];
        k->st[i].ca[0] = (uint8_t)t[TSS_COLORARG0]; k->st[i].ca[1] = (uint8_t)t[TSS_COLORARG1]; k->st[i].ca[2] = (uint8_t)t[TSS_COLORARG2];
        k->st[i].aa[0] = (uint8_t)t[TSS_ALPHAARG0]; k->st[i].aa[1] = (uint8_t)t[TSS_ALPHAARG1]; k->st[i].aa[2] = (uint8_t)t[TSS_ALPHAARG2];
        k->st[i].res = (uint8_t)t[TSS_RESULTARG];
        k->st[i].ttype = (uint8_t)tex_type_of(S->tex[i]);
        uint32_t f = t[TSS_TEXTURETRANSFORMFLAGS];
        if (f & 0x100) { uint32_t n = f & 0xFF; k->st[i].proj = (uint8_t)(n >= 2 && n <= 4 ? n : 4); }
        if (t[TSS_COLOROP] == 1) break;
    }
    k->specular = S->rs[RS_SPECULARENABLE] != 0;
}
static Tex *bound_tex(Device *d, int s) {
    Obj *o = d->st.tex[s];
    if (!o) return NULL;
    Tex *t = (Tex *)o;
    return t->mtl ? t : NULL;
}
typedef struct { __unsafe_unretained id<MTLBuffer> buf; uint32_t off; uint32_t stride; int on; } UpStream;

static void post_consts(Device *d, PSConsts *k);
static void video_consts(Device *d, PSConsts *k);
// the bindings of prepare: only a binding that differs from the binding of the current encoder goes to Metal
// (Device.enc_vbuf ..). A new offset in the same buffer uses the offset call.
static void bind_vbuf(Device *d, M4Render *e, __unsafe_unretained id<MTLBuffer> b, NSUInteger off, NSUInteger i) {
    if (d->enc_vbuf[i] == b) { if (d->enc_voff[i] != off) { [e setVertexBufferOffset:off atIndex:i]; d->enc_voff[i] = off; } return; }
    [e setVertexBuffer:b offset:off atIndex:i]; d->enc_vbuf[i] = b; d->enc_voff[i] = off;
}
static void bind_fbuf0(Device *d, M4Render *e, __unsafe_unretained id<MTLBuffer> b, NSUInteger off) {
    if (d->enc_fbuf0 == b) { if (d->enc_foff0 != off) { [e setFragmentBufferOffset:off atIndex:0]; d->enc_foff0 = off; } return; }
    [e setFragmentBuffer:b offset:off atIndex:0]; d->enc_fbuf0 = b; d->enc_foff0 = off;
}
static void bind_ftex(Device *d, M4Render *e, __unsafe_unretained id<MTLTexture> t, __unsafe_unretained id<MTLSamplerState> s, NSUInteger i) {
    if (d->enc_ftex[i] != t) { [e setFragmentTexture:t atIndex:i]; d->enc_ftex[i] = t; }
    if (d->enc_fsmp[i] != s) { [e setFragmentSamplerState:s atIndex:i]; d->enc_fsmp[i] = s; }
}
static void bind_vtex(Device *d, M4Render *e, __unsafe_unretained id<MTLTexture> t, __unsafe_unretained id<MTLSamplerState> s, NSUInteger i) {
    if (d->enc_vtex[i] != t) { [e setVertexTexture:t atIndex:i]; d->enc_vtex[i] = t; }
    if (d->enc_vsmp[i] != s) { [e setVertexSamplerState:s atIndex:i]; d->enc_vsmp[i] = s; }
}
// everything a draw needs; 0: skip the draw (the reason was logged)
static int rtl_want(Device *d);
static void rtl_bind(Device *d, M4Render *e);
static int rfl_want(Device *d);
static void rfl_bind(Device *d, M4Render *e);
static int enh_is_scene_target(const Device *d, const Surf *s);
static int fn_ready(D3D9Fn *f);
static int prepare(Device *d, int points, const UpStream *up, uint32_t *instances, int indexed) {
    State *S = &d->st;
    Decl *dc = S->decl;
    if (!dc) { LOG_ONCE("[d3d9] draw without a vertex declaration or FVF"); return 0; }
    if (!d->rt[0]) { LOG_ONCE("[d3d9] draw without a render target"); return 0; }
    Shader *vs = S->vs;
    int ff = !vs;
    uint8_t cls[16] = {0};
    uint16_t present = 0;
    PSOKey pk; memset(&pk, 0, sizeof pk);
    FFVSKey fk; memset(&fk, 0, sizeof fk);
    uint32_t streams = 0, ends[16] = {0};
    for (uint32_t i = 0; i < dc->n; i++) {
        int usage = dc->el[i].usage, index = dc->el[i].index, type = dc->el[i].type, r = -1;
        if (type > DT_FLOAT16_4 || dc->el[i].stream > 15) continue;
        if (ff) r = ff_reg(usage, index);
        else {
            for (int k = 0; k < 16 && r < 0; k++)
                if (vs->info.in[k].used && vs->info.in[k].usage == usage && vs->info.in[k].index == index) r = k;
            if (r < 0 && usage == DU_POSITIONT)
                for (int k = 0; k < 16 && r < 0; k++)
                    if (vs->info.in[k].used && vs->info.in[k].usage == DU_POSITION && vs->info.in[k].index == index) r = k;
        }
        if (r < 0 || (present >> r & 1)) continue;
        if (dt_mtl[type] == MTLVertexFormatInvalid) { LOG_ONCE("[d3d9] vertex element type %d (UDEC3) is not supported", type); return 0; }
        present |= (uint16_t)(1u << r);
        cls[r] = (uint8_t)dt_class(type);
        uint32_t st = dc->el[i].stream;
        pk.vl.attr[r].fmt = (uint8_t)dt_mtl[type]; pk.vl.attr[r].buf = (uint8_t)(1 + st); pk.vl.attr[r].off = dc->el[i].offset;
        streams |= 1u << st;
        uint32_t end = (uint32_t)dc->el[i].offset + dt_size[type];
        if (end > ends[st]) ends[st] = end;
        if (ff) {
            if (usage == DU_POSITIONT) fk.pretransformed = 1;
            else if (usage == DU_NORMAL) fk.has_normal = 1;
            else if (usage == DU_PSIZE) fk.has_psize = 1;
            else if (usage == DU_COLOR) { if (index == 0) fk.has_color0 = 1; else fk.has_color1 = 1; }
            else if (usage == DU_TEXCOORD) fk.tc_dim[index] = dt_comps[type];
        }
    }
    *instances = 1;
    if (indexed && (S->stream[0].freq & 0x40000000u)) *instances = S->stream[0].freq & 0x3FFFFFFFu;
    for (uint32_t s = 0; s < 16; s++) if (streams >> s & 1) {
        uint32_t stride, off;
        if (s == 0 && up && up->on) { stride = up->stride; off = up->off; }
        else {
            if (!S->stream[s].vb) { LOG_ONCE("[d3d9] a draw reads stream %u, which has no vertex buffer", s); return 0; }
            stride = S->stream[s].stride; off = S->stream[s].off;
        }
        if ((stride & 3) || (off & 3)) { LOG_ONCE("[d3d9] stream %u: stride %u / offset %u not a multiple of 4 bytes", s, stride, off); return 0; }
        if (!stride) { pk.vl.lay[1 + s].stride = (ends[s] + 3) & ~3u; pk.vl.lay[1 + s].step = MTLVertexStepFunctionConstant; }
        else {
            pk.vl.lay[1 + s].stride = stride;
            uint32_t fq = S->stream[s].freq;
            if (*instances > 1 && (fq & 0x80000000u)) { pk.vl.lay[1 + s].step = MTLVertexStepFunctionPerInstance; pk.vl.lay[1 + s].rate = (uint16_t)(fq & 0xFFFF); }
            else pk.vl.lay[1 + s].step = MTLVertexStepFunctionPerVertex;
        }
    }
    // shaders
    D3D9Fn *vf, *pf;
    if (ff) { ff_vs_key(d, &fk, points); vf = ff_vs_fn(d, &fk, cls, present, points); }
    else vf = vs_fn(d, vs, cls, present, points);
    int flat = S->rs[RS_SHADEMODE] == 1, sprite = points && S->rs[RS_POINTSPRITEENABLE];
    // ray-traced light shadows (rt_enh.h contact 2): rtl_want can end the render pass (the TLAS build of the frame)
    int rtl = S->ps && S->ps->enh_rtl && !flat && !sprite && rtl_want(d);
    // the material reflection (rt_enh.h ssr): rfl_want can end the render pass (its textures)
    int rfl = !rtl && S->ps && S->ps->enh_cube >= 0 && !flat && !sprite && rfl_want(d);
    if (S->ps) pf = ps_fn(d, S->ps, flat, sprite, rtl, &rfl);
    else { FFPSKey qk; memset(&qk, 0, sizeof qk); ff_ps_key(d, &qk); pf = ff_ps_fn(d, &qk, flat, sprite); }
    // A draw into the scene target does not wait for the compilation of its shaders or of its pipeline state: while
    // they compile (about 300 ms for a shader that the Metal shader cache does not have), the draw is skipped, and its
    // object appears in the first frame after the compilation. The game draws the scene in each frame. Other draws
    // (post-processing, the HUD, shadow maps, textures that the game can draw only once) wait.
    int nowait = enh_is_scene_target(d, d->rt[0]);
    if (nowait && vf && pf && (!fn_ready(vf) || !fn_ready(pf))) {
        LOG_ONCE("[d3d9] a draw into the scene target is skipped while its shaders compile (first in frame %u)", d->frame + 1);
        return 0;
    }
    fn_wait(d, vf); fn_wait(d, pf);
    if (!vf || !vf->fn || !pf || !pf->fn) return 0;
    // pipeline
    pk.vid = vf->fid; pk.pid = pf->fid;
    int srgb = S->rs[RS_SRGBWRITEENABLE] != 0;
    uint32_t sb = S->rs[RS_SRCBLEND], db = S->rs[RS_DESTBLEND], sba = S->rs[RS_SRCBLENDALPHA], dba = S->rs[RS_DESTBLENDALPHA];
    if (sb == 12) { sb = 5; db = 6; } else if (sb == 13) { sb = 6; db = 5; }
    if (!S->rs[RS_SEPARATEALPHABLENDENABLE]) { sba = sb; dba = db; }
    else if (sba == 12) { sba = 5; dba = 6; } else if (sba == 13) { sba = 6; dba = 5; }
    for (int i = 0; i < 4; i++) {
        if (!d->rt[i]) continue;
        const Fmt *f = d->rt[i]->tex->f;
        pk.c[i].fmt = (uint16_t)((srgb && f->srgb != MTLPixelFormatInvalid) ? f->srgb : f->mtl);
        uint32_t cw = i == 0 ? S->rs[RS_COLORWRITEENABLE] : S->rs[RS_COLORWRITEENABLE1 + i - 1];
        pk.c[i].mask = (uint8_t)(((cw & 1) ? MTLColorWriteMaskRed : 0) | ((cw & 2) ? MTLColorWriteMaskGreen : 0) |
                                 ((cw & 4) ? MTLColorWriteMaskBlue : 0) | ((cw & 8) && f->alpha ? MTLColorWriteMaskAlpha : 0));
        if (S->rs[RS_ALPHABLENDENABLE] && f->blend) {
            pk.c[i].en = 1;
            pk.c[i].sb = (uint8_t)blend_factor(sb, f->alpha); pk.c[i].db = (uint8_t)blend_factor(db, f->alpha);
            pk.c[i].op = (uint8_t)blend_op(S->rs[RS_BLENDOP]);
            pk.c[i].sba = (uint8_t)blend_factor(sba, f->alpha); pk.c[i].dba = (uint8_t)blend_factor(dba, f->alpha);
            pk.c[i].opa = (uint8_t)blend_op(S->rs[RS_SEPARATEALPHABLENDENABLE] ? S->rs[RS_BLENDOPALPHA] : S->rs[RS_BLENDOP]);
        }
    }
    if (d->ds && !d->pass_nods) { pk.dfmt = (uint16_t)d->ds->tex->f->mtl; if (d->ds->tex->f->kind == 2) pk.sfmt = pk.dfmt; }
    pk.samples = (uint8_t)d->rt[0]->tex->ms;
    int pso_pending;
    id<MTLRenderPipelineState> pso = pso_get(d, &pk, vf, pf, !nowait, &pso_pending);
    if (!pso) {
        if (pso_pending) LOG_ONCE("[d3d9] a draw into the scene target is skipped while Metal creates its pipeline state "
                                  "(first in frame %u)", d->frame + 1);
        return 0;
    }
    // textures that need their mipmaps generated (blits, before the render pass)
    for (int s = 0; s < 16; s++) if (pf->samplers >> s & 1) { Tex *t = bound_tex(d, s); if (t && t->mips_dirty) tex_gen_mips(d, t); }
    for (int s = 0; s < 4; s++) if (vf->samplers >> s & 1) { Tex *t = bound_tex(d, 16 + s); if (t && t->mips_dirty) tex_gen_mips(d, t); }
    M4Render *e = begin_pass(d);
    uint64_t serial = d->serial;
    if (pso != d->cur_pso) { [e setRenderPipelineState:pso]; d->cur_pso = pso; }
    id<MTLDepthStencilState> dss = dss_get(d);
    if (dss != d->cur_dss) { [e setDepthStencilState:dss]; d->cur_dss = dss; }
    // fixed-function state: set when it differs from what this encoder has (enc_ok 0: a new encoder, or clear_quad
    // changed it)
    uint32_t sref = S->rs[RS_STENCILREF] & 0xFF, cull = S->rs[RS_CULLMODE], fill = S->rs[RS_FILLMODE];
    uint32_t bias = S->rs[RS_SLOPESCALEDEPTHBIAS], blend = S->rs[RS_BLENDFACTOR];
    int all = !d->enc_ok;
    if (all) {
        // a new encoder, or clear_quad changed the bindings: no binding is known
        memset(d->enc_vbuf, 0, sizeof d->enc_vbuf); memset(d->enc_ftex, 0, sizeof d->enc_ftex); memset(d->enc_fsmp, 0, sizeof d->enc_fsmp);
        memset(d->enc_vtex, 0, sizeof d->enc_vtex); memset(d->enc_vsmp, 0, sizeof d->enc_vsmp); d->enc_fbuf0 = nil;
        d->enc_rtl = nil;
        d->enc_rfl = 0;
        d->enc_vp.width = -1.0; d->enc_sc.width = 0;
        [e setFrontFacingWinding:MTLWindingClockwise];
    }
    if (all || sref != d->enc_sref) [e setStencilReferenceValue:sref];
    if (all || cull != d->enc_cull) [e setCullMode:cull == 2 ? MTLCullModeFront : cull == 3 ? MTLCullModeBack : MTLCullModeNone];
    if (fill == 1) LOG_ONCE("[d3d9] D3DFILL_POINT is drawn as wireframe");
    if (all || fill != d->enc_fill) [e setTriangleFillMode:fill == 3 ? MTLTriangleFillModeFill : MTLTriangleFillModeLines];
    if (all || bias != d->enc_bias) [e setDepthBias:0 slopeScale:fbits(bias) clamp:0];
    if (all || blend != d->enc_blend) {
        float bf[4]; color4(blend, bf);
        [e setBlendColorRed:bf[0] green:bf[1] blue:bf[2] alpha:bf[3]];
    }
    d->enc_ok = 1; d->enc_sref = sref; d->enc_cull = cull; d->enc_fill = fill; d->enc_bias = bias; d->enc_blend = blend;
    // viewport and scissor rectangle in Direct3D pixels; the storage of the target can have another size (Tex.sn / sd)
    const Tex *rt0 = d->rt[0]->tex;
    double sk = (double)rt0->sn / (double)rt0->sd;
    MTLViewport vpm = {(double)S->vp[0] * sk, (double)S->vp[1] * sk, (double)S->vp[2] * sk, (double)S->vp[3] * sk, fbits(S->vp[4]), fbits(S->vp[5])};
    if (memcmp(&vpm, &d->enc_vp, sizeof vpm)) { [e setViewport:vpm]; d->enc_vp = vpm; }
    int64_t x0 = 0, y0 = 0, x1 = d->pass_w, y1 = d->pass_h;
    if (S->rs[RS_SCISSORTESTENABLE]) {
        int64_t q[4] = {st_c(rt0, S->scissor[0]), st_c(rt0, S->scissor[1]), st_c(rt0, S->scissor[2]), st_c(rt0, S->scissor[3])};
        if (q[0] > x0) x0 = q[0];
        if (q[1] > y0) y0 = q[1];
        if (q[2] < x1) x1 = q[2];
        if (q[3] < y1) y1 = q[3];
    }
    if (x1 <= x0 || y1 <= y0) return 0;   // nothing inside the scissor rectangle
    MTLScissorRect scm = {(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
    if (memcmp(&scm, &d->enc_sc, sizeof scm)) { [e setScissorRect:scm]; d->enc_sc = scm; }
    // constants (the jitter of temporal anti-aliasing is in pos_fixup, its phase also in the pixel shader constants for
    // texkill, d3d_kill_ref: a change of the phase uploads them again)
    int jp = taa_jitter_phase(d);
    if (jp != d->taa_jit_up) { d->vsc_dirty = d->ffc_dirty = d->psc_dirty = 1; d->taa_jit_up = jp; }
    __unsafe_unretained id<MTLBuffer> cb; uint32_t co;
    if (ff) {
        if (d->ffc_dirty || d->ffc_up.serial != serial) {
            FFVSConsts *k = ring_alloc(d, sizeof(FFVSConsts), &cb, &co);
            ff_consts(d, k);
            d->ffc_up.buf = (__bridge void *)cb; d->ffc_up.off = co; d->ffc_up.serial = serial; d->ffc_dirty = 0;
        }
        bind_vbuf(d, e, (__bridge id<MTLBuffer>)d->ffc_up.buf, d->ffc_up.off, 0);
    } else {
        if (d->vsc_dirty || d->vsc_up.serial != serial) {
            VSConsts *k = ring_alloc(d, sizeof(VSConsts), &cb, &co);
            pos_fixup(d, k->pos_fixup);
            memset(k->clip, 0, sizeof k->clip);
            memcpy(k->i, S->vsi, sizeof k->i); memcpy(k->b, S->vsb, sizeof k->b);
            int n = vs->info.max_const_f; if (n > VS_CONST_F) n = VS_CONST_F;
            memcpy(k->c, S->vsf, (size_t)n * 16);
            d->vsc_up.buf = (__bridge void *)cb; d->vsc_up.off = co; d->vsc_up.serial = serial; d->vsc_dirty = 0;
        }
        bind_vbuf(d, e, (__bridge id<MTLBuffer>)d->vsc_up.buf, d->vsc_up.off, 0);
    }
    if (d->psc_dirty || d->psc_up.serial != serial) {
        PSConsts *k = ring_alloc(d, sizeof(PSConsts), &cb, &co);
        ps_consts_header(d, k);
        int n = S->ps ? S->ps->info.max_const_f : 0; if (n > PS_CONST_F) n = PS_CONST_F;
        memcpy(k->c, S->psf, (size_t)n * 16);
        // d3d9_enh_scene_target: the game's bloom is off while the dual Kawase bloom is on; the tone constants of the
        // replaced UberPostProcess shader (only in this copy; the game's constants do not change)
        if (S->ps && S->ps->enh_bloomscale >= 0 && S->ps->enh_bloomscale < n && rt_enh && rt_enh->bloom > 0)
            memset(k->c[S->ps->enh_bloomscale], 0, 16);
        if (S->ps && S->ps->enh_post) post_consts(d, k);
        if (S->ps && S->ps->enh_video) video_consts(d, k);
        d->psc_up.buf = (__bridge void *)cb; d->psc_up.off = co; d->psc_up.serial = serial; d->psc_dirty = 0;
    }
    bind_fbuf0(d, e, (__bridge id<MTLBuffer>)d->psc_up.buf, d->psc_up.off);
    // vertex streams
    for (uint32_t s = 0; s < 16; s++) if (streams >> s & 1) {
        if (s == 0 && up && up->on) { bind_vbuf(d, e, up->buf, up->off, 1); continue; }
        VB *b = S->stream[s].vb;
        bind_vbuf(d, e, (__bridge id<MTLBuffer>)b->st.buf, b->st.off + S->stream[s].off, 1 + s);
        b->last_use = serial;
    }
    // textures and samplers
    for (int s = 0; s < 16; s++) if (pf->samplers >> s & 1) {
        int want = pf->stype[s] ? pf->stype[s] : 2;
        Tex *t = bound_tex(d, s);
        if (t && tex_type_of(&t->o) != want) { LOG_ONCE("[d3d9] sampler %d: the bound texture's type does not match the shader", s); t = NULL; }
        if (t && S->samp[s][SAMP_SRGBTEXTURE] && srgb_in_shader(t) && !S->ps)
            LOG_ONCE("[d3d9] sRGB read of a render target stored with 16 bits per channel in the fixed-function pipeline: no sRGB conversion");
        id<MTLTexture> tv = t ? tex_view(t, S->samp[s][SAMP_SRGBTEXTURE] != 0) : d->dummy[want];
        // MetalFX upscaling: the post-processing shader reads the upscaled scene (output size) in place of the scene
        if (s == 0 && t && d->taa_up_frame == d->frame + 1 && S->ps && S->ps->enh_post && (t->ms > 1 ? t->resolve : t->mtl) == d->taa_up_src)
            tv = d->taa_up;
        // ray-traced light shadows: the rays replace the baked shadow of the light
        if (rtl && s == S->ps->enh_rtl_shadow) tv = d->white;
        bind_ftex(d, e, tv, samp_get(d, s, t), (NSUInteger)s);
        if (t) t->last_use = serial;
    }
    for (int s = 0; s < 4; s++) if (vf->samplers >> s & 1) {
        int want = vf->stype[s] ? vf->stype[s] : 2;
        Tex *t = bound_tex(d, 16 + s);
        if (t && tex_type_of(&t->o) != want) t = NULL;
        if (t && S->samp[16 + s][SAMP_SRGBTEXTURE] && srgb_in_shader(t))
            LOG_ONCE("[d3d9] sRGB read of a render target stored with 16 bits per channel in a vertex shader: no sRGB conversion");
        bind_vtex(d, e, t ? tex_view(t, S->samp[16 + s][SAMP_SRGBTEXTURE] != 0) : d->dummy[want], samp_get(d, 16 + s, t), (NSUInteger)s);
        if (t) t->last_use = serial;
    }
    if (rtl) rtl_bind(d, e);
    if (rfl) rfl_bind(d, e);
    d->last_vl = pk.vl; memcpy(d->last_cls, cls, sizeof d->last_cls); d->last_present = present; d->last_streams = streams;
    d->last_vf = vf;
    return 1;
}
// vertices (or indices) of `prims` primitives of D3DPRIMITIVETYPE `pt`
static int prim_count(uint32_t pt, uint32_t prims, MTLPrimitiveType *mt, uint32_t *n) {
    switch (pt) {
    case 1: *mt = MTLPrimitiveTypePoint; *n = prims; return 1;
    case 2: *mt = MTLPrimitiveTypeLine; *n = prims * 2; return 1;
    case 3: *mt = MTLPrimitiveTypeLineStrip; *n = prims + 1; return 1;
    case 4: *mt = MTLPrimitiveTypeTriangle; *n = prims * 3; return 1;
    case 5: *mt = MTLPrimitiveTypeTriangleStrip; *n = prims + 2; return 1;
    case 6: *mt = MTLPrimitiveTypeTriangle; *n = prims + 2; return 1;   // fans become lists
    default: return 0;
    }
}
// ---------------- scene enhancements (rt_enh.h) ----------------
RtEnh *rt_enh;
void (*rt_enh_sync)(RtEnh *e);
static struct { uint32_t w, h, fmt, creg; } enh_lp;
void d3d9_enh_light_pass(uint32_t w, uint32_t h, uint32_t fmt, uint32_t creg) {
    if (!w || !h || creg > 256 - 4) rt_fatal("[d3d9] d3d9_enh_light_pass: bad light pass %ux%u, constants c%u", w, h, creg);
    enh_lp.w = w; enh_lp.h = h; enh_lp.fmt = fmt; enh_lp.creg = creg;
}
// d3d9_enh_camera_vs: the camera comes from the vertex shader constants creg .. creg + 3
static struct { int on; uint32_t creg; } enh_camvs;
void d3d9_enh_camera_vs(uint32_t creg) {
    if (creg > 256 - 4) rt_fatal("[d3d9] d3d9_enh_camera_vs: bad constant register c%u", creg);
    enh_camvs.on = 1; enh_camvs.creg = creg;
}
// M = view * proj (row vectors, register r = row r) with a rigid view and a centered perspective projection
// (P00 = sx, P11 = sy, P22 = a, P23 = 1, P32 = b): the columns 0, 1 and 3 of the rotation part are sx, sy and 1 times
// the view axes, column 2 is a times column 3 (plus b in row 3). Returns 0 when M is not of this form (a world
// transform with scale, an orthographic or off-center projection, a 4x3 matrix).
static float enh_dot3(const float (*m)[4], int i, int j) { return m[0][i] * m[0][j] + m[1][i] * m[1][j] + m[2][i] * m[2][j]; }
static int enh_camera_split(const float (*m)[4], float view[16], float proj[16]) {
    float sx = sqrtf(enh_dot3(m, 0, 0)), sy = sqrtf(enh_dot3(m, 1, 1)), n3 = sqrtf(enh_dot3(m, 3, 3));
    if (!(sx > 1e-4f && sy > 1e-4f && isfinite(sx) && isfinite(sy)) || !(fabsf(n3 - 1.0f) < 0.01f)) return 0;
    if (fabsf(enh_dot3(m, 0, 1)) > 0.01f * sx * sy || fabsf(enh_dot3(m, 0, 3)) > 0.01f * sx || fabsf(enh_dot3(m, 1, 3)) > 0.01f * sy) return 0;
    float a = enh_dot3(m, 2, 3) / (n3 * n3);
    for (int r = 0; r < 3; r++) if (fabsf(m[r][2] - a * m[r][3]) > 1e-3f * (fabsf(a) + 1.0f)) return 0;
    float b = m[3][2] - a * m[3][3];
    if (!(a > 0.0f && b < 0.0f && isfinite(a) && isfinite(b))) return 0;
    for (int r = 0; r < 4; r++) {
        view[r * 4 + 0] = m[r][0] / sx; view[r * 4 + 1] = m[r][1] / sy; view[r * 4 + 2] = m[r][3]; view[r * 4 + 3] = r == 3 ? 1.0f : 0.0f;
    }
    const float P[16] = {sx, 0, 0, 0, 0, sy, 0, 0, 0, 0, a, 1, 0, 0, b, 0};
    memcpy(proj, P, sizeof P);
    return 1;
}
static int enh_same(const float *x, const float *y, int n) {
    for (int i = 0; i < n; i++) if (fabsf(x[i] - y[i]) > 1e-3f * (1.0f + fabsf(x[i]))) return 0;
    return 1;
}
// cam_shift_add: one object of a scene draw of frame f (lw: its LocalToWorld, 4 registers, row-major). The first
// object of a frame makes the objects of the frame before it the previous objects (when it is frame f - 1).
static void cam_shift_add(Device *d, uint32_t f, const float *lw) {
    if (d->cs_frame != f) {
        if (d->cs_frame && d->cs_frame + 1 == f) {
            memcpy(d->cs_prev, d->cs_cur, sizeof d->cs_prev);
            d->cs_prev_n = d->cs_n; d->cs_prev_frame = d->cs_frame;
        } else {
            d->cs_prev_n = 0; d->cs_prev_frame = 0;
        }
        d->cs_frame = f; d->cs_n = 0;
    }
    if (d->cs_n == CS_MAX) return;
    float o[12];
    for (int r = 0; r < 4; r++)
        for (int c = 0; c < 3; c++) {
            o[r * 3 + c] = lw[r * 4 + c];
            if (!isfinite(o[r * 3 + c])) return;
        }
    for (uint32_t i = 0; i < d->cs_n; i++) if (!memcmp(d->cs_cur[i], o, sizeof o)) return;   // the same object again
    memcpy(d->cs_cur[d->cs_n++], o, sizeof o);
}
static int cs_near(float a, float b, float tol) { return fabsf(a - b) <= tol; }
// the rows 0 to 2 (rotation and scale) of two objects are equal
static int cs_same_rot(const float *a, const float *b) {
    for (int i = 0; i < 9; i++) if (!cs_near(a[i], b[i], 1e-5f * (1.0f + fabsf(a[i])))) return 0;
    return 1;
}
// the support of the shift s: the objects of this frame with an object of the previous frame that has the same rows
// 0 to 2 and the translation of the object minus s
static int cs_support(const Device *d, const float s[3]) {
    int n = 0;
    for (uint32_t i = 0; i < d->cs_n; i++) {
        const float *a = d->cs_cur[i];
        for (uint32_t j = 0; j < d->cs_prev_n; j++) {
            const float *b = d->cs_prev[j];
            int k = 0;
            for (; k < 3; k++) {
                float t = a[9 + k] - s[k];
                if (!cs_near(t, b[9 + k], 0.02f + 2e-6f * fabsf(t))) break;
            }
            if (k == 3 && cs_same_rot(a, b)) { n++; break; }
        }
    }
    return n;
}
// cam_shift: the camera movement from frame f - 1 to frame f in the space of the LocalToWorld of the game (the
// translation of a static object in frame f minus its translation in frame f - 1: the camera position of frame f - 1
// minus that of frame f). Unreal Engine 3 draws the scene relative to the camera: its view matrix has no
// translation, so the reprojection of the camera alone has no movement of the camera. Each pair of objects of the two
// frames with the same rows 0 to 2 gives a shift; the shift of the most objects (the static ones) is the movement.
// Returns 0 when the two frames have no such objects, when fewer than two objects share a shift, or when two
// different shifts have the most objects.
static int cam_shift(const Device *d, uint32_t f, float sh[3]) {
    if (d->cs_frame != f || !d->cs_prev_frame || d->cs_prev_frame + 1 != f) return 0;
    int best = 0, second = 0;
    float bs[3] = {0, 0, 0};
    for (uint32_t i = 0; i < d->cs_n; i++)
        for (uint32_t j = 0; j < d->cs_prev_n; j++) {
            const float *a = d->cs_cur[i], *b = d->cs_prev[j];
            if (!cs_same_rot(a, b)) continue;
            float s[3] = {a[9] - b[9], a[10] - b[10], a[11] - b[11]};
            int same = best > 0;
            for (int k = 0; k < 3 && same; k++) same = cs_near(s[k], bs[k], 0.02f + 2e-6f * fabsf(a[9 + k]));
            if (same) continue;   // the shift of the best support again
            int n = cs_support(d, s);
            if (n > best) { second = best; best = n; memcpy(bs, s, sizeof bs); }
            else if (n > second) second = n;
        }
    if (best < 2 || best == second) return 0;
    memcpy(sh, bs, sizeof bs);
    return 1;
}
// counts the camera of one draw; the camera with the most draws in a frame is the scene camera
static void enh_camera_vote(Device *d, uint32_t f, const float view[16], const float proj[16]) {
    if (d->enh_cam_frame != f) { d->enh_cam_frame = f; d->enh_ncam = 0; }
    for (uint32_t i = 0; i < d->enh_ncam; i++)
        if (enh_same(d->enh_cam[i].view, view, 16) && enh_same(d->enh_cam[i].proj, proj, 16)) { d->enh_cam[i].n++; return; }
    uint32_t k = d->enh_ncam;
    if (k == 4) {   // full: the camera with the fewest draws gives its place
        k = 0;
        for (uint32_t i = 1; i < 4; i++) if (d->enh_cam[i].n < d->enh_cam[k].n) k = i;
        if (d->enh_cam[k].n > 1) return;
    } else d->enh_ncam++;
    memcpy(d->enh_cam[k].view, view, 64); memcpy(d->enh_cam[k].proj, proj, 64); d->enh_cam[k].n = 1;
}
// temporal anti-aliasing: r = inverse(m) * p (row-major Direct3D matrices, clip = position * M), so that the clip
// position of a pixel in the camera m gives its clip position in the camera p: clip_p = clip_m * r. Returns 0 when
// m has no inverse.
static int taa_reproj(const float *m, const float *p, float *r) {
    double w[4][8];
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) { w[i][j] = m[i * 4 + j]; w[i][j + 4] = i == j ? 1.0 : 0.0; }
    for (int c = 0; c < 4; c++) {   // Gauss-Jordan elimination with partial pivoting
        int pv = c;
        for (int i = c + 1; i < 4; i++) if (fabs(w[i][c]) > fabs(w[pv][c])) pv = i;
        if (!(fabs(w[pv][c]) > 1e-12)) return 0;
        if (pv != c) for (int j = 0; j < 8; j++) { double t = w[c][j]; w[c][j] = w[pv][j]; w[pv][j] = t; }
        double s = 1.0 / w[c][c];
        for (int j = 0; j < 8; j++) w[c][j] *= s;
        for (int i = 0; i < 4; i++) {
            if (i == c || w[i][c] == 0.0) continue;
            double k = w[i][c];
            for (int j = 0; j < 8; j++) w[i][j] -= k * w[c][j];
        }
    }
    for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++) {
            double v = 0.0;
            for (int k = 0; k < 4; k++) v += w[i][k + 4] * (double)p[k * 4 + j];
            if (!isfinite(v)) return 0;
            r[i * 4 + j] = (float)v;
        }
    return 1;
}
static struct { int on; float dir[3]; } enh_ld;
void d3d9_enh_light_dir(float x, float y, float z) {
    float n = sqrtf(x * x + y * y + z * z);
    if (!(n > 0.0f) || !isfinite(n)) rt_fatal("[d3d9] d3d9_enh_light_dir: the direction (%g, %g, %g) has no length", x, y, z);
    enh_ld.on = 1; enh_ld.dir[0] = x / n; enh_ld.dir[1] = y / n; enh_ld.dir[2] = z / n;
}
// d3d9_enh_scene_target: the scene target (a render target of the scene format, of the size of the back buffer)
static int enh_is_scene_target(const Device *d, const Surf *s) {
    if (!enh_st.on || !s || s->swap || s->tex->fmt != enh_st.fmt || !d->swap || !d->swap->bb) return 0;
    if (s->w == d->swap->bb->w && s->h == d->swap->bb->h) return 1;
    // a larger target of the scene format is a scene target of an earlier, larger resolution (smaller ones are other
    // passes of the game)
    if (s->w >= d->swap->bb->w && s->h >= d->swap->bb->h) LOG_ONCE("[d3d9] scene target %ux%u differs from the back buffer %ux%u; such frames have no ambient occlusion and no "
             "contact shadows", s->w, s->h, d->swap->bb->w, d->swap->bb->h);
    return 0;
}
static int enh_is_light_target(const Surf *s) { return enh_lp.w && s && s->w == enh_lp.w && s->h == enh_lp.h && s->tex->fmt == enh_lp.fmt; }
static float det3(float a0, float a1, float a2, float b0, float b1, float b2, float c0, float c1, float c2) {
    return a0 * (b1 * c2 - b2 * c1) - a1 * (b0 * c2 - b2 * c0) + a2 * (b0 * c1 - b1 * c0);
}
// the light of a projector matrix M (register r = row r, clip = position * M): the point where clip x, y and w are 0
// (the 4D cross product of the columns x, y and w), or a direction when that point is at infinity
static int enh_light_of(const float (*m)[4], float out[4]) {
    float a[4], b[4], c[4], z[3];
    for (int r = 0; r < 4; r++) { a[r] = m[r][0]; b[r] = m[r][1]; c[r] = m[r][3]; }
    for (int r = 0; r < 3; r++) z[r] = m[r][2];
    float L[4] = { det3(a[1], a[2], a[3], b[1], b[2], b[3], c[1], c[2], c[3]),
                  -det3(a[0], a[2], a[3], b[0], b[2], b[3], c[0], c[2], c[3]),
                   det3(a[0], a[1], a[3], b[0], b[1], b[3], c[0], c[1], c[3]),
                  -det3(a[0], a[1], a[2], b[0], b[1], b[2], c[0], c[1], c[2])};
    float n3 = sqrtf(L[0] * L[0] + L[1] * L[1] + L[2] * L[2]);
    if (!(n3 > 0.0f) || !isfinite(n3) || !isfinite(L[3])) return 0;
    if (fabsf(L[3]) > 1e-7f * n3) {
        for (int i = 0; i < 3; i++) out[i] = L[i] / L[3];
        out[3] = 1.0f;
    } else {
        // a direction: toward the light, against the projector's depth gradient
        float sg = L[0] * z[0] + L[1] * z[1] + L[2] * z[2] > 0.0f ? -1.0f : 1.0f;
        for (int i = 0; i < 3; i++) out[i] = sg * L[i] / n3;
        out[3] = 0.0f;
    }
    return 1;
}
// a draw that passed prepare(): the light pass and the opaque scene of the back buffer are captured
static void enh_note_draw(Device *d) {
    d->enh_view_draw = 0;
    if (!rt_enh) return;
    State *S = &d->st; Surf *r0 = d->rt[0];
    uint32_t f = d->frame + 1;
    if (!r0) return;
    // MetalFX: the velocity buffer of the game (the draws of moving objects into a G16R16 target with the constant
    // "IndividualVelocityScale"); the draws of one frame must agree on the target and on the scale
    if (enh_st.on && rt_enh->aa >= 1 && S->ps && S->ps->enh_vel >= 0 && r0->tex->fmt == 34 && !r0->swap) {
        const float *v = S->psf[S->ps->enh_vel];
        if (d->taa_vel_frame != f) {
            d->taa_vel_frame = f; d->taa_vel = r0->tex->mtl; d->taa_vel_ivs[0] = v[0]; d->taa_vel_ivs[1] = v[1]; d->taa_vel_ok = 1;
        } else if (d->taa_vel_ok && (d->taa_vel != r0->tex->mtl || v[0] != d->taa_vel_ivs[0] || v[1] != d->taa_vel_ivs[1])) {
            LOG_ONCE("[d3d9] MetalFX: the velocity draws of a frame have different targets or scales (%g %g, then %g %g); such "
                     "frames have no motion of moving objects", d->taa_vel_ivs[0], d->taa_vel_ivs[1], v[0], v[1]);
            d->taa_vel_ok = 0;
        }
    }
    if (!d->ds && enh_is_light_target(r0) && S->vs && d->enh_light_frame != f) {
        if (enh_light_of((const float (*)[4])S->vsf[enh_lp.creg], d->enh_sc.light)) d->enh_light_frame = f;
    }
    if (enh_st.on) {
        int taa = rt_enh->aa >= 1;
        if (taa && d->ds && enh_is_scene_target(d, r0)) d->taa_ds = d->ds->tex->mtl;
        if (rt_enh->ao <= 0 && rt_enh->contact <= 0 && rt_enh->gi <= 0 && rt_enh->ssr <= 0 && !taa) return;
        if (!d->ds || !enh_is_scene_target(d, r0)) return;
        // temporal anti-aliasing: the camera of the first depth-writing draw of the foreground (after the clear of the
        // scene depth buffer). The weapon has its own near plane; taa_fore maps its depth to the scene camera.
        if (taa && d->taa_fore_frame == f && d->taa_fore_pframe != f && S->rs[RS_ZENABLE] && S->rs[RS_ZWRITEENABLE] &&
            S->vs && enh_camvs.on) {
            float v[16], p[16];
            if (enh_camera_split((const float (*)[4])S->vsf[enh_camvs.creg], v, p) && p[14] != 0.0f && isfinite(p[10]) && isfinite(p[14])) {
                d->taa_fore_p22 = p[10]; d->taa_fore_p32 = p[14]; d->taa_fore_pframe = f;
            }
        }
        if (S->ps && S->ps->enh_light && S->rs[RS_ALPHABLENDENABLE]) d->enh_lit_frame = f;
        // the brightest directional light pass of the frame gives the light of the contact shadows (also the passes
        // after the scene passes of the frame: the next frame uses that light)
        if (S->vs && S->ps && S->vs->enh_lightdir >= 0 && S->ps->enh_lightcolor >= 0) {
            const float *lc = S->psf[S->ps->enh_lightcolor], *ld = S->vsf[S->vs->enh_lightdir];
            float y = 0.2126f * lc[0] + 0.7152f * lc[1] + 0.0722f * lc[2];
            float n = sqrtf(ld[0] * ld[0] + ld[1] * ld[1] + ld[2] * ld[2]);
            if (y > 0.0f && isfinite(y) && n > 1e-6f && isfinite(n) && (d->enh_dl_frame != f || y > d->enh_dl_lum)) {
                d->enh_dl_frame = f; d->enh_dl_lum = y;
                for (int i = 0; i < 3; i++) d->enh_dl[i] = ld[i] / n;
            }
        }
        if (d->enh_done == f) return;
    } else {
        if (rt_enh->ao <= 0 && rt_enh->contact <= 0 && rt_enh->gi <= 0 && rt_enh->ssr <= 0 && rt_enh->bloom <= 0) return;
        if (d->enh_done == f || !r0->swap) return;
    }
    if (d->ds && S->rs[RS_ZENABLE] && S->rs[RS_ZWRITEENABLE] && !S->rs[RS_ALPHABLENDENABLE]) {
        if (enh_camvs.on) {
            // a draw without a centered perspective camera is not a draw of the scene view. Example: some frames of
            // the game first draw a planar reflection into the scene target, with a mirrored camera and an oblique
            // near plane. Such a view must not start the passes (they would use its depth, and the draws of the
            // scene view after it would not count).
            float v[16], p[16];
            if (!S->vs || !enh_camera_split((const float (*)[4])S->vsf[enh_camvs.creg], v, p)) {
                LOG_ONCE("[d3d9] a depth-writing draw into the scene target has no centered perspective camera "
                         "(for example a planar reflection); such draws are not part of the scene view");
                return;
            }
            d->enh_scene = f;
            enh_camera_vote(d, f, v, p);
            if (S->vs->enh_l2w >= 0) cam_shift_add(d, f, S->vsf[S->vs->enh_l2w]);
            d->enh_view_draw = 1;
        } else {
            d->enh_scene = f;
            memcpy(d->enh_sc.view, S->xf[2], sizeof d->enh_sc.view);
            memcpy(d->enh_sc.proj, S->xf[3], sizeof d->enh_sc.proj);
        }
        d->enh_color = r0->tex->mtl; d->enh_depth = d->ds->tex->mtl;
        d->enh_depth_w = d->ds->w; d->enh_depth_h = d->ds->h;
    }
}
// HDR output and tone mapping (rt_enh.h) act on the scene and keep the UI at paper white. A draw into the back
// buffer with no depth test and with alpha blending is a UI draw (in a level of the game: the HUD, the text and the
// menus, after the game's full-screen copy of its post-processed scene); the other draws into the back buffer are
// scene draws. At each change from scene draws to UI draws the back buffer is copied into tm_ref, at most TM_COPIES
// times in a frame (later changes in that frame keep the last copy). A frame of the game has one change in a level
// and two in some frames of the pause menu.
#define TM_COPIES 4
static void tm_note(Device *d) {
    if (!rt_enh || (rt_enh->tonemap != 1 && rt_enh->hdr != 1)) return;
    if (enh_st.on) return;   // d3d9_enh_scene_target: the replaced post-processing shader does the scene curve
    Surf *r0 = d->rt[0];
    if (!r0 || !r0->swap || r0->swap != d->swap) return;
    const uint32_t *rs = d->st.rs;
    uint32_t f = d->frame + 1;
    if ((d->ds && rs[RS_ZENABLE]) || !rs[RS_ALPHABLENDENABLE]) { d->tm_scene = f; d->tm_ui = 0; return; }
    int start = !d->tm_ui && d->tm_scene == f;
    d->tm_ui = 1;
    if (!start) return;
    if (d->tm_ref_frame != f) { d->tm_ref_frame = f; d->tm_copies = 0; }
    if (d->tm_copies >= TM_COPIES) return;
    d->tm_copies++;
    Tex *bt = r0->tex;
    if (d->pend.active) begin_pass_flush_clear(d);
    if (bt->ms > 1) tex_resolve(d, bt);
    id<MTLTexture> src = bt->ms > 1 ? bt->resolve : bt->mtl;
    if (!d->tm_ref || d->tm_ref.width != src.width || d->tm_ref.height != src.height || d->tm_ref.pixelFormat != src.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:src.width
                                                                                      height:src.height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead;
        d->tm_ref = [d->mtl newTextureWithDescriptor:td];
        if (!d->tm_ref) rt_fatal("[d3d9] out of GPU memory for the scene copy of HDR output (%lux%lu)",
                                 (unsigned long)src.width, (unsigned long)src.height);
    }
    [get_blit(d) copyFromTexture:src toTexture:d->tm_ref];
    bt->last_use = cur_serial(d);
}
// ---- ray-traced ambient occlusion (rt_enh.h ao 4): the scene geometry for Metal ray tracing ----
// The instances of a frame are its depth-writing draws into the scene depth buffer before the scene passes that draw a
// static mesh: an indexed triangle list from buffers that are not DYNAMIC, a FLOAT3 or FLOAT4 position, no blend
// weights or blend indices, one instance, and a vertex shader with "LocalToWorld" (an affine matrix). A GPU-skinned
// draw (blend weights and indices, "BoneMatrices") has its own BLAS in its frame (rta_capture_skin).
// Each mesh (its buffers, offsets, stride and triangle range) has one primitive acceleration structure (BLAS). The GPU
// builds it in the frame of its first use, and again after a lock that can write one of its buffers (VB.rt_gen). One
// instance for each mesh and transform of the frame goes into the instance acceleration structure (TLAS) of the
// frame, which enh_apply builds before the scene passes. A BLAS that no frame used for RTA_IDLE frames is released.
#define RTA_MAXB 16384             // BLAS
#define RTA_HASH (RTA_MAXB * 2)    // the mesh table and the instance table of a frame (power of 2)
#define RTA_MAXI 16384             // instances in a frame
#define RTA_NEWB 512               // BLAS builds in a frame
#define RTA_RING 6                 // TLAS (at most three frames are in flight, at most two builds in a frame: rta_tlas)
#define RTA_MASK_RIGID 0x1u        // the instance mask of static and rigid meshes (the rays of ray-traced light shadows)
#define RTA_MASK_SKIN 0x2u         // the instance mask of GPU-skinned meshes (the characters; the game has its own shadows
                                   // of them, so the rays of ray-traced light shadows do not test them)
#define RTA_MAXSK 256              // GPU-skinned draws in a frame (each has its own BLAS, built in its frame)
#define RTA_SKB (RTA_MAXSK * 256)  // the bone registers of the skinned draws of a frame
#define RTA_SKRING 4               // frames of skinned geometry (at most three frames are in flight)
#define RTA_IDLE 600u              // frames
typedef struct { const VB *vb, *ib; uint32_t voff, stride, ioff, tris, i32, pad; } RtaKey;
// a GPU-skinned draw of this frame (rta_capture_skin). vb NULL: the buffer was released before rta_tlas.
typedef struct {
    const VB *vb, *ib; uint64_t vgen, igen;
    uint32_t vstart, stride, pos, idx, w, wbgra, nv;   // the vertex data: rta_skin (RtaSkinJob)
    uint32_t ioff, tris, i32;                          // the triangles (index buffer offset, count, 32-bit indices)
    uint32_t bone, nb;                                 // the first of its registers in rta_skb, their number
    uint32_t ok;                                       // rta_tlas: 1 its BLAS is built (rta.skas[ring][index])
    float m[12];                                       // the transform (LocalToWorld), as in rta.inst
} RtaSkin;
static float rta_skb[RTA_SKB][4];
static struct {
    int state;                          // 0: not set up; 1: ready; -1: the GPU has no ray tracing
    NSMutableArray *as;                 // [slot]: the BLAS (id<MTLAccelerationStructure>), or NSNull (not built)
    RtaKey key[RTA_MAXB];               // [slot]: the mesh; vb NULL: the slot has no mesh
    uint64_t vgen[RTA_MAXB], igen[RTA_MAXB];  // [slot]: the rt_gen of the vertex and index buffer of the BLAS
    uint32_t last[RTA_MAXB];            // [slot]: the last frame with an instance of the mesh
    uint32_t pendf[RTA_MAXB];           // [slot]: the frame whose build list (pend) has the slot
    uint32_t used[RTA_MAXB];            // [slot]: the build (bgen) of the TLAS that has the BLAS
    uint32_t nslots, nfree, free_[RTA_MAXB];
    int32_t hash[RTA_HASH];             // slot + 1 of a mesh (each slot is at most once in the table); 0: empty
    uint32_t pend[RTA_NEWB], npend;     // the slots to build in this frame
    struct { uint32_t b; float m[12]; } inst[RTA_MAXI];   // the instances of this frame: slot, columns 0..3 of rows 0..2
    uint32_t ni;
    uint32_t dstamp[RTA_HASH]; uint64_t dkey[RTA_HASH];    // the instance table of this frame (frame, key)
    id<MTLAccelerationStructure> tlas[RTA_RING];
    NSArray *tlist[RTA_RING];           // [ring]: the BLAS of the TLAS (EnhScene.blas does not retain them)
    id<MTLBuffer> tscratch[RTA_RING], bscratch;
    uint32_t ring, sweep;
    uint32_t bgen;                      // TLAS builds
    uint32_t tlas_frame, tlas_ni;       // the frame of the last TLAS build (rta_tlas) and its number of instances
    id<MTLAccelerationStructure> cur;   // the TLAS of tlas_frame (nil: none), its BLAS and its instance count
    NSArray *cur_list;
    uint32_t cur_n;
    uint64_t gen;
    float fix[2]; uint32_t fix_frame;   // the clip-space offset of the instances of fix_frame (pos_fixup: half pixel, jitter)
    RtaSkin sk[RTA_MAXSK];              // the GPU-skinned draws of this frame
    uint32_t nsk, nsk_built, nskb;      // their number, those that rta_tlas has handled, the registers used in rta_skb
    id<MTLAccelerationStructure> skas[RTA_SKRING][RTA_MAXSK];   // [frame % RTA_SKRING][draw]: the BLAS of the draw
    id<MTLBuffer> skout[RTA_SKRING], skscr;   // the skinned positions of a frame; the build scratch
    uint32_t skused;                    // bytes of skout used in this frame
    id<MTLComputePipelineState> skpso;  // rta_skin
    int skstate;                        // 0: rta_skin not set up; 1: ready; -1: it did not compile (logged)
    int logged, logged_full, logged_new, logged_inst, logged_rtl, logged_sk, logged_skfull;
} rta;
static uint64_t rta_hash(const void *p, size_t n) {
    uint64_t h = 1469598103934665603ull; const uint8_t *b = p;
    for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ull; }
    return h;
}
static int rta_ready(Device *d) {
    if (rta.state) return rta.state > 0;
    if (!d->mtl.supportsRaytracing) {
        rta.state = -1;
        rt_log("[d3d9] ray-traced ambient occlusion: the GPU has no Metal ray tracing; the frames have no ambient occlusion");
        return 0;
    }
    rta.as = [NSMutableArray arrayWithCapacity:1024];
    rta.state = 1;
    return 1;
}
// a slot without a mesh: its BLAS is released; its table entry stays until the next sweep (rta_sweep)
static void rta_drop(uint32_t s) {
    memset(&rta.key[s], 0, sizeof rta.key[s]);
    rta.as[s] = [NSNull null];
    rta.pendf[s] = 0;
}
// vb_destroy: the builds of this frame that read the buffer do not run
static void rta_forget(const VB *b) {
    if (rta.state <= 0 || !b->rt_gen) return;
    for (uint32_t i = 0; i < rta.npend; i++) {
        uint32_t s = rta.pend[i];
        if (rta.key[s].vb == b || rta.key[s].ib == b) rta_drop(s);
    }
    for (uint32_t i = rta.nsk_built; i < rta.nsk; i++)
        if (rta.sk[i].vb == b || rta.sk[i].ib == b) rta.sk[i].vb = rta.sk[i].ib = NULL;
}
// rta_capture: a GPU-skinned draw (blend weights and indices; a vertex shader with "BoneMatrices") as an instance of
// the frame, with a copy of its bone registers. The position, the blend indices (UBYTE4) and the blend weights (UBYTE4N
// or D3DCOLOR) are in one vertex stream. rta_tlas computes the positions (rta_skin) and builds the BLAS of the draw.
static void rta_capture_skin(Device *d, uint32_t prims, uint32_t first, int32_t base, int i32, const uint8_t *icpu,
                             const float (*L)[4]) {
    State *S = &d->st; const Decl *dc = S->decl; uint32_t f = d->frame + 1;
    int pe = -1, ie = -1, we = -1;
    for (uint32_t i = 0; i < dc->n; i++) {
        if (dc->el[i].index != 0) continue;
        if (dc->el[i].usage == DU_POSITION && pe < 0) pe = (int)i;
        else if (dc->el[i].usage == DU_BLENDINDICES && ie < 0) ie = (int)i;
        else if (dc->el[i].usage == DU_BLENDWEIGHT && we < 0) we = (int)i;
    }
    if (pe < 0 || ie < 0 || we < 0) return;
    uint32_t sn = dc->el[pe].stream;
    if (dc->el[ie].stream != sn || dc->el[we].stream != sn ||
        (dc->el[pe].type != DT_FLOAT3 && dc->el[pe].type != DT_FLOAT4) || dc->el[ie].type != DT_UBYTE4 ||
        (dc->el[we].type != DT_UBYTE4N && dc->el[we].type != DT_D3DCOLOR) ||
        ((dc->el[pe].offset | dc->el[ie].offset | dc->el[we].offset) & 3u)) {
        LOG_ONCE("[d3d9] ray tracing: a GPU-skinned draw has a vertex layout without float positions, UBYTE4 blend indices "
                 "and UBYTE4N blend weights in one stream; such draws are not in the ray tracing geometry");
        return;
    }
    uint32_t stride = S->stream[sn].stride, isz = i32 ? 4u : 2u;
    VB *vb = S->stream[sn].vb, *ib = S->ib;
    if (!vb || !vb->st.buf || !ib->st.buf || stride < 12 || (stride & 3u) || base < 0 || ((vb->usage | ib->usage) & USAGE_DYNAMIC)) return;
    uint64_t vstart = (uint64_t)vb->st.off + S->stream[sn].off + (uint64_t)(uint32_t)base * stride, ioff = (uint64_t)first * isz;
    uint64_t n = (uint64_t)prims * 3, mx = 0;
    if (ioff + n * isz > ib->len || vstart > UINT32_MAX || ioff > UINT32_MAX || ((ib->st.off + ioff) % isz)) return;
    for (uint64_t i = 0; i < n; i++) {
        uint32_t v = i32 ? ((const uint32_t *)icpu)[first + i] : ((const uint16_t *)icpu)[first + i];
        if (v > mx) mx = v;
    }
    uint32_t end = dc->el[pe].offset + 12u;
    if (dc->el[ie].offset + 4u > end) end = dc->el[ie].offset + 4u;
    if (dc->el[we].offset + 4u > end) end = dc->el[we].offset + 4u;
    if ((vstart & 3u) || vstart - vb->st.off + mx * stride + end > vb->len || vstart + (mx + 1) * stride > UINT32_MAX) return;
    if (!rta_ready(d)) return;
    uint32_t breg = (uint32_t)S->vs->enh_bones, nb = VS_CONST_F - breg;
    // one instance for each mesh, bone set and transform
    float m[12];
    for (int c = 0; c < 4; c++) for (int j = 0; j < 3; j++) m[c * 3 + j] = L[c][j];
    uint64_t dk = rta_hash(S->vsf[breg], (size_t)nb * 16u) ^ (rta_hash(m, sizeof m) * 0x9E3779B97F4A7C15ull) ^
                  rta_hash(&vb, sizeof vb) ^ (rta_hash(&ib, sizeof ib) << 1) ^ (vstart * 31u + ioff * 131u + prims);
    uint32_t ds = (uint32_t)dk & (RTA_HASH - 1);
    while (rta.dstamp[ds] == f && rta.dkey[ds] != dk) ds = (ds + 1) & (RTA_HASH - 1);
    if (rta.dstamp[ds] == f) return;
    if (rta.nsk >= RTA_MAXSK || rta.nskb + nb > RTA_SKB) {
        if (!rta.logged_skfull) rt_log("[d3d9] ray tracing: a frame has more than %d GPU-skinned draws; the others are not in "
                                       "the ray tracing geometry", RTA_MAXSK);
        rta.logged_skfull = 1;
        return;
    }
    rta.dstamp[ds] = f; rta.dkey[ds] = dk;
    if (!vb->rt_gen) vb->rt_gen = ++rta.gen;
    if (!ib->rt_gen) ib->rt_gen = ++rta.gen;
    if (rta.fix_frame != f) { float fx[4]; pos_fixup(d, fx); rta.fix[0] = fx[0]; rta.fix[1] = fx[1]; rta.fix_frame = f; }
    RtaSkin *k = &rta.sk[rta.nsk++];
    k->vb = vb; k->ib = ib; k->vgen = vb->rt_gen; k->igen = ib->rt_gen;
    k->vstart = (uint32_t)vstart; k->stride = stride;
    k->pos = dc->el[pe].offset; k->idx = dc->el[ie].offset; k->w = dc->el[we].offset;
    k->wbgra = dc->el[we].type == DT_D3DCOLOR; k->nv = (uint32_t)mx + 1u;
    k->ioff = (uint32_t)ioff; k->tris = prims; k->i32 = (uint32_t)i32;
    k->bone = rta.nskb; k->nb = nb; k->ok = 0;
    memcpy(rta_skb[rta.nskb], S->vsf[breg], (size_t)nb * 16u);
    rta.nskb += nb;
    memcpy(k->m, m, sizeof m);
}
// draw(): the draw as an instance of the frame (see above)
static void rta_capture(Device *d, uint32_t pt, uint32_t prims, int indexed, uint32_t first, int32_t base, int i32,
                        const uint8_t *icpu, uint32_t inst) {
    State *S = &d->st; uint32_t f = d->frame + 1;
    if (!rt_enh || (rt_enh->ao != 4 && rt_enh->ssr != 4 && rt_enh->gi != 4 && (rt_enh->contact != 2 || !d->rtl_ok)) || !enh_st.on ||
        !enh_camvs.on) return;
    if (!indexed || pt != 4 || inst != 1 || !icpu || !S->ib || !S->vs || S->vs->enh_l2w < 0 || !S->decl) return;
    if (!d->ds || !d->enh_depth || d->ds->tex->mtl != d->enh_depth || d->enh_done == f || !S->rs[RS_ZENABLE] ||
        !S->rs[RS_ZWRITEENABLE]) return;
    const Decl *dc = S->decl; int pe = -1, skin = 0;
    for (uint32_t i = 0; i < dc->n; i++) {
        if (dc->el[i].usage == DU_BLENDWEIGHT || dc->el[i].usage == DU_BLENDINDICES) skin = 1;
        if (pe < 0 && dc->el[i].usage == DU_POSITION && dc->el[i].index == 0) pe = (int)i;
    }
    const float (*L)[4] = (const float (*)[4])S->vsf[S->vs->enh_l2w];
    if (fabsf(L[0][3]) > 1e-3f || fabsf(L[1][3]) > 1e-3f || fabsf(L[2][3]) > 1e-3f || fabsf(L[3][3] - 1.0f) > 1e-3f) return;
    if (skin) {
        if (S->vs->enh_bones >= 0) rta_capture_skin(d, prims, first, base, i32, icpu, L);
        return;
    }
    if (pe < 0 || (dc->el[pe].type != DT_FLOAT3 && dc->el[pe].type != DT_FLOAT4)) return;
    uint32_t sn = dc->el[pe].stream, stride = S->stream[sn].stride, isz = i32 ? 4u : 2u;
    VB *vb = S->stream[sn].vb, *ib = S->ib;
    if (!vb || !vb->st.buf || !ib->st.buf || stride < 12 || (stride & 3u) || base < 0 || ((vb->usage | ib->usage) & USAGE_DYNAMIC)) return;
    uint64_t voff = (uint64_t)S->stream[sn].off + dc->el[pe].offset + (uint64_t)(uint32_t)base * stride, ioff = (uint64_t)first * isz;
    if (voff > UINT32_MAX || ioff > UINT32_MAX || ((vb->st.off + voff) & 3u) || ((ib->st.off + ioff) % isz)) return;
    if (!rta_ready(d)) return;
    RtaKey k = {vb, ib, (uint32_t)voff, stride, (uint32_t)ioff, prims, (uint32_t)i32, 0};
    if (!vb->rt_gen) vb->rt_gen = ++rta.gen;
    if (!ib->rt_gen) ib->rt_gen = ++rta.gen;
    uint32_t pos = (uint32_t)rta_hash(&k, sizeof k) & (RTA_HASH - 1);
    int32_t s = -1;
    while (rta.hash[pos]) {
        int32_t c = rta.hash[pos] - 1;
        if (!memcmp(&rta.key[c], &k, sizeof k)) { s = c; break; }
        pos = (pos + 1) & (RTA_HASH - 1);
    }
    if (s < 0 || rta.vgen[s] != vb->rt_gen || rta.igen[s] != ib->rt_gen) {
        // a new mesh, or new contents of its buffers: the indices and the vertices it reads are in the buffers
        uint64_t n = (uint64_t)prims * 3, mx = 0;
        if (ioff + n * isz > ib->len) return;
        for (uint64_t i = 0; i < n; i++) {
            uint32_t v = i32 ? ((const uint32_t *)icpu)[first + i] : ((const uint16_t *)icpu)[first + i];
            if (v > mx) mx = v;
        }
        if (voff + mx * stride + 12u > vb->len) return;
        if ((s < 0 || rta.pendf[s] != f) && rta.npend >= RTA_NEWB) {
            if (!rta.logged_new) rt_log("[d3d9] ray-traced ambient occlusion: a frame has more than %d new meshes; the others "
                                        "are built in the next frames", RTA_NEWB);
            rta.logged_new = 1;
            return;
        }
        if (s < 0) {
            if (rta.nfree) s = (int32_t)rta.free_[--rta.nfree];
            else if (rta.nslots < RTA_MAXB) { s = (int32_t)rta.nslots++; [rta.as addObject:[NSNull null]]; }
            else {
                if (!rta.logged_full) rt_log("[d3d9] ray-traced ambient occlusion: more than %d meshes; the other meshes are not "
                                             "in the ray tracing geometry", RTA_MAXB);
                rta.logged_full = 1;
                return;
            }
            rta.key[s] = k; rta.hash[pos] = s + 1;
        }
        if (rta.pendf[s] != f) { rta.pend[rta.npend++] = (uint32_t)s; rta.pendf[s] = f; }
        rta.vgen[s] = vb->rt_gen; rta.igen[s] = ib->rt_gen;
    }
    rta.last[s] = f;
    // one instance for each mesh and transform
    float m[12];
    for (int c = 0; c < 4; c++) for (int j = 0; j < 3; j++) m[c * 3 + j] = L[c][j];
    uint64_t dk = rta_hash(m, sizeof m) ^ ((uint64_t)(uint32_t)s * 0x9E3779B97F4A7C15ull);
    uint32_t ds = (uint32_t)dk & (RTA_HASH - 1);
    while (rta.dstamp[ds] == f && rta.dkey[ds] != dk) ds = (ds + 1) & (RTA_HASH - 1);
    if (rta.dstamp[ds] == f) return;
    if (rta.ni >= RTA_MAXI) {
        if (!rta.logged_inst) rt_log("[d3d9] ray-traced ambient occlusion: a frame has more than %d instances; the others are "
                                     "not in the ray tracing geometry", RTA_MAXI);
        rta.logged_inst = 1;
        return;
    }
    rta.dstamp[ds] = f; rta.dkey[ds] = dk;
    if (rta.fix_frame != f) { float fx[4]; pos_fixup(d, fx); rta.fix[0] = fx[0]; rta.fix[1] = fx[1]; rta.fix_frame = f; }
    rta.inst[rta.ni].b = (uint32_t)s;
    memcpy(rta.inst[rta.ni].m, m, sizeof m);
    rta.ni++;
}
// every 256 TLAS: the BLAS without an instance for RTA_IDLE frames are released; the mesh table is made again
static void rta_sweep(uint32_t f) {
    if (++rta.sweep < 256) return;
    rta.sweep = 0;
    memset(rta.hash, 0, sizeof rta.hash);
    rta.nfree = 0;
    for (uint32_t s = 0; s < rta.nslots; s++) {
        if (rta.key[s].vb && f - rta.last[s] > RTA_IDLE) rta_drop(s);
        if (!rta.key[s].vb) { rta.free_[rta.nfree++] = s; continue; }
        uint32_t pos = (uint32_t)rta_hash(&rta.key[s], sizeof rta.key[s]) & (RTA_HASH - 1);
        while (rta.hash[pos]) pos = (pos + 1) & (RTA_HASH - 1);
        rta.hash[pos] = (int32_t)s + 1;
    }
}
// The TLAS of this frame from its instances so far (rta_capture), after the builds of the new BLAS: at the first
// light pass with ray-traced shadows (prepare, rtl_want) and at enh_apply (rta_build). d->cmd, no open encoder. A
// later call in the same frame builds again only when instances or meshes came after the last build. Sets rta.cur
// (nil: no instance) and rta.cur_list.
// rta_tlas: the positions (rta_skin) and the BLAS of the skinned draws of this frame since the last call (d->cmd, no
// open encoder). A draw whose buffers changed or were released since its capture has no BLAS (ok 0).
static void rta_skin_build(Device *d, uint32_t f) {
    uint32_t a = rta.nsk_built, b = rta.nsk;
    rta.nsk_built = b;
    if (a >= b) return;
    if (!rta.skstate) {
        NSError *err = nil;
        id<MTLFunction> fn = [d->util_lib newFunctionWithName:@"rta_skin"];
        rta.skpso = fn ? [d->mtl newComputePipelineStateWithFunction:fn error:&err] : nil;
        rta.skstate = rta.skpso ? 1 : -1;
        if (!rta.skpso) rt_log("[d3d9] ray tracing: the skinning kernel did not compile (%s); the skinned meshes are not in "
                               "the ray tracing geometry", err ? err.localizedDescription.UTF8String : "no function");
    }
    if (rta.skstate < 0) return;
    uint32_t r = f % RTA_SKRING;
    if (a == 0) rta.skused = 0;
    uint64_t need = 0;
    for (uint32_t i = a; i < b; i++) need += ((uint64_t)rta.sk[i].nv * 12u + 255u) & ~(uint64_t)255u;
    if (!rta.skout[r] || rta.skused + need > rta.skout[r].length) {
        // a new buffer (the command buffers that use the last one keep it)
        uint64_t len = (rta.skused + need) * 3 / 2;
        rta.skout[r] = [d->mtl newBufferWithLength:(NSUInteger)len options:MTLResourceStorageModePrivate];
        if (!rta.skout[r]) rt_fatal("[d3d9] out of GPU memory for the skinned ray tracing geometry (%llu bytes)", (unsigned long long)len);
        rta.skused = 0;
    }
    uint32_t b0 = rta.sk[a].bone, nreg = rta.nskb - b0, boff;
    __unsafe_unretained id<MTLBuffer> bbuf;
    void *bp = ring_alloc(d, nreg * 16u, &bbuf, &boff);
    memcpy(bp, rta_skb[b0], (size_t)nreg * 16u);
    uint64_t ser = cur_serial(d);
    uint32_t out[RTA_MAXSK];
    M4Compute *ce = [d->cmd computeCommandEncoder];
    if (!ce) rt_fatal("[d3d9] Metal did not create the skinning encoder");
    [ce setComputePipelineState:rta.skpso];
    [ce setBuffer:bbuf offset:boff atIndex:2];
    [ce setBuffer:rta.skout[r] offset:0 atIndex:3];
    NSUInteger tg = rta.skpso.maxTotalThreadsPerThreadgroup < 64 ? rta.skpso.maxTotalThreadsPerThreadgroup : 64;
    for (uint32_t i = a; i < b; i++) {
        RtaSkin *k = &rta.sk[i];
        VB *vb = (VB *)k->vb, *ib = (VB *)k->ib;
        if (!vb || vb->rt_gen != k->vgen || ib->rt_gen != k->igen || !vb->st.buf || !ib->st.buf) continue;
        out[i - a] = (uint32_t)rta.skused;
        rta.skused += ((uint64_t)k->nv * 12u + 255u) & ~(uint64_t)255u;
        struct { uint32_t vstart, stride, pos, idx, w, wbgra, nv, bone, nb, out; } j =
            {k->vstart, k->stride, k->pos, k->idx, k->w, k->wbgra, k->nv, k->bone - b0, k->nb, out[i - a]};
        [ce setBuffer:(__bridge id<MTLBuffer>)vb->st.buf offset:0 atIndex:0];
        [ce setBytes:&j length:sizeof j atIndex:1];
        [ce dispatchThreads:MTLSizeMake(k->nv, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
        if (vb->last_use < ser) vb->last_use = ser;
        if (ib->last_use < ser) ib->last_use = ser;
        k->ok = 1;
    }
    [ce endEncoding];
    NSMutableArray *descs = [NSMutableArray arrayWithCapacity:b - a];
    NSUInteger off[RTA_MAXSK], total = 0;
    uint32_t nb = 0, sl[RTA_MAXSK];
    for (uint32_t i = a; i < b; i++) {
        RtaSkin *k = &rta.sk[i];
        if (!k->ok) continue;
        VB *ib = (VB *)k->ib;
        // Metal 4 descriptors: GPU address ranges; the command buffer keeps the buffers (mtl4.h keep:)
        id<MTLBuffer> ibb = (__bridge id<MTLBuffer>)ib->st.buf;
        [d->cmd keep:ibb];
        MTL4AccelerationStructureTriangleGeometryDescriptor *g = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
        g.vertexBuffer = MTL4BufferRangeMake(rta.skout[r].gpuAddress + out[i - a], (uint64_t)k->nv * 12u);
        g.vertexStride = 12; g.vertexFormat = MTLAttributeFormatFloat3;
        g.indexBuffer = MTL4BufferRangeMake(ibb.gpuAddress + ib->st.off + k->ioff, (uint64_t)k->tris * 3u * (k->i32 ? 4u : 2u));
        g.indexType = k->i32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16; g.triangleCount = k->tris; g.opaque = YES;
        MTL4PrimitiveAccelerationStructureDescriptor *pd = [MTL4PrimitiveAccelerationStructureDescriptor new];
        pd.geometryDescriptors = @[g];
        pd.usage = MTLAccelerationStructureUsagePreferFastBuild;   // built and traced in one frame
        MTLAccelerationStructureSizes sz = [d->mtl accelerationStructureSizesWithDescriptor:pd];
        if (!rta.skas[r][i] || rta.skas[r][i].size < sz.accelerationStructureSize) {
            rta.skas[r][i] = [d->mtl newAccelerationStructureWithSize:sz.accelerationStructureSize * 5 / 4];
            if (!rta.skas[r][i]) rt_fatal("[d3d9] out of GPU memory for the skinned ray tracing geometry (%lu bytes)",
                                          (unsigned long)sz.accelerationStructureSize);
        }
        [descs addObject:pd];
        sl[nb] = i; off[nb] = total; nb++;
        total += (sz.buildScratchBufferSize + 255u) & ~(NSUInteger)255u;
    }
    [d->cmd keep:rta.skout[r]];
    if (!nb) return;
    if (!rta.skscr || rta.skscr.length < total) {
        rta.skscr = [d->mtl newBufferWithLength:total * 3 / 2 options:MTLResourceStorageModePrivate];
        if (!rta.skscr) rt_fatal("[d3d9] out of GPU memory for the skinned ray tracing build (%lu bytes)", (unsigned long)total);
    }
    M4Compute *e = [d->cmd accelerationStructureCommandEncoder];
    if (!e) rt_fatal("[d3d9] Metal did not create the ray tracing build encoder");
    for (uint32_t i = 0; i < nb; i++)
        [e buildAccelerationStructure:rta.skas[r][sl[i]] descriptor:descs[i] scratchBuffer:rta.skscr scratchBufferOffset:off[i]];
    [e endEncoding];
    if (!rta.logged_sk) {
        uint64_t nv = 0;
        for (uint32_t i = 0; i < nb; i++) nv += rta.sk[sl[i]].nv;
        rt_log("[d3d9] ray tracing: the first skinned meshes: %u GPU-skinned draws with %llu vertices in the frame", nb,
               (unsigned long long)nv);
        rta.logged_sk = 1;
    }
}
static void rta_tlas(Device *d) {
    uint32_t f = d->frame + 1;
    if (rta.state <= 0) return;
    if (rta.tlas_frame == f && rta.tlas_ni == rta.ni && !rta.npend && rta.nsk_built == rta.nsk) return;
    rta.tlas_frame = f; rta.tlas_ni = rta.ni; rta.cur = nil; rta.cur_list = nil;
    if (rta.npend) {
        NSMutableArray *descs = [NSMutableArray arrayWithCapacity:rta.npend];
        uint32_t sl[RTA_NEWB], nb = 0;
        NSUInteger off[RTA_NEWB], total = 0;
        uint64_t ser = cur_serial(d);
        for (uint32_t i = 0; i < rta.npend; i++) {
            uint32_t s = rta.pend[i];
            const RtaKey *k = &rta.key[s];
            if (!k->vb || rta.pendf[s] != f) continue;   // dropped (rta_forget)
            rta.pendf[s] = 0;
            VB *vb = (VB *)k->vb, *ib = (VB *)k->ib;
            if (vb->rt_gen != rta.vgen[s] || ib->rt_gen != rta.igen[s] || !vb->st.buf || !ib->st.buf) { rta_drop(s); continue; }
            // Metal 4 descriptors: GPU address ranges (the vertex range ends at the end of the buffer: the mesh has no
            // vertex count); the command buffer keeps the buffers (mtl4.h keep:)
            id<MTLBuffer> vbb = (__bridge id<MTLBuffer>)vb->st.buf, ibb = (__bridge id<MTLBuffer>)ib->st.buf;
            [d->cmd keep:vbb]; [d->cmd keep:ibb];
            MTL4AccelerationStructureTriangleGeometryDescriptor *g = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
            g.vertexBuffer = MTL4BufferRangeMake(vbb.gpuAddress + vb->st.off + k->voff, (uint64_t)-1);
            g.vertexStride = k->stride; g.vertexFormat = MTLAttributeFormatFloat3;
            g.indexBuffer = MTL4BufferRangeMake(ibb.gpuAddress + ib->st.off + k->ioff, (uint64_t)k->tris * 3u * (k->i32 ? 4u : 2u));
            g.indexType = k->i32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16; g.triangleCount = k->tris; g.opaque = YES;
            MTL4PrimitiveAccelerationStructureDescriptor *pd = [MTL4PrimitiveAccelerationStructureDescriptor new];
            pd.geometryDescriptors = @[g];
            // a BLAS is built once and traced in every frame: a slower build for faster rays
            pd.usage = MTLAccelerationStructureUsagePreferFastIntersection;
            MTLAccelerationStructureSizes sz = [d->mtl accelerationStructureSizesWithDescriptor:pd];
            id<MTLAccelerationStructure> as = [d->mtl newAccelerationStructureWithSize:sz.accelerationStructureSize];
            if (!as) rt_fatal("[d3d9] out of GPU memory for the ray tracing geometry (%lu bytes)", (unsigned long)sz.accelerationStructureSize);
            rta.as[s] = as;
            [descs addObject:pd];
            sl[nb] = s; off[nb] = total; nb++;
            total += (sz.buildScratchBufferSize + 255u) & ~(NSUInteger)255u;
            // the GPU reads the buffers in this command buffer
            if (vb->last_use < ser) vb->last_use = ser;
            if (ib->last_use < ser) ib->last_use = ser;
        }
        rta.npend = 0;
        if (nb) {
            if (!rta.bscratch || rta.bscratch.length < total) {
                rta.bscratch = [d->mtl newBufferWithLength:total options:MTLResourceStorageModePrivate];
                if (!rta.bscratch) rt_fatal("[d3d9] out of GPU memory for the ray tracing build (%lu bytes)", (unsigned long)total);
            }
            M4Compute *e = [d->cmd accelerationStructureCommandEncoder];
            if (!e) rt_fatal("[d3d9] Metal did not create the ray tracing build encoder");
            for (uint32_t i = 0; i < nb; i++)
                [e buildAccelerationStructure:rta.as[sl[i]] descriptor:descs[i] scratchBuffer:rta.bscratch scratchBufferOffset:off[i]];
            [e endEncoding];
        }
    }
    rta_skin_build(d, f);
    uint32_t ni = rta.ni, nsk = rta.nsk;
    if (!ni && !nsk) return;
    NSMutableArray *list = [NSMutableArray arrayWithCapacity:256];
    __unsafe_unretained id<MTLBuffer> ibuf; uint32_t ioff;
    // the instances name their BLAS by resource ID (the Metal 4 instance descriptor has no list of BLAS)
    MTLIndirectAccelerationStructureInstanceDescriptor *id_ = ring_alloc(d, (ni + nsk) * (uint32_t)sizeof *id_, &ibuf, &ioff);
    uint32_t nd = 0, bg = ++rta.bgen;
    for (uint32_t i = 0; i < ni; i++) {
        uint32_t s = rta.inst[i].b;
        id a = rta.as[s];
        if (a == [NSNull null]) continue;   // its build did not run
        if (rta.used[s] != bg) { rta.used[s] = bg; [list addObject:a]; }
        memset(&id_[nd], 0, sizeof id_[nd]);
        for (int c = 0; c < 4; c++) for (int j = 0; j < 3; j++) id_[nd].transformationMatrix.columns[c].elements[j] = rta.inst[i].m[c * 3 + j];
        id_[nd].options = MTLAccelerationStructureInstanceOptionOpaque | MTLAccelerationStructureInstanceOptionDisableTriangleCulling;
        id_[nd].mask = RTA_MASK_RIGID;
        id_[nd].accelerationStructureID = ((id<MTLAccelerationStructure>)a).gpuResourceID;
        nd++;
    }
    uint32_t skr = f % RTA_SKRING;
    for (uint32_t i = 0; i < nsk; i++) {
        if (!rta.sk[i].ok) continue;
        memset(&id_[nd], 0, sizeof id_[nd]);
        for (int c = 0; c < 4; c++) for (int j = 0; j < 3; j++) id_[nd].transformationMatrix.columns[c].elements[j] = rta.sk[i].m[c * 3 + j];
        id_[nd].options = MTLAccelerationStructureInstanceOptionOpaque | MTLAccelerationStructureInstanceOptionDisableTriangleCulling;
        id_[nd].mask = RTA_MASK_SKIN;
        id_[nd].accelerationStructureID = rta.skas[skr][i].gpuResourceID;
        [list addObject:rta.skas[skr][i]];
        nd++;
    }
    if (!nd) return;
    MTL4InstanceAccelerationStructureDescriptor *td = [MTL4InstanceAccelerationStructureDescriptor new];
    td.instanceCount = nd;
    td.instanceDescriptorBuffer = MTL4BufferRangeMake(ibuf.gpuAddress + ioff, (uint64_t)nd * sizeof *id_);
    td.instanceDescriptorStride = sizeof *id_;
    td.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeIndirect;
    // the build reads the instances and their BLAS
    [d->cmd keep:ibuf];
    for (id<MTLAccelerationStructure> x in list) [d->cmd keep:x];
    MTLAccelerationStructureSizes sz = [d->mtl accelerationStructureSizesWithDescriptor:td];
    uint32_t r = rta.ring++ % RTA_RING;
    if (!rta.tlas[r] || rta.tlas[r].size < sz.accelerationStructureSize) {
        rta.tlas[r] = [d->mtl newAccelerationStructureWithSize:sz.accelerationStructureSize * 3 / 2];
        if (!rta.tlas[r]) rt_fatal("[d3d9] out of GPU memory for the ray tracing scene (%lu bytes)", (unsigned long)sz.accelerationStructureSize);
    }
    if (!rta.tscratch[r] || rta.tscratch[r].length < sz.buildScratchBufferSize) {
        rta.tscratch[r] = [d->mtl newBufferWithLength:sz.buildScratchBufferSize * 3 / 2 + 256u options:MTLResourceStorageModePrivate];
        if (!rta.tscratch[r]) rt_fatal("[d3d9] out of GPU memory for the ray tracing build (%lu bytes)", (unsigned long)sz.buildScratchBufferSize);
    }
    M4Compute *e = [d->cmd accelerationStructureCommandEncoder];
    if (!e) rt_fatal("[d3d9] Metal did not create the ray tracing build encoder");
    [e buildAccelerationStructure:rta.tlas[r] descriptor:td scratchBuffer:rta.tscratch[r] scratchBufferOffset:0];
    [e endEncoding];
    // the command buffer keeps the BLAS of this frame and the TLAS until the GPU completes it; the ring keeps them
    // until a later build uses its entry (the command buffers of the scene passes and of the light passes can come later)
    id<MTLAccelerationStructure> t = rta.tlas[r];
    [d->cmd addCompletedHandler:^(M4Cmd *cb) { (void)list; (void)t; (void)cb; }];
    rta.tlist[r] = list;
    rta.cur = t; rta.cur_list = list; rta.cur_n = nd;
}
// enh_apply (d->cmd, no open encoder; ao 4, ssr 4, gi 4 or contact 2): the TLAS of this frame (rta_tlas), and the
// camera of the scene passes. Sets d->enh_sc.tlas (nil: the frame has no instance), .blas, .ivp and .cam.
static void rta_build(Device *d) {
    uint32_t f = d->frame + 1;
    d->enh_sc.tlas = nil; d->enh_sc.blas = nil;
    if (rta.state <= 0) return;
    rta_tlas(d);
    if (rta.cur && rta.tlas_frame == f) {
        float vp[16], iv[16], ivp[16], one[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
        mat_mul(d->enh_sc.view, d->enh_sc.proj, vp);
        if (rta.fix_frame == f) {
            // the depth buffer has the offset of pos_fixup (clip.xy += fix.xy * clip.w): vp * J, J the identity with row 3 (fix.x, fix.y, 0, 1)
            float jm[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, rta.fix[0], rta.fix[1], 0, 1};
            mat_mul(vp, jm, vp);
        }
        if (taa_reproj(vp, one, ivp) && taa_reproj(d->enh_sc.view, one, iv)) {
            d->enh_sc.tlas = rta.cur; d->enh_sc.blas = rta.cur_list;
            memcpy(d->enh_sc.ivp, ivp, sizeof ivp);
            d->enh_sc.cam[0] = iv[12]; d->enh_sc.cam[1] = iv[13]; d->enh_sc.cam[2] = iv[14]; d->enh_sc.cam[3] = 0.0f;
            if (!rta.logged) {
                rt_log("[d3d9] ray tracing: the first scene has %u instances of %lu meshes", rta.cur_n, (unsigned long)rta.cur_list.count);
                rta.logged = 1;
            }
        }
    }
    rta_sweep(f);
}
// prepare: a light pass of a point or spot light (Shader.enh_rtl) with ray-traced shadows (rt_enh.h contact 2) in the
// scene view. The first such pass of a frame builds the TLAS of the frame (rta_tlas; the render pass ends). Sets
// d->rtl_ivp (the inverse of the view-projection matrix of the draw). 0: the draw has no ray-traced shadows.
static int rtl_want(Device *d) {
    State *S = &d->st; uint32_t f = d->frame + 1;
    if (!rt_enh || rt_enh->contact != 2 || !d->rtl_ok || !enh_st.on || rta.state <= 0) return 0;
    if (!S->vs || S->vs->enh_lightpos < 0 || S->vs->enh_vpm < 0 || S->vs->enh_campos < 0) return 0;
    if (!d->ds || !d->enh_depth || d->ds->tex->mtl != d->enh_depth) return 0;
    static const float one[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
    if (!taa_reproj(S->vsf[S->vs->enh_vpm], one, d->rtl_ivp)) return 0;
    if (rta.tlas_frame != f) {
        ensure_cmd(d);
        end_encoders(d);
        rta_tlas(d);
        if (!rta.logged_rtl && rta.cur) {
            rt_log("[d3d9] ray-traced light shadows: the first light pass has a scene of %u instances of %lu meshes, %d rays per "
                   "pixel, a light radius of %.2f m", rta.cur_n, (unsigned long)rta.cur_list.count, RTL_RAYS, RTL_SRC);
            rta.logged_rtl = 1;
        }
    }
    return rta.tlas_frame == f && rta.cur != nil;
}
// prepare (after rtl_want returned 1, the viewport of the draw set): the constants and the TLAS of the light pass
static void rtl_bind(Device *d, M4Render *e) {
    State *S = &d->st;
    RtlConsts c; memset(&c, 0, sizeof c);
    memcpy(c.ivp, d->rtl_ivp, sizeof c.ivp);
    const MTLViewport *v = &d->enc_vp;
    c.vp[0] = (float)v->originX; c.vp[1] = (float)v->originY;
    c.vp[2] = v->width > 0.0 ? (float)(1.0 / v->width) : 0.0f; c.vp[3] = v->height > 0.0 ? (float)(1.0 / v->height) : 0.0f;
    float fx[4]; pos_fixup(d, fx);
    double zr = v->zfar - v->znear;
    c.fix[0] = fx[0]; c.fix[1] = fx[1]; c.fix[2] = (float)v->znear; c.fix[3] = zr != 0.0 ? (float)(1.0 / zr) : 1.0f;
    const float *lp = S->vsf[S->vs->enh_lightpos], *cp = S->vsf[S->vs->enh_campos];
    c.light[0] = lp[0]; c.light[1] = lp[1]; c.light[2] = lp[2]; c.light[3] = lp[3] > 0.0f ? 1.0f / lp[3] : FLT_MAX;
    c.cam[0] = cp[0]; c.cam[1] = cp[1]; c.cam[2] = cp[2]; c.cam[3] = 1.0f;
    float u = d3d9_enh_world_scale();
    c.src = RTL_SRC * u; c.nearm = RTL_NEAR * u; c.bias0 = RTL_BIAS * u; c.bias1 = 0.002f;
    c.frame = d->frame + 1; c.mask = RTA_MASK_RIGID;
    [e setFragmentBytes:&c length:sizeof c atIndex:2];
    [e setFragmentAccelerationStructure:rta.cur atBufferIndex:3];
    if (d->enc_rtl != rta.cur) {
        for (id<MTLAccelerationStructure> a in rta.cur_list) [e useResource:a usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        d->enc_rtl = rta.cur;
    }
}
// the material reflection: rfl_z to 1 (no fragment), in a render pass on d->cmd (no open encoder)
static void rfl_clear(Device *d) {
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = d->rfl_z;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 1.0, 1.0, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    M4Render *e = [d->cmd renderCommandEncoderWithDescriptor:rp];
    if (!e) rt_fatal("[d3d9] Metal did not create the clear of the material reflection");
    [e endEncoding];
    d->rfl_dirty = 0;
}
// prepare: a draw of a pixel shader with a material cube map (Shader.enh_cube) records the material reflection
// (rt_enh.h ssr, d3d9_enh_scene): an opaque draw with the depth test into the scene target and its depth buffer
// (single-sampled), no alpha test (the entry has early depth tests), before the scene passes of the frame. The
// textures are made at the size of the scene depth
// buffer; a frame whose rfl_z has writes of an earlier frame (no scene passes ran since) clears it first. Both end
// the render pass. 0: the draw does not record it.
static int rfl_want(Device *d) {
    State *S = &d->st; uint32_t f = d->frame + 1;
    if (!rt_enh || rt_enh->ssr <= 0 || !enh_st.on || d->enh_done == f) return 0;
    if (!S->rs[RS_ZENABLE] || S->rs[RS_ALPHABLENDENABLE] || S->rs[RS_ALPHATESTENABLE] || !(S->rs[RS_COLORWRITEENABLE] & 7u)) return 0;
    if (!d->ds || !d->enh_depth || d->ds->tex->mtl != d->enh_depth || !d->rt[0] || d->rt[0]->tex->mtl != d->enh_color ||
        d->enh_color.sampleCount != 1 || d->enh_depth.sampleCount != 1) return 0;
    NSUInteger w = d->enh_depth.width, h = d->enh_depth.height;
    if (!d->rfl_z || d->rfl_z.width != w || d->rfl_z.height != h) {
        ensure_cmd(d);
        end_encoders(d);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        d->rfl_z = [d->mtl newTextureWithDescriptor:td];
        td.pixelFormat = MTLPixelFormatRGBA16Float; td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d->rfl_w = [d->mtl newTextureWithDescriptor:td];
        d->rfl_g = [d->mtl newTextureWithDescriptor:td];
        if (!d->rfl_z || !d->rfl_w || !d->rfl_g) rt_fatal("[d3d9] out of GPU memory for the material reflection (%lux%lu)", (unsigned long)w, (unsigned long)h);
        rfl_clear(d);
    } else if (d->rfl_dirty && d->rfl_frame != f) {
        ensure_cmd(d);
        end_encoders(d);
        rfl_clear(d);
    }
    d->rfl_frame = f; d->rfl_dirty = 1;
    if (!d->rfl_logged) {
        rt_log("[d3d9] material reflections %lux%lu: the first draw with a material cube map (pixel shader %08x, sampler %d)",
               (unsigned long)w, (unsigned long)h, S->ps->info.hash, S->ps->enh_cube);
        d->rfl_logged = 1;
    }
    return 1;
}
// prepare (after rfl_want returned 1): the textures of the material reflection, once for each encoder
static void rfl_bind(Device *d, M4Render *e) {
    if (d->enc_rfl) return;
    [e setFragmentTexture:d->dummy[3] atIndex:16];
    [e setFragmentTexture:d->white_cube atIndex:17];
    [e setFragmentTexture:d->rfl_z atIndex:18];
    [e setFragmentTexture:d->rfl_w atIndex:19];
    [e setFragmentTexture:d->rfl_g atIndex:20];
    d->enc_rfl = 1;
}
// Present: the instances and builds of a frame without scene passes do not carry over to the next frame
static void rta_frame_end(void) {
    if (rta.state <= 0) return;
    for (uint32_t i = 0; i < rta.npend; i++) rta.pendf[rta.pend[i]] = 0;
    for (uint32_t i = 0; i < rta.npend; i++) {
        uint32_t s = rta.pend[i];
        if (rta.key[s].vb && rta.as[s] == [NSNull null]) rta_drop(s);   // a new mesh: no BLAS
        else if (rta.key[s].vb) rta.vgen[s] = rta.igen[s] = 0;          // new contents: built at its next use
    }
    rta.npend = 0; rta.ni = 0;
    rta.nsk = rta.nsk_built = rta.nskb = 0;
}
static void sm_replay(Device *d, uint32_t f, const float s[3]);
// the end of the opaque scene of this frame (a target change, a copy or clear of the back buffer, Present; with
// d3d9_enh_scene_target: a clear of the scene depth buffer, a copy from the scene target, the post draw): the
// ambient occlusion, contact shadow and bloom passes run once, on the GPU after the draws recorded so far
static void enh_apply(Device *d) {
    uint32_t f = d->frame + 1;
    if (!rt_enh || d->enh_scene != f || d->enh_done == f) return;
    if (!d->enh_color || !d->enh_depth) return;   // no scene draw since the passes ran (a color clear came after them)
    d->enh_done = f;
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_encoders(d);
    if (enh_st.on) {
        memcpy(d->enh_sc.light, d->enh_dl, sizeof d->enh_dl); d->enh_sc.light[3] = 0.0f;
        // the light of this frame, or of the previous frame when its light pass comes after the scene passes
        d->enh_sc.have_light = d->enh_dl_frame != 0 && (d->enh_dl_frame == f || d->enh_dl_frame + 1 == f);
    } else if (enh_ld.on) {
        memcpy(d->enh_sc.light, enh_ld.dir, sizeof enh_ld.dir); d->enh_sc.light[3] = 0.0f;
        d->enh_sc.have_light = 1;
    } else d->enh_sc.have_light = d->enh_light_frame == f;
    int ao = rt_enh->ao, contact = rt_enh->contact, gi = rt_enh->gi, ssr = rt_enh->ssr;
    if (enh_camvs.on && (ao > 0 || contact > 0 || gi > 0 || ssr > 0)) {
        // the camera with the most draws (the level geometry, whose world transform is the identity)
        uint32_t best = 0, n = d->enh_cam_frame == f ? d->enh_ncam : 0;
        for (uint32_t i = 1; i < n; i++) if (d->enh_cam[i].n > d->enh_cam[best].n) best = i;
        if (n) {
            memcpy(d->enh_sc.view, d->enh_cam[best].view, 64); memcpy(d->enh_sc.proj, d->enh_cam[best].proj, 64);
            if (rt_verbose && !d->enh_cam_logged) {
                const float *P = d->enh_sc.proj;
                rt_log("[d3d9] scene camera from vertex shader constants c%u: %u of the frame's draws, P00 %.4f P11 %.4f near %.3f far %.1f",
                       enh_camvs.creg, d->enh_cam[best].n, P[0], P[5], -P[14] / P[10], P[14] / (1.0f - P[10]));
                d->enh_cam_logged = 1;
            }
        } else {
            // no draw of this frame had a perspective camera (a menu, a loading screen): no scene passes
            ao = contact = gi = ssr = 0;
        }
    }
    // the histories of global illumination, reflections and ray-traced ambient occlusion: the reprojection from this
    // camera to the camera of the previous frame
    d->enh_sc.frame = f; d->enh_sc.have_prev = 0;
    if (gi > 0 || ssr > 0 || ao == 4) {
        float m[16];
        mat_mul(d->enh_sc.view, d->enh_sc.proj, m);
        d->enh_sc.have_prev = d->enh_prev_frame && d->enh_prev_frame + 1 == f && taa_reproj(m, d->enh_prev_m, d->enh_sc.prev);
        memcpy(d->enh_prev_m, m, sizeof m); d->enh_prev_frame = f;
    }
    if (gpt.on) { commit(d); ensure_cmd(d); }
    // ray-traced ambient occlusion, reflections and global illumination: the geometry of this frame
    if (ao == 4 || ssr == 4 || gi == 4 || rt_enh->contact == 2) rta_build(d);
    else { d->enh_sc.tlas = nil; d->enh_sc.blas = nil; }
    if (gpt.on) gpt_commit(d, &gpt.rta_ns, &gpt.rta_n);
    // the material reflection of this frame (rfl_want)
    int rfl = d->rfl_dirty && d->rfl_frame == f;
    d->enh_sc.rfl_z = rfl ? d->rfl_z : nil; d->enh_sc.rfl_w = rfl ? d->rfl_w : nil; d->enh_sc.rfl_g = rfl ? d->rfl_g : nil;
    d->enh_sc.rfl = enh_st.on;   // rfl_want records it only with the scene target (enh_st)
    // temporal anti-aliasing of this frame (the condition of its motion vectors below)
    d->enh_sc.taa = enh_st.on && rt_enh->aa >= 1 && enh_camvs.on && d3d9_enh_taa_available(d->mtl);
    d3d9_enh_scene(d->mtl, d->cmd, d->enh_color, d->enh_depth, &d->enh_sc, ao, contact, gi, ssr);
    if (d->rfl_dirty) rfl_clear(d);   // after the scene passes read it (the same command buffer)
    d->enh_sc.rfl_z = d->enh_sc.rfl_w = d->enh_sc.rfl_g = nil;
    if (!enh_st.on) d3d9_enh_bloom(d->mtl, d->cmd, d->enh_color, rt_enh->bloom, 0);   // else at the post draw (enh_post_draw)
    if (gpt.on) gpt_commit(d, &gpt.enh_ns, &gpt.enh_n);
    // temporal anti-aliasing: the motion vectors of the camera from the scene depth (before the game can clear it);
    // MetalFX runs at the post draw (enh_post_draw)
    if (enh_st.on && rt_enh->aa >= 1 && enh_camvs.on && d3d9_enh_taa_available(d->mtl)) {
        uint32_t best = 0, n = d->enh_cam_frame == f ? d->enh_ncam : 0;
        for (uint32_t i = 1; i < n; i++) if (d->enh_cam[i].n > d->enh_cam[best].n) best = i;
        float r[16], s[3] = {0.0f, 0.0f, 0.0f};
        const float *rp = NULL;
        if (n) {
            mat_mul(d->enh_cam[best].view, d->enh_cam[best].proj, d->taa_m);   // enh_camera_split: M = view * proj
            d->taa_cam_frame = f;
            // frame generation: the camera (Direct3D projection, row-major: P11 = cot(fov / 2), P00 = P11 / aspect,
            // depth = P22 + P32 / z). Unreal Engine 3 uses a far plane at infinity: P22 = 1 - e and P32 = -near x (1 - e),
            // so the depth at infinity is 1 - e and the standard formula gives a negative far plane. For such a matrix
            // the far plane for MetalFX is near x (1 - e) / e, the distance at which the term e of the depth and the term
            // of the distance are equal (the depth of the matrix and of a standard frustum then agree within e).
            const float *P = d->enh_cam[best].proj;
            float zn = P[10] != 0.0f ? -P[14] / P[10] : 0.0f, zf = 1.0f - P[10] != 0.0f ? P[14] / (1.0f - P[10]) : 0.0f;
            if (zn > 0.0f && zf < 0.0f && P[10] > 0.0f && P[10] < 1.0f) {
                LOG_ONCE("[d3d9] frame generation: the scene camera has its far plane at infinity (depth %g at infinity); "
                         "MetalFX gets the far plane %g", P[10], -zf);
                zf = -zf;
            }
            if (P[0] > 0.0f && P[5] > 0.0f && zn > 0.0f && zf > zn && isfinite(zf)) {
                d->fg_cam[0] = 2.0f * atanf(1.0f / P[5]) * (180.0f / (float)M_PI);
                d->fg_cam[1] = zn; d->fg_cam[2] = zf; d->fg_cam[3] = P[5] / P[0];
                memcpy(d->fg_view, d->enh_cam[best].view, sizeof d->fg_view);
                memcpy(d->fg_proj, d->enh_cam[best].proj, sizeof d->fg_proj);
                d->fg_cam_frame = f;
            } else LOG_ONCE("[d3d9] frame generation: the scene camera has no near and far plane (near %g, far %g); "
                            "such frames have no generated frame", zn, zf);
            if (d->taa_prev_frame && d->taa_prev_frame + 1 == f) {
                // the camera of the previous frame with the movement of the camera (cam_shift): a position of this
                // frame is at position - s in the space of the previous frame, so the previous camera is
                // translate(-s) * taa_prev_m (row 3 minus s times rows 0 to 2)
                float pm[16];
                if (cam_shift(d, f, s)) {
                    memcpy(pm, d->taa_prev_m, sizeof pm);
                    for (int j = 0; j < 4; j++)
                        pm[12 + j] -= s[0] * pm[j] + s[1] * pm[4 + j] + s[2] * pm[8 + j];
                    if (taa_reproj(d->taa_m, pm, r)) rp = r;
                } else LOG_ONCE("[d3d9] temporal anti-aliasing: a frame has no camera movement (no two objects of the frame and "
                                "the frame before it with the same shift); such frames have the motion vectors 0");
            }
        }
        // the Direct3D half-pixel offset in clip space (the depth buffer can be stored at the render size)
        float hx = d->enh_depth_w ? 1.0f / (float)d->enh_depth_w : 0.0f, hy = d->enh_depth_h ? 1.0f / (float)d->enh_depth_h : 0.0f;
        if (d3d9_enh_taa_motion(d->mtl, d->cmd, d->enh_depth, rp, 0, hx, hy)) {
            d->taa_mv_frame = f; d->taa_fore_frame = 0;
            if (!rp) d->stat_taa_still++;
            else sm_replay(d, f, s);   // the moving objects of the scene (rp: the camera movement s of this frame exists)
        }
    }
    d->enh_color = d->enh_depth = nil;
}
// ---- temporal anti-aliasing: the motion vectors of the foreground (the first-person weapon and arms) ----
// The game draws the foreground after a clear of the scene depth buffer, with its own camera; the depth reprojection
// of the scene camera does not apply to it, and the game draws no velocity for it. Its depth-writing draws of a frame
// (gm_record) are drawn again after the last of them (gm_replay, enh_post_draw) into the motion vectors, with a vertex
// shader that runs the draw's own vertex shader with its constants of this frame and with the constants of the same
// draw in the previous frame (gm_vs_entry): the motion of the weapon, its sway and the animation of its bones. The same
// draw is the draw with the same vertex shader, input layout, buffers and range (in draw order when several are
// equal). A draw without such a draw in the previous frame keeps the motion 0 (logged).
#define GM_MAX 64   // the foreground draws of a frame
typedef struct {
    uint32_t vhash, streams;
    uint16_t present; uint8_t cls[16];
    uint8_t indexed, i32, mt, pad;
    VLayout vl;
    const VB *vb[16]; uint32_t voff[16];   // per stream: the buffer and the stream offset
    const VB *ib;                          // the index buffer
    uint32_t first, n; int32_t base;       // the first index (indexed) or vertex, the count, the base vertex
} GmKey;
typedef struct {
    GmKey key;                             // zeroed with memset (padding included), compared with memcmp
    const void *vst[16], *ist;             // the storage of the buffers at the draw (Store.buf) ...
    uint32_t vsto[16], isto;               // ... and its offset (Store.off): gm_replay draws only from the same storage
    uint32_t cull, bias;                   // D3DRS_CULLMODE, D3DRS_SLOPESCALEDEPTHBIAS
    MTLViewport vp;
    VSConsts k;                            // the constants of the draw (the floats it does not read are 0)
} GmDraw;
static struct {
    uint32_t frame, prev_frame;            // the frames of cur and prev (0: none)
    uint32_t n, prev_n;
    GmDraw cur[GM_MAX], prev[GM_MAX];
    uint8_t cur_ok[GM_MAX], prev_ok[GM_MAX];   // 0: a buffer of the draw was released (gm_forget)
    NSMutableArray *fns;                   // [draw of cur]: the motion vertex function (D3D9Fn)
    D3D9Fn *fs;                            // gm_fs
    NSMutableDictionary *psos;             // GmPsoKey -> the pipeline state
    id<MTLDepthStencilState> dss;          // depth test "less or equal", no depth write
    int logged;
} gm;
// vb_destroy: the draws that read the buffer are not drawn again, and are no previous draw
static void gm_forget(const VB *b) {
    for (uint32_t i = 0; i < gm.n; i++) {
        if (gm.cur[i].key.ib == b) gm.cur_ok[i] = 0;
        for (int s = 0; s < 16; s++) if (gm.cur[i].key.vb[s] == b) gm.cur_ok[i] = 0;
    }
    for (uint32_t i = 0; i < gm.prev_n; i++) {
        if (gm.prev[i].key.ib == b) gm.prev_ok[i] = 0;
        for (int s = 0; s < 16; s++) if (gm.prev[i].key.vb[s] == b) gm.prev_ok[i] = 0;
    }
}
// the motion vertex function of vertex shader vs for an input layout: an entry of vs->fns (the key VSFnKey with
// points 0x80, which vs_fn does not use)
static D3D9Fn *gm_vs_fn(Device *d, Shader *vs, const uint8_t *cls, uint16_t present) {
    VSFnKey k; memset(&k, 0, sizeof k);
    memcpy(k.cls, cls, 16); k.present = present; k.points = 0x80;
    NSData *key = [NSData dataWithBytes:&k length:sizeof k];
    D3D9Fn *f = vs->fns[key];
    if (!f) {
        f = compile_fn(d, gm_vs_entry(&vs->info, cls, present), "vs_main", "motion vertex shader", vs->info.hash, &vs->info);
        if (vs->fns.count >= 256) { [vs->fns removeAllObjects]; vs->memo_vf = nil; }
        vs->fns[key] = f;
    }
    return f;
}
// what a motion draw (gm_replay, sm_replay) cannot draw again, for the draw that passed prepare (NULL: it can): no
// vertex shader, points, fans and lines, instancing, vertices from user memory (DrawPrimitiveUP), vertex textures,
// alpha test (the depth of the draw then has holes that the motion draw would fill), dynamic buffers
static const char *gm_cannot(const Device *d, uint32_t pt, int indexed, uint32_t inst, const UpStream *up) {
    const State *S = &d->st;
    const char *no = !S->vs ? "a fixed-function vertex stage" : (pt != 4 && pt != 5) ? "no triangle list or strip" :
                     inst != 1 ? "instancing" : up ? "vertices from user memory" : (indexed && !S->ib) ? "no index buffer" :
                     !d->last_vf || d->last_vf->samplers ? "vertex textures" : S->rs[RS_ALPHATESTENABLE] ? "alpha test" : NULL;
    if (!no) for (uint32_t s = 0; s < 16 && !no; s++) if (d->last_streams >> s & 1) {
        const VB *b = S->stream[s].vb;
        if (!b || !b->st.buf) no = "a stream without a vertex buffer";
        else if (b->usage & 0x200) no = "a dynamic vertex buffer";   // D3DUSAGE_DYNAMIC: the game rewrites it in the frame
    }
    if (!no && indexed && (S->ib->usage & 0x200)) no = "a dynamic index buffer";
    return no;
}
// the key of the draw that passed prepare (k zeroed), and the storage of its buffers (vst, vsto, ist, isto)
static void gm_key(const Device *d, GmKey *k, const void **vst, uint32_t *vsto, const void **ist, uint32_t *isto,
                   uint32_t pt, int indexed, uint32_t first, int32_t base, uint32_t n, int i32) {
    const State *S = &d->st;
    k->vhash = S->vs->info.hash; k->streams = d->last_streams; k->present = d->last_present;
    memcpy(k->cls, d->last_cls, 16);
    k->indexed = (uint8_t)(indexed != 0); k->i32 = (uint8_t)(i32 != 0); k->mt = (uint8_t)pt;
    k->vl = d->last_vl;
    for (uint32_t s = 0; s < 16; s++) if (k->streams >> s & 1) {
        const VB *b = S->stream[s].vb;
        k->vb[s] = b; k->voff[s] = S->stream[s].off; vst[s] = b->st.buf; vsto[s] = b->st.off;
    }
    if (indexed) { k->ib = S->ib; *ist = S->ib->st.buf; *isto = S->ib->st.off; }
    k->first = first; k->n = n; k->base = base;
}
// a draw of frame f that passed prepare: kept when it is a depth-writing draw of the foreground into the scene depth
// buffer (after the clear that set taa_fore_frame) that gm_replay can draw again
static void gm_record(Device *d, uint32_t pt, int indexed, uint32_t first, int32_t base, uint32_t n, int i32, uint32_t inst,
                      const UpStream *up) {
    State *S = &d->st;
    uint32_t f = d->frame + 1;
    if (!rt_enh || rt_enh->aa < 1 || !enh_st.on || d->taa_fore_frame != f || !d->ds || !d->taa_ds || d->ds->tex->mtl != d->taa_ds)
        return;
    if (!S->rs[RS_ZENABLE] || !S->rs[RS_ZWRITEENABLE] || S->rs[RS_ALPHABLENDENABLE] || !d->rt[0] || !enh_is_scene_target(d, d->rt[0]))
        return;
    if (gm.frame != f) {
        if (gm.frame && gm.frame + 1 == f) {
            memcpy(gm.prev, gm.cur, sizeof gm.prev); memcpy(gm.prev_ok, gm.cur_ok, sizeof gm.prev_ok);
            gm.prev_n = gm.n; gm.prev_frame = gm.frame;
        } else { gm.prev_n = 0; gm.prev_frame = 0; }
        gm.frame = f; gm.n = 0;
        if (!gm.fns) gm.fns = [NSMutableArray arrayWithCapacity:GM_MAX];
        [gm.fns removeAllObjects];
    }
    const char *no = gm_cannot(d, pt, indexed, inst, up);
    if (no) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: a draw of the foreground has %s; its pixels have the motion 0", no);
        return;
    }
    if (gm.n == GM_MAX) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: the foreground of a frame has more than %d draws; the pixels of the others "
                 "have the motion 0", GM_MAX);
        return;
    }
    GmDraw *g = &gm.cur[gm.n];
    memset(g, 0, sizeof *g);
    gm_key(d, &g->key, g->vst, g->vsto, &g->ist, &g->isto, pt, indexed, first, base, n, i32);
    g->cull = S->rs[RS_CULLMODE]; g->bias = S->rs[RS_SLOPESCALEDEPTHBIAS];
    g->vp = d->enc_vp;
    // the constants as prepare uploaded them: the header and the floats that the shader reads
    const uint8_t *src = (const uint8_t *)[(__bridge id<MTLBuffer>)d->vsc_up.buf contents] + d->vsc_up.off;
    int nc = S->vs->info.max_const_f; if (nc > VS_CONST_F) nc = VS_CONST_F; if (nc < 0) nc = 0;
    memcpy(&g->k, src, offsetof(VSConsts, c) + (size_t)nc * 16);
    gm.cur_ok[gm.n] = 1;
    [gm.fns addObject:gm_vs_fn(d, S->vs, d->last_cls, d->last_present)];
    gm.n++;
}
typedef struct { uint64_t vid; VLayout vl; uint16_t dfmt, sfmt; } GmPsoKey;
// the fragment shader, the pipeline state cache and the depth-stencil state of the motion draws (gm_replay and
// sm_replay); 0 when the fragment shader did not compile (logged by compile_fn)
static int gm_setup(Device *d) {
    if (!gm.fs) {
        char *src = strdup(gm_fs_src);
        gm.fs = compile_fn(d, src, "gm_fs", "foreground motion fragment shader", 0, NULL);
        gm.psos = [NSMutableDictionary new];
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionLessEqual;
        dd.depthWriteEnabled = NO;
        gm.dss = [d->mtl newDepthStencilStateWithDescriptor:dd];
        if (!gm.dss) rt_fatal("[d3d9] Metal did not create the depth-stencil state of the foreground motion vectors");
    }
    fn_wait(d, gm.fs);
    return gm.fs->fn != nil;
}
// the pipeline state of a motion draw (vertex function vf, input layout vl) into the motion vectors mv with the depth
// buffer format dfmt; nil when Metal did not create it (logged)
static id<MTLRenderPipelineState> gm_pso(Device *d, D3D9Fn *vf, const VLayout *vl, id<MTLTexture> mv, MTLPixelFormat dfmt) {
    int stencil = dfmt == MTLPixelFormatDepth32Float_Stencil8;
    GmPsoKey pk; memset(&pk, 0, sizeof pk);
    pk.vid = vf->fid; pk.vl = *vl; pk.dfmt = (uint16_t)dfmt; pk.sfmt = (uint16_t)(stencil ? dfmt : MTLPixelFormatInvalid);
    NSData *key = [NSData dataWithBytes:&pk length:sizeof pk];
    id pso = gm.psos[key];
    if (!pso) {
        PSOKey dk; memset(&dk, 0, sizeof dk);
        dk.vl = *vl;
        dk.c[0].fmt = (uint16_t)mv.pixelFormat; dk.c[0].mask = (uint8_t)MTLColorWriteMaskAll;
        dk.dfmt = pk.dfmt; dk.sfmt = pk.sfmt; dk.samples = 1;
        NSError *err = nil;
        pso = [d->mtl newRenderPipelineStateWithDescriptor:pso_desc(&dk, vf->fn, gm.fs->fn) error:&err];
        if (!pso) {
            rt_log("[d3d9] temporal anti-aliasing: the pipeline state of the motion vectors of a draw was not created: %s",
                   err.localizedDescription.UTF8String);
            pso = [NSNull null];
        }
        if (gm.psos.count >= 1024) [gm.psos removeAllObjects];
        gm.psos[key] = pso;
    }
    return pso == [NSNull null] ? nil : pso;
}
// a render encoder of the motion draws into mv with the depth (and stencil) of ds, which they test and do not change
static M4Render *gm_encoder(Device *d, id<MTLTexture> mv, id<MTLTexture> ds, NSString *label) {
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_encoders(d);
    MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
    p.colorAttachments[0].texture = mv;
    p.colorAttachments[0].loadAction = MTLLoadActionLoad;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    p.depthAttachment.texture = ds;
    p.depthAttachment.loadAction = MTLLoadActionLoad;
    p.depthAttachment.storeAction = MTLStoreActionStore;
    if (ds.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
        p.stencilAttachment.texture = ds;
        p.stencilAttachment.loadAction = MTLLoadActionLoad;
        p.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    M4Render *e = [d->cmd renderCommandEncoderWithDescriptor:p];
    if (!e) rt_fatal("[d3d9] Metal did not create the render encoder of the %s", label.UTF8String);
    [e setLabel:label];
    [e setDepthStencilState:gm.dss];
    [e setFrontFacingWinding:MTLWindingClockwise];
    return e;
}
// one motion draw: the draw of key k with its state (g: cull, bias, viewport), the constants of this frame kc and of
// the previous frame kp (klen bytes each; the rest of VSConsts is 0)
static void gm_draw(Device *d, M4Render *e, id<MTLRenderPipelineState> pso, const GmKey *k, uint32_t cull, uint32_t bias,
                    const MTLViewport *vp, const void *kc_src, const void *kp_src, size_t klen, uint64_t serial) {
    [e setRenderPipelineState:pso];
    [e setCullMode:cull == 2 ? MTLCullModeFront : cull == 3 ? MTLCullModeBack : MTLCullModeNone];
    [e setDepthBias:0 slopeScale:fbits(bias) clamp:0];
    [e setViewport:*vp];
    float half[2] = {(float)vp->width * 0.5f, (float)vp->height * 0.5f};
    [e setFragmentBytes:half length:sizeof half atIndex:0];
    __unsafe_unretained id<MTLBuffer> cb; uint32_t co;
    uint8_t *kc = ring_alloc(d, sizeof(VSConsts), &cb, &co);
    memcpy(kc, kc_src, klen); memset(kc + klen, 0, sizeof(VSConsts) - klen);
    [e setVertexBuffer:cb offset:co atIndex:0];
    uint8_t *kp = ring_alloc(d, sizeof(VSConsts), &cb, &co);
    memcpy(kp, kp_src, klen); memset(kp + klen, 0, sizeof(VSConsts) - klen);
    [e setVertexBuffer:cb offset:co atIndex:GM_PREV_BUF];
    for (uint32_t s = 0; s < 16; s++) if (k->streams >> s & 1) {
        VB *b = (VB *)k->vb[s];
        [e setVertexBuffer:(__bridge id<MTLBuffer>)b->st.buf offset:b->st.off + k->voff[s] atIndex:1 + s];
        b->last_use = serial;
    }
    MTLPrimitiveType mt = k->mt == 5 ? MTLPrimitiveTypeTriangleStrip : MTLPrimitiveTypeTriangle;
    if (k->indexed) {
        VB *ib = (VB *)k->ib;
        [e drawIndexedPrimitives:mt indexCount:k->n indexType:k->i32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                     indexBuffer:(__bridge id<MTLBuffer>)ib->st.buf indexBufferOffset:ib->st.off + k->first * (k->i32 ? 4u : 2u)
                   instanceCount:1 baseVertex:k->base baseInstance:0];
        ib->last_use = serial;
    } else [e drawPrimitives:mt vertexStart:k->first vertexCount:k->n instanceCount:1];
}
// the buffers of a recorded draw still have the storage they had at the draw
static int gm_same_storage(const GmKey *k, const void *const *vst, const uint32_t *vsto, const void *ist, uint32_t isto) {
    if (k->indexed && (k->ib->st.buf != ist || k->ib->st.off != isto)) return 0;
    for (uint32_t s = 0; s < 16; s++) if (k->streams >> s & 1)
        if (k->vb[s]->st.buf != vst[s] || k->vb[s]->st.off != vsto[s]) return 0;
    return 1;
}
// the draws of the foreground of frame f again, into the motion vectors (after d3d9_enh_taa_motion of the foreground)
static void gm_replay(Device *d, uint32_t f) {
    id<MTLTexture> mv = d3d9_enh_taa_motion_target(), ds = d->taa_ds;
    if (gm.frame != f || !gm.n || !mv || !ds || ds.sampleCount != 1) return;
    if (mv.width != ds.width || mv.height != ds.height) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: the motion vectors (%lux%lu) and the depth buffer of the foreground (%lux%lu) "
                 "differ in size; the foreground has the motion 0", (unsigned long)mv.width, (unsigned long)mv.height,
                 (unsigned long)ds.width, (unsigned long)ds.height);
        return;
    }
    if (!gm.prev_frame || gm.prev_frame + 1 != f) return;   // no previous frame: the foreground keeps the motion 0
    if (!gm_setup(d)) return;
    MTLPixelFormat dfmt = ds.pixelFormat;
    // the previous draw of each draw: the first unused draw of the previous frame with the same key
    uint8_t used[GM_MAX] = {0};
    int pj[GM_MAX];
    uint32_t nm = 0;
    for (uint32_t i = 0; i < gm.n; i++) {
        pj[i] = -1;
        if (!gm.cur_ok[i]) continue;
        for (uint32_t j = 0; j < gm.prev_n; j++)
            if (!used[j] && gm.prev_ok[j] && !memcmp(&gm.cur[i].key, &gm.prev[j].key, sizeof(GmKey))) { pj[i] = (int)j; used[j] = 1; nm++; break; }
        if (pj[i] < 0)
            LOG_ONCE("[d3d9] temporal anti-aliasing: a draw of the foreground has no draw with the same shader, buffers and range "
                     "in the previous frame; its pixels have the motion 0");
    }
    if (!nm) return;
    M4Render *e = gm_encoder(d, mv, ds, @"TAA foreground motion");
    uint64_t serial = cur_serial(d);
    uint32_t drawn = 0;
    for (uint32_t i = 0; i < gm.n; i++) {
        if (pj[i] < 0) continue;
        const GmDraw *g = &gm.cur[i], *q = &gm.prev[pj[i]];
        D3D9Fn *vf = gm.fns[i];
        fn_wait(d, vf);
        if (!vf->fn) continue;   // the compilation failed (logged by compile_fn)
        // the buffers still hold what the draw read: the same storage as at the draw
        if (!gm_same_storage(&g->key, g->vst, g->vsto, g->ist, g->isto)) {
            LOG_ONCE("[d3d9] temporal anti-aliasing: a buffer of a draw of the foreground changed its storage after the draw; "
                     "its pixels have the motion 0");
            continue;
        }
        id<MTLRenderPipelineState> pso = gm_pso(d, vf, &g->key.vl, mv, dfmt);
        if (!pso) continue;
        gm_draw(d, e, pso, &g->key, g->cull, g->bias, &g->vp, &g->k, &q->k, sizeof(VSConsts), serial);
        drawn++;
    }
    [e endEncoding];
    if (drawn && !gm.logged) {
        rt_log("[d3d9] temporal anti-aliasing: the foreground has the motion of its draws (%u of %u draws in the first frame)", drawn, gm.n);
        gm.logged = 1;
    }
}
// ---- temporal anti-aliasing: the motion vectors of the moving objects of the scene ----
// The game draws its velocity buffer only in the main menu (taa_vel); in the levels the motion vectors have only the
// motion of the camera (the depth reprojection of enh_apply). The depth-writing draws of the scene view whose vertex
// shader has a "LocalToWorld" (sm_record) are kept with their constants. After the motion vectors of the camera, each
// draw whose object moved since the previous frame is drawn again into the motion vectors with the scene depth buffer
// (sm_replay), as the foreground is (gm_vs_entry: its vertex shader with its constants of this frame and with those of
// the same draw in the previous frame). The object of a draw moved when its LocalToWorld has other rows 0 to 2
// (rotation and scale), or a translation that moved by another amount than the camera (cam_shift), or when the bone
// matrices of the draw changed (skinned meshes: the animation). The same draw is the draw with the same key (GmKey; in
// draw order when several are equal). A draw without such a draw in the previous frame (an object that came into
// view) has the motion of the camera.
#define SM_MAX 8192           // the recorded scene draws of a frame
#define SM_HASH 16384         // the buckets of the table of the draws of the previous frame (a power of 2)
#define SM_ARENA (32u << 20)  // the bytes of the constants of the draws of a frame
#define SM_DEAD 1024          // the released buffers and shaders of the last two frames
#define SM_REPLAY 1024        // the moving draws of a frame that are drawn again
typedef struct {
    GmKey key;                // zeroed with memset (padding included), compared with memcmp
    Shader *vs;
    const void *vst[16], *ist;   // the storage of the buffers at the draw (gm_same_storage)
    uint32_t vsto[16], isto;
    uint32_t cull, bias;      // D3DRS_CULLMODE, D3DRS_SLOPESCALEDEPTHBIAS
    MTLViewport vp;
    uint32_t koff, klen;      // the constants in the arena: VSConsts up to the registers that the shader reads
    int l2w, bones;           // the registers of "LocalToWorld" and of "BoneMatrices" (-1: none)
    uint64_t h;               // the hash of key
    int32_t next;             // the previous frame: the next draw of the same bucket (draw order), -1: none
    uint8_t used;             // the previous frame: sm_replay matched the draw to a draw of this frame
} SmDraw;
static struct {
    uint32_t frame, prev_frame;           // the frames of cur and prev (0: none)
    uint32_t n, prev_n, cap;              // the draws of cur and prev, the capacity of each array
    SmDraw *cur, *prev;
    uint8_t *ka, *pka;                    // the constants of the draws of cur and prev
    uint32_t kused, kcap, pkcap;
    int32_t head[SM_HASH];                // prev: the first draw of each bucket, -1: none
    const void *dead[SM_DEAD];            // the buffers and shaders released (sm_forget) ...
    uint32_t dead_f[SM_DEAD], ndead;      // ... in the frames dead_f (the last two frames)
    uint32_t dead_full;                   // a frame in which more than SM_DEAD were released (0: none)
    int logged;
} sm;
// vb_destroy, shader_destroy: a draw with the buffer or shader o is not drawn again and is no previous draw
static void sm_forget(const Device *d, const void *o) {
    if (!sm.frame) return;
    if (sm.ndead == SM_DEAD) { sm.dead_full = d->frame + 1; return; }
    sm.dead[sm.ndead] = o; sm.dead_f[sm.ndead++] = d->frame + 1;
}
static int sm_alive(const SmDraw *g) {
    for (uint32_t i = 0; i < sm.ndead; i++) {
        const void *o = sm.dead[i];
        if (o == g->vs || o == g->key.ib) return 0;
        for (int s = 0; s < 16; s++) if (o == g->key.vb[s]) return 0;
    }
    return 1;
}
// the first draw of frame f: the draws of the frame before it become the previous draws (when it is frame f - 1)
static void sm_roll(uint32_t f) {
    if (sm.frame && sm.frame + 1 == f) {
        SmDraw *t = sm.prev; sm.prev = sm.cur; sm.cur = t;
        uint8_t *ka = sm.pka; sm.pka = sm.ka; sm.ka = ka;
        uint32_t c = sm.pkcap; sm.pkcap = sm.kcap; sm.kcap = c;
        sm.prev_n = sm.n; sm.prev_frame = sm.frame;
    } else { sm.prev_n = 0; sm.prev_frame = 0; }
    sm.frame = f; sm.n = 0; sm.kused = 0;
    memset(sm.head, 0xff, sizeof sm.head);
    for (uint32_t j = sm.prev_n; j-- > 0;) {
        SmDraw *q = &sm.prev[j];
        uint32_t b = (uint32_t)q->h & (SM_HASH - 1);
        q->next = sm.head[b]; sm.head[b] = (int32_t)j; q->used = 0;
    }
    uint32_t k = 0;
    for (uint32_t i = 0; i < sm.ndead; i++)
        if (sm.dead_f[i] + 1 >= f) { sm.dead[k] = sm.dead[i]; sm.dead_f[k++] = sm.dead_f[i]; }
    sm.ndead = k;
    if (sm.dead_full && sm.dead_full + 1 < f) sm.dead_full = 0;
}
// a draw of frame f that passed prepare: kept when it is a depth-writing draw of the scene view (enh_note_draw) with a
// LocalToWorld that sm_replay can draw again
static void sm_record(Device *d, uint32_t pt, int indexed, uint32_t first, int32_t base, uint32_t n, int i32, uint32_t inst,
                      const UpStream *up) {
    State *S = &d->st;
    uint32_t f = d->frame + 1;
    if (!d->enh_view_draw || !rt_enh || rt_enh->aa < 1 || !enh_st.on || !enh_camvs.on || d->taa_fore_frame == f || !S->vs ||
        S->vs->enh_l2w < 0)
        return;
    if (sm.frame != f) sm_roll(f);
    const char *no = gm_cannot(d, pt, indexed, inst, up);
    if (no) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: a draw of the scene has %s; when its object moves, its pixels have only the "
                 "motion of the camera", no);
        return;
    }
    int nc = S->vs->info.max_const_f; if (nc > VS_CONST_F) nc = VS_CONST_F;
    if (S->vs->enh_l2w + 4 > nc) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: a vertex shader of the scene does not read its LocalToWorld (registers %d to %d, "
                 "it reads %d); when the object of its draws moves, their pixels have only the motion of the camera",
                 S->vs->enh_l2w, S->vs->enh_l2w + 3, nc);
        return;
    }
    if (sm.n == SM_MAX) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: the scene of a frame has more than %d draws; when the objects of the others "
                 "move, their pixels have only the motion of the camera", SM_MAX);
        return;
    }
    uint32_t klen = (uint32_t)(offsetof(VSConsts, c) + (size_t)nc * 16), kstep = (klen + 15u) & ~15u;
    if (kstep > SM_ARENA - sm.kused) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: the constants of the scene draws of a frame need more than %u MB; when the "
                 "objects of the others move, their pixels have only the motion of the camera", SM_ARENA >> 20);
        return;
    }
    if (sm.n == sm.cap) {
        uint32_t cap = sm.cap ? sm.cap * 2 : 1024;
        SmDraw *c = realloc(sm.cur, cap * sizeof *c);
        if (!c) rt_fatal("[d3d9] out of memory for the draws of the motion vectors of moving objects");
        sm.cur = c;
        SmDraw *p = realloc(sm.prev, cap * sizeof *p);
        if (!p) rt_fatal("[d3d9] out of memory for the draws of the motion vectors of moving objects");
        sm.prev = p; sm.cap = cap;
    }
    if (sm.kused + kstep > sm.kcap) {
        uint32_t cap = sm.kcap ? sm.kcap : (1u << 20);
        while (cap < sm.kused + kstep) cap *= 2;
        if (cap > SM_ARENA) cap = SM_ARENA;
        uint8_t *a = realloc(sm.ka, cap);
        if (!a) rt_fatal("[d3d9] out of memory for the constants of the motion vectors of moving objects");
        sm.ka = a; sm.kcap = cap;
    }
    SmDraw *g = &sm.cur[sm.n];
    memset(g, 0, sizeof *g);
    gm_key(d, &g->key, g->vst, g->vsto, &g->ist, &g->isto, pt, indexed, first, base, n, i32);
    g->vs = S->vs;
    g->cull = S->rs[RS_CULLMODE]; g->bias = S->rs[RS_SLOPESCALEDEPTHBIAS];
    g->vp = d->enc_vp;
    // the constants as prepare uploaded them: the header and the floats that the shader reads
    memcpy(sm.ka + sm.kused, (const uint8_t *)[(__bridge id<MTLBuffer>)d->vsc_up.buf contents] + d->vsc_up.off, klen);
    g->koff = sm.kused; g->klen = klen; sm.kused += kstep;
    g->l2w = S->vs->enh_l2w;
    g->bones = S->vs->enh_bones >= 0 && S->vs->enh_bones < nc ? S->vs->enh_bones : -1;
    g->h = rta_hash(&g->key, sizeof g->key);
    g->next = -1;
    sm.n++;
}
// the object of draw g moved since its draw q of the previous frame (s: the camera movement, cam_shift)
static int sm_moved(const SmDraw *g, const SmDraw *q, const float s[3]) {
    const float *a = (const float *)(sm.ka + g->koff + offsetof(VSConsts, c));
    const float *b = (const float *)(sm.pka + q->koff + offsetof(VSConsts, c));
    const float *la = a + g->l2w * 4, *lb = b + q->l2w * 4;   // row-major, the translation in row 3
    for (int r = 0; r < 3; r++)
        for (int c = 0; c < 3; c++)
            if (!cs_near(la[r * 4 + c], lb[r * 4 + c], 1e-5f * (1.0f + fabsf(la[r * 4 + c])))) return 1;
    for (int c = 0; c < 3; c++) {
        float t = la[12 + c] - s[c];
        if (!cs_near(t, lb[12 + c], 0.02f + 2e-6f * fabsf(t))) return 1;
    }
    if (g->bones >= 0 && memcmp(a + g->bones * 4, b + g->bones * 4, g->klen - offsetof(VSConsts, c) - (size_t)g->bones * 16)) return 1;
    return 0;
}
// the compilation of f ended (without waiting for it)
static int fn_ready(D3D9Fn *f) {
    if (!f->pending) return 1;
    if (dispatch_semaphore_wait(f->pending, DISPATCH_TIME_NOW) != 0) return 0;
    f->pending = nil;
    return 1;
}
// the moving objects of the scene of frame f again, into the motion vectors (after d3d9_enh_taa_motion of the camera in
// enh_apply, with the camera movement s)
static void sm_replay(Device *d, uint32_t f, const float s[3]) {
    id<MTLTexture> mv = d3d9_enh_taa_motion_target(), ds = d->enh_depth;
    if (sm.frame != f || !sm.n || !sm.prev_frame || sm.prev_frame + 1 != f || !mv || !ds || ds.sampleCount != 1) return;
    if (mv.width != ds.width || mv.height != ds.height) return;   // d3d9_enh_taa_motion makes mv the size of enh_depth
    if (d->taa_vel_frame && d->taa_vel_frame + 1 >= f) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: the game draws a velocity buffer (main menu); its moving objects have the motion "
                 "of the velocity buffer and are not drawn again");
        return;
    }
    if (sm.dead_full) {
        LOG_ONCE("[d3d9] temporal anti-aliasing: more than %d buffers and shaders were released in two frames; such frames "
                 "have only the motion of the camera", SM_DEAD);
        return;
    }
    if (!gm_setup(d)) return;
    uint32_t cur[SM_REPLAY], prev[SM_REPLAY], nm = 0;
    for (uint32_t i = 0; i < sm.n; i++) {
        const SmDraw *g = &sm.cur[i];
        int32_t j = sm.head[(uint32_t)g->h & (SM_HASH - 1)];
        while (j >= 0 && (sm.prev[j].used || sm.prev[j].h != g->h || memcmp(&sm.prev[j].key, &g->key, sizeof(GmKey))))
            j = sm.prev[j].next;
        if (j < 0) continue;
        SmDraw *q = &sm.prev[j];
        q->used = 1;
        if (q->klen != g->klen || !sm_moved(g, q, s)) continue;
        // the buffers and the shader of the two draws exist, and the buffers still hold what the draw read
        if (!sm_alive(g) || !sm_alive(q) || !gm_same_storage(&g->key, g->vst, g->vsto, g->ist, g->isto)) continue;
        if (nm == SM_REPLAY) {
            LOG_ONCE("[d3d9] temporal anti-aliasing: a frame has more than %d draws of moving objects; the pixels of the "
                     "others have only the motion of the camera", SM_REPLAY);
            break;
        }
        cur[nm] = i; prev[nm++] = (uint32_t)j;
    }
    if (!nm) return;
    MTLPixelFormat dfmt = ds.pixelFormat;
    M4Render *e = nil;
    uint64_t serial = 0;
    uint32_t drawn = 0;
    for (uint32_t m = 0; m < nm; m++) {
        const SmDraw *g = &sm.cur[cur[m]], *q = &sm.prev[prev[m]];
        D3D9Fn *vf = gm_vs_fn(d, g->vs, g->key.cls, g->key.present);
        if (!fn_ready(vf)) continue;   // compiling: until it ends, the draw has the motion of the camera
        if (!vf->fn) continue;         // the compilation failed (logged by compile_fn)
        id<MTLRenderPipelineState> pso = gm_pso(d, vf, &g->key.vl, mv, dfmt);
        if (!pso) continue;
        if (!e) { e = gm_encoder(d, mv, ds, @"TAA scene object motion"); serial = cur_serial(d); }
        gm_draw(d, e, pso, &g->key, g->cull, g->bias, &g->vp, sm.ka + g->koff, sm.pka + q->koff, g->klen, serial);
        drawn++;
    }
    if (e) [e endEncoding];
    if (drawn && !sm.logged) {
        rt_log("[d3d9] temporal anti-aliasing: the moving objects of the scene have the motion of their draws (%u draws in the "
               "first frame)", drawn);
        sm.logged = 1;
    }
}
// d3d9_enh_scene_target: before the draw of the replaced UberPostProcess shader. Ambient occlusion and contact
// shadows (when no copy from the scene target came first in this frame), then the temporal anti-aliasing and the bloom
// of the scene copy at sampler 0, once per frame; the draw then reads the changed scene.
static void enh_post_draw(Device *d) {
    if (!rt_enh) return;
    uint32_t f = d->frame + 1;
    // the reactive mask of MetalFX: the change of the scene target by the effects (the translucent draws after
    // taa_pre_draw), before enh_apply changes the scene target
    if (d->taa_pre_frame == f && d->taa_mask_frame != f && d->taa_pre_src) {
        d->taa_mask_frame = f;
        if (d->pend.active) begin_pass_flush_clear(d);
        ensure_cmd(d);
        end_encoders(d);
        if (d3d9_enh_taa_reactive(d->mtl, d->cmd, d->taa_pre_src)) d->taa_mask_ok = f;
    }
    enh_apply(d);
    Surf *r0 = d->rt[0];
    if (r0 && r0->swap && r0->swap == d->swap) {
        if (r0->tex->f->mtl == MTLPixelFormatRGBA16Float) d->post_frame = f;
        else LOG_ONCE("[d3d9] the back buffer (format %u) is not RGBA16Float; no HDR range after post-processing", r0->tex->fmt);
    } else LOG_ONCE("[d3d9] UberPostProcess draws into a render target that is not the back buffer; its output is SDR");
    // temporal anti-aliasing (once per frame, when the motion vectors of this frame exist), then the bloom
    int taa = rt_enh->aa >= 1 && d->taa_mv_frame == f && d->taa_last != f;
    int bloom = rt_enh->bloom > 0 && d->enh_bloom_frame != f;
    if (!taa && !bloom) return;
    Tex *t = bound_tex(d, 0);
    if (!t || t->fmt != enh_st.fmt || t->cube || t->volume || !d->swap || !d->swap->bb || t->w != d->swap->bb->w || t->h != d->swap->bb->h) {
        LOG_ONCE("[d3d9] UberPostProcess: sampler 0 is not a scene copy of the back buffer size; such frames have no bloom and no anti-aliasing");
        return;
    }
    if (d->pend.active) begin_pass_flush_clear(d);
    if (t->ms > 1) tex_resolve(d, t);
    ensure_cmd(d);
    end_encoders(d);
    id<MTLTexture> scene = t->ms > 1 ? t->resolve : t->mtl, out = scene;
    if (taa) {
        // the frame has the jitter when the previous frame had MetalFX (taa_jitter_phase); else MetalFX starts again
        int jittered = d->taa_last && d->taa_last + 1 == f;
        uint32_t phases = taa_phases(t);
        float jx = 0.0f, jy = 0.0f;
        if (jittered) d3d9_enh_taa_jitter(f, phases, (uint32_t)scene.width, t->w, &jx, &jy);
        // the motion of moving objects alone for the histories of the next frame (while taa_mv holds the motion of the
        // camera), then the motion of moving objects from the velocity buffer of the game, then the foreground (gm_replay)
        if (d->taa_vel_frame == f && d->taa_vel_ok &&
            d3d9_enh_obj_motion(d->mtl, d->cmd, d->taa_vel, d->taa_vel_ivs[0], d->taa_vel_ivs[1], f))
            LOG_ONCE("[d3d9] the histories of the scene effects use the motion of moving objects of the previous frame");
        if (d->taa_vel_frame == f && d->taa_vel_ok &&
            d3d9_enh_taa_velocity(d->mtl, d->cmd, d->taa_vel, d->taa_vel_ivs[0], d->taa_vel_ivs[1])) d->stat_vel++;
        if (d->taa_mask_ok == f) d->stat_mask++;
        if (d->taa_fore_frame == f) {
            // the depth of the foreground in the depth space of the scene camera (rt_enh.h d3d9_enh_taa_motion)
            float ka = 1.0f, kb = 0.0f;
            if (d->taa_fore_pframe == f && d->fg_cam_frame == f) {
                ka = d->fg_proj[14] / d->taa_fore_p32; kb = d->fg_proj[10] - d->taa_fore_p22 * ka;
                LOG_ONCE("[d3d9] temporal anti-aliasing: the foreground has its own projection (P22 %g, P32 %g; the scene camera "
                         "P22 %g, P32 %g); its depth is mapped to the scene camera", d->taa_fore_p22, d->taa_fore_p32,
                         d->fg_proj[10], d->fg_proj[14]);
            } else LOG_ONCE("[d3d9] temporal anti-aliasing: a frame has a foreground without a perspective camera, or no scene "
                            "camera; the depth of such a foreground is not mapped to the scene camera");
            if (d3d9_enh_taa_motion(d->mtl, d->cmd, d->taa_ds, NULL, 1, ka, kb)) gm_replay(d, f);
        }
        // the output size is the Direct3D size of the scene; its storage is smaller with upscaling
        // MTSR takes the near and far plane of the scene camera (fg_cam: the last frame that had them)
        int engine = RT_ENH_TAA_OF(rt_enh->aa);
        // rt_enh.h sharpen 0 .. 3: the sharpness of contrast-adaptive sharpening (MetalFX), or of the sharpening of MTSR
        // (0.5: the default of MTSR)
        static const float sharp_cas[4] = {0.0f, 0.3f, 0.6f, 1.0f}, sharp_mtsr[4] = {0.0f, 0.25f, 0.5f, 1.0f};
        const float *sharp = engine == RT_ENH_TAA_MTSR ? sharp_mtsr : sharp_cas;
        float sh = rt_enh->sharpen >= 0 && rt_enh->sharpen <= 3 ? sharp[rt_enh->sharpen] : 0.0f;
        id<MTLTexture> o = nil;
        float zn = d->fg_cam_frame ? d->fg_cam[1] : 0.0f, zf = d->fg_cam_frame ? d->fg_cam[2] : 0.0f;
        if (d3d9_enh_taa(d->mtl, d->cmd, scene, t->w, t->h, jx, jy, !jittered, (int)phases, sh, d->taa_mask_ok == f, engine, zn, zf, &o)) {
            d->taa_last = f;
            d->stat_taa++;
            if (!jittered) d->stat_taa_reset++;
            if (d->taa_cam_frame == f) { memcpy(d->taa_prev_m, d->taa_m, sizeof d->taa_prev_m); d->taa_prev_frame = f; }
            out = o;
            d->fg_jx = jx; d->fg_jy = jy;
            if (o != scene) { d->taa_up = o; d->taa_up_src = scene; d->taa_up_frame = f; }
        }
    }
    if (bloom) {
        d->enh_bloom_frame = f;
        d3d9_enh_bloom(d->mtl, d->cmd, out, rt_enh->bloom, 1);
    }
    t->last_use = cur_serial(d);
}
// MetalFX frame generation: a copy of the back buffer before the UI draws of the frame (the scene)
static void fg_copy(Device *d, Tex *bt) {
    uint32_t f = d->frame + 1;
    d->fg_copy_frame = f;
    if (d->pend.active) begin_pass_flush_clear(d);
    if (bt->ms > 1) tex_resolve(d, bt);
    id<MTLTexture> src = bt->ms > 1 ? bt->resolve : bt->mtl;
    int i = d->fg_scene_frame[0] + 1 == f ? 1 : 0;   // keep the copy of the previous frame
    id<MTLTexture> t = d->fg_scene[i];
    if (!t || t.width != src.width || t.height != src.height || t.pixelFormat != src.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat width:src.width
                                                                                      height:src.height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        t = [d->mtl newTextureWithDescriptor:td];
        if (!t) rt_fatal("[d3d9] out of GPU memory for the scene copy of frame generation (%lux%lu)",
                         (unsigned long)src.width, (unsigned long)src.height);
        d->fg_scene[i] = t;
    }
    [get_blit(d) copyFromTexture:src toTexture:t];
    d->fg_scene_frame[i] = f; d->fg_cur = i;
    bt->last_use = cur_serial(d);
}
// before a draw: the first draw into the back buffer after the post-processing draw is the first UI draw
static void fg_note(Device *d) {
    uint32_t f = d->frame + 1;
    if (!rt_enh || rt_enh->fg != 1 || rt_enh->aa < 1 || d->post_frame != f || d->fg_copy_frame == f) return;
    Surf *r0 = d->rt[0];
    if (!r0 || !r0->swap || r0->swap != d->swap || (d->st.ps && d->st.ps->enh_post)) return;
    fg_copy(d, r0->tex);
}
// at Present: the generated frame between the previous frame and this frame (img: this frame with its UI), or nil.
// *half: the minimum time that the generated frame stays on the screen before this frame replaces it. The display shows
// a frame for whole refresh intervals, and a present waits for the next refresh: half the smoothed frame time rounded
// up would make the two presents of a frame take longer than the frame, so that the presents queue up and the game
// waits for drawables. Thus *half is half the frame time rounded down to whole refresh intervals (at least one), less
// half an interval so that the present takes the first refresh at that time.
static id<MTLTexture> fg_frame(Device *d, Tex *bt, id<MTLTexture> img, double *half) {
    uint32_t f = d->frame + 1;
    uint64_t t = now_ns();
    double ft = d->fg_last_ns ? (double)(t - d->fg_last_ns) / 1e9 : 0.0;
    d->fg_last_ns = t;
    if (!rt_enh || rt_enh->fg != 1 || rt_enh->aa < 1 || !enh_st.on) return nil;
    // MetalFX ran in this frame (its motion vectors and depth are of this frame), with a scene camera
    if (d->taa_last != f || d->fg_cam_frame != f || img.pixelFormat != MTLPixelFormatRGBA16Float) return nil;
    if (d->fg_copy_frame != f) fg_copy(d, bt);   // no UI draw in this frame: the back buffer is the scene
    // a frame time above 100 ms (a loading screen, a hitch) starts the smoothed frame time again
    if (ft <= 0.0 || ft > 0.1) { d->fg_interval = 0.0; d->fg_n = 0; return nil; }
    d->fg_interval = d->fg_interval > 0.0 ? d->fg_interval * 0.9 + ft * 0.1 : ft;
    int c = d->fg_cur, pv = 1 - c;
    if (!d->fg_scene[pv] || d->fg_scene_frame[pv] + 1 != f) return nil;   // no copy of the previous frame
    EnhFG k = {d->fg_jx, d->fg_jy, (float)d->fg_interval, d->fg_cam[0], d->fg_cam[1], d->fg_cam[2], d->fg_cam[3], {0}, {0},
               d->fg_enc_frame + 1 != f};
    memcpy(k.view, d->fg_view, sizeof k.view);
    memcpy(k.proj, d->fg_proj, sizeof k.proj);
    ensure_cmd(d);
    end_encoders(d);
    id<MTLTexture> out = nil;
    if (!d3d9_enh_fg(d->mtl, d->cmd, d->fg_scene[c], d->fg_scene[pv], img, &k, &out)) return nil;
    d->fg_enc_frame = f;
    d->stat_fg++;
    if (d->fg_refresh <= 0.0) {
        d->fg_refresh = 1.0 / rt_display_refresh_hz();   // cocoa_refresh_hz: above 0
        rt_log("[d3d9] frame generation: display refresh %.1f Hz", 1.0 / d->fg_refresh);
    }
    // n: the refresh intervals of the generated frame on the screen. Half the frame time rounds up to the next whole
    // interval when it is less than 0.25 interval below it: a frame of 32.4 ms on 120 Hz (x = 1.94) shows each of its
    // two images for 2 intervals; rounded down, the generated image showed for 1 interval and the real image for 3, an
    // uneven motion at the same frame rate. Hysteresis: n goes down only when x is 0.35 interval below n, so that a
    // frame time near a limit does not change n from frame to frame.
    double x = d->fg_interval * 0.5 / d->fg_refresh;
    int n = d->fg_n;
    if (n < 1 || x + 0.25 >= (double)n + 1.0 || x + 0.35 < (double)n) n = (int)floor(x + 0.25);
    if (n < 1) n = 1;
    d->fg_n = n;
    *half = ((double)n - 0.5) * d->fg_refresh;
    return out;
}
// MetalFX reactive mask: before the first translucent draw of the scene view in a frame (after its depth-writing
// draws), a copy of the scene target. A draw of another view (the planar reflection: a viewport that does not cover the
// depth buffer) does not start it. The height fog draw does not start it: the fog is a smooth pass over the whole
// scene, not an effect, so the copy comes after it and the mask holds only the effects (fire, smoke, sparks).
// d3d9_enh_scene_target: the draw starts the height fog and the translucent draws of the scene view. Unreal Engine 3
// draws the opaque scene, then its light passes, then the height fog and the translucent objects (fire, smoke,
// sparks). The draw is the height fog draw, or a draw after a light pass of this frame with blending and no depth
// write, into the scene target with a depth buffer, that is not a light pass (the decals of the opaque scene
// come before the light passes). The scene passes (enh_apply) run before it, so that the fog and the translucent
// objects are not changed by them. A frame with no such draw keeps the end of the scene as the point of the passes.
static int enh_is_translucent(Device *d) {
    State *S = &d->st; Surf *r0 = d->rt[0];
    uint32_t f = d->frame + 1;
    if (!rt_enh || !enh_st.on || d->enh_scene != f || !r0 || !d->ds || !S->ps || !enh_is_scene_target(d, r0)) return 0;
    if (!S->rs[RS_ALPHABLENDENABLE] || S->rs[RS_ZWRITEENABLE]) return 0;
    return S->ps->enh_fog || (d->enh_lit_frame == f && !S->ps->enh_light);
}
static void taa_pre_draw(Device *d) {
    State *S = &d->st; Surf *r0 = d->rt[0];
    uint32_t f = d->frame + 1;
    if (!rt_enh || rt_enh->aa < 1 || d->taa_pre_frame == f || d->enh_scene != f || !r0 || !d->ds || !d->taa_ds) return;
    if (d->ds->tex->mtl != d->taa_ds || !enh_is_translucent(d)) return;
    if (S->vp[0] || S->vp[1] || S->vp[2] != d->ds->w || S->vp[3] != d->ds->h) return;
    if (S->ps->enh_fog) return;   // the height fog: the next translucent draw of this frame takes the copy
    d->taa_pre_frame = f;
    d->taa_pre_src = nil;
    if (!d3d9_enh_taa_reactive_available(d->mtl)) return;
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_encoders(d);
    if (d3d9_enh_taa_reactive_pre(d->mtl, d->cmd, r0->tex->mtl)) d->taa_pre_src = r0->tex->mtl;
}
// indexed: idx/ioff/i32 the index source (CPU pointer for fans), first = start index; else first = start vertex
static uint32_t draw(Device *d, uint32_t pt, uint32_t prims, int indexed, uint32_t first, int32_t base,
                     __unsafe_unretained id<MTLBuffer> ibuf, uint32_t ioff, int i32, const uint8_t *icpu, const UpStream *up) {
    MTLPrimitiveType mt; uint32_t n;
    if (!prim_count(pt, prims, &mt, &n)) return D3DERR_INVALIDCALL;
    if (!prims) return D3D_OK;
    if (prims > 0x555555u) return D3DERR_INVALIDCALL;
    uint32_t inst = 1;
    tm_note(d);
    if (enh_st.on && d->st.ps && d->st.ps->enh_post) enh_post_draw(d);
    else if (enh_st.on) {
        // the scene passes before the fog and the translucent draws; the reactive mask copy (taa_pre_draw) after them
        if (d->enh_done != d->frame + 1 && d->ds && d->enh_depth && d->ds->tex->mtl == d->enh_depth && enh_is_translucent(d)) {
            if (d->st.ps->enh_fog) LOG_ONCE("[d3d9] the scene passes run before the height fog draw (first in frame %u)", d->frame + 1);
            else LOG_ONCE("[d3d9] the scene passes run before the first translucent draw (first in frame %u)", d->frame + 1);
            enh_apply(d);
        }
        taa_pre_draw(d); fg_note(d);
    }
    if (!prepare(d, pt == 1, up, &inst, indexed)) { d->stat_skipped++; return D3D_OK; }
    d->stat_draws++;
    enh_note_draw(d);
    gm_record(d, pt, indexed, first, base, n, i32, inst, up);
    sm_record(d, pt, indexed, first, base, n, i32, inst, up);
    if (!up) rta_capture(d, pt, prims, indexed, first, base, i32, icpu, inst);
    M4Render *e = d->enc;
    if (pt == 6) {
        // triangle fan -> triangle list: (0, i + 1, i + 2)
        __unsafe_unretained id<MTLBuffer> fb; uint32_t fo;
        uint32_t *ix = ring_alloc(d, prims * 12, &fb, &fo);
        for (uint32_t i = 0; i < prims; i++) {
            if (indexed) {
                uint32_t a, b, c;
                if (i32) { const uint32_t *s = (const uint32_t *)icpu + first; a = s[0]; b = s[i + 1]; c = s[i + 2]; }
                else { const uint16_t *s = (const uint16_t *)icpu + first; a = s[0]; b = s[i + 1]; c = s[i + 2]; }
                ix[i * 3] = a; ix[i * 3 + 1] = b; ix[i * 3 + 2] = c;
            } else { ix[i * 3] = first; ix[i * 3 + 1] = first + i + 1; ix[i * 3 + 2] = first + i + 2; }
        }
        [e drawIndexedPrimitives:mt indexCount:prims * 3 indexType:MTLIndexTypeUInt32 indexBuffer:fb indexBufferOffset:fo
                   instanceCount:inst baseVertex:indexed ? base : 0 baseInstance:0];
        return D3D_OK;
    }
    if (indexed)
        [e drawIndexedPrimitives:mt indexCount:n indexType:i32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16 indexBuffer:ibuf
               indexBufferOffset:ioff + first * (i32 ? 4u : 2u) instanceCount:inst baseVertex:base baseInstance:0];
    else [e drawPrimitives:mt vertexStart:first vertexCount:n instanceCount:1];
    return D3D_OK;
}

// ---------------- copies, fills and presentation ----------------
// a render pass of its own on one color target (the current pass ends; the next draw starts a new one)
static M4Render *util_pass(Device *d, id<MTLTexture> tex, NSUInteger level, NSUInteger slice, int clear,
                                             MTLClearColor cc) {
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_encoders(d);
    MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
    p.colorAttachments[0].texture = tex;
    p.colorAttachments[0].level = level;
    p.colorAttachments[0].slice = slice;
    p.colorAttachments[0].loadAction = clear ? MTLLoadActionClear : MTLLoadActionLoad;
    p.colorAttachments[0].clearColor = cc;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    M4Render *e = [d->cmd renderCommandEncoderWithDescriptor:p];
    if (!e) rt_fatal("[d3d9] Metal did not create a render encoder for a copy");
    return e;
}
// draw `src` (rectangle sr of a sw x sh image) into rectangle dr of a dw x dh target
static void util_quad(Device *d, M4Render *e, char tag, int blend, MTLPixelFormat dfmt, id<MTLTexture> src,
                      id<MTLSamplerState> smp, const int32_t *sr, uint32_t sw, uint32_t sh, const int32_t *dr, uint32_t dw, uint32_t dh,
                      __unsafe_unretained id<MTLBuffer> fbuf, uint32_t foff, const uint32_t *fbytes) {
    UtilKey k; memset(&k, 0, sizeof k);
    k.tag = tag; k.mask = 1; k.blend = (uint8_t)blend; k.samples = 1; k.fmt[0] = (uint16_t)dfmt;
    [e setRenderPipelineState:util_pso(d, &k)];
    [e setViewport:(MTLViewport){0, 0, dw, dh, 0, 1}];
    float r[12] = {2.0f * dr[0] / dw - 1.0f, 1.0f - 2.0f * dr[1] / dh, 2.0f * dr[2] / dw - 1.0f, 1.0f - 2.0f * dr[3] / dh,
                   (float)sr[0] / sw, (float)sr[1] / sh, (float)sr[2] / sw, (float)sr[3] / sh, 0, 0, 0, 0};
    [e setVertexBytes:r length:sizeof r atIndex:0];
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentSamplerState:smp atIndex:0];
    if (fbuf) { [e setFragmentBuffer:fbuf offset:foff atIndex:0]; [e setFragmentBytes:fbytes length:4 atIndex:1]; }
    [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
static Surf *surf_of(uint32_t g) {
    static ComClass *const cls[] = {&c_surface};
    return (Surf *)obj_of(g, cls, 1);
}
// a RECT from guest memory clipped to w x h; 0 if empty or outside
static int read_rect(uint32_t p, uint32_t w, uint32_t h, int32_t *r) {
    if (!p) { r[0] = 0; r[1] = 0; r[2] = (int32_t)w; r[3] = (int32_t)h; return 1; }
    memcpy(r, G2H(p), 16);
    return r[0] >= 0 && r[1] >= 0 && r[2] <= (int32_t)w && r[3] <= (int32_t)h && r[0] < r[2] && r[1] < r[3];
}
static uint32_t stretch_rect(Device *d, Surf *s, uint32_t srp, Surf *t, uint32_t drp, uint32_t filter) {
    Tex *st = s->tex, *dt = t->tex;
    if (st->pool != POOL_DEFAULT || dt->pool != POOL_DEFAULT || !st->mtl || !dt->mtl) return D3DERR_INVALIDCALL;
    int32_t sr[4], dr[4];
    if (!read_rect(srp, s->w, s->h, sr) || !read_rect(drp, t->w, t->h, dr)) return D3DERR_INVALIDCALL;
    if (st->f->kind || dt->f->kind) {
        // depth-stencil: whole surfaces of the same size and format
        if (st->fmt != dt->fmt || s->w != t->w || s->h != t->h || srp || drp || st->ms != dt->ms) return D3DERR_INVALIDCALL;
        [get_blit(d) copyFromTexture:st->mtl toTexture:dt->mtl];
        st->last_use = dt->last_use = dt->last_write = cur_serial(d);
        return D3D_OK;
    }
    if (!(dt->mtl.usage & MTLTextureUsageRenderTarget) || (dt->ms > 1 && st->ms <= 1)) return D3DERR_INVALIDCALL;
    if (st->ms > 1) tex_resolve(d, st);
    id<MTLTexture> src = st->ms > 1 ? st->resolve : st->mtl;
    int same = sr[2] - sr[0] == dr[2] - dr[0] && sr[3] - sr[1] == dr[3] - dr[1];
    if (same && st->f->mtl == dt->f->mtl && !tex_alt(st) && !tex_alt(dt) && dt->ms <= 1 && src != dt->mtl) {
        [get_blit(d) copyFromTexture:src sourceSlice:st->cube ? s->face : 0 sourceLevel:s->level
                        sourceOrigin:MTLOriginMake((NSUInteger)sr[0], (NSUInteger)sr[1], 0)
                          sourceSize:MTLSizeMake((NSUInteger)(sr[2] - sr[0]), (NSUInteger)(sr[3] - sr[1]), 1)
                           toTexture:dt->mtl destinationSlice:dt->cube ? t->face : 0 destinationLevel:t->level
                   destinationOrigin:MTLOriginMake((NSUInteger)dr[0], (NSUInteger)dr[1], 0)];
    } else {
        if (dt->ms > 1) { LOG_ONCE("[d3d9] StretchRect into a multisampled surface is not supported"); return D3DERR_INVALIDCALL; }
        if (src == dt->mtl && s->level == t->level && s->face == t->face) {
            LOG_ONCE("[d3d9] StretchRect within one surface is not supported");
            return D3DERR_INVALIDCALL;
        }
        // the source as a single-level view, so the copy reads the source level
        id<MTLTexture> sv = [tex_view(st, 0) newTextureViewWithPixelFormat:tex_view(st, 0).pixelFormat
                                                               textureType:MTLTextureType2D
                                                                    levels:NSMakeRange(s->level, 1)
                                                                    slices:NSMakeRange(st->cube ? s->face : 0, 1)];
        M4Render *e = util_pass(d, dt->mtl, t->level, dt->cube ? t->face : 0, 0, MTLClearColorMake(0, 0, 0, 0));
        int32_t drs[4] = {(int32_t)st_c(dt, dr[0]), (int32_t)st_c(dt, dr[1]), (int32_t)st_c(dt, dr[2]), (int32_t)st_c(dt, dr[3])};   // storage pixels
        util_quad(d, e, dt->f->alpha ? 'K' : 'O', 0, dt->f->mtl, sv, filter == 1 ? d->samp_pt : d->samp_lin,
                  sr, s->w, s->h, drs, (uint32_t)st_c(dt, t->w), (uint32_t)st_c(dt, t->h), nil, 0, NULL);
        [e endEncoding];
    }
    st->last_use = dt->last_use = dt->last_write = cur_serial(d);
    dt->init[t->face * dt->levels + t->level] = 1;
    if (dt->usage & USAGE_AUTOGENMIPMAP) dt->mips_dirty = 1;
    return D3D_OK;
}
static uint32_t color_fill(Device *d, Surf *s, uint32_t rp, uint32_t color) {
    Tex *t = s->tex;
    if (t->pool != POOL_DEFAULT || !t->mtl || t->f->kind || t->ms > 1 || !(t->mtl.usage & MTLTextureUsageRenderTarget)) return D3DERR_INVALIDCALL;
    int32_t r[4];
    if (!read_rect(rp, s->w, s->h, r)) return D3DERR_INVALIDCALL;
    float c[4]; color4(color, c);
    if (!t->f->alpha) c[3] = 1.0f;
    int full = r[0] == 0 && r[1] == 0 && r[2] == (int32_t)s->w && r[3] == (int32_t)s->h;
    M4Render *e = util_pass(d, t->mtl, s->level, t->cube ? s->face : 0, full, MTLClearColorMake(c[0], c[1], c[2], c[3]));
    if (!full) {
        UtilKey k; memset(&k, 0, sizeof k);
        k.tag = 'C'; k.mask = 1; k.samples = 1; k.fmt[0] = (uint16_t)t->f->mtl;
        [e setRenderPipelineState:util_pso(d, &k)];
        // the storage can have another size than the Direct3D size (Tex.sn / sd)
        NSUInteger sw = (NSUInteger)st_c(t, s->w), sh = (NSUInteger)st_c(t, s->h);
        NSUInteger q0 = (NSUInteger)st_c(t, r[0]), q1 = (NSUInteger)st_c(t, r[1]), q2 = (NSUInteger)st_c(t, r[2]), q3 = (NSUInteger)st_c(t, r[3]);
        if (q2 <= q0 || q3 <= q1) { [e endEncoding]; return D3D_OK; }   // smaller than one storage pixel
        [e setViewport:(MTLViewport){0, 0, (double)sw, (double)sh, 0, 1}];
        [e setScissorRect:(MTLScissorRect){q0, q1, q2 - q0, q3 - q1}];
        float q[12] = {-1, 1, 1, -1, 0, 0, 1, 1, 0, 0, 0, 0}, cols[4][4];
        for (int i = 0; i < 4; i++) memcpy(cols[i], c, 16);
        [e setVertexBytes:q length:sizeof q atIndex:0];
        [e setFragmentBytes:cols length:sizeof cols atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    }
    [e endEncoding];
    t->last_use = t->last_write = d->serial;
    t->init[s->face * t->levels + s->level] = 1;
    if (t->usage & USAGE_AUTOGENMIPMAP) t->mips_dirty = 1;
    return D3D_OK;
}
// SYSTEMMEM surface -> DEFAULT surface
static uint32_t update_surface(Device *d, Surf *s, uint32_t srp, Surf *t, uint32_t dpp) {
    Tex *st = s->tex, *dt = t->tex;
    if (!st->sys || dt->sys || !dt->mtl || st->fmt != dt->fmt || dt->ms > 1 || dt->f->kind) return D3DERR_INVALIDCALL;
    int32_t sr[4];
    if (!read_rect(srp, s->w, s->h, sr)) return D3DERR_INVALIDCALL;
    int32_t dx = 0, dy = 0;
    if (dpp) { memcpy(&dx, G2H(dpp), 4); memcpy(&dy, G2H(dpp + 4), 4); }
    uint32_t w = (uint32_t)(sr[2] - sr[0]), h = (uint32_t)(sr[3] - sr[1]);
    if (dx < 0 || dy < 0 || (uint64_t)dx + w > t->w || (uint64_t)dy + h > t->h) return D3DERR_INVALIDCALL;
    const Fmt *f = st->f;
    if (f->block && ((sr[0] | sr[1] | dx | dy) & 3)) return D3DERR_INVALIDCALL;
    uint32_t pitch = fmt_pitch(f, s->w);
    uint32_t xb = f->block ? (uint32_t)sr[0] / 4 * f->bpp : (uint32_t)sr[0] * f->bpp, yb = f->block ? (uint32_t)sr[1] / 4 : (uint32_t)sr[1];
    const uint8_t *src = (const uint8_t *)G2H(st->sys[s->face * st->levels + s->level]) + (size_t)yb * pitch + xb;
    // block formats: a partial block at the right or bottom edge of the level is a whole block in the copy
    uint32_t cw = w, ch = h;
    if (f->block) { if ((uint32_t)dx + cw > t->w) cw = t->w - (uint32_t)dx; if ((uint32_t)dy + ch > t->h) ch = t->h - (uint32_t)dy; }
    tex_upload(d, dt, t->face, t->level, (uint32_t)dx, (uint32_t)dy, 0, cw, ch, 1, src, pitch, 0);
    dt->init[t->face * dt->levels + t->level] = 1;
    if ((dt->usage & USAGE_AUTOGENMIPMAP) && t->level == 0) dt->mips_dirty = 1;
    return D3D_OK;
}
// SYSTEMMEM texture -> DEFAULT texture, every level the destination has (matched by size)
static uint32_t update_texture(Device *d, Tex *s, Tex *t) {
    if (!s->sys || t->sys || !t->mtl || s->fmt != t->fmt || s->cube != t->cube || s->volume != t->volume) return D3DERR_INVALIDCALL;
    uint32_t base = 0;
    while (base < s->levels && (mip(s->w, base) != t->w || mip(s->h, base) != t->h || mip(s->d, base) != t->d)) base++;
    if (base == s->levels) return D3DERR_INVALIDCALL;
    uint32_t n = t->levels;
    if (s->levels - base < n) {
        if (!(t->usage & USAGE_AUTOGENMIPMAP)) return D3DERR_INVALIDCALL;
        n = 1;
    }
    for (uint32_t fa = 0; fa < t->faces; fa++) for (uint32_t l = 0; l < n; l++) {
        uint32_t w = mip(t->w, l), h = mip(t->h, l), dd = mip(t->d, l);
        const Fmt *f = s->f;
        uint32_t pitch = fmt_pitch(f, w), slice = pitch * fmt_rows(f, h);
        tex_upload(d, t, fa, l, 0, 0, 0, w, h, dd, G2H(s->sys[fa * s->levels + base + l]), pitch, slice);
        t->init[fa * t->levels + l] = 1;
    }
    if (t->usage & USAGE_AUTOGENMIPMAP) t->mips_dirty = 1;
    return D3D_OK;
}
// DEFAULT render target -> SYSTEMMEM surface of the same size and format
static uint32_t get_rt_data(Device *d, Surf *s, Surf *t) {
    Tex *st = s->tex, *dt = t->tex;
    if (!st->mtl || !dt->sys || st->fmt != dt->fmt || s->w != t->w || s->h != t->h || st->f->kind) return D3DERR_INVALIDCALL;
    uint32_t pitch = fmt_pitch(st->f, s->w);
    if (!st->init[s->face * st->levels + s->level] && !(st->mtl.usage & MTLTextureUsageRenderTarget)) {
        memset(G2H(dt->sys[t->face * dt->levels + t->level]), 0, (size_t)pitch * fmt_rows(st->f, s->h));
        return D3D_OK;
    }
    tex_read(d, st, s->face, s->level, 0, 0, 0, s->w, s->h, 1, G2H(dt->sys[t->face * dt->levels + t->level]), pitch, 0);
    return D3D_OK;
}

// ---- swap chains ----
// MetalFX upscaling: after a change of rt_enh.h aa between the native size and the upscaling sizes, new storage for the
// render targets and depth buffers of the back buffer size, at the end of a frame (no render pass is open). Their
// content is not kept: the game draws them again in each frame. The new storage starts cleared (color 0, alpha 1
// for formats without alpha; depth 1, stencil 0). MetalFX starts again at the new input size.
static void up_apply(Device *d) {
    if (!rt_enh || !d->up_list) return;
    int want = rt_enh->aa >= 2 && rt_enh->aa < RT_ENH_AA_MODES ? rt_enh->aa : 1;
    uint32_t sn, sd, osn, osd;
    up_scale(want, &sn, &sd);
    up_scale(d->up_mode, &osn, &osd);
    d->up_mode = want;
    if (sn == osn && sd == osd) return;
    if (d->pend.active) begin_pass_flush_clear(d);
    ensure_cmd(d);
    end_encoders(d);
    unsigned n = 0;
    for (Tex *t = d->up_list; t; t = t->up_next) {
        id<MTLTexture> old = t->mtl;
        t->sn = sn; t->sd = sd;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:old.pixelFormat
                                                                                      width:(NSUInteger)st_c(t, t->w)
                                                                                     height:(NSUInteger)st_c(t, t->h) mipmapped:NO];
        td.usage = old.usage; td.storageMode = old.storageMode;
        id<MTLTexture> x = [d->mtl newTextureWithDescriptor:td];
        if (!x) rt_fatal("[d3d9] out of GPU memory for a %ux%u render target stored at %lux%lu (MetalFX upscaling)",
                         t->w, t->h, (unsigned long)td.width, (unsigned long)td.height);
        t->mtl = x; t->view = nil; t->srgb = nil; t->rtsrgb = nil;
        MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
        if (t->f->kind) {
            p.depthAttachment.texture = x;
            p.depthAttachment.loadAction = MTLLoadActionClear; p.depthAttachment.clearDepth = 1.0;
            p.depthAttachment.storeAction = MTLStoreActionStore;
            if (t->f->kind == 2) {
                p.stencilAttachment.texture = x;
                p.stencilAttachment.loadAction = MTLLoadActionClear; p.stencilAttachment.clearStencil = 0;
                p.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        } else {
            p.colorAttachments[0].texture = x;
            p.colorAttachments[0].loadAction = MTLLoadActionClear;
            p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, t->f->alpha ? 0 : 1);
            p.colorAttachments[0].storeAction = MTLStoreActionStore;
        }
        M4Render *e = [d->cmd renderCommandEncoderWithDescriptor:p];
        if (!e) rt_fatal("[d3d9] Metal did not create the clear encoder of a render target (MetalFX upscaling)");
        e.label = @"new storage (MetalFX upscaling)";
        [e endEncoding];
        t->last_use = t->last_write = cur_serial(d);
        n++;
    }
    // the per-frame references to the old storage
    d->enh_color = d->enh_depth = nil; d->taa_ds = nil; d->taa_vel = nil; d->taa_pre_src = nil; d->taa_up_src = nil; d->taa_up = nil;
    d->rfl_z = d->rfl_w = d->rfl_g = nil; d->rfl_dirty = 0;
    d->taa_last = 0;
    rt_log("[d3d9] MetalFX: %u render targets and depth buffers of the back buffer size now stored at %u/%u of the size",
           n, sn, sd);
}
static void swap_destroy(Obj *o) {
    Swap *sw = (Swap *)o;
    if (sw->bb) { sw->bb->swap = NULL; priv_unref(&sw->bb->o); }
    sw->layer = nil; sw->front = nil;
    free(sw);
}
// the back buffer of presentation parameters `pp` (already validated)
static uint32_t swap_make_bb(Device *d, Swap *sw) {
    uint32_t err;
    d->making_bb = 1;   // tex_new: the storage of a back buffer (d3d9_enh_scene_target)
    Surf *bb = surf_new(d, sw->pp[0], sw->pp[1], sw->pp[2], USAGE_RENDERTARGET, POOL_DEFAULT, sw->pp[4] == 1 ? d->caps_ms_counts[sw->pp[5]] : sw->pp[4],
                        sw->pp[5], (sw->pp[11] & 1) != 0, &err);
    d->making_bb = 0;
    if (!bb) return err;
    bb->o.com.refs = 0; bb->o.priv = 1;   // owned by the swap chain
    bb->swap = sw;
    if (sw->bb) { sw->bb->swap = NULL; priv_unref(&sw->bb->o); }
    sw->bb = bb;
    sw->front = nil;
    return D3D_OK;
}
static uint32_t gamma_identity(const uint16_t *r) {
    for (int i = 0; i < 256; i++) for (int c = 0; c < 3; c++) if (r[c * 256 + i] != (uint16_t)(i * 257)) return 0;
    return 1;
}
static void gamma_reset(Swap *sw) { for (int i = 0; i < 256; i++) for (int c = 0; c < 3; c++) sw->ramp[c * 256 + i] = (uint16_t)(i * 257); }

// The constants of present_enh_fs. GT7 tone mapping: a port of the reference implementation gt7_tone_mapping.cpp
// v1.0 of Polyphony Digital ("Driving Toward Reality: Physically Based Tone Mapping and Perceptual Fidelity in Gran
// Turismo 7", SIGGRAPH 2025 course "Physically Based Shading in Theory and Practice"):
//
//   MIT License
//
//   Copyright (c) 2025 Polyphony Digital Inc.
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
//   documentation files (the "Software"), to deal in the Software without restriction, including without
//   limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the
//   Software, and to permit persons to whom the Software is furnished to do so, subject to the following
//   conditions:
//
//   The above copyright notice and this permission notice shall be included in all copies or substantial
//   portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
//   TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
//   THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
//   CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
//   DEALINGS IN THE SOFTWARE.
//
// The curve parameters are those of the reference (alpha 0.25, mid point 0.538, linear section 0.444, blend ratio
// 0.6, chroma fade 0.98 .. 1.16). The toe strength is a parameter: the reference value 1.280 for the HDR scene of the
// replaced post-processing shader (d3d9_enh_scene_target, post_consts); 1.06 for the presented image of a game whose
// image is display-referred SDR: with the reference toe the curve made its shadows much darker (sRGB 0.20 became 0.13,
// sRGB 0.05 became 0.01).
// With 1.06 and the expansion knee at 0.25, SDR output maps sRGB 0.05, 0.20, 0.40, 0.60, 0.70, 0.80 and 0.90 to
// 0.04, 0.18, 0.39, 0.60, 0.75, 0.90 and 1.00. The units are EDR units (1.0 = SDR white, which follows
// the display brightness). SDR output has paper white and the target 1.0. HDR output has the paper white and the
// peak of the calibration in nits, converted to EDR units: SDR white is taken as
// 100 nits x the potential EDR headroom / the current EDR headroom (rt_enh.h, RT_ENH_HDR_PEAK_NITS and
// RT_ENH_HDR_PAPER_NITS).
typedef struct { uint32_t mode; float paper, target, target_i, kA, kB, kC, mid, lin, toe, blend, fade0, fade1, rel, w, h; } PresentTM;
static float pq_enc(float n) {
    float ym = powf(n > 0 ? n / 10000.0f : 0.0f, 0.1593017578125f);
    return powf((0.8359375f + 18.8515625f * ym) / (1.0f + 18.6875f * ym), 78.84375f);
}
static void present_tm_consts(PresentTM *k, uint32_t mode, float paper, float peak, uint32_t w, uint32_t h, float toe) {
    memset(k, 0, sizeof *k);
    k->mode = mode;
    k->paper = paper;
    k->target = peak;
    k->rel = peak > paper ? peak / paper : 1.0f;
    k->w = (float)w; k->h = (float)h;
    const float alpha = 0.25f, mid = 0.538f, lin = 0.444f;
    float kk = (lin - 1.0f) / (alpha - 1.0f);
    k->kA = k->target * lin + k->target * kk;
    k->kB = -k->target * kk * expf(lin / kk);
    k->kC = -1.0f / (kk * k->target);
    k->mid = mid; k->lin = lin; k->toe = toe;
    k->blend = 0.6f; k->fade0 = 0.98f; k->fade1 = 1.16f;
    // ICtCp intensity of a gray of the target luminance (the LMS rows of the reference sum to 1)
    float p = pq_enc(k->target * 100.0f);
    k->target_i = (2048.0f * p + 2048.0f * p) / 4096.0f;
}

// paper white and the peak in EDR units for HDR output (rt_enh.h); the log shows each change
static void tm_calib(Device *d, int tonemap, float *paper, float *peak, float *white_nits) {
    static const int peaks[RT_ENH_HDR_PEAKS] = RT_ENH_HDR_PEAK_NITS, papers[RT_ENH_HDR_PAPERS] = RT_ENH_HDR_PAPER_NITS;
    if (rt_enh->hdr_peak < 0 || rt_enh->hdr_peak >= RT_ENH_HDR_PEAKS || rt_enh->hdr_paper < 0 || rt_enh->hdr_paper >= RT_ENH_HDR_PAPERS)
        rt_fatal("[d3d9] HDR calibration out of range: peak %d, paper white %d", rt_enh->hdr_peak, rt_enh->hdr_paper);
    float headroom = rt_cocoa_edr_headroom(), potential = rt_cocoa_edr_potential();
    if (!(headroom >= 1.0f) || !(potential >= headroom))
        rt_fatal("[d3d9] HDR output: the screen gave the EDR headroom %.3f and the potential EDR headroom %.3f", headroom, potential);
    float white = 100.0f * potential / headroom;  // the nits of SDR white (rt_enh.h)
    *white_nits = white;
    *paper = (float)papers[rt_enh->hdr_paper] / white;
    *peak = peaks[rt_enh->hdr_peak] ? (float)peaks[rt_enh->hdr_peak] / white : headroom;   // 0: automatic (rt_enh.h)
    if (headroom != d->tm_logged.headroom || potential != d->tm_logged.potential ||
        peaks[rt_enh->hdr_peak] != d->tm_logged.peak || papers[rt_enh->hdr_paper] != d->tm_logged.paper) {
        rt_log("[d3d9] HDR output: peak %s%d nits (%.2f x SDR white), paper white %d nits (%.2f x SDR white)%s; the screen: EDR "
               "headroom %.2f of %.2f, SDR white approximately %.0f nits, peak approximately %.0f nits",
               peaks[rt_enh->hdr_peak] ? "" : "automatic, ",
               peaks[rt_enh->hdr_peak] ? peaks[rt_enh->hdr_peak] : (int)lroundf(white * headroom), *peak,
               papers[rt_enh->hdr_paper], *paper, tonemap ? ", GT7 tone mapping" : "",
               headroom, potential, white, white * headroom);
        d->tm_logged.headroom = headroom; d->tm_logged.potential = potential;
        d->tm_logged.peak = peaks[rt_enh->hdr_peak]; d->tm_logged.paper = papers[rt_enh->hdr_paper];
    }
}
// the tone constants of the post-processing shaders of post_msl in c216 .. c219 (c220 .. c223: the same curve with the
// target at paper white, for the shaders of Singularity): GT7 tone mapping (mode 1)
// and HDR output (mode 8) when the shader draws into an RGBA16Float back buffer of an EDR layer; SDR otherwise.
// The units of the curve are those of the GT7 reference (1.0 = 100 nits). paper: the curve value of the game's white
// (1.0 after its color grade); target: the peak. SDR output: the SDR setup of the reference (initializeAsSDR: paper
// white and target 250 nits; the result is then divided by the target). HDR output: the paper white and the peak in
// nits of the calibration (tm_calib).
static void post_consts(Device *d, PSConsts *k) {
    _Static_assert(sizeof(PresentTM) == 64, "PresentTM is four float4 registers");
    uint32_t mode = 0; float paper = 2.5f, peak = 2.5f;
    Surf *r0 = d->rt[0];
    if (rt_enh) {
        if (rt_enh->tonemap == 1) mode |= 1u;
        if (rt_enh->hdr == 1 && r0 && r0->swap && r0->swap == d->swap && r0->swap->edr && r0->tex->f->mtl == MTLPixelFormatRGBA16Float) {
            mode |= 8u;
            float p, q, white;
            tm_calib(d, (int)(mode & 1u), &p, &q, &white);
            paper = p * white / 100.0f;
            peak = q * white / 100.0f;
        }
    }
    PresentTM tm, tms;
    present_tm_consts(&tm, mode, paper, peak, r0 ? r0->w : 0, r0 ? r0->h : 0, 1.28f);
    present_tm_consts(&tms, mode, paper, paper, r0 ? r0->w : 0, r0 ? r0->h : 0, 1.28f);
    memcpy(k->c[216], &tm, sizeof tm);
    memcpy(k->c[220], &tms, sizeof tms);
}
// the constants of video_lib in c216 (enh_video_out): HDR output when the movie draws into the RGBA16Float back buffer
// of an EDR layer; then the frame has values above paper white (video_frame)
static void video_consts(Device *d, PSConsts *k) {
    Surf *r0 = d->rt[0];
    memset(k->c[216], 0, 16);
    if (!rt_enh || rt_enh->hdr != 1 || !r0 || !r0->swap || r0->swap != d->swap || !r0->swap->edr ||
        r0->tex->f->mtl != MTLPixelFormatRGBA16Float) return;
    float paper, peak, white;
    tm_calib(d, rt_enh->tonemap == 1, &paper, &peak, &white);
    k->c[216][0] = 1.0f; k->c[216][1] = paper * white; k->c[216][2] = peak * white;
    if (d->video_frame != d->frame + 1) LOG_ONCE("[d3d9] Bink movie with HDR output: BT.2446 Method A, paper white %.0f nits, peak %.0f nits",
                                                 paper * white, peak * white);
    d->video_frame = d->frame + 1;
}

// the frame rate limit (rt_enh.h fps) in frames per second; 0: no limit
static double fps_limit(void) {
    static const int lim[RT_ENH_FPS_LIMITS] = RT_ENH_FPS_LIMIT;
    if (!rt_enh || rt_enh->fps <= 0) return 0.0;
    if (rt_enh->fps >= RT_ENH_FPS_LIMITS) rt_fatal("[d3d9] frame rate limit out of range: %d", rt_enh->fps);
    return (double)lim[rt_enh->fps];
}
// the mach_absolute_time time base; seconds of mach_absolute_time (the time base of CACurrentMediaTime and of the
// display link)
static mach_timebase_info_data_t mach_tb(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom && mach_timebase_info(&tb) != KERN_SUCCESS) rt_fatal("[d3d9] mach_timebase_info failed");
    return tb;
}
static double mach_s(void) { mach_timebase_info_data_t tb = mach_tb(); return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9; }
// The frame rate limit: Present returns at the start of the next frame, `iv` seconds after the start of this frame, at
// the first display refresh at or after that time (the display link, cocoa_vsync). The game then measures even frame
// times. A frame that is late by more than one interval starts the pacing again at the current time. A late frame
// (its start time is not in the future) returns immediately: it does not wait for the next refresh, so the game does
// not lose up to one refresh for each slow frame (the loading screen). Without a display link (no window on a screen)
// the start times have no refresh grid.
static void fps_wait(Device *d, double iv) {
    double now = mach_s(), t = d->fps_next;
    if (t <= 0.0 || now - t > iv) t = now;
    bool late = t <= now;
    double ts, per;
    if (rt_display_vsync(&ts, &per)) t = ts + ceil((t - ts) / per - 0.05) * per;   // 5 % of a refresh: timer jitter
    if (!late && t > now) {
        mach_timebase_info_data_t tb = mach_tb();
        uint64_t until = mach_absolute_time() + (uint64_t)((t - now) * 1e9 * tb.denom / tb.numer);
        while (mach_wait_until(until) == KERN_ABORTED) {}
    }
    d->fps_next = t + iv;
}
static uint32_t swap_present(Device *d, Swap *sw, uint32_t srp, uint32_t drp, uint32_t override) {
    Surf *bb = sw->bb;
    Tex *bt = bb->tex;
    enh_apply(d);
    if (d->pend.active) begin_pass_flush_clear(d);
    if (bt->ms > 1) tex_resolve(d, bt);
    ensure_cmd(d);
    end_encoders(d);
    uint32_t hwnd = override ? override : sw->hwnd;
    CAMetalLayer *layer = override ? (__bridge CAMetalLayer *)rt_window_layer(override) : sw->layer;
    if (!layer) { LOG_ONCE("[d3d9] Present: window 0x%x has no Metal layer", hwnd); return D3DERR_INVALIDCALL; }
    int32_t sr[4];
    if (!read_rect(srp, bb->w, bb->h, sr)) return D3DERR_INVALIDCALL;
    id<MTLTexture> img = bt->ms > 1 ? bt->resolve : bt->mtl;
    // MetalFX frame generation: the generated frame first, then this frame (fg_frame: half)
    double half = 0.0;
    id<MTLTexture> mid = !override && sw == d->swap ? fg_frame(d, bt, img, &half) : nil;
    end_encoders(d);   // fg_frame can leave the blit encoder of its scene copy open
    uint32_t DW = 0, DH = 0;
    for (int fi = mid ? 0 : 1; fi < 2; fi++) {
        id<MTLTexture> src = fi == 0 ? mid : img;
        uint64_t td = now_ns();
        id<CAMetalDrawable> dr = [layer nextDrawable];
        d->fr_dr_ns += now_ns() - td;
        if (!dr) {
            rt_log("[d3d9] Present: the window gave no drawable; the frame is not shown");
            commit(d);
            return D3D_OK;
        }
        id<MTLTexture> dt = dr.texture;
        DW = (uint32_t)dt.width; DH = (uint32_t)dt.height;
        // the destination rectangle is in client coordinates; the drawable covers the client area
        int cw = 0, ch = 0;
        rt_window_size(hwnd, &cw, &ch);
        if (cw <= 0 || ch <= 0) { cw = (int)DW; ch = (int)DH; }
        int32_t drc[4] = {0, 0, (int32_t)DW, (int32_t)DH};
        if (drp) {
            int32_t q[4]; memcpy(q, G2H(drp), 16);
            drc[0] = (int32_t)((int64_t)q[0] * DW / cw); drc[1] = (int32_t)((int64_t)q[1] * DH / ch);
            drc[2] = (int32_t)((int64_t)q[2] * DW / cw); drc[3] = (int32_t)((int64_t)q[3] * DH / ch);
        }
        MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
        p.colorAttachments[0].texture = dt;
        p.colorAttachments[0].loadAction = MTLLoadActionClear;
        p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        p.colorAttachments[0].storeAction = MTLStoreActionStore;
        M4Render *e = [d->cmd renderCommandEncoderWithDescriptor:p];
        if (!e) rt_fatal("[d3d9] Metal did not create the presentation encoder");
        int scaled = (sr[2] - sr[0]) != drc[2] - drc[0] || (sr[3] - sr[1]) != drc[3] - drc[1];
        // the gamma ramp applies in full-screen mode (D3D9 ignores it for windowed swap chains)
        uint32_t gamma = !sw->pp[8] && !gamma_identity(sw->ramp);
        // reduced banding and d3d9_enh_scene_target (rt_enh.h): a back buffer of 16 bits per channel is dithered into an
        // 8-bit or a 10-bit drawable
        if ((bt->f->mtl == MTLPixelFormatRGBA16Unorm || bt->f->mtl == MTLPixelFormatRGBA16Float) &&
            (dt.pixelFormat == MTLPixelFormatBGRA8Unorm || dt.pixelFormat == MTLPixelFormatBGR10A2Unorm))
            gamma |= dt.pixelFormat == MTLPixelFormatBGR10A2Unorm ? 6u : 2u;
        __unsafe_unretained id<MTLBuffer> rb; uint32_t ro;
        float *ramp = ring_alloc(d, 256 * 16, &rb, &ro);
        for (int i = 0; i < 256; i++) for (int c = 0; c < 3; c++) ramp[i * 4 + c] = sw->ramp[c * 256 + i] / 65535.0f;
        for (int i = 0; i < 256; i++) ramp[i * 4 + 3] = 1.0f;
        // enhancement: HDR output and GT7 tone mapping (an EDR drawable always takes this path, so that the frames
        // presented while the layer changes back to SDR are encoded for the layer they go to)
        int edr_dt = dt.pixelFormat == MTLPixelFormatRGBA16Float;
        uint32_t tm_mode = (rt_enh && rt_enh->tonemap == 1 ? 1u : 0u) | (edr_dt ? 2u : 0u) | (rt_enh && rt_enh->hdr == 1 ? 8u : 0u);
        if (tm_mode) {
            __unsafe_unretained id<MTLBuffer> tb; uint32_t to;
            PresentTM *k = ring_alloc(d, sizeof(PresentTM), &tb, &to);
            float paper = 1.0f, peak = 1.0f;
            if (edr_dt && (tm_mode & 8)) {
                float white;
                tm_calib(d, (int)(tm_mode & 1u), &paper, &peak, &white);
                if (rt_enh->hdr_test) tm_mode |= 32u;
            }
            // the scene of this frame and its copy before the UI (tm_note); the back buffer itself when the last draw was
            // not a UI draw
            uint32_t f = d->frame + 1;
            int ref = sw == d->swap && d->tm_ui && d->tm_ref_frame == f && d->tm_ref && d->tm_ref.width == img.width && d->tm_ref.height == img.height;
            if (sw == d->swap && d->tm_scene == f) tm_mode |= 16u;
            if (sw == d->swap && (d->post_frame == f || d->video_frame == f) && (tm_mode & 9u)) tm_mode |= 64u;
            present_tm_consts(k, tm_mode, paper, peak, DW, DH, 1.06f);
            [e setFragmentBuffer:tb offset:to atIndex:2];
            [e setFragmentTexture:ref ? d->tm_ref : img atIndex:1];
        }
        util_quad(d, e, tm_mode ? 'H' : 'P', 0, dt.pixelFormat, src, scaled ? d->samp_lin : d->samp_pt, sr, bb->w, bb->h, drc, DW, DH, rb, ro, &gamma);
        // the D3D9 cursor (SetCursorProperties / ShowCursor) follows the mouse
        if (d->cursor && d->cursor_show && sw == d->swap) {
            int mx = 0, my = 0;
            rt_window_cursor(hwnd, &mx, &my);
            if (mx != d->last_mx || my != d->last_my) {
                d->last_mx = mx; d->last_my = my;
                d->cur_x = (int)((int64_t)mx * bb->w / cw); d->cur_y = (int)((int64_t)my * bb->h / ch);
            }
            int32_t cs[4] = {0, 0, d->cur_w, d->cur_h};
            int64_t x0 = d->cur_x - d->hot_x, y0 = d->cur_y - d->hot_y;
            int32_t cd[4] = {(int32_t)(drc[0] + (x0 - sr[0]) * (drc[2] - drc[0]) / (sr[2] - sr[0])),
                             (int32_t)(drc[1] + (y0 - sr[1]) * (drc[3] - drc[1]) / (sr[3] - sr[1])), 0, 0};
            cd[2] = cd[0] + (int32_t)((int64_t)d->cur_w * (drc[2] - drc[0]) / (sr[2] - sr[0]));
            cd[3] = cd[1] + (int32_t)((int64_t)d->cur_h * (drc[3] - drc[1]) / (sr[3] - sr[1]));
            util_quad(d, e, 'K', 1, dt.pixelFormat, d->cursor, d->samp_pt, cs, (uint32_t)d->cur_w, (uint32_t)d->cur_h, cd, DW, DH, nil, 0, NULL);
        }
        [e endEncoding];
        // the generated frame at the next refresh (the previous frame on the screen for at least half a refresh
        // interval); this frame when the generated frame was on the screen for `half`. Both presents use the frame
        // pacing of the layer: with a plain present for the generated frame, the user saw about 1 frame per second.
        // the frame rate limit (fps_wait): each frame stays on the screen for at least 1 / limit seconds (with frame
        // generation the limit is that of the presented frames)
        double lim = fps_limit();
        if (mid) [d->cmd presentDrawable:dr afterMinimumDuration:fmax(fi == 1 ? half : d->fg_refresh * 0.5, lim > 0.0 ? 1.0 / lim : 0.0)];
        else if (lim > 0.0) [d->cmd presentDrawable:dr afterMinimumDuration:1.0 / lim];
        else [d->cmd presentDrawable:dr];
    }
    if (!override) {
        int want = rt_enh && rt_enh->hdr == 1;
        if (want != sw->edr) { rt_cocoa_layer_edr((__bridge void *)layer, want, 0); sw->edr = want; }
        else if (want && d->frame % 60 == 0) rt_cocoa_layer_edr((__bridge void *)layer, 1, 1);
    }
    // the front buffer (GetFrontBufferData) is the presented image
    if (!sw->front) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:img.pixelFormat width:img.width height:img.height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead;
        sw->front = [d->mtl newTextureWithDescriptor:td];
        if (!sw->front) rt_fatal("[d3d9] out of GPU memory for the front buffer");
    }
    [get_blit(d) copyFromTexture:img toTexture:sw->front];
    bt->last_use = d->serial;
    uint64_t s = d->serial;
    commit(d);
    rta_frame_end();
    // at most three frames in flight
    d->frame_serial[d->frame % 3] = s;
    d->frame++;
    {
        // a hitch: what the frame spent on shader compiles, pipeline creations, waits for the GPU and for drawables (the
        // rest is the game: its code and its file reads). Frames over 50 ms with RT_VERBOSE; frames over 250 ms (a
        // freeze) always, so that the log of a normal run shows the cause of a freeze.
        uint64_t t = now_ns(), ft = d->last_present_ns ? t - d->last_present_ns : 0;
        d->last_present_ns = t;
        if (ft > d->stat_frame_max) d->stat_frame_max = ft;
        if (ft > 50000000ull) d->stat_long++;
        if (ft > (rt_verbose ? 50000000ull : 250000000ull))
            rt_log("[d3d9] frame %u took %.1f ms: %llu waits for shader compiles %.1f ms, %llu pipeline states %.1f ms, waits for "
                   "the GPU %.1f ms, waits for drawables %.1f ms", d->frame, ft / 1e6, (unsigned long long)d->fr_cc, d->fr_cc_ns / 1e6,
                   (unsigned long long)d->fr_pso, d->fr_pso_ns / 1e6, d->fr_gpu_ns / 1e6, d->fr_dr_ns / 1e6);
        d->fr_cc = d->fr_cc_ns = d->fr_pso = d->fr_pso_ns = d->fr_gpu_ns = d->fr_dr_ns = 0;
    }
    if (gpt.on && ++gpt.frames == 600) {
        // the command buffers of the last frames can still run: their times count in the next report
        double nf = (double)gpt.frames;
        uint32_t lost;
        double busy = gpt_busy(&lost);
        uint64_t rn = atomic_exchange(&gpt.rta_ns, 0), en = atomic_exchange(&gpt.enh_ns, 0);
        uint32_t rc = atomic_exchange(&gpt.rta_n, 0), ec = atomic_exchange(&gpt.enh_n, 0);
        rt_log("[d3d9] GPU time per frame (mean of %u frames): GPU busy %.2f ms%s; ray tracing builds %.2f ms (%u frames); enhancement "
               "scene passes %.2f ms (%u frames); settings ao %d contact %d gi %d ssr %d aa %d bloom %d",
               gpt.frames, busy * 1e3 / nf, lost ? " (too many command buffers: not all counted)" : "", rc ? rn / 1e6 / rc : 0.0, rc, ec ? en / 1e6 / ec : 0.0, ec,
               rt_enh ? rt_enh->ao : 0, rt_enh ? rt_enh->contact : 0, rt_enh ? rt_enh->gi : 0, rt_enh ? rt_enh->ssr : 0,
               rt_enh ? rt_enh->aa : 0, rt_enh ? rt_enh->bloom : 0);
        gpt.frames = 0;
    }
    if (rt_verbose && (d->frame == 1 || d->frame % 600 == 0)) {
        rt_log("[d3d9] frame %u presented: back buffer %ux%u -> drawable %ux%u, %llu draws, %llu not drawn since the last report",
               d->frame, bb->w, bb->h, DW, DH, (unsigned long long)d->stat_draws, (unsigned long long)d->stat_skipped);
        rt_log("[d3d9]   %llu shader compiles started, waits %.1f ms (longest %.1f ms), %llu pipeline states %.1f ms (longest %.1f ms), "
               "longest frame %.1f ms, %llu frames over 50 ms",
               (unsigned long long)d->stat_cc, d->stat_cc_ns / 1e6, d->stat_cc_max / 1e6, (unsigned long long)d->stat_pso,
               d->stat_pso_ns / 1e6, d->stat_pso_max / 1e6, d->stat_frame_max / 1e6, (unsigned long long)d->stat_long);
        if (rt_enh && rt_enh->aa >= 1)
            rt_log("[d3d9]   %s: %llu frames, %llu history resets, %llu frames with no camera motion vectors, %llu with the "
                   "motion of moving objects, %llu with a reactive mask, %llu generated frames",
                   rt_enh->aa >= RT_ENH_AA_MTSR ? "MTSR" : "MetalFX",
                   (unsigned long long)d->stat_taa, (unsigned long long)d->stat_taa_reset, (unsigned long long)d->stat_taa_still,
                   (unsigned long long)d->stat_vel, (unsigned long long)d->stat_mask, (unsigned long long)d->stat_fg);
        d->stat_taa = d->stat_taa_reset = d->stat_taa_still = d->stat_fg = d->stat_vel = d->stat_mask = 0;
        d->stat_draws = d->stat_skipped = 0;
        d->stat_cc = d->stat_cc_ns = d->stat_cc_max = d->stat_pso = d->stat_pso_ns = d->stat_pso_max = d->stat_long = d->stat_frame_max = 0;
    }
    uint64_t old = d->frame_serial[d->frame % 3];
    if (old) wait_serial(d, old);
    // the frame rate limit: the start of the next frame (two presented frames with frame generation)
    if (!override && sw == d->swap) {
        double lim = fps_limit();
        if (lim > 0.0) fps_wait(d, (mid ? 2.0 : 1.0) / lim);
        else d->fps_next = 0.0;
    }
    // the settings of the next frame (rt_enh.h)
    if (rt_enh && rt_enh_sync) rt_enh_sync(rt_enh);
    up_apply(d);
    return D3D_OK;
}
// validate presentation parameters (defaults are written back, as Direct3D 9 does)
static uint32_t pp_check(Device *d, uint32_t gpp, uint32_t focus, uint32_t *pp) {
    for (int i = 0; i < 14; i++) pp[i] = rd32(gpp + 4u * (uint32_t)i);
    uint32_t hwnd = pp[7] ? pp[7] : focus;
    if (!hwnd || !rt_window_layer(hwnd)) { rt_log("[d3d9] presentation window 0x%x is not a window of this process", hwnd); return D3DERR_INVALIDCALL; }
    int windowed = pp[8] != 0;
    if (windowed && (!pp[0] || !pp[1])) {
        int w = 0, h = 0; rt_window_size(hwnd, &w, &h);
        if (!pp[0]) pp[0] = w > 0 ? (uint32_t)w : 640;
        if (!pp[1]) pp[1] = h > 0 ? (uint32_t)h : 480;
    }
    if (windowed && pp[2] == FMT_UNKNOWN) pp[2] = FMT_X8R8G8B8;
    const Fmt *f = fmt_find(pp[2]);
    if (!pp[0] || !pp[1] || !f || !f->rt || f->kind || (pp[2] != FMT_X8R8G8B8 && pp[2] != FMT_A8R8G8B8 && pp[2] != FMT_R5G6B5)) {
        rt_log("[d3d9] back buffer %ux%u format %u is not supported", pp[0], pp[1], pp[2]);
        return D3DERR_INVALIDCALL;
    }
    if (!pp[3]) pp[3] = 1;
    if (pp[3] > 3 || pp[6] < 1 || pp[6] > 3 || (pp[6] == 3 && pp[3] != 1)) return D3DERR_INVALIDCALL;
    if (pp[4] == 1) { if (pp[5] >= d->n_ms) return D3DERR_INVALIDCALL; }
    else if (pp[4] >= 2) {
        int ok = 0;
        for (uint32_t i = 0; i < d->n_ms; i++) if (d->caps_ms_counts[i] == pp[4]) ok = 1;
        if (!ok || pp[5] != 0 || pp[6] != 1) return D3DERR_INVALIDCALL;
    }
    if (pp[9]) {
        const Fmt *df = fmt_find(pp[10]);
        if (!df || !df->kind) { rt_log("[d3d9] automatic depth-stencil format %u is not supported", pp[10]); return D3DERR_INVALIDCALL; }
    }
    if (pp[13] != 0 && pp[13] != 1 && pp[13] != 0x80000000u) return D3DERR_INVALIDCALL;
    for (int i = 0; i < 14; i++) wr32(gpp + 4u * (uint32_t)i, pp[i]);
    return D3D_OK;
}
static void layer_setup(Swap *sw) {
    CAMetalLayer *l = sw->layer;
    BOOL sync = sw->pp[13] != 0x80000000u;
    uint32_t hwnd = sw->hwnd, w = sw->pp[0], h = sw->pp[1];
    int windowed = sw->pp[8] != 0;
    dispatch_async(dispatch_get_main_queue(), ^{ l.displaySyncEnabled = sync; });
    // full screen: the client area becomes the display mode (the window is sized to the back buffer) and the window
    // goes to macOS full screen; windowed: the window leaves macOS full screen
    if (!windowed) rt_cocoa_set_size(hwnd, (int)w, (int)h);
    rt_cocoa_full_screen(hwnd, !windowed);
}
static Swap *swap_new(Device *d, const uint32_t *pp, uint32_t focus, uint32_t *err) {
    Swap *sw = calloc(1, sizeof *sw);
    if (!sw) { *err = E_OUTOFMEMORY_; return NULL; }
    memcpy(sw->pp, pp, sizeof sw->pp);
    sw->hwnd = pp[7] ? pp[7] : focus;
    sw->layer = (__bridge CAMetalLayer *)rt_window_layer(sw->hwnd);
    sw->edr = -1;                  // the first Present sets the layer's output mode
    gamma_reset(sw);
    obj_wrap(&sw->o, &c_swap, d, swap_destroy);
    *err = swap_make_bb(d, sw);
    if (*err) { sw->o.com.refs = 0; sw->o.priv = 1; priv_unref(&sw->o); return NULL; }
    layer_setup(sw);
    return sw;
}

// ---------------- adapter ----------------
typedef struct { Obj o; } D3D9;
static void d3d9_destroy(Obj *o) { free(o); }

static uint32_t ms_counts(id<MTLDevice> dev, uint32_t *out) {
    static const uint32_t cand[4] = {2, 4, 8, 16};
    uint32_t n = 0;
    for (int i = 0; i < 4; i++) if ([dev supportsTextureSampleCount:cand[i]]) out[n++] = cand[i];
    return n;
}
// Display modes (X8R8G8B8, 60 Hz): common sizes that fit the screen, the largest 16:10 and 16:9 sizes that fit, and the
// screen itself. The largest sizes fill the width of a MacBook screen, whose own shape is not 16:10. The list is in the
// order of the width, then of the height, without doubles.
#define MAX_MODES D3D9_MAX_MODES
static void mode_add(uint32_t (*m)[2], uint32_t *n, uint32_t w, uint32_t h) {
    uint32_t i = 0;
    while (i < *n && (m[i][0] < w || (m[i][0] == w && m[i][1] < h))) i++;
    if ((i < *n && m[i][0] == w && m[i][1] == h) || *n == MAX_MODES) return;
    memmove(m + i + 1, m + i, (*n - i) * sizeof *m);
    m[i][0] = w; m[i][1] = h; (*n)++;
}
uint32_t d3d9_display_modes(uint32_t sw, uint32_t sh, uint32_t (*m)[2]) {
    static const uint16_t std[][2] = {{640, 480}, {800, 600}, {1024, 768}, {1152, 864}, {1280, 720}, {1280, 768}, {1280, 800},
                                      {1280, 960}, {1280, 1024}, {1360, 768}, {1366, 768}, {1440, 900}, {1600, 900}, {1600, 1200},
                                      {1680, 1050}, {1920, 1080}, {1920, 1200}, {2560, 1440}, {2560, 1600}, {2880, 1800},
                                      {3200, 1800}, {3840, 2160}, {3840, 2400}, {5120, 2880}};
    static const uint32_t shape[][2] = {{8, 5}, {16, 9}};
    uint32_t n = 0;
    if (!sw || !sh) return 0;
    mode_add(m, &n, sw, sh);
    for (size_t i = 0; i < sizeof shape / sizeof shape[0]; i++) {
        uint32_t kw = sw / shape[i][0], kh = sh / shape[i][1], k = kw < kh ? kw : kh;
        if (k * shape[i][0] >= 640) mode_add(m, &n, k * shape[i][0], k * shape[i][1]);
    }
    for (size_t i = 0; i < sizeof std / sizeof std[0]; i++)
        if (std[i][0] <= sw && std[i][1] <= sh) mode_add(m, &n, std[i][0], std[i][1]);
    return n;
}
static uint32_t mode_list(uint32_t (*m)[2]) {
    int sw = 0, sh = 0;
    rt_cocoa_screen_size(&sw, &sh);
    return sw > 0 && sh > 0 ? d3d9_display_modes((uint32_t)sw, (uint32_t)sh, m) : 0;
}
static void fill_caps(uint32_t p, uint32_t type) {
    uint8_t c[304]; memset(c, 0, sizeof c);
#define CU(off, v) do { uint32_t v_ = (v); memcpy(c + (off), &v_, 4); } while (0)
#define CF(off, v) do { float v_ = (v); memcpy(c + (off), &v_, 4); } while (0)
    CU(0, type); CU(4, 0); CU(8, 0x20000); CU(12, 0x60120000); CU(16, 0x3A0); CU(20, 0x80000001u); CU(24, 3);
    CU(28, 0x1BBEF0); CU(32, 0x1FCFF2); CU(36, 0xF732191); CU(40, 0xFF); CU(44, 0x3FFF); CU(48, 0x3FFF); CU(52, 0xFF);
    CU(56, 0x84208); CU(60, 0x1EC45); CU(64, 0x07030700); CU(68, 0x07030700); CU(72, 0x03030300); CU(76, 0x3F); CU(80, 0x3F);
    CU(84, 0x1F); CU(88, 8192); CU(92, 8192); CU(96, 2048); CU(100, 8192); CU(104, 8192); CU(108, 16); CF(112, 1e10f);
    CF(116, -32768.0f); CF(120, -32768.0f); CF(124, 32768.0f); CF(128, 32768.0f); CF(132, 0.0f); CU(136, 0x1FF);
    CU(140, 0x100008); CU(144, 0x3FFFFFF); CU(148, 8); CU(152, 8); CU(156, 0x13B); CU(160, 8); CU(164, 0); CU(168, 4);
    CU(172, 0); CF(176, 256.0f); CU(180, 0x555555); CU(184, 0xFFFFFF); CU(188, 16); CU(192, 508); CU(196, 0xFFFE0300u);
    CU(200, 256); CU(204, 0xFFFF0300u); CF(208, 8.0f); CU(212, 0x51); CF(216, 0.0f); CU(224, 0); CU(228, 0); CU(232, 1);
    CU(236, 0x3BF); CU(240, 4); CU(244, 0x03000300);
    CU(248, 1); CU(252, 24); CU(256, 32); CU(260, 4);                     // D3DVSHADERCAPS2_0
    CU(264, 0x1F); CU(268, 24); CU(272, 32); CU(276, 4); CU(280, 512);    // D3DPSHADERCAPS2_0
    CU(284, 0x03000300); CU(288, 65535); CU(292, 65535); CU(296, 32768); CU(300, 32768);
#undef CU
#undef CF
    memcpy(G2H(p), c, sizeof c);
}
static int fmt_is_display(uint32_t f) { return f == FMT_X8R8G8B8; }
static int fmt_is_bb(uint32_t f) { return f == FMT_X8R8G8B8 || f == FMT_A8R8G8B8 || f == FMT_R5G6B5; }

static uint32_t check_format(uint32_t usage, uint32_t rtype, uint32_t fmt) {
    if (rtype == RTYPE_VERTEXBUFFER) return fmt == FMT_VERTEXDATA ? D3D_OK : D3DERR_NOTAVAILABLE;
    if (rtype == RTYPE_INDEXBUFFER) return (fmt == FMT_INDEX16 || fmt == FMT_INDEX32) ? D3D_OK : D3DERR_NOTAVAILABLE;
    const Fmt *f = fmt_find(fmt);
    if (!f) return D3DERR_NOTAVAILABLE;
    if (rtype != RTYPE_SURFACE && rtype != RTYPE_TEXTURE && rtype != RTYPE_CUBETEXTURE && rtype != RTYPE_VOLUMETEXTURE && rtype != RTYPE_VOLUME)
        return D3DERR_NOTAVAILABLE;
    if (usage & USAGE_DEPTHSTENCIL) return (f->kind && rtype == RTYPE_SURFACE) ? D3D_OK : D3DERR_NOTAVAILABLE;
    if (f->kind) return D3DERR_NOTAVAILABLE;
    if ((rtype == RTYPE_VOLUMETEXTURE || rtype == RTYPE_VOLUME) && f->block) return D3DERR_NOTAVAILABLE;
    if ((usage & USAGE_RENDERTARGET) && !f->rt) return D3DERR_NOTAVAILABLE;
    if (usage & USAGE_DMAP) return D3DERR_NOTAVAILABLE;
    id<MTLDevice> dev = rt_metal_device();
    int filt = f->f32 ? dev.supports32BitFloatFiltering : 1;
    if ((usage & USAGE_QUERY_FILTER) && !filt) return D3DERR_NOTAVAILABLE;
    if ((usage & (USAGE_QUERY_SRGBREAD | USAGE_QUERY_SRGBWRITE)) && f->srgb == MTLPixelFormatInvalid) return D3DERR_NOTAVAILABLE;
    if ((usage & USAGE_QUERY_SRGBWRITE) && !f->rt) return D3DERR_NOTAVAILABLE;
    if ((usage & USAGE_QUERY_POSTPIXELSHADER_BLENDING) && !f->blend) return D3DERR_NOTAVAILABLE;
    if ((usage & USAGE_QUERY_LEGACYBUMPMAP) && !f->bump) return D3DERR_NOTAVAILABLE;
    if ((usage & USAGE_AUTOGENMIPMAP) && (!f->rt || !filt || rtype == RTYPE_VOLUMETEXTURE)) return D3DOK_NOAUTOGEN;
    return D3D_OK;
}

static uint32_t qi(CPU *c, ComObj *self, const ComMethod *m, const Guid *const *ids, int n) {
    uint32_t out = M(2);
    if (!out) return E_POINTER_;
    const void *g = G2H(M(1));
    for (int i = 0; i < n; i++) if (guid_eq(g, ids[i])) { obj_addref((Obj *)self); wr32(out, self->guest); return D3D_OK; }
    wr32(out, 0);
    return E_NOINTERFACE_;
}
METHOD(m_AddRef) { return obj_addref((Obj *)self); }
METHOD(m_Release) { return obj_release((Obj *)self); }
#define QI_METHOD(name, ...) METHOD(name) { static const Guid *const ids_[] = {&IID_Unknown, __VA_ARGS__}; \
    return qi(c, self, m, ids_, (int)(sizeof ids_ / sizeof ids_[0])); }
QI_METHOD(qi_d3d9, &IID_D3D9)
QI_METHOD(qi_device, &IID_Device)
QI_METHOD(qi_texture, &IID_Resource, &IID_BaseTex, &IID_Tex)
QI_METHOD(qi_cube, &IID_Resource, &IID_BaseTex, &IID_Cube)
QI_METHOD(qi_voltex, &IID_Resource, &IID_BaseTex, &IID_VolTex)
QI_METHOD(qi_volume, &IID_Volume)
QI_METHOD(qi_surface, &IID_Resource, &IID_Surface)
QI_METHOD(qi_vb, &IID_Resource, &IID_VB)
QI_METHOD(qi_ib, &IID_Resource, &IID_IB)
QI_METHOD(qi_decl, &IID_Decl)
QI_METHOD(qi_vs, &IID_VS)
QI_METHOD(qi_ps, &IID_PS)
QI_METHOD(qi_query, &IID_Query)
QI_METHOD(qi_sb, &IID_SB)
QI_METHOD(qi_swap, &IID_Swap)

METHOD(d3d_RegisterSoftwareDevice) { return D3DERR_NOTAVAILABLE; }
METHOD(d3d_GetAdapterCount) { return 1; }
METHOD(d3d_GetAdapterIdentifier) {
    uint32_t a = M(1), p = M(3);
    if (a != 0 || !p) return D3DERR_INVALIDCALL;
    uint8_t *o = G2H(p);
    memset(o, 0, 1100);
    id<MTLDevice> dev = rt_metal_device();
    snprintf((char *)o, 512, "%s", "Metal");
    snprintf((char *)o + 512, 512, "%s", dev ? dev.name.UTF8String : "Metal");
    snprintf((char *)o + 1024, 32, "%s", "\\\\.\\DISPLAY1");
    uint32_t ver[2] = {0x00000001u, 0x00060000u};   // DriverVersion (LARGE_INTEGER): 6.0.0.1
    memcpy(o + 1056, ver, 8);
    uint32_t vendor = 0x106B, devid = 0, z = 0;
    memcpy(o + 1064, &vendor, 4); memcpy(o + 1068, &devid, 4); memcpy(o + 1072, &z, 4); memcpy(o + 1076, &z, 4);
    uint64_t reg = dev ? dev.registryID : 0;
    memcpy(o + 1080, &reg, 8); memcpy(o + 1088, "D3D9MTL", 8);
    return D3D_OK;
}
METHOD(d3d_GetAdapterModeCount) {
    if (M(1) != 0 || !fmt_is_display(M(2))) return 0;
    uint32_t m_[MAX_MODES][2];
    return mode_list(m_);
}
static void write_mode(uint32_t p, uint32_t w, uint32_t h) { wr32(p, w); wr32(p + 4, h); wr32(p + 8, 60); wr32(p + 12, FMT_X8R8G8B8); }
METHOD(d3d_EnumAdapterModes) {
    uint32_t a = M(1), fmt = M(2), i = M(3), p = M(4);
    if (a != 0 || !p) return D3DERR_INVALIDCALL;
    if (!fmt_is_display(fmt)) return D3DERR_NOTAVAILABLE;
    uint32_t ml[MAX_MODES][2], n = mode_list(ml);
    if (i >= n) return D3DERR_INVALIDCALL;
    write_mode(p, ml[i][0], ml[i][1]);
    return D3D_OK;
}
METHOD(d3d_GetAdapterDisplayMode) {
    if (M(1) != 0 || !M(2)) return D3DERR_INVALIDCALL;
    int w = 0, h = 0; rt_cocoa_screen_size(&w, &h);
    write_mode(M(2), (uint32_t)w, (uint32_t)h);
    return D3D_OK;
}
METHOD(d3d_CheckDeviceType) {
    uint32_t a = M(1), type = M(2), dfmt = M(3), bfmt = M(4), windowed = M(5);
    if (a != 0) return D3DERR_INVALIDCALL;
    if (type != 1) return D3DERR_NOTAVAILABLE;
    if (!fmt_is_display(dfmt) && !(windowed && dfmt == FMT_UNKNOWN)) return D3DERR_NOTAVAILABLE;
    if (bfmt == FMT_UNKNOWN ? !windowed : !fmt_is_bb(bfmt)) return D3DERR_NOTAVAILABLE;
    return D3D_OK;
}
METHOD(d3d_CheckDeviceFormat) {
    uint32_t a = M(1), type = M(2), dfmt = M(3), usage = M(4), rtype = M(5), fmt = M(6);
    if (a != 0) return D3DERR_INVALIDCALL;
    if (type != 1 || !fmt_is_display(dfmt)) return D3DERR_NOTAVAILABLE;
    return check_format(usage, rtype, fmt);
}
METHOD(d3d_CheckDeviceMultiSampleType) {
    uint32_t a = M(1), type = M(2), fmt = M(3), mst = M(5), pq = M(6);
    if (a != 0) return D3DERR_INVALIDCALL;
    const Fmt *f = fmt_find(fmt);
    if (type != 1 || !f || (!f->rt && !f->kind) || mst > 16) return D3DERR_NOTAVAILABLE;
    uint32_t counts[4], n = ms_counts(rt_metal_device(), counts), q = 1;
    if (mst == 1) q = n;
    else if (mst >= 2) {
        int ok = 0;
        for (uint32_t i = 0; i < n; i++) if (counts[i] == mst) ok = 1;
        if (!ok) return D3DERR_NOTAVAILABLE;
    }
    if (mst == 1 && !n) return D3DERR_NOTAVAILABLE;
    if (pq) wr32(pq, q);
    return D3D_OK;
}
METHOD(d3d_CheckDepthStencilMatch) {
    uint32_t a = M(1), type = M(2), rfmt = M(4), dsfmt = M(5);
    if (a != 0) return D3DERR_INVALIDCALL;
    const Fmt *r = fmt_find(rfmt), *dsf = fmt_find(dsfmt);
    return (type == 1 && r && r->rt && dsf && dsf->kind) ? D3D_OK : D3DERR_NOTAVAILABLE;
}
METHOD(d3d_CheckDeviceFormatConversion) {
    uint32_t a = M(1), type = M(2), sfmt = M(3), tfmt = M(4);
    if (a != 0) return D3DERR_INVALIDCALL;
    const Fmt *s = fmt_find(sfmt), *t = fmt_find(tfmt);
    return (type == 1 && s && t && !s->kind && !s->block && t->rt) ? D3D_OK : D3DERR_NOTAVAILABLE;
}
METHOD(d3d_GetDeviceCaps) {
    if (M(1) != 0 || !M(3)) return D3DERR_INVALIDCALL;
    if (M(2) != 1) return D3DERR_NOTAVAILABLE;
    fill_caps(M(3), 1);
    return D3D_OK;
}
METHOD(d3d_GetAdapterMonitor) { return M(1) == 0 ? 1 : 0; }

// ---------------- device lifecycle ----------------
static void dev_drop_bindings(Device *d) {
    if (d->rec) { SB *r = d->rec; d->rec = NULL; priv_unref(&r->o); }
    state_unbind(&d->st);
    for (int i = 0; i < 4; i++) REBIND(d->rt[i], NULL);
    REBIND(d->ds, NULL);
    d->occl = NULL;
    d->pend.active = 0;
}
static void dev_last_public(Obj *o) {
    Device *d = (Device *)o;
    commit(d);
    wait_serial(d, d->submitted);
    dev_drop_bindings(d);
    if (d->auto_ds) { Surf *s = d->auto_ds; d->auto_ds = NULL; priv_unref(&s->o); }
    if (d->swap) { Swap *s = d->swap; d->swap = NULL; priv_unref(&s->o); }
    for (uint32_t i = 0; i < d->nfvfd; i++) priv_unref(&d->fvfd[i].decl->o);
    d->nfvfd = 0;
    Obj *d3d = d->d3d; d->d3d = NULL;
    priv_unref(d3d);
}
static void dev_destroy(Obj *o) {
    Device *d = (Device *)o;
    if (d->sy) wait_serial(d, d->submitted);
    d->enc = nil; d->blit = nil; d->cmd = nil;
    if (d->sy) process_deferred(d);
    for (uint32_t i = 0; i < d->ndef; i++) if (d->defq[i].kind == 1) { CFRelease(d->defq[i].ref); gvm_free(d->defq[i].a); }
    free(d->defq);
    for (uint32_t i = 0; i < d->nslabs; i++) { CFRelease(d->slabs[i].buf); gvm_free(d->slabs[i].g); }
    free(d->slabs);
    for (int i = 0; i < NCLS; i++) free(d->freel[i]);
    for (uint32_t i = 0; i < d->nchunks; i++) CFRelease(d->chunks[i].buf);
    free(d->chunks);
    d->pso_cache = d->dss_cache = d->samp_cache = d->ff_fns = d->util = nil;
    d->memo_pso = nil; d->memo_dss = nil;
    for (int i = 0; i < 20; i++) d->memo_samp[i] = nil;
    for (int i = 0; i < PSO_MEMO; i++) d->memo_psos[i] = nil;
    for (int i = 0; i < SAMP_MEMO; i++) d->memo_samps[i] = nil;
    d->util_lib = nil;
    for (int i = 0; i < 5; i++) d->dummy[i] = nil;
    d->vis = nil; d->cursor = nil; d->samp_lin = d->samp_pt = nil;
    d->enh_color = d->enh_depth = nil;
    d->white = d->white_cube = nil; d->rfl_z = d->rfl_w = d->rfl_g = nil;
    d->queue = nil; d->mtl = nil;
    free(d->fvfd); free(d->pal); free(d->st.lights);
    if (d->sy) { pthread_mutex_destroy(&d->sy->mu); pthread_cond_destroy(&d->sy->cv); free(d->sy); }
    free(d);
}
// a 1x1 texture of `type` that reads (0, 0, 0, 1), or (1, 1, 1, 1) with white
static id<MTLTexture> dummy_tex(Device *d, MTLTextureType type, int white) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = type; td.pixelFormat = MTLPixelFormatRGBA8Unorm; td.width = td.height = td.depth = 1;
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [d->mtl newTextureWithDescriptor:td];
    if (!t) return nil;
    const uint8_t px[4] = {white ? 255 : 0, white ? 255 : 0, white ? 255 : 0, 255};
    int n = type == MTLTextureTypeCube ? 6 : 1;
    for (int s = 0; s < n; s++) [t replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1) mipmapLevel:0 slice:(NSUInteger)s withBytes:px bytesPerRow:4 bytesPerImage:4];
    return t;
}
static id<MTLSamplerState> util_sampler(Device *d, int linear) {
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.supportArgumentBuffers = YES;   // bound through argument tables (mtl4.h)
    sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    return [d->mtl newSamplerStateWithDescriptor:sd];
}
// Metal objects of a new device; 0 (logged) if one cannot be created
static int dev_init_metal(Device *d) {
    {
        const char *v = getenv("SING_GPU_TIMING");
        if (v && atoi(v) > 0 && !gpt.iv) {
            gpt.iv = calloc(GPT_MAXIV, sizeof gpt.iv[0]);
            if (!gpt.iv) rt_fatal("[d3d9] out of memory for the GPU timing");
            gpt.on = 1;
        }
    }
    d->mtl = rt_metal_device();
    if (!d->mtl) { rt_log("[d3d9] no Metal device"); return 0; }
    // compilations from source use more CPU threads (the first use of a shader without a result in the Metal shader
    // cache waits for its compilation)
    d->mtl.shouldMaximizeConcurrentCompilation = YES;
    sl_start(d->mtl);
    // Metal 4 (mtl4.h): GPUs of the Metal 4 family
    d->queue = [[M4Queue alloc] initWithDevice:d->mtl maxCommandBufferCount:64];
    if (!d->queue) { rt_graphics_error("The game cannot draw on this Mac. It needs an Apple M1 or later.", "[d3d9] the GPU (%s) has no Metal 4 command queue (Metal 4 needs an Apple M1 or later)", d->mtl.name.UTF8String); return 0; }
    d->sy = calloc(1, sizeof *d->sy);
    if (!d->sy) { rt_log("[d3d9] out of memory for the GPU completion state"); return 0; }
    pthread_mutex_init(&d->sy->mu, NULL);
    pthread_cond_init(&d->sy->cv, NULL);
    d->pso_cache = [NSMutableDictionary new]; d->dss_cache = [NSMutableDictionary new]; d->samp_cache = [NSMutableDictionary new];
    d->ff_fns = [NSMutableDictionary new]; d->util = [NSMutableDictionary new];
    d->curchunk = -1;
    NSError *err = nil;
    d->util_lib = [d->mtl newLibraryWithSource:@(util_msl) options:[MTLCompileOptions new] error:&err];
    if (!d->util_lib) { rt_log("[d3d9] utility shaders did not compile: %s", err.localizedDescription.UTF8String); return 0; }
    d->dummy[2] = dummy_tex(d, MTLTextureType2D, 0); d->dummy[3] = dummy_tex(d, MTLTextureTypeCube, 0); d->dummy[4] = dummy_tex(d, MTLTextureType3D, 0);
    d->white = dummy_tex(d, MTLTextureType2D, 1);
    d->white_cube = dummy_tex(d, MTLTextureTypeCube, 1);
    // ray-traced light shadows: rays in fragment shaders, hardware ray tracing
    d->rtl_ok = d->mtl.supportsRaytracingFromRender && d3d9_enh_hw_raytracing();
    d->vis = [d->mtl newBufferWithLength:VIS_SLOTS * 8 options:MTLResourceStorageModeShared];
    d->samp_lin = util_sampler(d, 1); d->samp_pt = util_sampler(d, 0);
    if (!d->dummy[2] || !d->dummy[3] || !d->dummy[4] || !d->white || !d->white_cube || !d->vis || !d->samp_lin || !d->samp_pt) { rt_log("[d3d9] Metal resources not created"); return 0; }
    memset(d->vis.contents, 0, VIS_SLOTS * 8);
    d->n_ms = ms_counts(d->mtl, d->caps_ms_counts);
    return 1;
}
// (re)create the implicit swap chain, its back buffer and the automatic depth-stencil surface, and reset the state
static uint32_t dev_reset(Device *d, const uint32_t *pp, uint32_t focus) {
    commit(d);
    wait_serial(d, d->submitted);
    dev_drop_bindings(d);
    uint32_t err;
    if (!d->swap) {
        Swap *sw = swap_new(d, pp, focus, &err);
        if (!sw) return err;
        sw->o.com.refs = 0; sw->o.priv = 1;   // owned by the device
        sw->implicit = 1;
        d->swap = sw;
    } else {
        Swap *sw = d->swap;
        memcpy(sw->pp, pp, sizeof sw->pp);
        sw->hwnd = pp[7] ? pp[7] : focus;
        sw->layer = (__bridge CAMetalLayer *)rt_window_layer(sw->hwnd);
        if ((err = swap_make_bb(d, sw))) return err;
        layer_setup(sw);
    }
    if (d->auto_ds) { Surf *s = d->auto_ds; d->auto_ds = NULL; priv_unref(&s->o); }
    if (pp[9]) {
        uint32_t ms = pp[4] == 1 ? d->caps_ms_counts[pp[5]] : pp[4];
        Surf *s = surf_new(d, pp[0], pp[1], pp[10], USAGE_DEPTHSTENCIL, POOL_DEFAULT, ms, pp[5], 0, &err);
        if (!s) return err;
        s->o.com.refs = 0; s->o.priv = 1;   // owned by the device
        d->auto_ds = s;
    }
    state_defaults(&d->st, pp[9] != 0, pp[0], pp[1]);
    d->st.swvp = (d->behavior & 0x20) != 0;
    REBIND(d->rt[0], d->swap->bb);
    REBIND(d->ds, d->auto_ds);
    mark_dirty(d);
    d->in_scene = 0;
    memcpy(d->pp, pp, sizeof d->pp);
    return D3D_OK;
}
METHOD(d3d_CreateDevice) {
    uint32_t a = M(1), type = M(2), focus = M(3), beh = M(4), gpp = M(5), out = M(6);
    if (!out || !gpp) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    if (a != 0) return D3DERR_INVALIDCALL;
    if (type != 1) return D3DERR_NOTAVAILABLE;
    if (!(beh & 0xE0)) return D3DERR_INVALIDCALL;   // D3DCREATE_SOFTWARE / HARDWARE / MIXED_VERTEXPROCESSING
    Device *d = calloc(1, sizeof *d);
    if (!d) return E_OUTOFMEMORY_;
    obj_wrap(&d->o, &c_device, NULL, dev_destroy);
    d->o.last_public = dev_last_public;
    d->d3d = (Obj *)self; priv_ref(d->d3d);
    d->adapter = a; d->devtype = type; d->focus = focus; d->behavior = beh;
    uint32_t pp[14], err = D3DERR_NOTAVAILABLE;
    if (!dev_init_metal(d) || (err = pp_check(d, gpp, focus, pp)) || (err = dev_reset(d, pp, focus))) {
        obj_release(&d->o);
        return err;
    }
    rt_log("[d3d9] device on %s: %ux%u format %u, %s, %u samples, depth format %u", d->mtl.name.UTF8String, pp[0], pp[1], pp[2],
           pp[8] ? "windowed" : "full screen", pp[4], pp[9] ? pp[10] : 0);
    wr32(out, d->o.com.guest);
    return D3D_OK;
}

// ---------------- state blocks ----------------
#define MSET(a, i) ((a)[(i) >> 6] |= 1ull << ((i) & 63))
#define MHAS(a, i) (((a)[(i) >> 6] >> ((i) & 63)) & 1)
// the state that Set* calls change: the recording state block between BeginStateBlock and EndStateBlock
static State *wst(Device *d) { return d->rec ? &d->rec->st : &d->st; }
static Mask *wmk(Device *d) { return d->rec ? &d->rec->mk : NULL; }
static void changed(Device *d) { if (!d->rec) mark_dirty(d); }
static void mask_light(Mask *k, uint32_t idx) {
    for (uint32_t i = 0; i < k->nlight_idx; i++) if (k->light_idx[i] == idx) return;
    if (k->nlight_idx == k->caplight_idx) {
        uint32_t cap = k->caplight_idx ? k->caplight_idx * 2 : 8;
        if (cap > MAX_LIGHTS) return;
        uint32_t *q = realloc(k->light_idx, cap * sizeof *q);
        if (!q) rt_fatal("[d3d9] out of memory recording a state block");
        k->light_idx = q; k->caplight_idx = cap;
    }
    k->light_idx[k->nlight_idx++] = idx;
}
static const uint8_t rs_pixel[] = {7, 8, 9, 14, 15, 16, 19, 20, 23, 24, 25, 26, 36, 37, 38, 27, 195, 52, 53, 54, 55, 56, 57, 58, 59, 60,
    128, 129, 130, 131, 132, 133, 134, 135, 198, 199, 200, 201, 202, 203, 204, 205, 168, 171, 174, 175, 176, 185, 186, 187, 188, 189,
    190, 191, 192, 193, 194, 206, 207, 208, 209};
static const uint8_t rs_vertex[] = {22, 28, 34, 35, 36, 37, 38, 48, 139, 141, 140, 136, 137, 142, 148, 147, 145, 146, 151, 152, 154,
    155, 156, 157, 158, 159, 160, 161, 162, 163, 166, 167, 170, 172, 173, 178, 179, 180, 181, 182, 183, 184, 143, 29, 9};
static void mask_for(Mask *k, uint32_t type) {
    memset(k, 0, offsetof(Mask, light_idx));
    int all = type == 1, px = type == 2, vx = type == 3;
    if (all) {
        memset(k->rs, 0xFF, sizeof k->rs); memset(k->tss, 0xFF, sizeof k->tss);
        for (int s = 0; s < 20; s++) k->samp[s] = 0xFFFFFFFFu;
        k->tex = 0xFFFFF; k->streams = k->freq = 0xFFFF;
        memset(k->vsf, 0xFF, sizeof k->vsf); memset(k->psf, 0xFF, sizeof k->psf); memset(k->xf, 0xFF, sizeof k->xf);
        k->vsi = k->vsb = k->psi = k->psb = 0xFFFF;
        k->vs = k->ps = k->decl = k->ib = k->vp = k->scissor = k->material = k->npatch = 1; k->clip = 0xFF;
        k->lights_all = 1;
        return;
    }
    if (px) {
        for (size_t i = 0; i < sizeof rs_pixel; i++) MSET(k->rs, rs_pixel[i]);
        for (int s = 0; s < 8; s++) k->tss[s] = ~((1ull << TSS_TEXCOORDINDEX) | (1ull << TSS_TEXTURETRANSFORMFLAGS));
        for (int s = 0; s < 20; s++) k->samp[s] = ~(1u << SAMP_DMAPOFFSET);
        k->ps = 1; memset(k->psf, 0xFF, sizeof k->psf); k->psi = k->psb = 0xFFFF;
    }
    if (vx) {
        for (size_t i = 0; i < sizeof rs_vertex; i++) MSET(k->rs, rs_vertex[i]);
        for (int s = 0; s < 8; s++) k->tss[s] = (1ull << TSS_TEXCOORDINDEX) | (1ull << TSS_TEXTURETRANSFORMFLAGS);
        for (int s = 0; s < 20; s++) k->samp[s] = 1u << SAMP_DMAPOFFSET;
        k->vs = 1; k->decl = 1; k->freq = 0xFFFF; memset(k->vsf, 0xFF, sizeof k->vsf); k->vsi = k->vsb = 0xFFFF;
        k->lights_all = 1;
    }
}
static void copy_light(State *to, const Light *l) {
    Light *t = light_get(to, l->idx);
    if (!t) return;
    memcpy(t->data, l->data, sizeof t->data);
    light_enable(to, l->idx, l->enabled);
}
static void sb_transfer(State *to, State *from, const Mask *k) {
    for (int i = 0; i < 256; i++) if (MHAS(k->rs, i)) to->rs[i] = from->rs[i];
    for (int s = 0; s < 8; s++) if (k->tss[s]) for (int j = 0; j < 33; j++) if ((k->tss[s] >> j) & 1) to->tss[s][j] = from->tss[s][j];
    for (int s = 0; s < 20; s++) if (k->samp[s]) for (int j = 0; j < 14; j++) if ((k->samp[s] >> j) & 1) to->samp[s][j] = from->samp[s][j];
    for (int s = 0; s < 20; s++) if ((k->tex >> s) & 1) REBIND(to->tex[s], from->tex[s]);
    if (k->vs) REBIND(to->vs, from->vs);
    if (k->ps) REBIND(to->ps, from->ps);
    if (k->decl) { REBIND(to->decl, from->decl); to->fvf = from->fvf; }
    if (k->ib) REBIND(to->ib, from->ib);
    for (int s = 0; s < 16; s++) {
        if ((k->streams >> s) & 1) { REBIND(to->stream[s].vb, from->stream[s].vb); to->stream[s].off = from->stream[s].off; to->stream[s].stride = from->stream[s].stride; }
        if ((k->freq >> s) & 1) to->stream[s].freq = from->stream[s].freq;
    }
    for (int i = 0; i < 256; i++) if (MHAS(k->vsf, i)) memcpy(to->vsf[i], from->vsf[i], 16);
    for (int i = 0; i < 224; i++) if (MHAS(k->psf, i)) memcpy(to->psf[i], from->psf[i], 16);
    for (int i = 0; i < 16; i++) {
        if ((k->vsi >> i) & 1) memcpy(to->vsi[i], from->vsi[i], 16);
        if ((k->psi >> i) & 1) memcpy(to->psi[i], from->psi[i], 16);
        if ((k->vsb >> i) & 1) to->vsb[i] = from->vsb[i];
        if ((k->psb >> i) & 1) to->psb[i] = from->psb[i];
    }
    for (int i = 0; i < 512; i++) if (MHAS(k->xf, i)) memcpy(to->xf[i], from->xf[i], 64);
    if (k->vp) memcpy(to->vp, from->vp, sizeof to->vp);
    if (k->scissor) memcpy(to->scissor, from->scissor, sizeof to->scissor);
    if (k->material) memcpy(to->material, from->material, sizeof to->material);
    for (int i = 0; i < 8; i++) if ((k->clip >> i) & 1) memcpy(to->clip[i], from->clip[i], 16);
    if (k->npatch) to->npatch = from->npatch;
    if (k->lights_all) { for (uint32_t i = 0; i < from->nlights; i++) copy_light(to, &from->lights[i]); }
    else for (uint32_t i = 0; i < k->nlight_idx; i++) { Light *l = light_find(from, k->light_idx[i]); if (l) copy_light(to, l); }
}
static void sb_destroy(Obj *o) {
    SB *b = (SB *)o;
    state_unbind(&b->st);
    free(b->st.lights);
    free(b->mk.light_idx);
    free(b);
}
static SB *sb_new(Device *d) {
    SB *b = calloc(1, sizeof *b);
    if (!b) return NULL;
    state_defaults(&b->st, 0, 0, 0);
    obj_wrap(&b->o, &c_sb, d, sb_destroy);
    return b;
}
METHOD(sb_Capture) {
    SB *b = (SB *)self; Device *d = b->o.dev;
    if (d->rec) return D3DERR_INVALIDCALL;
    sb_transfer(&b->st, &d->st, &b->mk);
    return D3D_OK;
}
METHOD(sb_Apply) {
    SB *b = (SB *)self; Device *d = b->o.dev;
    if (d->rec) return D3DERR_INVALIDCALL;
    uint32_t srgb = d->st.rs[RS_SRGBWRITEENABLE];
    sb_transfer(&d->st, &b->st, &b->mk);
    if ((d->st.rs[RS_SRGBWRITEENABLE] != 0) != (srgb != 0)) targets_changing(d);
    mark_dirty(d);
    return D3D_OK;
}

// ---------------- device methods ----------------
#define DEVICE Device *d = (Device *)self
static Tex *tex_of(uint32_t g) { static ComClass *const cls[] = {&c_texture, &c_cube, &c_voltex}; return (Tex *)obj_of(g, cls, 3); }
static VB *vb_of(uint32_t g) { static ComClass *const cls[] = {&c_vb}; return (VB *)obj_of(g, cls, 1); }
static VB *ib_of(uint32_t g) { static ComClass *const cls[] = {&c_ib}; return (VB *)obj_of(g, cls, 1); }
static Shader *vs_of(uint32_t g) { static ComClass *const cls[] = {&c_vs}; return (Shader *)obj_of(g, cls, 1); }
static Shader *ps_of(uint32_t g) { static ComClass *const cls[] = {&c_ps}; return (Shader *)obj_of(g, cls, 1); }
static Decl *decl_of(uint32_t g) { static ComClass *const cls[] = {&c_decl}; return (Decl *)obj_of(g, cls, 1); }
// write an interface pointer with a new reference (0 for none)
static void put_obj(uint32_t out, Obj *o) {
    if (o) obj_addref(o);
    wr32(out, o ? o->com.guest : 0);
}

METHOD(dev_TestCooperativeLevel) { return D3D_OK; }
METHOD(dev_GetAvailableTextureMem) {
    DEVICE;
    uint64_t total = d->mtl.recommendedMaxWorkingSetSize, used = d->mtl.currentAllocatedSize;
    uint64_t a = total > used ? total - used : 0;
    if (a > 0x7FC00000u) a = 0x7FC00000u;
    return (uint32_t)(a & ~0xFFFFFull);
}
METHOD(dev_EvictManagedResources) { return D3D_OK; }
METHOD(dev_GetDirect3D) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; put_obj(M(1), d->d3d); return D3D_OK; }
METHOD(dev_GetDeviceCaps) { if (!M(1)) return D3DERR_INVALIDCALL; fill_caps(M(1), 1); return D3D_OK; }
static void display_mode(Device *d, Swap *sw, uint32_t p) {
    if (sw->pp[8]) { int w = 0, h = 0; rt_cocoa_screen_size(&w, &h); write_mode(p, (uint32_t)w, (uint32_t)h); }
    else write_mode(p, sw->pp[0], sw->pp[1]);
}
METHOD(dev_GetDisplayMode) { DEVICE; if (M(1) != 0 || !M(2)) return D3DERR_INVALIDCALL; display_mode(d, d->swap, M(2)); return D3D_OK; }
METHOD(dev_GetCreationParameters) {
    DEVICE; uint32_t p = M(1);
    if (!p) return D3DERR_INVALIDCALL;
    wr32(p, d->adapter); wr32(p + 4, d->devtype); wr32(p + 8, d->focus); wr32(p + 12, d->behavior);
    return D3D_OK;
}
METHOD(dev_SetCursorProperties) {
    DEVICE; int32_t hx = (int32_t)M(1), hy = (int32_t)M(2);
    Surf *s = surf_of(M(3));
    if (!s || s->tex->fmt != FMT_A8R8G8B8 || s->w > 256 || s->h > 256 || hx < 0 || hy < 0 || (uint32_t)hx >= s->w || (uint32_t)hy >= s->h)
        return D3DERR_INVALIDCALL;
    Tex *t = s->tex;
    uint32_t pitch = s->w * 4;
    uint8_t *px = malloc((size_t)pitch * s->h);
    if (!px) return E_OUTOFMEMORY_;
    if (t->sys) {
        const uint8_t *src = G2H(t->sys[s->face * t->levels + s->level]);
        memcpy(px, src, (size_t)pitch * s->h);
    } else tex_read(d, t, s->face, s->level, 0, 0, 0, s->w, s->h, 1, px, pitch, 0);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:s->w height:s->h mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> ct = [d->mtl newTextureWithDescriptor:td];
    if (!ct) { free(px); return D3DERR_OUTOFVIDEOMEMORY; }
    [ct replaceRegion:MTLRegionMake2D(0, 0, s->w, s->h) mipmapLevel:0 withBytes:px bytesPerRow:pitch];
    free(px);
    d->cursor = ct; d->cur_w = (int)s->w; d->cur_h = (int)s->h; d->hot_x = hx; d->hot_y = hy;
    return D3D_OK;
}
METHOD(dev_SetCursorPosition) {
    DEVICE;
    d->cur_x = (int32_t)M(1); d->cur_y = (int32_t)M(2);
    rt_window_cursor(d->swap ? d->swap->hwnd : 0, &d->last_mx, &d->last_my);
    return D3D_OK;
}
METHOD(dev_ShowCursor) { DEVICE; int was = d->cursor_show; d->cursor_show = M(1) != 0; return (uint32_t)was; }
METHOD(dev_CreateAdditionalSwapChain) {
    DEVICE; uint32_t gpp = M(1), out = M(2);
    if (!gpp || !out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    uint32_t pp[14], err = pp_check(d, gpp, d->focus, pp);
    if (err) return err;
    Swap *sw = swap_new(d, pp, d->focus, &err);
    if (!sw) return err;
    wr32(out, sw->o.com.guest);
    return D3D_OK;
}
METHOD(dev_GetSwapChain) {
    DEVICE;
    if (!M(2)) return D3DERR_INVALIDCALL;
    if (M(1) != 0) { wr32(M(2), 0); return D3DERR_INVALIDCALL; }
    put_obj(M(2), &d->swap->o);
    return D3D_OK;
}
METHOD(dev_GetNumberOfSwapChains) { return 1; }
METHOD(dev_Reset) {
    DEVICE; uint32_t gpp = M(1);
    if (!gpp || d->rec) return D3DERR_INVALIDCALL;
    uint32_t pp[14], err = pp_check(d, gpp, d->focus, pp);
    if (err) return err;
    err = dev_reset(d, pp, d->focus);
    if (err) rt_log("[d3d9] Reset to %ux%u failed: 0x%x", pp[0], pp[1], err);
    return err;
}
METHOD(dev_Present) { DEVICE; uint32_t r = swap_present(d, d->swap, M(1), M(2), M(3)); return r; }
static uint32_t get_bb(Swap *sw, uint32_t idx, uint32_t out) {
    if (!out) return D3DERR_INVALIDCALL;
    if (idx >= sw->pp[3]) { wr32(out, 0); return D3DERR_INVALIDCALL; }
    if (idx > 0) LOG_ONCE("[d3d9] back buffer %u is the same surface as back buffer 0", idx);
    put_obj(out, &sw->bb->o);
    return D3D_OK;
}
METHOD(dev_GetBackBuffer) { DEVICE; if (M(1) != 0) return D3DERR_INVALIDCALL; return get_bb(d->swap, M(2), M(4)); }
static void raster_status(Swap *sw, uint32_t p) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    uint64_t ns = mach_absolute_time() * tb.numer / tb.denom, period = 1000000000ull / 60;
    uint32_t lines = sw->pp[1] + 45, line = (uint32_t)((ns % period) * lines / period);
    wr32(p, line >= sw->pp[1] ? 1 : 0);
    wr32(p + 4, line >= sw->pp[1] ? 0 : line);
}
METHOD(dev_GetRasterStatus) { DEVICE; if (M(1) != 0 || !M(2)) return D3DERR_INVALIDCALL; raster_status(d->swap, M(2)); return D3D_OK; }
METHOD(dev_SetDialogBoxMode) { return D3D_OK; }
METHOD(dev_SetGammaRamp) {
    DEVICE;
    if (M(1) == 0 && M(3)) memcpy(d->swap->ramp, G2H(M(3)), sizeof d->swap->ramp);
    return 0;
}
METHOD(dev_GetGammaRamp) {
    DEVICE;
    if (M(1) == 0 && M(2)) memcpy(G2H(M(2)), d->swap->ramp, sizeof d->swap->ramp);
    return 0;
}
static uint32_t create_tex(Device *d, uint32_t w, uint32_t h, uint32_t dd, uint32_t levels, uint32_t usage, uint32_t fmt,
                           uint32_t pool, int cube, int volume, uint32_t out, uint32_t shared) {
    if (!out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    if (shared || pool > POOL_SCRATCH) return D3DERR_INVALIDCALL;
    uint32_t err;
    Tex *t = tex_new(d, w, h, dd, levels, usage, fmt, pool, cube, volume, 1, 0, 0, 0, &err);
    if (!t) return err;
    obj_wrap(&t->o, volume ? &c_voltex : cube ? &c_cube : &c_texture, d, tex_destroy);
    t->o.rtype = volume ? RTYPE_VOLUMETEXTURE : cube ? RTYPE_CUBETEXTURE : RTYPE_TEXTURE;
    wr32(out, t->o.com.guest);
    return D3D_OK;
}
METHOD(dev_CreateTexture) { DEVICE; return create_tex(d, M(1), M(2), 1, M(3), M(4), M(5), M(6), 0, 0, M(7), M(8)); }
METHOD(dev_CreateVolumeTexture) { DEVICE; return create_tex(d, M(1), M(2), M(3), M(4), M(5), M(6), M(7), 0, 1, M(8), M(9)); }
METHOD(dev_CreateCubeTexture) { DEVICE; return create_tex(d, M(1), M(1), 1, M(2), M(3), M(4), M(5), 1, 0, M(6), M(7)); }
static uint32_t create_buf(Device *d, uint32_t len, uint32_t usage, uint32_t fmt, uint32_t pool, uint32_t out, uint32_t shared, int index) {
    if (!out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    if (shared || !len || pool > POOL_SCRATCH || pool == POOL_SCRATCH) return D3DERR_INVALIDCALL;
    if (index && fmt != FMT_INDEX16 && fmt != FMT_INDEX32) return D3DERR_INVALIDCALL;
    VB *b = calloc(1, sizeof *b);
    if (!b) return E_OUTOFMEMORY_;
    if (!store_alloc(d, len, &b->st)) { free(b); return D3DERR_OUTOFVIDEOMEMORY; }
    b->len = len; b->usage = usage; b->fmt = index ? fmt : FMT_VERTEXDATA; b->pool = pool;
    obj_wrap(&b->o, index ? &c_ib : &c_vb, d, vb_destroy);
    b->o.rtype = index ? RTYPE_INDEXBUFFER : RTYPE_VERTEXBUFFER;
    b->fvf = index ? 0 : fmt;
    wr32(out, b->o.com.guest);
    return D3D_OK;
}
METHOD(dev_CreateVertexBuffer) { DEVICE; return create_buf(d, M(1), M(2), M(3), M(4), M(5), M(6), 0); }
METHOD(dev_CreateIndexBuffer) { DEVICE; return create_buf(d, M(1), M(2), M(3), M(4), M(5), M(6), 1); }
static int ms_valid(Device *d, uint32_t type, uint32_t q, uint32_t *count) {
    if (type == 0) { *count = 1; return 1; }
    if (type == 1) { if (q >= d->n_ms) return 0; *count = d->caps_ms_counts[q]; return 1; }
    for (uint32_t i = 0; i < d->n_ms; i++) if (d->caps_ms_counts[i] == type) { *count = type; return q == 0; }
    return 0;
}
static uint32_t create_surf(Device *d, uint32_t w, uint32_t h, uint32_t fmt, uint32_t usage, uint32_t pool, uint32_t mst, uint32_t q,
                            int lockable, uint32_t out, uint32_t shared) {
    if (!out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    uint32_t count;
    if (shared || !ms_valid(d, mst, q, &count)) return D3DERR_INVALIDCALL;
    uint32_t err;
    Surf *s = surf_new(d, w, h, fmt, usage, pool, count, q, lockable, &err);
    if (!s) return err;
    wr32(out, s->o.com.guest);
    return D3D_OK;
}
METHOD(dev_CreateRenderTarget) { DEVICE; return create_surf(d, M(1), M(2), M(3), USAGE_RENDERTARGET, POOL_DEFAULT, M(4), M(5), M(6) != 0, M(7), M(8)); }
METHOD(dev_CreateDepthStencilSurface) { DEVICE; return create_surf(d, M(1), M(2), M(3), USAGE_DEPTHSTENCIL, POOL_DEFAULT, M(4), M(5), 0, M(7), M(8)); }
METHOD(dev_CreateOffscreenPlainSurface) {
    DEVICE;
    if (M(4) == POOL_MANAGED) return D3DERR_INVALIDCALL;
    return create_surf(d, M(1), M(2), M(3), 0, M(4), 0, 0, 1, M(5), M(6));
}
METHOD(dev_UpdateSurface) {
    DEVICE; Surf *s = surf_of(M(1)), *t = surf_of(M(3));
    if (!s || !t) return D3DERR_INVALIDCALL;
    return update_surface(d, s, M(2), t, M(4));
}
METHOD(dev_UpdateTexture) {
    DEVICE; Tex *s = tex_of(M(1)), *t = tex_of(M(2));
    if (!s || !t) return D3DERR_INVALIDCALL;
    return update_texture(d, s, t);
}
METHOD(dev_GetRenderTargetData) {
    DEVICE; Surf *s = surf_of(M(1)), *t = surf_of(M(2));
    if (!s || !t) return D3DERR_INVALIDCALL;
    return get_rt_data(d, s, t);
}
static uint32_t front_data(Device *d, Swap *sw, Surf *t) {
    Tex *dt = t->tex;
    if (!dt->sys || dt->fmt != FMT_A8R8G8B8) return D3DERR_INVALIDCALL;
    Tex *bt = sw->bb->tex;
    uint8_t *dst = G2H(dt->sys[t->face * dt->levels + t->level]);
    uint32_t dpitch = t->w * 4;
    memset(dst, 0, (size_t)dpitch * t->h);
    if (!sw->front) return D3D_OK;   // nothing presented yet: black
    uint32_t w = bt->w < t->w ? bt->w : t->w, h = bt->h < t->h ? bt->h : t->h;
    if (bt->w != t->w || bt->h != t->h) LOG_ONCE("[d3d9] GetFrontBufferData: %ux%u front buffer copied into a %ux%u surface", bt->w, bt->h, t->w, t->h);
    uint32_t bpp = bt->f->bpp, spitch = bt->w * bpp;
    id<MTLBuffer> b = [d->mtl newBufferWithLength:(NSUInteger)spitch * bt->h options:MTLResourceStorageModeShared];
    if (!b) return E_OUTOFMEMORY_;
    [get_blit(d) copyFromTexture:sw->front sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(bt->w, bt->h, 1)
                        toBuffer:b destinationOffset:0 destinationBytesPerRow:spitch destinationBytesPerImage:(NSUInteger)spitch * bt->h];
    wait_serial(d, cur_serial(d));
    const uint8_t *src = b.contents;
    for (uint32_t y = 0; y < h; y++) {
        uint8_t *o = dst + (size_t)y * dpitch;
        const uint8_t *i = src + (size_t)y * spitch;
        for (uint32_t x = 0; x < w; x++) {
            if (bpp == 4) { memcpy(o + x * 4, i + x * 4, 4); o[x * 4 + 3] = 0xFF; }
            else if (bpp == 8 && bt->f->mtl == MTLPixelFormatRGBA16Float) {   // d3d9_enh_scene_target -> B, G, R, A bytes
                _Float16 v[4]; memcpy(v, i + x * 8, 8);
                for (int c = 0; c < 3; c++) {
                    float q = (float)v[c];
                    q = q > 0.0f ? (q < 1.0f ? q : 1.0f) : 0.0f;   // NaN -> 0
                    o[x * 4 + 2 - c] = (uint8_t)(q * 255.0f + 0.5f);
                }
                o[x * 4 + 3] = 0xFF;
            } else if (bpp == 8) {   // RGBA16Unorm (rt_enh.h reduced banding) -> B, G, R, A bytes
                uint16_t v[4]; memcpy(v, i + x * 8, 8);
                for (int c = 0; c < 3; c++) o[x * 4 + 2 - c] = (uint8_t)(((uint32_t)v[c] * 255u + 32767u) / 65535u);
                o[x * 4 + 3] = 0xFF;
            } else {
                uint16_t v; memcpy(&v, i + x * 2, 2);
                uint32_t r = (v >> 11) & 31, g = (v >> 5) & 63, bl = v & 31;
                o[x * 4] = (uint8_t)(bl * 255 / 31); o[x * 4 + 1] = (uint8_t)(g * 255 / 63); o[x * 4 + 2] = (uint8_t)(r * 255 / 31); o[x * 4 + 3] = 0xFF;
            }
        }
    }
    return D3D_OK;
}
METHOD(dev_GetFrontBufferData) { DEVICE; Surf *t = surf_of(M(2)); if (M(1) != 0 || !t) return D3DERR_INVALIDCALL; return front_data(d, d->swap, t); }
METHOD(dev_StretchRect) {
    DEVICE; Surf *s = surf_of(M(1)), *t = surf_of(M(3));
    if (!s || !t) return D3DERR_INVALIDCALL;
    if (s->swap || t->swap || (enh_st.on && d->enh_color && s->tex->mtl == d->enh_color)) enh_apply(d);
    return stretch_rect(d, s, M(2), t, M(4), M(5));
}
METHOD(dev_ColorFill) { DEVICE; Surf *s = surf_of(M(1)); if (!s) return D3DERR_INVALIDCALL; return color_fill(d, s, M(2), M(3)); }
METHOD(dev_SetRenderTarget) {
    DEVICE; uint32_t i = M(1);
    if (i >= 4) return D3DERR_INVALIDCALL;
    Surf *s = M(2) ? surf_of(M(2)) : NULL;
    if (M(2) && !s) return D3DERR_INVALIDCALL;
    if (!s && i == 0) return D3DERR_INVALIDCALL;
    if (s && (!s->tex->mtl || !(s->tex->usage & USAGE_RENDERTARGET) || s->volume)) return D3DERR_INVALIDCALL;
    if (!enh_st.on && s != d->rt[i] && !(i == 0 && s && (s->swap || enh_is_light_target(s)))) enh_apply(d);
    targets_changing(d);
    REBIND(d->rt[i], s);
    if (i == 0) {
        State *S = &d->st;
        S->vp[0] = S->vp[1] = 0; S->vp[2] = s->w; S->vp[3] = s->h; S->vp[4] = 0; S->vp[5] = ubits(1.0f);
        S->scissor[0] = S->scissor[1] = 0; S->scissor[2] = (int32_t)s->w; S->scissor[3] = (int32_t)s->h;
    }
    mark_dirty(d);
    return D3D_OK;
}
METHOD(dev_GetRenderTarget) {
    DEVICE; uint32_t i = M(1), out = M(2);
    if (i >= 4 || !out) return D3DERR_INVALIDCALL;
    put_obj(out, d->rt[i] ? &d->rt[i]->o : NULL);
    return d->rt[i] ? D3D_OK : D3DERR_NOTFOUND;
}
METHOD(dev_SetDepthStencilSurface) {
    DEVICE; Surf *s = M(1) ? surf_of(M(1)) : NULL;
    if (M(1) && (!s || !s->tex->f->kind)) return D3DERR_INVALIDCALL;
    // the scene ends when its depth buffer is replaced or removed while the back buffer is the target; binding a
    // depth buffer where there was none does not end it (the game binds its scene depth buffer again during the scene)
    if (!enh_st.on && s != d->ds && d->rt[0] && d->rt[0]->swap && d->ds && d->ds->tex->mtl == d->enh_depth) enh_apply(d);
    targets_changing(d);
    REBIND(d->ds, s);
    mark_dirty(d);
    return D3D_OK;
}
METHOD(dev_GetDepthStencilSurface) {
    DEVICE; uint32_t out = M(1);
    if (!out) return D3DERR_INVALIDCALL;
    put_obj(out, d->ds ? &d->ds->o : NULL);
    return d->ds ? D3D_OK : D3DERR_NOTFOUND;
}
METHOD(dev_BeginScene) { DEVICE; if (d->in_scene) return D3DERR_INVALIDCALL; d->in_scene = 1; return D3D_OK; }
METHOD(dev_EndScene) { DEVICE; if (!d->in_scene) return D3DERR_INVALIDCALL; d->in_scene = 0; return D3D_OK; }
METHOD(dev_Clear) {
    DEVICE; uint32_t count = M(1), rects = M(2), flags = M(3) & 7, color = M(4), stencil = M(6);
    float z = MF(5);
    if (rects && !count) rects = 0;
    if (!rects && count) return D3DERR_INVALIDCALL;
    if ((flags & 6) && !d->ds) return D3DERR_INVALIDCALL;
    if ((flags & 4) && d->ds->tex->f->kind != 2) flags &= ~4u;
    if (!flags) return D3D_OK;
    if (!enh_st.on && (flags & 2) && d->rt[0] && d->rt[0]->swap) enh_apply(d);
    // d3d9_enh_scene_target: a clear of the scene depth buffer after the scene draws of the frame (Unreal Engine 3
    // clears it before the foreground layer, the first-person weapon) ends the scene: the passes run while the
    // depth buffer still holds the scene
    if (enh_st.on && (flags & 2) && d->enh_depth && d->ds->tex->mtl == d->enh_depth) enh_apply(d);
    // temporal anti-aliasing: a clear of the scene depth buffer after the motion vectors of the frame; the draws after
    // it (the foreground) get the motion 0 (enh_post_draw)
    if (enh_st.on && (flags & 2) && d->taa_mv_frame == d->frame + 1 && d->taa_ds && d->ds->tex->mtl == d->taa_ds)
        d->taa_fore_frame = d->frame + 1;
    // a clear of the scene target's color after the passes: the game draws a new scene into it in the same frame
    // (some frames draw another view first); the passes run again at the end of that scene
    if (enh_st.on && (flags & 1) && enh_is_scene_target(d, d->rt[0]) && d->enh_done == d->frame + 1) d->enh_done = 0;
    State *S = &d->st;
    Surf *t0 = d->rt[0];
    int64_t W = t0->w, H = t0->h;
    int64_t x0 = S->vp[0], y0 = S->vp[1], x1 = (int64_t)S->vp[0] + S->vp[2], y1 = (int64_t)S->vp[1] + S->vp[3];
    if (S->rs[RS_SCISSORTESTENABLE]) {
        if (S->scissor[0] > x0) x0 = S->scissor[0];
        if (S->scissor[1] > y0) y0 = S->scissor[1];
        if (S->scissor[2] < x1) x1 = S->scissor[2];
        if (S->scissor[3] < y1) y1 = S->scissor[3];
    }
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > W) x1 = W;
    if (y1 > H) y1 = H;
    if (x1 <= x0 || y1 <= y0) return D3D_OK;
    float col[4]; color4(color, col);
    z = z < 0.0f ? 0.0f : z > 1.0f ? 1.0f : z;
    int full = !rects && x0 == 0 && y0 == 0 && x1 == W && y1 == H &&
               (!(flags & 6) || (d->ds->w == (uint32_t)W && d->ds->h == (uint32_t)H));
    if (full) {
        // a clear of whole targets becomes the load action of the next render pass
        end_pass(d);
        if (!d->pend.active) d->pend.flags = 0;
        d->pend.active = 1;
        d->pend.flags |= flags;
        if (flags & 1) memcpy(d->pend.color, col, sizeof col);
        if (flags & 2) d->pend.z = z;
        if (flags & 4) d->pend.stencil = stencil;
        return D3D_OK;
    }
    for (uint32_t i = 0; i < (rects ? count : 1); i++) {
        int64_t a0 = x0, b0 = y0, a1 = x1, b1 = y1;
        if (rects) {
            int32_t r[4]; memcpy(r, G2H(rects + 16 * i), 16);
            if (r[0] > a0) a0 = r[0];
            if (r[1] > b0) b0 = r[1];
            if (r[2] < a1) a1 = r[2];
            if (r[3] < b1) b1 = r[3];
            if (a1 <= a0 || b1 <= b0) continue;
        }
        const Tex *ct = t0->tex;   // the storage of the target can have another size than its Direct3D size
        clear_quad(d, flags, col, z, stencil, (int32_t)st_c(ct, a0), (int32_t)st_c(ct, b0), (int32_t)st_c(ct, a1), (int32_t)st_c(ct, b1));
    }
    d->cur_pso = nil; d->cur_dss = nil;
    return D3D_OK;
}
static int xf_index(uint32_t st) { return st < 512 ? (int)st : -1; }
METHOD(dev_SetTransform) {
    DEVICE; int i = xf_index(M(1));
    if (i < 0 || !M(2)) return D3DERR_INVALIDCALL;
    State *S = wst(d); memcpy(S->xf[i], G2H(M(2)), 64);
    if (d->rec) MSET(d->rec->mk.xf, i);
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetTransform) {
    DEVICE; int i = xf_index(M(1));
    if (i < 0 || !M(2)) return D3DERR_INVALIDCALL;
    memcpy(G2H(M(2)), d->st.xf[i], 64);
    return D3D_OK;
}
METHOD(dev_MultiplyTransform) {
    DEVICE; int i = xf_index(M(1));
    if (i < 0 || !M(2)) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    float m_[16]; memcpy(m_, G2H(M(2)), 64);
    mat_mul(S->xf[i], m_, S->xf[i]);
    if (d->rec) MSET(d->rec->mk.xf, i);
    changed(d);
    return D3D_OK;
}
METHOD(dev_SetViewport) {
    DEVICE;
    if (!M(1)) return D3DERR_INVALIDCALL;
    uint32_t v[6]; memcpy(v, G2H(M(1)), 24);
    if (!v[2] || !v[3]) return D3DERR_INVALIDCALL;
    State *S = wst(d); memcpy(S->vp, v, sizeof v);
    if (d->rec) d->rec->mk.vp = 1;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetViewport) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; memcpy(G2H(M(1)), d->st.vp, 24); return D3D_OK; }
METHOD(dev_SetMaterial) {
    DEVICE;
    if (!M(1)) return D3DERR_INVALIDCALL;
    State *S = wst(d); memcpy(S->material, G2H(M(1)), sizeof S->material);
    if (d->rec) d->rec->mk.material = 1;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetMaterial) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; memcpy(G2H(M(1)), d->st.material, sizeof d->st.material); return D3D_OK; }
METHOD(dev_SetLight) {
    DEVICE; uint32_t idx = M(1), p = M(2);
    if (!p) return D3DERR_INVALIDCALL;
    uint32_t v[26]; memcpy(v, G2H(p), sizeof v);
    if (v[0] < 1 || v[0] > 3) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    Light *l = light_get(S, idx);
    if (!l) return E_OUTOFMEMORY_;
    memcpy(l->data, v, sizeof v);
    if (d->rec) mask_light(&d->rec->mk, idx);
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetLight) {
    DEVICE; Light *l = light_find(&d->st, M(1));
    if (!l || !M(2)) return D3DERR_INVALIDCALL;
    memcpy(G2H(M(2)), l->data, sizeof l->data);
    return D3D_OK;
}
METHOD(dev_LightEnable) {
    DEVICE; State *S = wst(d);
    light_enable(S, M(1), M(2) != 0);
    if (d->rec) mask_light(&d->rec->mk, M(1));
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetLightEnable) {
    DEVICE; Light *l = light_find(&d->st, M(1));
    if (!l || !M(2)) return D3DERR_INVALIDCALL;
    wr32(M(2), l->enabled ? 128 : 0);
    return D3D_OK;
}
METHOD(dev_SetClipPlane) {
    DEVICE; uint32_t i = M(1);
    if (i >= 8 || !M(2)) return D3DERR_INVALIDCALL;
    State *S = wst(d); memcpy(S->clip[i], G2H(M(2)), 16);
    if (d->rec) d->rec->mk.clip |= (uint8_t)(1u << i);
    return D3D_OK;
}
METHOD(dev_GetClipPlane) {
    DEVICE; uint32_t i = M(1);
    if (i >= 8 || !M(2)) return D3DERR_INVALIDCALL;
    memcpy(G2H(M(2)), d->st.clip[i], 16);
    return D3D_OK;
}
METHOD_NP(dev_SetRenderState) {
    DEVICE; uint32_t s = M(1), v = M(2);
    if (s >= 256) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    if (!d->rec && s == RS_SRGBWRITEENABLE && (S->rs[s] != 0) != (v != 0)) targets_changing(d);
    S->rs[s] = v;
    if (d->rec) MSET(d->rec->mk.rs, s);
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetRenderState) {
    DEVICE; uint32_t s = M(1);
    if (s >= 256 || !M(2)) return D3DERR_INVALIDCALL;
    wr32(M(2), d->st.rs[s]);
    return D3D_OK;
}
METHOD(dev_CreateStateBlock) {
    DEVICE; uint32_t type = M(1), out = M(2);
    if (!out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    if (type < 1 || type > 3 || d->rec) return D3DERR_INVALIDCALL;
    SB *b = sb_new(d);
    if (!b) return E_OUTOFMEMORY_;
    b->type = type;
    mask_for(&b->mk, type);
    sb_transfer(&b->st, &d->st, &b->mk);
    wr32(out, b->o.com.guest);
    return D3D_OK;
}
METHOD(dev_BeginStateBlock) {
    DEVICE;
    if (d->rec) return D3DERR_INVALIDCALL;
    SB *b = sb_new(d);
    if (!b) return E_OUTOFMEMORY_;
    b->o.com.refs = 0; b->o.priv = 1;   // held by the device until EndStateBlock
    d->rec = b;
    return D3D_OK;
}
METHOD(dev_EndStateBlock) {
    DEVICE; uint32_t out = M(1);
    if (!out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    if (!d->rec) return D3DERR_INVALIDCALL;
    SB *b = d->rec; d->rec = NULL;
    b->o.com.refs = 1; b->o.priv = 0;
    wr32(out, b->o.com.guest);
    return D3D_OK;
}
METHOD(dev_SetClipStatus) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; memcpy(d->st.clipstatus, G2H(M(1)), 8); return D3D_OK; }
METHOD(dev_GetClipStatus) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; memcpy(G2H(M(1)), d->st.clipstatus, 8); return D3D_OK; }
METHOD(dev_GetTexture) {
    DEVICE; int s = sampler_index(M(1));
    if (s < 0 || !M(2)) return D3DERR_INVALIDCALL;
    put_obj(M(2), d->st.tex[s]);
    return D3D_OK;
}
METHOD_NP(dev_SetTexture) {
    DEVICE; int s = sampler_index(M(1));
    if (s < 0) return D3DERR_INVALIDCALL;
    Tex *t = M(2) ? tex_of(M(2)) : NULL;
    if (M(2) && !t) return D3DERR_INVALIDCALL;
    if (t && !t->mtl) { LOG_ONCE("[d3d9] SetTexture of a SYSTEMMEM or SCRATCH texture: the stage reads no texture"); t = NULL; }
    State *S = wst(d);
    REBIND(S->tex[s], t);
    if (d->rec) d->rec->mk.tex |= 1u << s;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetTextureStageState) {
    DEVICE; uint32_t st = M(1), ty = M(2);
    if (st >= 8 || ty >= 33 || !M(3)) return D3DERR_INVALIDCALL;
    wr32(M(3), d->st.tss[st][ty]);
    return D3D_OK;
}
METHOD(dev_SetTextureStageState) {
    DEVICE; uint32_t st = M(1), ty = M(2);
    if (st >= 8 || ty >= 33) return D3DERR_INVALIDCALL;
    State *S = wst(d); S->tss[st][ty] = M(3);
    if (d->rec) d->rec->mk.tss[st] |= 1ull << ty;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetSamplerState) {
    DEVICE; int s = sampler_index(M(1)); uint32_t ty = M(2);
    if (s < 0 || ty >= 14 || !M(3)) return D3DERR_INVALIDCALL;
    wr32(M(3), d->st.samp[s][ty]);
    return D3D_OK;
}
METHOD_NP(dev_SetSamplerState) {
    DEVICE; int s = sampler_index(M(1)); uint32_t ty = M(2);
    if (s < 0 || ty >= 14) return D3DERR_INVALIDCALL;
    State *S = wst(d); S->samp[s][ty] = M(3);
    if (d->rec) d->rec->mk.samp[s] |= 1u << ty;
    changed(d);
    return D3D_OK;
}
METHOD(dev_ValidateDevice) { if (M(1)) wr32(M(1), 1); return D3D_OK; }
#define MAX_PALETTES 4096u
METHOD(dev_SetPaletteEntries) {
    DEVICE; uint32_t n = M(1), p = M(2);
    if (n >= MAX_PALETTES || !p) return D3DERR_INVALIDCALL;
    if (n >= d->npal) {
        if (n >= d->cappal) {
            uint32_t cap = d->cappal ? d->cappal : 16;
            while (cap <= n) cap *= 2;
            void *q = realloc(d->pal, cap * sizeof *d->pal);
            if (!q) return E_OUTOFMEMORY_;
            d->pal = q; d->cappal = cap;
        }
        memset(&d->pal[d->npal], 0, (n + 1 - d->npal) * sizeof *d->pal);
        d->npal = n + 1;
    }
    memcpy(d->pal[n].e, G2H(p), 1024);
    d->pal[n].n = 1;
    return D3D_OK;
}
METHOD(dev_GetPaletteEntries) {
    DEVICE; uint32_t n = M(1), p = M(2);
    if (n >= d->npal || !d->pal[n].n || !p) return D3DERR_INVALIDCALL;
    memcpy(G2H(p), d->pal[n].e, 1024);
    return D3D_OK;
}
METHOD(dev_SetCurrentTexturePalette) { DEVICE; d->st.cur_palette = M(1); return D3D_OK; }
METHOD(dev_GetCurrentTexturePalette) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; wr32(M(1), d->st.cur_palette); return D3D_OK; }
METHOD(dev_SetScissorRect) {
    DEVICE;
    if (!M(1)) return D3DERR_INVALIDCALL;
    State *S = wst(d); memcpy(S->scissor, G2H(M(1)), 16);
    if (d->rec) d->rec->mk.scissor = 1;
    return D3D_OK;
}
METHOD(dev_GetScissorRect) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; memcpy(G2H(M(1)), d->st.scissor, 16); return D3D_OK; }
METHOD(dev_SetSoftwareVertexProcessing) { DEVICE; d->st.swvp = M(1) != 0; return D3D_OK; }
METHOD(dev_GetSoftwareVertexProcessing) { DEVICE; return (uint32_t)d->st.swvp; }
METHOD(dev_SetNPatchMode) {
    DEVICE; State *S = wst(d); S->npatch = MF(1);
    if (d->rec) d->rec->mk.npatch = 1;
    if (S->npatch != 0.0f) LOG_ONCE("[d3d9] N-patches are not supported: geometry is drawn untessellated");
    return D3D_OK;
}
METHOD(dev_GetNPatchMode) { DEVICE; FPUSH(d->st.npatch); return 0; }

static uint32_t draw_up(Device *d, uint32_t pt, uint32_t prims, uint32_t data, uint32_t stride, int indexed, uint32_t minv,
                        uint32_t numv, uint32_t idx, uint32_t ifmt) {
    MTLPrimitiveType mt; uint32_t n;
    if (!data || !stride || !prim_count(pt, prims, &mt, &n)) return D3DERR_INVALIDCALL;
    if (!prims) return D3D_OK;
    if (prims > 0x555555u) return D3DERR_INVALIDCALL;
    uint64_t verts = indexed ? (uint64_t)minv + numv : n;
    uint64_t vbytes = verts * stride;
    if (vbytes > (64u << 20)) return D3DERR_INVALIDCALL;
    UpStream up;
    void *vp = ring_alloc(d, (uint32_t)vbytes, &up.buf, &up.off);
    memcpy(vp, G2H(data), (size_t)vbytes);
    up.stride = stride; up.on = 1;
    uint32_t r;
    if (indexed) {
        if (!idx || (ifmt != FMT_INDEX16 && ifmt != FMT_INDEX32)) return D3DERR_INVALIDCALL;
        int i32 = ifmt == FMT_INDEX32;
        uint32_t ibytes = n * (i32 ? 4u : 2u);
        __unsafe_unretained id<MTLBuffer> ib; uint32_t io;
        void *ip = ring_alloc(d, ibytes, &ib, &io);
        memcpy(ip, G2H(idx), ibytes);
        r = draw(d, pt, prims, 1, 0, 0, ib, io, i32, G2H(idx), &up);
    } else r = draw(d, pt, prims, 0, 0, 0, nil, 0, 0, NULL, &up);
    // Direct3D 9 unbinds stream 0 (and the indices) after a user-pointer draw
    State *S = &d->st;
    REBIND(S->stream[0].vb, NULL); S->stream[0].off = 0; S->stream[0].stride = 0;
    if (indexed) REBIND(S->ib, NULL);
    return r;
}
// Occlusion queries: the game reads the results of the queries of a frame at the start of the next frame, and waits
// for them. A query completes with its command buffer. Without a commit before Present, the results thus come only
// when the GPU has finished the whole frame, and the CPU waits for all of the GPU work of the frame. The first draw
// after the queries (outside a query) therefore commits the command buffer that holds them: the GPU starts the
// queries and the work before them while the CPU records the rest of the frame. It is called before the draw puts
// data into the draw data ring, so that the data of the draw goes with the command buffer of the draw.
static void q_flush_check(Device *d) {
    if (!d->q_flush || d->occl || !d->cmd) return;
    commit(d);
}
METHOD(dev_DrawPrimitive) { DEVICE; q_flush_check(d); return draw(d, M(1), M(3), 0, M(2), 0, nil, 0, 0, NULL, NULL); }
METHOD(dev_DrawIndexedPrimitive) {
    DEVICE; q_flush_check(d); uint32_t pt = M(1), start = M(5), prims = M(6); int32_t base = (int32_t)M(2);
    VB *ib = d->st.ib;
    if (!ib) return D3DERR_INVALIDCALL;
    MTLPrimitiveType mt; uint32_t n;
    if (!prim_count(pt, prims, &mt, &n)) return D3DERR_INVALIDCALL;
    int i32 = ib->fmt == FMT_INDEX32;
    uint64_t end = ((uint64_t)start + n) * (i32 ? 4u : 2u);
    if (end > ib->len) { LOG_ONCE("[d3d9] DrawIndexedPrimitive reads past the end of the index buffer"); return D3DERR_INVALIDCALL; }
    uint32_t r = draw(d, pt, prims, 1, start, base, (__bridge id<MTLBuffer>)ib->st.buf, ib->st.off, i32, G2H(ib->st.g), NULL);
    if (d->cmd) ib->last_use = d->serial;
    return r;
}
METHOD(dev_DrawPrimitiveUP) { DEVICE; q_flush_check(d); return draw_up(d, M(1), M(2), M(3), M(4), 0, 0, 0, 0, 0); }
METHOD(dev_DrawIndexedPrimitiveUP) { DEVICE; q_flush_check(d); return draw_up(d, M(1), M(4), M(7), M(8), 1, M(2), M(3), M(5), M(6)); }
METHOD(dev_ProcessVertices) { LOG_ONCE("[d3d9] ProcessVertices is not supported"); return D3DERR_INVALIDCALL; }
METHOD(dev_CreateVertexDeclaration) {
    DEVICE; uint32_t p = M(1), out = M(2);
    if (!p || !out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    Decl *dc = calloc(1, sizeof *dc);
    if (!dc) return E_OUTOFMEMORY_;
    uint32_t n = 0;
    for (;; n++) {
        if (n == 64) { free(dc); return D3DERR_INVALIDCALL; }
        const uint8_t *e = G2H(p + 8 * n);
        uint16_t stream, off; memcpy(&stream, e, 2); memcpy(&off, e + 2, 2);
        if (stream == 0xFF && e[4] == DT_UNUSED) break;
        if (stream > 15 || e[4] >= DT_UNUSED || e[6] > DU_SAMPLE) { free(dc); return D3DERR_INVALIDCALL; }
        dc->el[n].stream = stream; dc->el[n].offset = off; dc->el[n].type = e[4]; dc->el[n].method = e[5];
        dc->el[n].usage = e[6]; dc->el[n].index = e[7];
    }
    dc->n = n;
    obj_wrap(&dc->o, &c_decl, d, decl_destroy);
    wr32(out, dc->o.com.guest);
    return D3D_OK;
}
METHOD_NP(dev_SetVertexDeclaration) {
    DEVICE; Decl *dc = M(1) ? decl_of(M(1)) : NULL;
    if (M(1) && !dc) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    REBIND(S->decl, dc);
    S->fvf = dc ? dc->fvf : 0;
    if (d->rec) d->rec->mk.decl = 1;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetVertexDeclaration) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; put_obj(M(1), d->st.decl ? &d->st.decl->o : NULL); return D3D_OK; }
#define MAX_FVF_DECLS 1024u
METHOD(dev_SetFVF) {
    DEVICE; uint32_t fvf = M(1);
    State *S = wst(d);
    if (!fvf) { S->fvf = 0; if (d->rec) d->rec->mk.decl = 1; return D3D_OK; }
    Decl *dc = NULL;
    for (uint32_t i = 0; i < d->nfvfd; i++) if (d->fvfd[i].fvf == fvf) { dc = d->fvfd[i].decl; break; }
    if (!dc) {
        if (d->nfvfd >= MAX_FVF_DECLS) { rt_log("[d3d9] more than %u FVF codes in use", MAX_FVF_DECLS); return D3DERR_INVALIDCALL; }
        dc = calloc(1, sizeof *dc);
        if (!dc) return E_OUTOFMEMORY_;
        if (!fvf_to_decl(fvf, dc)) { free(dc); rt_log("[d3d9] FVF 0x%x is not valid", fvf); return D3DERR_INVALIDCALL; }
        if (d->nfvfd == d->capfvfd) {
            uint32_t cap = d->capfvfd ? d->capfvfd * 2 : 16;
            void *q = realloc(d->fvfd, cap * sizeof *d->fvfd);
            if (!q) { free(dc); return E_OUTOFMEMORY_; }
            d->fvfd = q; d->capfvfd = cap;
        }
        obj_wrap(&dc->o, &c_decl, d, decl_destroy);
        dc->o.com.refs = 0; dc->o.priv = 1;   // held by the FVF cache
        d->fvfd[d->nfvfd].fvf = fvf; d->fvfd[d->nfvfd].decl = dc; d->nfvfd++;
    }
    REBIND(S->decl, dc);
    S->fvf = fvf;
    if (d->rec) d->rec->mk.decl = 1;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetFVF) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; wr32(M(1), d->st.fvf); return D3D_OK; }
static uint32_t create_shader(Device *d, uint32_t p, uint32_t out, int ps) {
    if (!p || !out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    const uint32_t *tok = G2H(p);
    size_t n = d3d9_shader_length(tok, 1u << 20);
    if (!n) return D3DERR_INVALIDCALL;
    uint32_t ver = tok[0];
    if ((ver >> 16) != (ps ? 0xFFFFu : 0xFFFEu)) return D3DERR_INVALIDCALL;
    Shader *s = calloc(1, sizeof *s);
    if (!s) return E_OUTOFMEMORY_;
    s->ps = ps;
    s->tok = malloc(n * 4);
    if (!s->tok) { free(s); return E_OUTOFMEMORY_; }
    memcpy(s->tok, tok, n * 4);
    s->ntok = (uint32_t)n;
    shader_roles(s);
    if (s->enh_post && rt_verbose)
        rt_log("[d3d9] pixel shader: %s (GT7 tone mapping and HDR output %s its code)",
               s->enh_post == 1 ? "UberPostProcess" : "post-processing with the HUD", s->enh_post == 1 ? "replace" : "change");
    if (!d3d9_translate_shader(s->tok, n, NULL, &s->info)) {
        rt_log("[d3d9] %s shader %u.%u not translated: %s", ps ? "pixel" : "vertex", (ver >> 8) & 0xFF, ver & 0xFF, s->info.error);
        free(s->info.msl); free(s->tok); free(s);
        return D3DERR_INVALIDCALL;
    }
    if (ps) {
        s->var = calloc(MAX_PVAR, sizeof *s->var);
        if (!s->var) { free(s->info.msl); free(s->tok); free(s); return E_OUTOFMEMORY_; }
        // shader model 2 and 3: the variant does not depend on the draw state, so the compilation of the usual
        // form (no flat shading, no point sprites) starts now. A material with baked lighting draws with the
        // variant that filters its 2D lighting samplers bicubic (ps_fn: rt_enh, a 2D texture with a filtered
        // magnification), so that variant is the one that compiles now; else the first draw of the material waits
        // for its compilation (about 300 ms)
        if (((ver >> 8) & 0xFF) >= 2) {
            uint16_t bic = 0;
            if (rt_enh)
                for (int i = 0; i < 16; i++)
                    if ((s->enh_bicubic >> i & 1) && s->info.sampler_type[i] != 3 && s->info.sampler_type[i] != 4)
                        bic |= (uint16_t)(1u << i);
            PVar *pv = &s->var[s->nvar++];
            memset(&pv->key, 0, sizeof pv->key);
            pv->key.bicubic = bic;
            pv->ok = d3d9_translate_shader(s->tok, n, &pv->key, &pv->info);
            if (!pv->ok) rt_log("[d3d9] pixel shader %08x: %s", s->info.hash, pv->info.error);
            else {
                // the same replacements as ps_fn and sl_source
                if (s->enh_post) post_msl(s, &pv->info);
                else if (s->enh_video) video_msl(&pv->info);
                else if (s->enh_esm) esm_msl(s, &pv->info);
                pv->fn[0] = compile_fn(d, ps_entry(&pv->info, 0, 0, 0, 0, -1), "ps_main", "pixel shader", pv->info.hash, &pv->info);
                pv->fn[0]->sl_id = sl_add_ps(s, &pv->key, 0, 0);
                // ray-traced light shadows on: the entry of the light passes compiles now as well (ps_fn)
                if (s->enh_rtl && d->rtl_ok && rt_enh && rt_enh->contact == 2)
                    pv->rtl = compile_fn(d, ps_entry(&pv->info, 0, 0, 0, 1, -1), "ps_main", "pixel shader with ray-traced light shadows",
                                         pv->info.hash, &pv->info);
                // reflections on: the entry with the material reflection compiles now as well (the same checks as ps_fn)
                int cr = s->enh_cube;
                if (cr >= 0 && rt_enh && rt_enh->ssr > 0 && (pv->info.samplers >> cr & 1) && pv->info.sampler_type[cr] == 3 &&
                    !pv->info.writes_depth && (pv->info.color_mask & 1) && !strstr(pv->info.msl, "discard_fragment"))
                    pv->rfl = compile_fn(d, ps_entry(&pv->info, 0, 0, 0, 0, cr), "ps_main", "pixel shader with the material reflection",
                                         pv->info.hash, &pv->info);
            }
        }
    } else s->fns = [NSMutableDictionary new];
    obj_wrap(&s->o, ps ? &c_ps : &c_vs, d, shader_destroy);
    wr32(out, s->o.com.guest);
    return D3D_OK;
}
METHOD(dev_CreateVertexShader) { DEVICE; return create_shader(d, M(1), M(2), 0); }
METHOD_NP(dev_SetVertexShader) {
    DEVICE; Shader *s = M(1) ? vs_of(M(1)) : NULL;
    if (M(1) && !s) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    REBIND(S->vs, s);
    if (d->rec) d->rec->mk.vs = 1;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetVertexShader) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; put_obj(M(1), d->st.vs ? &d->st.vs->o : NULL); return D3D_OK; }
// shader constants: kind 0 float (4 floats), 1 int (4 ints), 2 bool (1 BOOL)
static uint32_t set_consts(Device *d, int ps, int kind, uint32_t start, uint32_t p, uint32_t count) {
    uint32_t lim = kind ? 16 : ps ? 224 : 256;
    if ((uint64_t)start + count > lim || (count && !p)) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    Mask *k = wmk(d);
    for (uint32_t i = 0; i < count; i++) {
        uint32_t r = start + i;
        if (kind == 0) {
            memcpy(ps ? S->psf[r] : S->vsf[r], G2H(p + 16 * i), 16);
            if (k) MSET(ps ? k->psf : k->vsf, r);
        } else if (kind == 1) {
            memcpy(ps ? S->psi[r] : S->vsi[r], G2H(p + 16 * i), 16);
            if (k) { if (ps) k->psi |= (uint16_t)(1u << r); else k->vsi |= (uint16_t)(1u << r); }
        } else {
            uint32_t v = rd32(p + 4 * i) != 0;
            if (ps) S->psb[r] = v; else S->vsb[r] = v;
            if (k) { if (ps) k->psb |= (uint16_t)(1u << r); else k->vsb |= (uint16_t)(1u << r); }
        }
    }
    changed(d);
    return D3D_OK;
}
static uint32_t get_consts(Device *d, int ps, int kind, uint32_t start, uint32_t p, uint32_t count) {
    uint32_t lim = kind ? 16 : ps ? 224 : 256;
    if ((uint64_t)start + count > lim || (count && !p)) return D3DERR_INVALIDCALL;
    State *S = &d->st;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t r = start + i;
        if (kind == 0) memcpy(G2H(p + 16 * i), ps ? S->psf[r] : S->vsf[r], 16);
        else if (kind == 1) memcpy(G2H(p + 16 * i), ps ? S->psi[r] : S->vsi[r], 16);
        else wr32(p + 4 * i, ps ? S->psb[r] : S->vsb[r]);
    }
    return D3D_OK;
}
METHOD_NP(dev_SetVertexShaderConstantF) { DEVICE; return set_consts(d, 0, 0, M(1), M(2), M(3)); }
METHOD(dev_GetVertexShaderConstantF) { DEVICE; return get_consts(d, 0, 0, M(1), M(2), M(3)); }
METHOD_NP(dev_SetVertexShaderConstantI) { DEVICE; return set_consts(d, 0, 1, M(1), M(2), M(3)); }
METHOD(dev_GetVertexShaderConstantI) { DEVICE; return get_consts(d, 0, 1, M(1), M(2), M(3)); }
METHOD_NP(dev_SetVertexShaderConstantB) { DEVICE; return set_consts(d, 0, 2, M(1), M(2), M(3)); }
METHOD(dev_GetVertexShaderConstantB) { DEVICE; return get_consts(d, 0, 2, M(1), M(2), M(3)); }
METHOD_NP(dev_SetPixelShaderConstantF) { DEVICE; return set_consts(d, 1, 0, M(1), M(2), M(3)); }
METHOD(dev_GetPixelShaderConstantF) { DEVICE; return get_consts(d, 1, 0, M(1), M(2), M(3)); }
METHOD_NP(dev_SetPixelShaderConstantI) { DEVICE; return set_consts(d, 1, 1, M(1), M(2), M(3)); }
METHOD(dev_GetPixelShaderConstantI) { DEVICE; return get_consts(d, 1, 1, M(1), M(2), M(3)); }
METHOD_NP(dev_SetPixelShaderConstantB) { DEVICE; return set_consts(d, 1, 2, M(1), M(2), M(3)); }
METHOD(dev_GetPixelShaderConstantB) { DEVICE; return get_consts(d, 1, 2, M(1), M(2), M(3)); }
METHOD_NP(dev_SetStreamSource) {
    DEVICE; uint32_t n = M(1);
    if (n >= 16) return D3DERR_INVALIDCALL;
    VB *b = M(2) ? vb_of(M(2)) : NULL;
    if (M(2) && !b) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    REBIND(S->stream[n].vb, b);
    S->stream[n].off = M(3); S->stream[n].stride = M(4);
    if (d->rec) d->rec->mk.streams |= 1u << n;
    return D3D_OK;
}
METHOD(dev_GetStreamSource) {
    DEVICE; uint32_t n = M(1);
    if (n >= 16 || !M(2) || !M(3) || !M(4)) return D3DERR_INVALIDCALL;
    put_obj(M(2), d->st.stream[n].vb ? &d->st.stream[n].vb->o : NULL);
    wr32(M(3), d->st.stream[n].off); wr32(M(4), d->st.stream[n].stride);
    return D3D_OK;
}
METHOD_NP(dev_SetStreamSourceFreq) {
    DEVICE; uint32_t n = M(1), v = M(2);
    if (n >= 16) return D3DERR_INVALIDCALL;
    if ((v & 0xC0000000u) == 0xC0000000u || (n == 0 && (v & 0x80000000u)) || !(v & 0x3FFFFFFFu)) return D3DERR_INVALIDCALL;
    State *S = wst(d); S->stream[n].freq = v;
    if (d->rec) d->rec->mk.freq |= 1u << n;
    return D3D_OK;
}
METHOD(dev_GetStreamSourceFreq) { DEVICE; if (M(1) >= 16 || !M(2)) return D3DERR_INVALIDCALL; wr32(M(2), d->st.stream[M(1)].freq); return D3D_OK; }
METHOD_NP(dev_SetIndices) {
    DEVICE; VB *b = M(1) ? ib_of(M(1)) : NULL;
    if (M(1) && !b) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    REBIND(S->ib, b);
    if (d->rec) d->rec->mk.ib = 1;
    return D3D_OK;
}
METHOD(dev_GetIndices) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; put_obj(M(1), d->st.ib ? &d->st.ib->o : NULL); return D3D_OK; }
METHOD(dev_CreatePixelShader) { DEVICE; return create_shader(d, M(1), M(2), 1); }
METHOD_NP(dev_SetPixelShader) {
    DEVICE; Shader *s = M(1) ? ps_of(M(1)) : NULL;
    if (M(1) && !s) return D3DERR_INVALIDCALL;
    State *S = wst(d);
    REBIND(S->ps, s);
    if (d->rec) d->rec->mk.ps = 1;
    changed(d);
    return D3D_OK;
}
METHOD(dev_GetPixelShader) { DEVICE; if (!M(1)) return D3DERR_INVALIDCALL; put_obj(M(1), d->st.ps ? &d->st.ps->o : NULL); return D3D_OK; }
METHOD(dev_DrawPatch) { LOG_ONCE("[d3d9] patches are not supported"); return D3DERR_INVALIDCALL; }
METHOD(dev_DeletePatch) { return D3DERR_INVALIDCALL; }
METHOD(dev_CreateQuery) {
    DEVICE; uint32_t type = M(1), out = M(2);
    if (type != QUERY_EVENT && type != QUERY_OCCLUSION) { if (out) wr32(out, 0); return D3DERR_NOTAVAILABLE; }
    if (!out) return D3D_OK;   // support check
    Query *q = calloc(1, sizeof *q);
    if (!q) { wr32(out, 0); return E_OUTOFMEMORY_; }
    q->type = type;
    obj_wrap(&q->o, &c_query, d, query_destroy);
    wr32(out, q->o.com.guest);
    return D3D_OK;
}

// ---------------- resources ----------------
#define OBJ Obj *o = (Obj *)self
METHOD(res_GetDevice) { OBJ; if (!M(1)) return D3DERR_INVALIDCALL; put_obj(M(1), &o->dev->o); return D3D_OK; }
#define MAX_PRIVATE_DATA (1u << 20)
METHOD(res_SetPrivateData) {
    OBJ; uint32_t g = M(1), data = M(2), size = M(3), flags = M(4);
    if (!g || (!data && size) || size > MAX_PRIVATE_DATA || ((flags & SPD_IUNKNOWN) && size != 4)) return D3DERR_INVALIDCALL;
    for (PrivData **pp = &o->pd; *pp; pp = &(*pp)->next)
        if (!memcmp((*pp)->guid, G2H(g), 16)) { PrivData *x = *pp; *pp = x->next; pd_free(x); break; }
    PrivData *p = calloc(1, sizeof *p);
    if (!p) return E_OUTOFMEMORY_;
    memcpy(p->guid, G2H(g), 16);
    p->flags = flags & SPD_IUNKNOWN; p->size = size;
    if (p->flags) { p->unk = data; if (data) guest_iunknown_call(data, 1); }
    else if (size) {
        p->data = malloc(size);
        if (!p->data) { free(p); return E_OUTOFMEMORY_; }
        memcpy(p->data, G2H(data), size);
    }
    p->next = o->pd; o->pd = p;
    return D3D_OK;
}
static PrivData *pd_find(Obj *o, uint32_t g) {
    if (!g) return NULL;
    for (PrivData *p = o->pd; p; p = p->next) if (!memcmp(p->guid, G2H(g), 16)) return p;
    return NULL;
}
METHOD(res_GetPrivateData) {
    OBJ; uint32_t data = M(2), psize = M(3);
    PrivData *p = pd_find(o, M(1));
    if (!p) return D3DERR_NOTFOUND;
    if (!psize) return D3DERR_INVALIDCALL;
    uint32_t have = rd32(psize);
    wr32(psize, p->size);
    if (!data) return D3D_OK;
    if (have < p->size) return D3DERR_MOREDATA;
    if (p->flags) { wr32(data, p->unk); if (p->unk) guest_iunknown_call(p->unk, 1); }
    else if (p->size) memcpy(G2H(data), p->data, p->size);
    return D3D_OK;
}
METHOD(res_FreePrivateData) {
    OBJ; uint32_t g = M(1);
    if (!g) return D3DERR_INVALIDCALL;
    for (PrivData **pp = &o->pd; *pp; pp = &(*pp)->next)
        if (!memcmp((*pp)->guid, G2H(g), 16)) { PrivData *x = *pp; *pp = x->next; pd_free(x); return D3D_OK; }
    return D3DERR_NOTFOUND;
}
METHOD(res_SetPriority) { OBJ; uint32_t old = o->priority; o->priority = M(1); return old; }
METHOD(res_GetPriority) { OBJ; return o->priority; }
METHOD(res_PreLoad) { return 0; }
METHOD(res_GetType) { OBJ; return (uint32_t)o->rtype; }

// ---- textures ----
#define TEX Tex *t = (Tex *)self; Device *d = t->o.dev
METHOD(tex_SetLOD) {
    TEX; (void)d;
    if (t->pool != POOL_MANAGED) return 0;
    uint32_t old = t->lod, l = M(1);
    t->lod = l < t->levels ? l : t->levels - 1;
    return old;
}
METHOD(tex_GetLOD) { TEX; (void)d; return t->pool == POOL_MANAGED ? t->lod : 0; }
METHOD(tex_GetLevelCount) { TEX; (void)d; return t->levels; }
METHOD(tex_SetAutoGenFilterType) {
    TEX; (void)d;
    if (M(1) == 0) return D3DERR_INVALIDCALL;
    t->filter = M(1);
    if (!(t->usage & USAGE_AUTOGENMIPMAP)) return D3D_OK;
    if (M(1) != 1 && M(1) != 2) LOG_ONCE("[d3d9] automatic mipmaps use a box filter (filter type %u requested)", M(1));
    return D3D_OK;
}
METHOD(tex_GetAutoGenFilterType) { TEX; (void)d; return t->filter; }
METHOD(tex_GenerateMipSubLevels) { TEX; if ((t->usage & USAGE_AUTOGENMIPMAP) && t->mtl) tex_gen_mips(d, t); return 0; }
static void surf_desc(uint32_t p, Tex *t, uint32_t w, uint32_t h, uint32_t rtype) {
    wr32(p, t->fmt); wr32(p + 4, rtype); wr32(p + 8, t->usage); wr32(p + 12, t->pool);
    wr32(p + 16, t->ms > 1 ? t->ms : 0); wr32(p + 20, t->msq); wr32(p + 24, w); wr32(p + 28, h);
}
static void vol_desc(uint32_t p, Tex *t, uint32_t level) {
    wr32(p, t->fmt); wr32(p + 4, RTYPE_VOLUME); wr32(p + 8, t->usage); wr32(p + 12, t->pool);
    wr32(p + 16, mip(t->w, level)); wr32(p + 20, mip(t->h, level)); wr32(p + 24, mip(t->d, level));
}
METHOD(tex_GetLevelDesc) {
    TEX; (void)d; uint32_t l = M(1), p = M(2);
    if (l >= t->levels || !p) return D3DERR_INVALIDCALL;
    if (t->volume) vol_desc(p, t, l);
    else surf_desc(p, t, mip(t->w, l), mip(t->h, l), RTYPE_SURFACE);
    return D3D_OK;
}
static uint32_t get_sub(Tex *t, uint32_t face, uint32_t level, uint32_t out) {
    if (!out) return D3DERR_INVALIDCALL;
    if (face >= t->faces || level >= t->levels) { wr32(out, 0); return D3DERR_INVALIDCALL; }
    Surf *s = tex_sub(t, face, level);
    if (!s) { wr32(out, 0); return E_OUTOFMEMORY_; }
    put_obj(out, &s->o);
    return D3D_OK;
}
METHOD(tex_GetSurfaceLevel) { TEX; (void)d; return get_sub(t, 0, M(1), M(2)); }
METHOD(cube_GetCubeMapSurface) { TEX; (void)d; return get_sub(t, M(1), M(2), M(3)); }
METHOD(voltex_GetVolumeLevel) { TEX; (void)d; return get_sub(t, 0, M(1), M(2)); }
static uint32_t lock_rect(Device *d, Tex *t, uint32_t face, uint32_t level, uint32_t out, uint32_t rp, uint32_t flags) {
    if (!out) return D3DERR_INVALIDCALL;
    int32_t r[4];
    if (rp) memcpy(r, G2H(rp), 16);
    return sub_lock(d, t, face, level, rp ? r : NULL, NULL, flags, out, 0);
}
static uint32_t lock_box(Device *d, Tex *t, uint32_t level, uint32_t out, uint32_t bp, uint32_t flags) {
    if (!out) return D3DERR_INVALIDCALL;
    int32_t b[6];
    if (bp) memcpy(b, G2H(bp), 24);
    return sub_lock(d, t, 0, level, NULL, bp ? b : NULL, flags, out, 1);
}
METHOD(tex_LockRect) { TEX; return lock_rect(d, t, 0, M(1), M(2), M(3), M(4)); }
METHOD(tex_UnlockRect) { TEX; return sub_unlock(d, t, 0, M(1)); }
METHOD(cube_LockRect) { TEX; return lock_rect(d, t, M(1), M(2), M(3), M(4), M(5)); }
METHOD(cube_UnlockRect) { TEX; return sub_unlock(d, t, M(1), M(2)); }
METHOD(voltex_LockBox) { TEX; return lock_box(d, t, M(1), M(2), M(3), M(4)); }
METHOD(voltex_UnlockBox) { TEX; return sub_unlock(d, t, 0, M(1)); }
METHOD(tex_AddDirty) { return D3D_OK; }

// ---- surfaces and volumes ----
#define SURF Surf *s = (Surf *)self; Device *d = s->o.dev
static int iid_in(const void *g, const Guid *const *ids, int n) {
    if (guid_eq(g, &IID_Unknown)) return 1;
    for (int i = 0; i < n; i++) if (guid_eq(g, ids[i])) return 1;
    return 0;
}
METHOD(surf_GetContainer) {
    SURF; uint32_t g = M(1), out = M(2);
    if (!g || !out) return D3DERR_INVALIDCALL;
    wr32(out, 0);
    const void *id = G2H(g);
    if (s->o.container) {
        Tex *t = s->tex;
        const Guid *kind = t->volume ? &IID_VolTex : t->cube ? &IID_Cube : &IID_Tex;
        const Guid *ids[] = {&IID_Resource, &IID_BaseTex, kind};
        if (!iid_in(id, ids, 3)) return E_NOINTERFACE_;
        put_obj(out, &t->o);
        return D3D_OK;
    }
    if (s->swap) {
        const Guid *ids[] = {&IID_Swap};
        if (!iid_in(id, ids, 1)) return E_NOINTERFACE_;
        put_obj(out, &s->swap->o);
        return D3D_OK;
    }
    const Guid *ids[] = {&IID_Device};
    if (!iid_in(id, ids, 1)) return E_NOINTERFACE_;
    put_obj(out, &d->o);
    return D3D_OK;
}
METHOD(surf_GetDesc) {
    SURF; (void)d;
    if (!M(1)) return D3DERR_INVALIDCALL;
    if (s->volume) vol_desc(M(1), s->tex, s->level);
    else surf_desc(M(1), s->tex, s->w, s->h, RTYPE_SURFACE);
    return D3D_OK;
}
METHOD(surf_LockRect) { SURF; return lock_rect(d, s->tex, s->face, s->level, M(1), M(2), M(3)); }
METHOD(surf_UnlockRect) { SURF; return sub_unlock(d, s->tex, s->face, s->level); }
METHOD(vol_LockBox) { SURF; return lock_box(d, s->tex, s->level, M(1), M(2), M(3)); }
METHOD(vol_UnlockBox) { SURF; return sub_unlock(d, s->tex, 0, s->level); }
METHOD(surf_GetDC) { LOG_ONCE("[d3d9] IDirect3DSurface9::GetDC is not supported"); if (M(1)) wr32(M(1), 0); return D3DERR_INVALIDCALL; }
METHOD(surf_ReleaseDC) { return D3DERR_INVALIDCALL; }

// ---- vertex and index buffers ----
METHOD(buf_Lock) {
    VB *b = (VB *)self; Device *d = b->o.dev;
    uint32_t off = M(1), size = M(2), out = M(3), flags = M(4);
    if (!out) return D3DERR_INVALIDCALL;
    if (off > b->len || (size && (uint64_t)off + size > b->len)) { wr32(out, 0); return D3DERR_INVALIDCALL; }
    if (!(flags & LOCK_READONLY)) b->rt_gen = 0;   // the contents can change: a new ray tracing geometry version
    // storage the GPU may still read is replaced (DISCARD: new contents; otherwise a copy) unless NOOVERWRITE or READONLY
    if (!(flags & (LOCK_NOOVERWRITE | LOCK_READONLY)) && b->last_use && b->last_use > done_serial(d)) {
        Store n;
        if (!store_alloc(d, b->len, &n)) { wr32(out, 0); return D3DERR_OUTOFVIDEOMEMORY; }
        if (!(flags & LOCK_DISCARD)) memcpy(G2H(n.g), G2H(b->st.g), b->len);
        store_free(d, &b->st, b->last_use);
        b->st = n;
        b->last_use = 0;
    }
    b->nlocked++;
    wr32(out, b->st.g + off);
    return D3D_OK;
}
METHOD(buf_Unlock) { VB *b = (VB *)self; if (b->nlocked > 0) b->nlocked--; return D3D_OK; }
METHOD(vb_GetDesc) {
    VB *b = (VB *)self; uint32_t p = M(1);
    if (!p) return D3DERR_INVALIDCALL;
    wr32(p, FMT_VERTEXDATA); wr32(p + 4, RTYPE_VERTEXBUFFER); wr32(p + 8, b->usage); wr32(p + 12, b->pool); wr32(p + 16, b->len); wr32(p + 20, b->fvf);
    return D3D_OK;
}
METHOD(ib_GetDesc) {
    VB *b = (VB *)self; uint32_t p = M(1);
    if (!p) return D3DERR_INVALIDCALL;
    wr32(p, b->fmt); wr32(p + 4, RTYPE_INDEXBUFFER); wr32(p + 8, b->usage); wr32(p + 12, b->pool); wr32(p + 16, b->len);
    return D3D_OK;
}

// ---- declarations and shaders ----
METHOD(decl_GetDeclaration) {
    Decl *dc = (Decl *)self; uint32_t p = M(1), pn = M(2);
    if (!pn) return D3DERR_INVALIDCALL;
    if (p) {
        for (uint32_t i = 0; i <= dc->n; i++) {
            uint8_t *e = G2H(p + 8 * i);
            if (i == dc->n) { static const uint8_t end[8] = {0xFF, 0, 0, 0, DT_UNUSED, 0, 0, 0}; memcpy(e, end, 8); break; }
            memcpy(e, &dc->el[i].stream, 2); memcpy(e + 2, &dc->el[i].offset, 2);
            e[4] = dc->el[i].type; e[5] = dc->el[i].method; e[6] = dc->el[i].usage; e[7] = dc->el[i].index;
        }
    }
    wr32(pn, dc->n + 1);
    return D3D_OK;
}
METHOD(shader_GetFunction) {
    Shader *s = (Shader *)self; uint32_t p = M(1), ps = M(2);
    if (!ps) return D3DERR_INVALIDCALL;
    uint32_t size = s->ntok * 4;
    if (p) {
        if (rd32(ps) < size) return D3DERR_INVALIDCALL;
        memcpy(G2H(p), s->tok, size);
    }
    wr32(ps, size);
    return D3D_OK;
}

// ---- queries ----
static void occl_end(Device *d, Query *q) {
    if (d->enc && d->occl == q) [d->enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
    q->active = 0;
    if (d->occl == q) d->occl = NULL;
    q->serial = q->nslots ? cur_serial(d) : 0;
    q->issued = 1;
    if (q->nslots) d->q_flush = 1;
}
METHOD(q_GetType) { return ((Query *)self)->type; }
METHOD(q_GetDataSize) { return 4; }
METHOD(q_Issue) {
    Query *q = (Query *)self; Device *d = q->o.dev; uint32_t f = M(1);
    if (q->type == QUERY_EVENT) {
        // the event follows the commands recorded so far: the command buffer being recorded (or the one that a pending
        // clear goes into), or else the last one submitted. Without recorded commands it does not open a command
        // buffer: an event issued after Present then completes with the presented frame, not with the next frame (the
        // game waits on it to stay one frame ahead of the GPU).
        if (f & 1) { q->serial = d->cmd || d->pend.active ? cur_serial(d) : d->submitted; q->issued = 1; }
        return D3D_OK;
    }
    if (f & 2) {   // D3DISSUE_BEGIN
        if (d->occl && d->occl != q) occl_end(d, d->occl);
        for (uint32_t k = 0; k < q->nslots; k++) d->vis_owner[q->slots[k]] = NULL;
        q->nslots = 0; q->acc = 0; q->issued = 0; q->active = 1;
        d->occl = q;
        if (d->enc) {
            uint32_t slot = vis_slot(d);
            if (d->enc && d->occl == q) {
                [d->enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:slot * 8];
                query_add_slot(d, q, slot);
            }
        }
    } else if (f & 1) {   // D3DISSUE_END
        if (q->active) occl_end(d, q);
        else { q->serial = 0; q->issued = 1; q->nslots = 0; q->acc = 0; }
    }
    return D3D_OK;
}
METHOD_NP(q_GetData) {   // the game calls it in a loop while it waits for the GPU
    Query *q = (Query *)self; Device *d = q->o.dev; uint32_t p = M(1), size = M(2);
    if (q->active) return S_FALSE_;
    if (q->issued && q->serial > done_serial(d)) {
        if (d->cmd && q->serial >= d->serial) { @autoreleasepool { commit(d); } }
        if (q->type != QUERY_EVENT || q->serial > d->submitted) return S_FALSE_;
        // The game polls an event query in a loop with the timer until the GPU completes it. The wait here blocks
        // on the completion of the command buffer for at most 2 ms instead of that spin, so the thread does not use
        // a CPU core. The game's own loop and time limit stay: the result is S_FALSE when the GPU is not done.
        // Occlusion queries do not wait: the game also reads them without a loop.
        Sync *sy = d->sy;
        struct timespec rel = {0, 2000000};
        pthread_mutex_lock(&sy->mu);
        if (sy->done < q->serial) pthread_cond_timedwait_relative_np(&sy->cv, &sy->mu, &rel);
        bool done = sy->done >= q->serial;
        pthread_mutex_unlock(&sy->mu);
        if (!done) return S_FALSE_;
    }
    if (p && size >= 4) {
        if (q->type == QUERY_EVENT) wr32(p, 1);
        else {
            uint64_t n = q->acc;
            for (uint32_t k = 0; k < q->nslots; k++) n += ((uint64_t *)d->vis.contents)[q->slots[k]];
            wr32(p, n > 0xFFFFFFFFull ? 0xFFFFFFFFu : (uint32_t)n);
        }
    }
    return D3D_OK;
}

// ---- swap chains ----
#define SWAP Swap *sw = (Swap *)self; Device *d = sw->o.dev
METHOD(swap_Present) { SWAP; uint32_t r = swap_present(d, sw, M(1), M(2), M(3)); return r; }
METHOD(swap_GetFrontBufferData) { SWAP; Surf *t = surf_of(M(1)); if (!t) return D3DERR_INVALIDCALL; return front_data(d, sw, t); }
METHOD(swap_GetBackBuffer) { SWAP; (void)d; return get_bb(sw, M(1), M(3)); }
METHOD(swap_GetRasterStatus) { SWAP; (void)d; if (!M(1)) return D3DERR_INVALIDCALL; raster_status(sw, M(1)); return D3D_OK; }
METHOD(swap_GetDisplayMode) { SWAP; if (!M(1)) return D3DERR_INVALIDCALL; display_mode(d, sw, M(1)); return D3D_OK; }
METHOD(swap_GetPresentParameters) {
    SWAP; (void)d;
    if (!M(1)) return D3DERR_INVALIDCALL;
    for (int i = 0; i < 14; i++) wr32(M(1) + 4u * (uint32_t)i, sw->pp[i]);
    return D3D_OK;
}

// ---------------- interface tables (vtable order of d3d9.h) ----------------
#define MD(name, n, fn) {name, n, fn, 0, NULL, 0}
#define UNKNOWN(qif) MD("QueryInterface", 3, qif), MD("AddRef", 1, m_AddRef), MD("Release", 1, m_Release)
#define RESOURCE MD("GetDevice", 2, res_GetDevice), MD("SetPrivateData", 5, res_SetPrivateData), \
    MD("GetPrivateData", 4, res_GetPrivateData), MD("FreePrivateData", 2, res_FreePrivateData), \
    MD("SetPriority", 2, res_SetPriority), MD("GetPriority", 1, res_GetPriority), MD("PreLoad", 1, res_PreLoad), \
    MD("GetType", 1, res_GetType)
#define BASETEX MD("SetLOD", 2, tex_SetLOD), MD("GetLOD", 1, tex_GetLOD), MD("GetLevelCount", 1, tex_GetLevelCount), \
    MD("SetAutoGenFilterType", 2, tex_SetAutoGenFilterType), MD("GetAutoGenFilterType", 1, tex_GetAutoGenFilterType), \
    MD("GenerateMipSubLevels", 1, tex_GenerateMipSubLevels)
static const ComMethod d3d9_m[] = {
    UNKNOWN(qi_d3d9),
    MD("RegisterSoftwareDevice", 2, d3d_RegisterSoftwareDevice), MD("GetAdapterCount", 1, d3d_GetAdapterCount),
    MD("GetAdapterIdentifier", 4, d3d_GetAdapterIdentifier), MD("GetAdapterModeCount", 3, d3d_GetAdapterModeCount),
    MD("EnumAdapterModes", 5, d3d_EnumAdapterModes), MD("GetAdapterDisplayMode", 3, d3d_GetAdapterDisplayMode),
    MD("CheckDeviceType", 6, d3d_CheckDeviceType), MD("CheckDeviceFormat", 7, d3d_CheckDeviceFormat),
    MD("CheckDeviceMultiSampleType", 7, d3d_CheckDeviceMultiSampleType), MD("CheckDepthStencilMatch", 6, d3d_CheckDepthStencilMatch),
    MD("CheckDeviceFormatConversion", 5, d3d_CheckDeviceFormatConversion), MD("GetDeviceCaps", 4, d3d_GetDeviceCaps),
    MD("GetAdapterMonitor", 2, d3d_GetAdapterMonitor), MD("CreateDevice", 7, d3d_CreateDevice),
};
static const ComMethod device_m[] = {
    UNKNOWN(qi_device),
    MD("TestCooperativeLevel", 1, dev_TestCooperativeLevel), MD("GetAvailableTextureMem", 1, dev_GetAvailableTextureMem),
    MD("EvictManagedResources", 1, dev_EvictManagedResources), MD("GetDirect3D", 2, dev_GetDirect3D),
    MD("GetDeviceCaps", 2, dev_GetDeviceCaps), MD("GetDisplayMode", 3, dev_GetDisplayMode),
    MD("GetCreationParameters", 2, dev_GetCreationParameters), MD("SetCursorProperties", 4, dev_SetCursorProperties),
    MD("SetCursorPosition", 4, dev_SetCursorPosition), MD("ShowCursor", 2, dev_ShowCursor),
    MD("CreateAdditionalSwapChain", 3, dev_CreateAdditionalSwapChain), MD("GetSwapChain", 3, dev_GetSwapChain),
    MD("GetNumberOfSwapChains", 1, dev_GetNumberOfSwapChains), MD("Reset", 2, dev_Reset), MD("Present", 5, dev_Present),
    MD("GetBackBuffer", 5, dev_GetBackBuffer), MD("GetRasterStatus", 3, dev_GetRasterStatus),
    MD("SetDialogBoxMode", 2, dev_SetDialogBoxMode), MD("SetGammaRamp", 4, dev_SetGammaRamp), MD("GetGammaRamp", 3, dev_GetGammaRamp),
    MD("CreateTexture", 9, dev_CreateTexture), MD("CreateVolumeTexture", 10, dev_CreateVolumeTexture),
    MD("CreateCubeTexture", 8, dev_CreateCubeTexture), MD("CreateVertexBuffer", 7, dev_CreateVertexBuffer),
    MD("CreateIndexBuffer", 7, dev_CreateIndexBuffer), MD("CreateRenderTarget", 9, dev_CreateRenderTarget),
    MD("CreateDepthStencilSurface", 9, dev_CreateDepthStencilSurface), MD("UpdateSurface", 5, dev_UpdateSurface),
    MD("UpdateTexture", 3, dev_UpdateTexture), MD("GetRenderTargetData", 3, dev_GetRenderTargetData),
    MD("GetFrontBufferData", 3, dev_GetFrontBufferData), MD("StretchRect", 6, dev_StretchRect), MD("ColorFill", 4, dev_ColorFill),
    MD("CreateOffscreenPlainSurface", 7, dev_CreateOffscreenPlainSurface), MD("SetRenderTarget", 3, dev_SetRenderTarget),
    MD("GetRenderTarget", 3, dev_GetRenderTarget), MD("SetDepthStencilSurface", 2, dev_SetDepthStencilSurface),
    MD("GetDepthStencilSurface", 2, dev_GetDepthStencilSurface), MD("BeginScene", 1, dev_BeginScene), MD("EndScene", 1, dev_EndScene),
    MD("Clear", 7, dev_Clear), MD("SetTransform", 3, dev_SetTransform), MD("GetTransform", 3, dev_GetTransform),
    MD("MultiplyTransform", 3, dev_MultiplyTransform), MD("SetViewport", 2, dev_SetViewport), MD("GetViewport", 2, dev_GetViewport),
    MD("SetMaterial", 2, dev_SetMaterial), MD("GetMaterial", 2, dev_GetMaterial), MD("SetLight", 3, dev_SetLight),
    MD("GetLight", 3, dev_GetLight), MD("LightEnable", 3, dev_LightEnable), MD("GetLightEnable", 3, dev_GetLightEnable),
    MD("SetClipPlane", 3, dev_SetClipPlane), MD("GetClipPlane", 3, dev_GetClipPlane), MD("SetRenderState", 3, dev_SetRenderState),
    MD("GetRenderState", 3, dev_GetRenderState), MD("CreateStateBlock", 3, dev_CreateStateBlock),
    MD("BeginStateBlock", 1, dev_BeginStateBlock), MD("EndStateBlock", 2, dev_EndStateBlock), MD("SetClipStatus", 2, dev_SetClipStatus),
    MD("GetClipStatus", 2, dev_GetClipStatus), MD("GetTexture", 3, dev_GetTexture), MD("SetTexture", 3, dev_SetTexture),
    MD("GetTextureStageState", 4, dev_GetTextureStageState), MD("SetTextureStageState", 4, dev_SetTextureStageState),
    MD("GetSamplerState", 4, dev_GetSamplerState), MD("SetSamplerState", 4, dev_SetSamplerState),
    MD("ValidateDevice", 2, dev_ValidateDevice), MD("SetPaletteEntries", 3, dev_SetPaletteEntries),
    MD("GetPaletteEntries", 3, dev_GetPaletteEntries), MD("SetCurrentTexturePalette", 2, dev_SetCurrentTexturePalette),
    MD("GetCurrentTexturePalette", 2, dev_GetCurrentTexturePalette), MD("SetScissorRect", 2, dev_SetScissorRect),
    MD("GetScissorRect", 2, dev_GetScissorRect), MD("SetSoftwareVertexProcessing", 2, dev_SetSoftwareVertexProcessing),
    MD("GetSoftwareVertexProcessing", 1, dev_GetSoftwareVertexProcessing), MD("SetNPatchMode", 2, dev_SetNPatchMode),
    MD("GetNPatchMode", 1, dev_GetNPatchMode), MD("DrawPrimitive", 4, dev_DrawPrimitive),
    MD("DrawIndexedPrimitive", 7, dev_DrawIndexedPrimitive), MD("DrawPrimitiveUP", 5, dev_DrawPrimitiveUP),
    MD("DrawIndexedPrimitiveUP", 9, dev_DrawIndexedPrimitiveUP), MD("ProcessVertices", 7, dev_ProcessVertices),
    MD("CreateVertexDeclaration", 3, dev_CreateVertexDeclaration), MD("SetVertexDeclaration", 2, dev_SetVertexDeclaration),
    MD("GetVertexDeclaration", 2, dev_GetVertexDeclaration), MD("SetFVF", 2, dev_SetFVF), MD("GetFVF", 2, dev_GetFVF),
    MD("CreateVertexShader", 3, dev_CreateVertexShader), MD("SetVertexShader", 2, dev_SetVertexShader),
    MD("GetVertexShader", 2, dev_GetVertexShader), MD("SetVertexShaderConstantF", 4, dev_SetVertexShaderConstantF),
    MD("GetVertexShaderConstantF", 4, dev_GetVertexShaderConstantF), MD("SetVertexShaderConstantI", 4, dev_SetVertexShaderConstantI),
    MD("GetVertexShaderConstantI", 4, dev_GetVertexShaderConstantI), MD("SetVertexShaderConstantB", 4, dev_SetVertexShaderConstantB),
    MD("GetVertexShaderConstantB", 4, dev_GetVertexShaderConstantB), MD("SetStreamSource", 5, dev_SetStreamSource),
    MD("GetStreamSource", 5, dev_GetStreamSource), MD("SetStreamSourceFreq", 3, dev_SetStreamSourceFreq),
    MD("GetStreamSourceFreq", 3, dev_GetStreamSourceFreq), MD("SetIndices", 2, dev_SetIndices), MD("GetIndices", 2, dev_GetIndices),
    MD("CreatePixelShader", 3, dev_CreatePixelShader), MD("SetPixelShader", 2, dev_SetPixelShader),
    MD("GetPixelShader", 2, dev_GetPixelShader), MD("SetPixelShaderConstantF", 4, dev_SetPixelShaderConstantF),
    MD("GetPixelShaderConstantF", 4, dev_GetPixelShaderConstantF), MD("SetPixelShaderConstantI", 4, dev_SetPixelShaderConstantI),
    MD("GetPixelShaderConstantI", 4, dev_GetPixelShaderConstantI), MD("SetPixelShaderConstantB", 4, dev_SetPixelShaderConstantB),
    MD("GetPixelShaderConstantB", 4, dev_GetPixelShaderConstantB), MD("DrawRectPatch", 4, dev_DrawPatch),
    MD("DrawTriPatch", 4, dev_DrawPatch), MD("DeletePatch", 2, dev_DeletePatch), MD("CreateQuery", 3, dev_CreateQuery),
};
static const ComMethod texture_m[] = { UNKNOWN(qi_texture), RESOURCE, BASETEX,
    MD("GetLevelDesc", 3, tex_GetLevelDesc), MD("GetSurfaceLevel", 3, tex_GetSurfaceLevel), MD("LockRect", 5, tex_LockRect),
    MD("UnlockRect", 2, tex_UnlockRect), MD("AddDirtyRect", 2, tex_AddDirty) };
static const ComMethod cube_m[] = { UNKNOWN(qi_cube), RESOURCE, BASETEX,
    MD("GetLevelDesc", 3, tex_GetLevelDesc), MD("GetCubeMapSurface", 4, cube_GetCubeMapSurface), MD("LockRect", 6, cube_LockRect),
    MD("UnlockRect", 3, cube_UnlockRect), MD("AddDirtyRect", 3, tex_AddDirty) };
static const ComMethod voltex_m[] = { UNKNOWN(qi_voltex), RESOURCE, BASETEX,
    MD("GetLevelDesc", 3, tex_GetLevelDesc), MD("GetVolumeLevel", 3, voltex_GetVolumeLevel), MD("LockBox", 5, voltex_LockBox),
    MD("UnlockBox", 2, voltex_UnlockBox), MD("AddDirtyBox", 2, tex_AddDirty) };
static const ComMethod volume_m[] = { UNKNOWN(qi_volume), MD("GetDevice", 2, res_GetDevice),
    MD("SetPrivateData", 5, res_SetPrivateData), MD("GetPrivateData", 4, res_GetPrivateData),
    MD("FreePrivateData", 2, res_FreePrivateData), MD("GetContainer", 3, surf_GetContainer), MD("GetDesc", 2, surf_GetDesc),
    MD("LockBox", 4, vol_LockBox), MD("UnlockBox", 1, vol_UnlockBox) };
static const ComMethod surface_m[] = { UNKNOWN(qi_surface), RESOURCE,
    MD("GetContainer", 3, surf_GetContainer), MD("GetDesc", 2, surf_GetDesc), MD("LockRect", 4, surf_LockRect),
    MD("UnlockRect", 1, surf_UnlockRect), MD("GetDC", 2, surf_GetDC), MD("ReleaseDC", 2, surf_ReleaseDC) };
static const ComMethod vb_m[] = { UNKNOWN(qi_vb), RESOURCE, MD("Lock", 5, buf_Lock), MD("Unlock", 1, buf_Unlock), MD("GetDesc", 2, vb_GetDesc) };
static const ComMethod ib_m[] = { UNKNOWN(qi_ib), RESOURCE, MD("Lock", 5, buf_Lock), MD("Unlock", 1, buf_Unlock), MD("GetDesc", 2, ib_GetDesc) };
static const ComMethod decl_m[] = { UNKNOWN(qi_decl), MD("GetDevice", 2, res_GetDevice), MD("GetDeclaration", 3, decl_GetDeclaration) };
static const ComMethod vs_m[] = { UNKNOWN(qi_vs), MD("GetDevice", 2, res_GetDevice), MD("GetFunction", 3, shader_GetFunction) };
static const ComMethod ps_m[] = { UNKNOWN(qi_ps), MD("GetDevice", 2, res_GetDevice), MD("GetFunction", 3, shader_GetFunction) };
static const ComMethod query_m[] = { UNKNOWN(qi_query), MD("GetDevice", 2, res_GetDevice), MD("GetType", 1, q_GetType),
    MD("GetDataSize", 1, q_GetDataSize), MD("Issue", 2, q_Issue), MD("GetData", 4, q_GetData) };
static const ComMethod sb_m[] = { UNKNOWN(qi_sb), MD("GetDevice", 2, res_GetDevice), MD("Capture", 1, sb_Capture), MD("Apply", 1, sb_Apply) };
static const ComMethod swap_m[] = { UNKNOWN(qi_swap), MD("Present", 6, swap_Present), MD("GetFrontBufferData", 2, swap_GetFrontBufferData),
    MD("GetBackBuffer", 4, swap_GetBackBuffer), MD("GetRasterStatus", 2, swap_GetRasterStatus),
    MD("GetDisplayMode", 2, swap_GetDisplayMode), MD("GetDevice", 2, res_GetDevice),
    MD("GetPresentParameters", 2, swap_GetPresentParameters) };
#define CLS(var, name, tbl) static ComClass var = {name, (int)(sizeof tbl / sizeof tbl[0]), tbl, 0, NULL}
CLS(c_d3d9, "IDirect3D9", d3d9_m);
CLS(c_device, "IDirect3DDevice9", device_m);
CLS(c_texture, "IDirect3DTexture9", texture_m);
CLS(c_cube, "IDirect3DCubeTexture9", cube_m);
CLS(c_voltex, "IDirect3DVolumeTexture9", voltex_m);
CLS(c_volume, "IDirect3DVolume9", volume_m);
CLS(c_surface, "IDirect3DSurface9", surface_m);
CLS(c_vb, "IDirect3DVertexBuffer9", vb_m);
CLS(c_ib, "IDirect3DIndexBuffer9", ib_m);
CLS(c_decl, "IDirect3DVertexDeclaration9", decl_m);
CLS(c_vs, "IDirect3DVertexShader9", vs_m);
CLS(c_ps, "IDirect3DPixelShader9", ps_m);
CLS(c_query, "IDirect3DQuery9", query_m);
CLS(c_sb, "IDirect3DStateBlock9", sb_m);
CLS(c_swap, "IDirect3DSwapChain9", swap_m);
_Static_assert(sizeof device_m / sizeof device_m[0] == 119, "IDirect3DDevice9 has 119 methods");
_Static_assert(sizeof d3d9_m / sizeof d3d9_m[0] == 17, "IDirect3D9 has 17 methods");
_Static_assert(sizeof texture_m / sizeof texture_m[0] == 22, "IDirect3DTexture9 has 22 methods");
_Static_assert(sizeof surface_m / sizeof surface_m[0] == 17, "IDirect3DSurface9 has 17 methods");
_Static_assert(sizeof vb_m / sizeof vb_m[0] == 14, "IDirect3DVertexBuffer9 has 14 methods");
_Static_assert(sizeof volume_m / sizeof volume_m[0] == 11, "IDirect3DVolume9 has 11 methods");
_Static_assert(sizeof swap_m / sizeof swap_m[0] == 10, "IDirect3DSwapChain9 has 10 methods");

// ---------------- exports ----------------
STDCALL(d3d9, Direct3DCreate9, 1) {
    uint32_t r = 0;
    g_lock();
    @autoreleasepool {
        if (!rt_metal_device()) rt_log("[d3d9] Direct3DCreate9: this Mac has no Metal device");
        else {
            D3D9 *o = calloc(1, sizeof *o);
            if (o) r = obj_wrap(&o->o, &c_d3d9, NULL, d3d9_destroy);
        }
    }
    g_unlock();
    rt_log("[d3d9] Direct3DCreate9(%u) -> 0x%x (Metal)", ARG(0), r);
    return r;
}
// D3DPERF (PIX markers): no performance tool is attached. BeginEvent and EndEvent return the event nesting
// level of the calling thread, as the Direct3D 9 documentation describes; a negative result is an error.
static _Thread_local int32_t perf_level;
STDCALL(d3d9, D3DPERF_GetStatus, 0) { return 0; }
STDCALL(d3d9, D3DPERF_SetOptions, 1) { return 0; }
STDCALL(d3d9, D3DPERF_BeginEvent, 2) { return (uint32_t)perf_level++; }
STDCALL(d3d9, D3DPERF_EndEvent, 0) { return perf_level > 0 ? (uint32_t)--perf_level : 0xFFFFFFFFu; }
