// NeonUpscaler.h — Pure Apple Silicon (arm64) Metal 4 Anisotropic Temporal Upscaler
// Zero external weights, zero neural network dependencies, 100% native Metal 4 compute.
#pragma once

// Claude: NEON_ALLOW_X86_64_HOST: the CrossOver hook builds it x86_64 (Rosetta; same Apple GPU)
#if !defined(__aarch64__) && !defined(__arm64__) && !defined(NEON_ALLOW_X86_64_HOST)
#error "NeonUpscaler targets Apple Silicon (arm64) Metal 4 GPUs only."
#endif

#include <cstddef>
#include <cstdint>
#include <memory>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace neon {

struct Config {
    // Claude: the first render size. The render-size textures are made at it and grow when a frame
    // renders larger (FrameParams::renderWidth/Height): the first growth rounds up to 64 pixels, any
    // later one goes straight to maxRenderWidth/Height (dynamic resolution), as MTSR. A growth copies
    // the old contents, so the history goes on, as it does for any size inside the textures.
    uint32_t renderWidth   = 0;
    uint32_t renderHeight  = 0;
    uint32_t maxRenderWidth  = 0;   // Claude: the largest render size a frame may have; 0 = renderWidth/Height
    uint32_t maxRenderHeight = 0;
    uint32_t displayWidth  = 0;
    uint32_t displayHeight = 0;
    bool     hdrInput      = true;  // true: linear HDR input (hue-preserving peak transfer internally)
    bool     reversedDepth = true;  // true: 1 = near, 0 = far.  false: 0 = near, 1 = far

    // Internal exposure. The upscaler works in a tonemapped space whose heuristics are tuned for a
    // normally exposed image; the output is always returned in the input's own units.
    //   autoExposure = true : exposure follows the frame's average luminance (HDR input only).
    //                         FrameParams::preExposure > 0 overrides it for that frame.
    //   autoExposure = false: exposure is FrameParams::preExposure, or exposureScale when that is <= 0.
    bool     autoExposure  = true;
    float    exposureScale = 1.0f;

    float    sharpness     = 0.5f;  // sharpening in the post pass [0..1]; on by default (Claude, as MTSR's 0.5).
                                    // 0 = off (the post pass still runs for edgeSmooth; 2 passes only when both
                                    // are 0). Detail in motion (kMotionDetail) is put back only with it on.

    // Metal 4 does no hazard tracking. When true, encode() opens with a consumer barrier (waits for
    // earlier render / compute / blit work on the queue that produced its inputs and its own history)
    // and closes with a producer barrier (later fragment / compute / blit stages wait for the output).
    // Set to false only if your renderer already emits those queue barriers around encode().
    bool     emitQueueBarriers = true;

    // Claude: the motion texture is at display resolution (MetalFX's outputResolutionMotionVectors).
    // Each render pixel reads the texel under its centre; FrameParams::motionVectorScale then converts
    // to display pixels instead of render pixels (as MTSR's Config::motionAtDisplayRes).
    bool     motionAtDisplayRes = false;

    // Claude: the motion vectors include the jitter (MetalFX's jitteredMotionVectors): each carries this
    // frame's jitter minus the last one's, which is taken out before use (as MTSR's Config::jitteredMotion).
    bool     jitteredMotion = false;

    // Claude: MTSR's edge smoothing in the post pass (stair steps along outlines become slopes), 0 = off.
    // The post pass runs whenever this or sharpening is on.
    float    edgeSmooth = 0.6f;

    // Claude: when the render size has stayed the same for this many frames and the render-size
    // textures are larger than it, they are remade at that size (contents copied, history kept), so
    // the memory of an earlier, larger size is given back. 0 = never. A size that changes more often
    // than this (dynamic resolution) keeps its textures.
    uint32_t shrinkAfterFrames = 600;
};

struct Jitter {
    float x = 0.0f;
    float y = 0.0f;
};

#ifdef __OBJC__
struct FrameParams {
    id<MTLTexture> colorTexture    = nil; // render-res linear HDR/LDR color
    id<MTLTexture> depthTexture    = nil; // render-res depth (R32Float or a depth format)
    id<MTLTexture> motionTexture   = nil; // 2D motion vectors (cur -> prev): render-res, or display-res with motionAtDisplayRes
    id<MTLTexture> outputTexture   = nil; // display-res upscaled output (RGBA16F, ShaderWrite usage)

    float jitterX            = 0.0f; // render-pixel jitter offset; use Upscaler::jitterForFrame()
    float jitterY            = 0.0f;
    float motionVectorScaleX = 1.0f; // scales motionTexture.rg to render pixels (cur -> prev); display pixels with motionAtDisplayRes
    float motionVectorScaleY = 1.0f;
    bool  reset              = false;
    float preExposure        = 0.0f;  // see Config::autoExposure
    float sharpness          = -1.0f; // < 0 uses Config::sharpness; [0..1] overrides per frame

    // Camera planes, used to linearise depth. Leave cameraFar at 0 for an infinite far plane.
    // Both may stay 0: depth tests then stay correct near the camera and lose a little accuracy
    // close to a finite far plane.
    float cameraNear         = 0.0f;
    float cameraFar          = 0.0f;

    // Kept last so positional initialisation of the fields above stays source compatible.
    id<MTLTexture> reactiveTexture = nil; // optional render-res mask, .r in [0,1]: 1 = use only the
                                          // current frame (particles, animated textures, anything
                                          // drawn without motion vectors or depth). A mask smaller
                                          // than the render size is ignored (logged once).
    // Claude: this frame's render size (dynamic resolution), up to Config::maxRenderWidth/Height, in the
    // top-left of the input textures. 0 = Config::renderWidth/Height.
    uint32_t renderWidth  = 0;
    uint32_t renderHeight = 0;
    // Claude: the game's exposure (HDR input): a 1x1 texture whose .r, times exposureTextureScale, is the
    // exposure for the frame, read on the GPU. Takes the place of preExposure and auto exposure.
    id<MTLTexture> exposureTexture = nil;
    float exposureTextureScale = 1.0f;

    // Claude: optional early retirement on a single ordered Metal 4 queue. Supply fresh options
    // used exactly once to commit this command buffer after all prior encodes on that queue.
    // Leave nil when the submitter is external. Requires emitQueueBarriers.
    MTL4CommitOptions* commitOptions = nil;
};
#endif

class Upscaler {
public:
    Upscaler();
    ~Upscaler();
    Upscaler(const Upscaler&) = delete;
    Upscaler& operator=(const Upscaler&) = delete;

#ifdef __OBJC__
    // Claude (85): may be called again (a new size or setting). The old buffers, textures and pipelines are
    // held 2 s for frames still on the GPU, as on destruction, and residencySet() stays the same object, so
    // a queue it is attached to needs nothing new. A render size above the display's is refused.
    bool init(id<MTLDevice> device, id<MTL4Compiler> compiler, const Config& cfg);
    // Claude: false: nothing was recorded and the output is unwritten (not initialised, a missing or
    // too-small texture, a texture that is not single-sample 2D with read use (inputs) or write use
    // (output), or textures for a larger render size could not be made). A jitter or vector scale that
    // is not a finite number makes the frame a reset. The caller keeps the
    // input and output textures resident on the queue; internal ones are in residencySet().
    bool encode(id<MTL4CommandBuffer> cmd, const FrameParams& fp);
    void attachResidency(id<MTL4CommandQueue> queue);
    void detachResidency(id<MTL4CommandQueue> queue);
    id<MTLResidencySet> residencySet() const;   // Claude: for [commandBuffer useResidencySet:] on a queue you do not own
#endif
#ifdef NEON_PASS_TIMING
    // Claude: test builds only. GPU timestamps between the passes; passTimes() gives the median ms of
    // {exposure + scatter, prepare, reconstruct, sharpen or smoothing} over frames [from, to) since passReset().
    void passReset();
    void passTimes(uint32_t from, uint32_t to, double out[4]) const;
#endif

    bool   isValid() const;               // init() succeeded; encode() returns false otherwise
    size_t allocatedMemoryBytes() const;  // Claude: all internal textures and buffers, replaced ones included until they are let go

    // Jitter. Claude: the upscaler finds each frame's jitter among the last jitterPhaseCount() frames'
    // and compares the frames that match, so any sequence that repeats within that many frames works
    // (the game's own cycle, as MTSR). jitterForFrame() gives one that does. A longer or random
    // sequence still upscales correctly; same-jitter change detection then has nothing to compare.
    // Claude (34): the count is the one for the render size of the last frame, as on a new instance.
    uint32_t jitterPhaseCount() const;
    uint32_t measuredJitterPeriod() const;   // Claude: the caller's jitter cycle as last measured; 0 = none yet
    bool     comparesNearestJitter() const;  // Claude (63): the caller's jitter never repeats; frames are compared with the nearest one
    Jitter   jitterForFrame(uint64_t frameIndex) const;

    static uint32_t jitterPhaseCount(uint32_t renderWidth, uint32_t displayWidth);
    // Halton (2,3) jitter in [-0.5, +0.5] render pixels with an explicit cycle length.
    static Jitter   jitter(uint32_t frameIndex, uint32_t phases);

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace neon
