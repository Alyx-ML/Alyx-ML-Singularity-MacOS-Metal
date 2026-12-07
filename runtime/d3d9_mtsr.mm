// MTSR temporal anti-aliasing and upscaling of the scene (d3d9_mtsr.h). Objective-C++ (ARC): MTSR.h takes
// the Metal objects as mtsr::Handle (third_party/mtsr/libMTSR.a holds the code of MTSR).
#import "d3d9_mtsr.h"
#include <MTSR.h>
#include <cmath>
#include <memory>
#include <string>

extern "C" {
void rt_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void rt_fatal(const char *fmt, ...) __attribute__((format(printf, 1, 2), noreturn));
}

// The frames that the Direct3D 9 layer keeps in flight (three), and the frame that it encodes: the size of the
// constant ring of MTSR (Config::framesInFlight).
static const uint32_t MTSR_FRAMES = 4;

// One upscaler, its output and the values it was made for. The command buffers keep it (M4Cmd keep:) until the GPU has
// run them, so a new upscaler does not free the textures of the old one while the GPU still uses them (Metal 4 does
// not track resources: the destructor of the upscaler must not run while a frame that uses them is in flight).
@interface MtsrBox : NSObject {
@public
    std::unique_ptr<mtsr::Upscaler> up;
    id<MTLTexture> out;   // RGBA16Float, ow x oh: FrameInputs::output
    NSUInteger iw, ih, ow, oh;
    int mask, sharpen;
}
@end
@implementation MtsrBox
@end

static MtsrBox *g_box;
// the values of the last upscaler that MTSR did not make: no new try (a blocking compile) until a value changes
static struct { NSUInteger iw, ih, ow, oh; int mask, sharpen, set; } g_failed;
static int g_logged_planes, g_logged_skip;

static const char *error_text(mtsr::Error e) {
    switch (e) {
    case mtsr::Error::UnsupportedDevice: return "the GPU is not in the Metal 4 family, or there is no Metal 4 compiler";
    case mtsr::Error::InvalidConfig: return "the sizes are not valid";
    case mtsr::Error::ShaderCompile: return "its shaders did not compile";
    case mtsr::Error::PipelineCompile: return "its pipeline states were not made";
    case mtsr::Error::ResourceAllocation: return "Metal did not make its textures, buffers, argument tables or residency set";
    }
    return "an unknown error";
}

id<MTLTexture> d3d9_mtsr_run(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> depth,
                               id<MTLTexture> motion, id<MTLTexture> mask, NSUInteger ow, NSUInteger oh,
                               float zn, float zf, float jx, float jy, float sharpness, int reset) {
    NSUInteger iw = color.width, ih = color.height;
    if (!(zn > 0.0f) || !(zf > zn) || !std::isfinite(zf)) {
        if (!g_logged_planes) rt_log("[d3d9] MTSR: no near and far plane of the scene camera (near %g, far %g); such frames have "
                                     "no anti-aliasing", zn, zf);
        g_logged_planes = 1;
        return nil;
    }
    if (depth.pixelFormat != MTLPixelFormatDepth32Float || depth.width != iw || depth.height != ih ||
        motion.pixelFormat != MTLPixelFormatRG16Float || motion.width != iw || motion.height != ih ||
        (mask && (mask.pixelFormat != MTLPixelFormatR8Unorm || mask.width != iw || mask.height != ih)) ||
        !iw || !ih || ow < iw || oh < ih || ow > UINT32_MAX || oh > UINT32_MAX)
        rt_fatal("[d3d9] MTSR: the inputs do not fit (color %lux%lu, depth %lux%lu format %lu, motion %lux%lu format %lu, "
                 "output %lux%lu)", (unsigned long)iw, (unsigned long)ih, (unsigned long)depth.width, (unsigned long)depth.height,
                 (unsigned long)depth.pixelFormat, (unsigned long)motion.width, (unsigned long)motion.height,
                 (unsigned long)motion.pixelFormat, (unsigned long)ow, (unsigned long)oh);
    int has_mask = mask != nil;
    int sharpen = sharpness > 0.0f;
    MtsrBox *b = g_box;
    if (!b || b->iw != iw || b->ih != ih || b->ow != ow || b->oh != oh || b->mask != has_mask || b->sharpen != sharpen) {
        if (g_failed.set && g_failed.iw == iw && g_failed.ih == ih && g_failed.ow == ow && g_failed.oh == oh &&
            g_failed.mask == has_mask && g_failed.sharpen == sharpen)
            return nil;
        g_box = nil;
        id<MTL4Compiler> comp = m4_compiler(dev);
        if (!comp) {
            rt_log("[d3d9] MTSR: no Metal 4 compiler; the scene has no anti-aliasing");
            g_failed = {iw, ih, ow, oh, has_mask, sharpen, 1};
            return nil;
        }
        mtsr::Config c;
        c.maxRenderWidth = (uint32_t)iw; c.maxRenderHeight = (uint32_t)ih;
        c.displayWidth = (uint32_t)ow; c.displayHeight = (uint32_t)oh;
        c.depthIsDepthFormat = true;   // Depth32Float
        c.reversedZ = false;           // Direct3D depth of the game: 0 at the near plane
        c.reactiveMask = has_mask != 0;
        // the sharpening of MTSR (the Sharpening setting); off: its pass 3 still runs for the edge smoothing
        c.sharpen = sharpen != 0;
        // the residency set goes to the command buffer through M4Cmd (useResidencySet below)
        c.attachResidencySet = false;
        // the encoders of mtl4.h do not order themselves against code that encodes into the command buffer itself
        c.queueBarriers = true;
        c.framesInFlight = MTSR_FRAMES;
        // the shaders: MTSR.metallib in the Resources folder of the app (next to the executable outside an app bundle)
        NSString *lib = [[NSBundle mainBundle] pathForResource:@"MTSR" ofType:@"metallib"];
        if (!lib) {
            rt_log("[d3d9] MTSR: the app has no MTSR.metallib (Contents/Resources); the scene has no anti-aliasing");
            g_failed = {iw, ih, ow, oh, has_mask, sharpen, 1};
            return nil;
        }
        c.metallibPath = lib.fileSystemRepresentation;
        // the other values (threadgroup size, Tuning) are the defaults of MTSR
        std::string log;
        auto r = mtsr::Upscaler::create(dev, comp, c, &log);
        if (!r) {
            while (!log.empty() && log.back() == '\n') log.pop_back();
            rt_log("[d3d9] MTSR did not start for %lux%lu -> %lux%lu: %s%s%s; the scene has no anti-aliasing",
                   (unsigned long)iw, (unsigned long)ih, (unsigned long)ow, (unsigned long)oh, error_text(r.error()),
                   log.empty() ? "" : ": ", log.c_str());
            g_failed = {iw, ih, ow, oh, has_mask, sharpen, 1};
            return nil;
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:ow height:oh mipmapped:NO];
        td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> out = [dev newTextureWithDescriptor:td];
        if (!out) {
            rt_log("[d3d9] MTSR: Metal did not make the output texture (%lux%lu); the scene has no anti-aliasing",
                   (unsigned long)ow, (unsigned long)oh);
            g_failed = {iw, ih, ow, oh, has_mask, sharpen, 1};
            return nil;
        }
        out.label = @"MTSR output";
        b = [MtsrBox new];
        b->up = std::make_unique<mtsr::Upscaler>(std::move(*r));
        b->out = out;
        b->iw = iw; b->ih = ih; b->ow = ow; b->oh = oh; b->mask = has_mask; b->sharpen = sharpen;
        g_box = b;
        g_failed.set = 0;
        reset = 1;
        rt_log("[d3d9] MTSR temporal %s %lux%lu -> %lux%lu (near %g, far %g%s%s, %llu KB of GPU memory)",
               ow != iw || oh != ih ? "upscaling" : "anti-aliasing", (unsigned long)iw, (unsigned long)ih,
               (unsigned long)ow, (unsigned long)oh, zn, zf, has_mask ? ", reactive mask" : "", sharpen ? ", sharpening" : "",
               (unsigned long long)(b->up->memoryFootprint() / 1024));
    }
    mtsr::FrameInputs in;
    in.color = color;
    in.depth = depth;
    in.motion = motion;
    in.reactive = mask;
    in.output = b->out;
    in.renderWidth = (uint32_t)iw; in.renderHeight = (uint32_t)ih;
    // MTSR: pixel (i, j) shows the point at its centre + jitter; the jitter of MetalFX (jx, jy) is the negation
    in.jitterX = -jx; in.jitterY = -jy;
    // motion texel x scale = the offset in input pixels from the position in this frame to the previous position
    in.motionScaleX = 1.0f; in.motionScaleY = 1.0f;
    in.cameraNear = zn; in.cameraFar = zf;
    in.preExposure = 1.0f;   // the scene is not pre-exposed
    in.sharpness = sharpness;
    in.reset = reset != 0;
    [cb keep:b];
    [cb keep:color]; [cb keep:depth]; [cb keep:motion]; [cb keep:b->out];
    if (mask) [cb keep:mask];
    [cb useResidencySet:(__bridge id<MTLResidencySet>)b->up->residencySet().ptr];
    // false: MTSR skipped the frame and did not write its output (inputs it cannot use, or no memory for its render
    // targets)
    if (!b->up->encode([cb external], in)) {
        if (!g_logged_skip) rt_log("[d3d9] MTSR skipped a frame (%lux%lu -> %lux%lu): its inputs are not usable, or Metal did not "
                                   "make its render targets; such frames have no anti-aliasing", (unsigned long)iw,
                                   (unsigned long)ih, (unsigned long)ow, (unsigned long)oh);
        g_logged_skip = 1;
        return nil;
    }
    return b->out;
}
void d3d9_mtsr_jitter(uint32_t frame, uint32_t render_w, uint32_t display_w, float *jx, float *jy) {
    mtsr::Jitter j = mtsr::Upscaler::jitter(frame, render_w, display_w);
    *jx = -j.x; *jy = -j.y;
}
void d3d9_mtsr_drop(void) {
    g_box = nil;
    g_failed.set = 0;
}
