// MTSR2.2 temporal anti-aliasing and upscaling of the scene (d3d9_mtsr.h). Objective-C++ (ARC): NeonUpscaler.h takes
// the Metal objects as id<...> (third_party/mtsr2.2/libNeonUpscaler.a holds the code and the shaders of MTSR2.2).
#import "d3d9_mtsr.h"
#include "graphics_error.h"
#include <NeonUpscaler.h>
#include <cmath>
#include <memory>

extern "C" {
void rt_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void rt_fatal(const char *fmt, ...) __attribute__((format(printf, 1, 2), noreturn));
}

// One upscaler, its output and the sizes it was made for. The command buffers keep it (M4Cmd keep:) until the GPU has
// run them, so a new upscaler does not free the textures of the old one while the GPU still uses them (Metal 4 does
// not track resources: the destructor of the upscaler must not run while a frame that uses them is in flight).
// MTSR2.2 keeps 32 frames of constants and argument tables (kRingSlots), more than the Direct3D 9 layer has in flight.
@interface MtsrBox : NSObject {
@public
    std::unique_ptr<neon::Upscaler> up;
    id<MTLTexture> out;   // RGBA16Float, ow x oh: FrameParams::outputTexture
    NSUInteger iw, ih, ow, oh;
}
@end
@implementation MtsrBox
@end

static MtsrBox *g_box;
// the sizes of the last upscaler that MTSR2.2 did not make: no new try (a blocking compile) until a size changes
static struct { NSUInteger iw, ih, ow, oh; int set; } g_failed;
static int g_logged_planes, g_logged_skip;

id<MTLTexture> d3d9_mtsr_run(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> depth,
                               id<MTLTexture> motion, id<MTLTexture> mask, NSUInteger ow, NSUInteger oh,
                               float zn, float zf, float jx, float jy, float sharpness, int reset) {
    NSUInteger iw = color.width, ih = color.height;
    if (!(zn > 0.0f) || !(zf > zn) || !std::isfinite(zf)) {
        if (!g_logged_planes) rt_log("[d3d9] MTSR2.2: no near and far plane of the scene camera (near %g, far %g); such frames have "
                                     "no anti-aliasing", zn, zf);
        g_logged_planes = 1;
        return nil;
    }
    if (depth.pixelFormat != MTLPixelFormatDepth32Float || depth.width != iw || depth.height != ih ||
        motion.pixelFormat != MTLPixelFormatRG16Float || motion.width != iw || motion.height != ih ||
        (mask && (mask.pixelFormat != MTLPixelFormatR8Unorm || mask.width != iw || mask.height != ih)) ||
        !iw || !ih || ow < iw || oh < ih || ow > UINT32_MAX || oh > UINT32_MAX)
        rt_fatal("[d3d9] MTSR2.2: the inputs do not fit (color %lux%lu, depth %lux%lu format %lu, motion %lux%lu format %lu, "
                 "output %lux%lu)", (unsigned long)iw, (unsigned long)ih, (unsigned long)depth.width, (unsigned long)depth.height,
                 (unsigned long)depth.pixelFormat, (unsigned long)motion.width, (unsigned long)motion.height,
                 (unsigned long)motion.pixelFormat, (unsigned long)ow, (unsigned long)oh);
    MtsrBox *b = g_box;
    if (!b || b->iw != iw || b->ih != ih || b->ow != ow || b->oh != oh) {
        if (g_failed.set && g_failed.iw == iw && g_failed.ih == ih && g_failed.ow == ow && g_failed.oh == oh)
            return nil;
        g_box = nil;
        id<MTL4Compiler> comp = m4_compiler(dev);
        if (!comp) {
            rt_graphics_error(RT_NO_AA, "[d3d9] MTSR2.2: no Metal 4 compiler; the scene has no anti-aliasing");
            g_failed = {iw, ih, ow, oh, 1};
            return nil;
        }
        neon::Config c;
        c.renderWidth = (uint32_t)iw; c.renderHeight = (uint32_t)ih;
        c.maxRenderWidth = (uint32_t)iw; c.maxRenderHeight = (uint32_t)ih;
        c.displayWidth = (uint32_t)ow; c.displayHeight = (uint32_t)oh;
        c.hdrInput = true;          // the scene is linear HDR (values far above 1.0 at lights)
        c.autoExposure = true;      // the scene is not pre-exposed: MTSR2.2 finds the exposure (as MetalFX, autoExposureEnabled)
        c.reversedDepth = false;    // Direct3D depth of the game: 0 at the near plane
        // the encoders of mtl4.h do not order themselves against code that encodes into the command buffer itself
        c.emitQueueBarriers = true;
        // the sharpening (the Sharpening setting) goes in each frame (FrameParams::sharpness); the other values are
        // the defaults of MTSR2.2
        c.sharpness = sharpness;
        auto up = std::make_unique<neon::Upscaler>();
        if (!up->init(dev, comp, c)) {   // the cause is on stderr (MTSR2.2 writes it)
            rt_graphics_error(RT_NO_AA, "[d3d9] MTSR2.2 did not start for %lux%lu -> %lux%lu (the GPU is not in the Metal 4 family, or its shaders, "
                   "pipeline states, textures, buffers or argument tables were not made); the scene has no anti-aliasing",
                   (unsigned long)iw, (unsigned long)ih, (unsigned long)ow, (unsigned long)oh);
            g_failed = {iw, ih, ow, oh, 1};
            return nil;
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:ow height:oh mipmapped:NO];
        td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> out = [dev newTextureWithDescriptor:td];
        if (!out) {
            rt_graphics_error(RT_NO_AA, "[d3d9] MTSR2.2: Metal did not make the output texture (%lux%lu); the scene has no anti-aliasing",
                   (unsigned long)ow, (unsigned long)oh);
            g_failed = {iw, ih, ow, oh, 1};
            return nil;
        }
        out.label = @"MTSR2.2 output";
        b = [MtsrBox new];
        b->up = std::move(up);
        b->out = out;
        b->iw = iw; b->ih = ih; b->ow = ow; b->oh = oh;
        g_box = b;
        g_failed.set = 0;
        reset = 1;
        rt_log("[d3d9] MTSR2.2 temporal %s %lux%lu -> %lux%lu (near %g, far %g, jitter cycle %u, %llu KB of GPU memory)",
               ow != iw || oh != ih ? "upscaling" : "anti-aliasing", (unsigned long)iw, (unsigned long)ih,
               (unsigned long)ow, (unsigned long)oh, zn, zf, b->up->jitterPhaseCount(),
               (unsigned long long)(b->up->allocatedMemoryBytes() / 1024));
    }
    neon::FrameParams fp;
    fp.colorTexture = color;
    fp.depthTexture = depth;
    fp.motionTexture = motion;
    fp.reactiveTexture = mask;
    fp.outputTexture = b->out;
    fp.renderWidth = (uint32_t)iw; fp.renderHeight = (uint32_t)ih;
    // MTSR2.2 (as MTSR): pixel (i, j) shows the point at its centre + jitter; the jitter of MetalFX (jx, jy) is the
    // negation
    fp.jitterX = -jx; fp.jitterY = -jy;
    // motion texel x scale = the offset in input pixels from the position in this frame to the previous position
    fp.motionVectorScaleX = 1.0f; fp.motionVectorScaleY = 1.0f;
    fp.cameraNear = zn; fp.cameraFar = zf;
    fp.preExposure = 0.0f;   // its own auto exposure (Config::autoExposure)
    fp.sharpness = sharpness;
    fp.reset = reset != 0;
    [cb keep:b];
    [cb keep:color]; [cb keep:depth]; [cb keep:motion]; [cb keep:b->out];
    if (mask) [cb keep:mask];
    [cb useResidencySet:b->up->residencySet()];
    // false: MTSR2.2 skipped the frame and did not write its output (a missing or too small texture, or no memory for
    // its render-size textures)
    if (!b->up->encode([cb external], fp)) {
        if (!g_logged_skip) rt_graphics_error(NULL, "[d3d9] MTSR2.2 skipped a frame (%lux%lu -> %lux%lu): its inputs are not usable, or Metal did "
                                   "not make its textures; such frames have no anti-aliasing", (unsigned long)iw,
                                   (unsigned long)ih, (unsigned long)ow, (unsigned long)oh);
        g_logged_skip = 1;
        return nil;
    }
    return b->out;
}
void d3d9_mtsr_jitter(uint32_t frame, uint32_t render_w, uint32_t display_w, float *jx, float *jy) {
    neon::Jitter j = neon::Upscaler::jitter(frame, neon::Upscaler::jitterPhaseCount(render_w, display_w));
    *jx = -j.x; *jy = -j.y;
}
void d3d9_mtsr_drop(void) {
    g_box = nil;
    g_failed.set = 0;
}
