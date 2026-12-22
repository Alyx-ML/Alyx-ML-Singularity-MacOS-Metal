/* Tests of the MTSR2.2 upscaler of the scene (runtime/d3d9_mtsr.mm), called by tests/rt_tests.c. Objective-C++ (ARC).
 *
 * 1. The jitter: d3d9_mtsr_jitter gives the negation of the MTSR2.2 sequence (neon::Upscaler::jitter) with the cycle
 *    length of MTSR2.2 for the render width and the display width (d3d9_mtsr.h).
 * 2. The upscaler on the GPU: d3d9_mtsr_run upscales a scene of one colour, with depth, motion 0 and a reactive mask
 *    of 0, for 12 frames. The output must have the size of the display and the colour of the scene (MTSR2.2 returns
 *    the image in the units of its input), and the GPU must run the command buffers without an error.
 * The test does not check that the sign of the jitter that MTSR2.2 gets in d3d9_mtsr_run is correct.
 */
#import "d3d9_mtsr.h"
#include <NeonUpscaler.h>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <dispatch/dispatch.h>

extern "C" int mtsr_tests(void);
extern "C" int mtsr_start_failure(void);

static int failed;
#define CHECK(cond) \
    do { \
        if (!(cond)) { \
            failed++; \
            printf("    FAILED %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        } \
    } while (0)

static void test_jitter(void) {
    // the render widths of the aa modes (native, quality 67 %, balanced 59 %, performance 50 %) for a 1920 display
    static const uint32_t render_w[] = {1920, 1286, 1133, 960};
    const uint32_t display_w = 1920;
    for (uint32_t rw : render_w) {
        uint32_t phases = neon::Upscaler::jitterPhaseCount(rw, display_w);
        CHECK(phases > 0);
        if (!phases) continue;
        for (uint32_t f = 0; f < 2 * phases + 3; f++) {
            float jx = 0.0f, jy = 0.0f, nx = 0.0f, ny = 0.0f;
            d3d9_mtsr_jitter(f, rw, display_w, &jx, &jy);
            neon::Jitter j = neon::Upscaler::jitter(f, phases);
            CHECK(jx == -j.x && jy == -j.y);
            CHECK(std::fabs(jx) <= 0.5f && std::fabs(jy) <= 0.5f);
            d3d9_mtsr_jitter(f + phases, rw, display_w, &nx, &ny);   // the cycle of MTSR2.2 repeats
            CHECK(nx == jx && ny == jy);
        }
    }
}

static id<MTLTexture> target(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

static void test_upscale(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    CHECK(dev != nil && [dev supportsFamily:MTLGPUFamilyMetal4]);
    if (!dev || ![dev supportsFamily:MTLGPUFamilyMetal4]) return;
    M4Queue *queue = [[M4Queue alloc] initWithDevice:dev maxCommandBufferCount:4];
    CHECK(queue != nil);
    if (!queue) return;
    const NSUInteger iw = 64, ih = 36, ow = 128, oh = 72;
    const float rgb[3] = {0.25f, 0.5f, 0.75f};
    id<MTLTexture> color = target(dev, MTLPixelFormatRGBA16Float, iw, ih);
    id<MTLTexture> depth = target(dev, MTLPixelFormatDepth32Float, iw, ih);
    id<MTLTexture> motion = target(dev, MTLPixelFormatRG16Float, iw, ih);
    id<MTLTexture> mask = target(dev, MTLPixelFormatR8Unorm, iw, ih);
    id<MTLBuffer> read = [dev newBufferWithLength:ow * oh * 8 options:MTLResourceStorageModeShared];
    CHECK(color && depth && motion && mask && read);
    if (!color || !depth || !motion || !mask || !read) return;

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    // the command buffers that did not complete; signalled after the last frame (the queue runs them in order)
    static std::atomic<int> errors;
    errors = 0;
    const uint32_t frames = 12;
    for (uint32_t f = 0; f < frames; f++) @autoreleasepool {
        M4Cmd *cb = [queue commandBuffer];
        // the scene of this frame: one colour, depth 0.5, no motion, no reactive pixels
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        id<MTLTexture> colors[3] = {color, motion, mask};
        for (int i = 0; i < 3; i++) {
            MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[i];
            a.texture = colors[i];
            a.loadAction = MTLLoadActionClear;
            a.storeAction = MTLStoreActionStore;
            a.clearColor = i == 0 ? MTLClearColorMake(rgb[0], rgb[1], rgb[2], 1.0) : MTLClearColorMake(0, 0, 0, 0);
        }
        rp.depthAttachment.texture = depth;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = 0.5;
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];

        float jx = 0.0f, jy = 0.0f;
        d3d9_mtsr_jitter(f, (uint32_t)iw, (uint32_t)ow, &jx, &jy);
        id<MTLTexture> out = d3d9_mtsr_run(dev, cb, color, depth, motion, mask, ow, oh, 0.1f, 1000.0f, jx, jy, 0.5f, f == 0);
        CHECK(out != nil);
        if (out) {
            CHECK(out.width == ow && out.height == oh && out.pixelFormat == MTLPixelFormatRGBA16Float);
            if (f + 1 == frames) {
                M4Compute *b = [cb blitCommandEncoder];
                [b copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(ow, oh, 1) toBuffer:read destinationOffset:0
            destinationBytesPerRow:ow * 8 destinationBytesPerImage:ow * oh * 8];
                [b endEncoding];
                [cb keep:read];
            }
        }
        const bool last = f + 1 == frames;
        [cb addCompletedHandler:^(M4Cmd *c) {
            if (c.status != MTLCommandBufferStatusCompleted) errors++;
            if (last) dispatch_semaphore_signal(done);
        }];
        [cb commit];
    }
    long timed_out = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    CHECK(timed_out == 0);
    if (timed_out) return;
    CHECK(errors == 0);
    if (errors) return;

    // every pixel of the output has the colour of the scene (2 % for the half floats and the exposure of MTSR2.2)
    const _Float16 *px = (const _Float16 *)read.contents;
    NSUInteger wrong = 0;
    float worst[3] = {rgb[0], rgb[1], rgb[2]};
    for (NSUInteger i = 0; i < ow * oh; i++)
        for (int k = 0; k < 3; k++) {
            float v = (float)px[i * 4 + k];
            if (!(std::fabs(v - rgb[k]) <= 0.02f * rgb[k])) {
                if (!wrong) worst[0] = (float)px[i * 4], worst[1] = (float)px[i * 4 + 1], worst[2] = (float)px[i * 4 + 2];
                wrong++;
            }
        }
    if (wrong) printf("    %lu channel values differ from the scene; the first wrong pixel is (%g, %g, %g)\n",
                      (unsigned long)wrong, worst[0], worst[1], worst[2]);
    CHECK(wrong == 0);
    d3d9_mtsr_drop();
}

// a GPU that is not in the Metal 4 family: MTSR2.2 cannot start on it. All other calls go to the GPU of this Mac.
@interface OldGPU : NSProxy
- (instancetype)initWithDevice:(id<MTLDevice>)dev;
@end
@implementation OldGPU {
    id<MTLDevice> _dev;
}
- (instancetype)initWithDevice:(id<MTLDevice>)dev { _dev = dev; return self; }
- (BOOL)supportsFamily:(MTLGPUFamily)family { return family == MTLGPUFamilyMetal4 ? NO : [_dev supportsFamily:family]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel { return [(NSObject *)_dev methodSignatureForSelector:sel]; }
- (void)forwardInvocation:(NSInvocation *)inv { [inv invokeWithTarget:_dev]; }
@end

// 1 when d3d9_mtsr_run gave no image because MTSR2.2 did not start (the test of the graphics failures, rt_tests.c)
int mtsr_start_failure(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return 0;
        id<MTLDevice> old = (id<MTLDevice>)[[OldGPU alloc] initWithDevice:dev];
        id<MTLTexture> color = target(dev, MTLPixelFormatRGBA16Float, 32, 32);
        id<MTLTexture> depth = target(dev, MTLPixelFormatDepth32Float, 32, 32);
        id<MTLTexture> motion = target(dev, MTLPixelFormatRG16Float, 32, 32);
        d3d9_mtsr_drop();
        return d3d9_mtsr_run(old, nil, color, depth, motion, nil, 64, 64, 0.1f, 1000.0f, 0.0f, 0.0f, 0.0f, 1) == nil;
    }
}

int mtsr_tests(void) {
    failed = 0;
    @autoreleasepool {
        test_jitter();
        test_upscale();
    }
    return failed;
}
