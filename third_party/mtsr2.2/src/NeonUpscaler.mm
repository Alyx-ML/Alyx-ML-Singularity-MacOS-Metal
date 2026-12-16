// NeonUpscaler.mm — Pure Apple Silicon (arm64) Metal 4 Temporal Upscaler
// Render-res 3x3 analysis + lean 2x2 display-res resolve, pre-bound Metal 4 argument tables,
// compile-time function constants, private untracked textures (no heap: the render-size ones are remade
// when the render size grows). Memory is about 40 bytes per render pixel plus 16 per display pixel (the
// two RGBA16F history textures); see allocatedMemoryBytes().
// Claude: NEON_ALLOW_X86_64_HOST lets the CrossOver hook build it x86_64 (CrossOver runs under Rosetta;
// the GPU is the same Apple GPU).
#if !defined(__aarch64__) && !defined(__arm64__) && !defined(NEON_ALLOW_X86_64_HOST)
#error "NeonUpscaler targets Apple Silicon (arm64) Metal 4 GPUs only."
#endif

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "../include/NeonUpscaler.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

namespace neon {

namespace {

// build.sh precompiles the shader and defines NEON_METALLIB_FILE, which removes the runtime source
// compile from init(). Without it the Metal source itself is embedded and compiled on first use.
#ifdef NEON_METALLIB_FILE
static const unsigned char kNeonMetallib[] = {
#embed NEON_METALLIB_FILE
};
#else
static const char kNeonShaderSource[] = {
#embed "NeonUpscaler.metal"
    , 0
};
#endif

struct PrepareParams {
    uint32_t renderSize[2];
    uint32_t blockGrid[2];
    float    mvScaleRender[2];
    float    mvScaleDisplay[2];
    float    invRenderSize[2];
    float    curJitter[2];
    float    prevJitter[2];
    float    depthA;
    float    depthB;
    uint32_t phaseIdx;
    uint32_t phaseCols;
    uint32_t phases;
    uint32_t reset;
    uint32_t statSlot;
    uint32_t phaseStatSlot;
    uint32_t phaseValid;
    uint32_t hasReactive;
    float    mvReadScale[2];
    uint32_t mvMax[2];
    float    prevScale[2];      // Claude: dynamic resolution (see the Metal struct)
    float    invTexRender[2];
    uint32_t prevRenderMax[2];
    uint32_t prevBlockMax[2];
    uint32_t sizeChanged;
    uint32_t prevStatSlot;      // Claude: last frame's stats slot (scene-cut vote restarts stillness)
    float    mvFix[2];          // Claude: added to the raw vector (Config::jitteredMotion), else 0
    float    prevToCurrentRender[2];  // Claude: last frame's raw units in this frame's pixels
    uint32_t motionUnitsChanged;
    float    phaseOff;          // Claude (63): see the Metal struct
};
// Claude: must match the Metal struct byte for byte (float2 / uint2 there are 8-aligned).
static_assert(offsetof(PrepareParams, mvReadScale) == 96 && offsetof(PrepareParams, mvMax) == 104 &&
              offsetof(PrepareParams, prevScale) == 112 && offsetof(PrepareParams, sizeChanged) == 144 && offsetof(PrepareParams, mvFix) == 152 &&
              offsetof(PrepareParams, prevToCurrentRender) == 160 && offsetof(PrepareParams, motionUnitsChanged) == 168 && sizeof(PrepareParams) == 176);

struct ReconstructParams {
    uint32_t renderSize[2];
    uint32_t displaySize[2];
    float    scale[2];
    float    invScale[2];
    float    invRenderSize[2];
    float    invDisplaySize[2];
    float    jitterOffset[2];
    float    mvScale[2];
    float    mvScaleRender[2];
    float    maxAccum;
    float    skyW;
    uint32_t reset;
    uint32_t statSlot;
    uint32_t sceneCutThreshold;
    float    prevJitterX;       // Claude: last frame's jitter for the relight (see the Metal struct)
    float    invTexRender[2];
    float    invBlkTex[2];
    uint32_t boxAll;            // Claude (70): 1 where the jitter gives a display pixel enough sample places (see kBoxAllMinPos)
    uint32_t phaseLive;         // Claude: this frame's jitter repeats a stored one (see the Metal struct)
    uint32_t mvMax[2];
    float    mvFix[2];          // Claude: as PrepareParams
    float    prevJitterY;
    float    pad2;
};
static_assert(offsetof(ReconstructParams, invTexRender) == 96 && offsetof(ReconstructParams, mvMax) == 120 &&
              offsetof(ReconstructParams, mvFix) == 128 && sizeof(ReconstructParams) == 144);

struct SharpenParams {
    uint32_t displaySize[2];
    float    sharpness;
    uint32_t statSlot;
    float    maxAccum;
    float    gainMoving;
    float    gainStill;
    float    blurFresh;
    float    ringLimit;
    float    edgeSmooth;
    float    edgeSmoothTex;
    float    upscale;
    float    invScale[2];
    float    jitterOffset[2];
    uint32_t renderMax[2];
    float    shKey;             // 0.5 / kAutoExposureKey when auto-exposure owns key, else 1.0
    float    pad0;
};
static_assert(offsetof(SharpenParams, invScale) == 48 && offsetof(SharpenParams, renderMax) == 64 &&
              offsetof(SharpenParams, shKey) == 72 && sizeof(SharpenParams) == 80);

struct ExposureParams {
    float    manualExposure;
    float    initExposure;
    float    keyLog2;
    float    invBlockCount;
    float    phases;
    uint32_t statSlot;
    uint32_t prevStatSlot;
    uint32_t ringSlot;
    uint32_t hasStats;
    uint32_t snap;
    uint32_t reset;
    uint32_t isFirstFrame;
    uint32_t hasExposureTex;    // Claude: the game's exposure texture
    float    exposureTexScale;
};
static_assert(sizeof(ExposureParams) == 56);

static constexpr float    kWScale     = 32768.0f; // scale linear w=near/viewZ by 2^15 to use full FP16 exponent range
static constexpr uint32_t kStatStride = 136; // uint32 per slot in the frame-statistics buffer (matches the shader)
static constexpr uint32_t kExpStride  = 8;   // float  per slot in the exposure buffer (two float4)
static constexpr uint32_t kIndStride  = 4;   // uint32 per ring slot for MTLDispatchThreadgroupsIndirectArguments (16-byte aligned)

static constexpr uint32_t kRingSlots      = 32;  // argument tables + constants: safe with 20+ upscales in flight
static constexpr uint32_t kStatSlots      = 128; // frame statistics + exposure: must outlive one jitter cycle (<= 72)
static constexpr uint32_t kConstStride    = 256;
// Claude: each ring slot is bound once. Frame submission only updates the mapped bytes.
struct FrameConstants {
    alignas(kConstStride) ExposureParams exposure;
    alignas(kConstStride) PrepareParams prepare;
    alignas(kConstStride) ReconstructParams reconstruct;
    alignas(kConstStride) SharpenParams sharpen;
};
static_assert(sizeof(FrameConstants) == 4 * kConstStride);

static constexpr uint32_t kPhaseCols      = 8;
static constexpr uint32_t kMaxPhases      = 72;
// Claude: a frame is compared with one of the same jitter up to this many frames back. Past the longest
// cycle, so a frame off the caller's cycle does not end the comparison; inside the statistics ring.
static constexpr uint32_t kMaxAge         = kMaxPhases + 8;
static_assert(kMaxAge + 1u == 81u, "kCleanBase in NeonUpscaler.metal is kMaxAge + 1: change both");   // Claude (74)
static constexpr float    kBoxAllMinPos   = 6.0f;   // Claude (70): sample places a display pixel needs for the settled box everywhere (see rp.boxAll)
static_assert(kMaxAge < kStatSlots);
static constexpr uint32_t kExecWidth      = 32;  // neon_prepare reduces each 8x8 group as exactly two SIMD groups

// Scene geometric-mean luminance that auto-exposure maps to exposure 1.0 — the brightness the
// reconstruction thresholds were tuned at.
static constexpr float kAutoExposureKey = 0.22f;

inline uint32_t divUp(uint32_t a, uint32_t b) { return (a + b - 1u) / b; }

id<MTL4ArgumentTable> makeArgTable(id<MTLDevice> dev, NSUInteger nBuf, NSUInteger nTex, NSString* label) {
    MTL4ArgumentTableDescriptor* d = [MTL4ArgumentTableDescriptor new];
    d.maxBufferBindCount       = nBuf;
    d.maxTextureBindCount      = nTex;
    d.maxSamplerStateBindCount = 0;
    d.initializeBindings       = YES;
    d.label                    = label;
    NSError* err = nil;
    id<MTL4ArgumentTable> tbl = [dev newArgumentTableWithDescriptor:d error:&err];
    if (!tbl) {
        fprintf(stderr, "NeonUpscaler: arg table %s failed: %s\n",
                label.UTF8String, err.localizedDescription.UTF8String);
    }
    return tbl;
}

// Claude: match the function constant indices in NeonUpscaler.metal. The host chooses
// the layout once. Only depth format and sharpening can change per frame.
struct PipelineOptions {
    bool depthFormat = false;
    bool writeOutput = false;
    bool emitEdgeTiles = false;
    bool sharpen = false;
    bool edgeSmooth = false;
    bool indirectTiles = false;
    bool quadSides = false;   // Claude (71): neon_prepare's block pattern, see kQuadSides in the shader
    bool quadOff = false;     // Claude (71): neon_prepare leaves the pattern term out, see kQuadOff
    bool boxUpright = false;  // Claude (72): neon_reconstruct's sample box stays upright where it is square, see kBoxUpright
    bool lineFew = false;     // Claude (75): neon_reconstruct's along-line box for few sample places, see kLineFew
};

id<MTLComputePipelineState> makeSpecializedPipeline(
    id<MTL4Compiler> compiler, id<MTLLibrary> lib, NSString* name,
    NSUInteger maxThreads, const Config& cfg, PipelineOptions options)
{
    MTLFunctionConstantValues* fcv = [MTLFunctionConstantValues new];
    auto flag = [&](NSUInteger index, bool value) {
        [fcv setConstantValue:&value type:MTLDataTypeBool atIndex:index];
    };
    flag(0, cfg.hdrInput);
    flag(1, options.depthFormat);
    flag(2, options.writeOutput);
    flag(3, options.emitEdgeTiles);
    flag(4, options.sharpen);
    flag(5, options.edgeSmooth);
    flag(6, options.indirectTiles);
    flag(7, cfg.motionAtDisplayRes);
    flag(8, options.quadSides);
    flag(9, options.quadOff);
    flag(10, options.boxUpright);
    flag(11, options.lineFew);

    MTL4LibraryFunctionDescriptor* baseFn = [MTL4LibraryFunctionDescriptor new];
    baseFn.library = lib;
    baseFn.name    = name;

    MTL4SpecializedFunctionDescriptor* specFn = [MTL4SpecializedFunctionDescriptor new];
    specFn.functionDescriptor = baseFn;
    specFn.constantValues     = fcv;

    MTL4ComputePipelineDescriptor* desc = [MTL4ComputePipelineDescriptor new];
    desc.computeFunctionDescriptor                       = specFn;
    desc.threadGroupSizeIsMultipleOfThreadExecutionWidth = (maxThreads % kExecWidth) == 0;
    desc.maxTotalThreadsPerThreadgroup                   = maxThreads;

    NSError* err = nil;
    id<MTLComputePipelineState> pso = [compiler newComputePipelineStateWithDescriptor:desc
                                                                  compilerTaskOptions:nil
                                                                                error:&err];
    if (!pso) {
        fprintf(stderr, "NeonUpscaler: pipeline %s failed: %s\n",
                name.UTF8String, err.localizedDescription.UTF8String);
    }
    return pso;
}

bool isDepthPixelFormat(MTLPixelFormat f) {
    return f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float ||
           f == MTLPixelFormatDepth32Float_Stencil8;
}

float halton(uint32_t index, uint32_t base) {
    float f = 1.0f, r = 0.0f;
    while (index > 0u) {
        f /= float(base);
        r += f * float(index % base);
        index /= base;
    }
    return r;
}

} // namespace

// Claude: one private, untracked texture (no heap: the render-size textures are remade when the
// render size grows, see allocRender).
static id<MTLTexture> makePrivateTexture(id<MTLDevice> dev, uint32_t w, uint32_t h, MTLPixelFormat fmt, NSString* label) {
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:std::max(w, 1u)
                                                                                 height:std::max(h, 1u)
                                                                              mipmapped:NO];
    td.usage              = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode        = MTLStorageModePrivate;
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    t.label = label;
    return t;
}

struct Upscaler::Impl {
    id<MTLDevice> device = nil;
    Config cfg{};
    bool   ready = false;

#ifdef NEON_PASS_TIMING
    // Claude: test builds only (see Upscaler::passTimes). 5 timestamps per frame, 400 frames.
    static constexpr uint32_t kTsFrames = 400;
    id<MTL4CounterHeap> tsHeap = nil;
    uint32_t tsFrame = 0;
    void ts(id<MTL4ComputeCommandEncoder> enc, uint32_t k) {
        if (!tsHeap) {
            MTL4CounterHeapDescriptor* d = [MTL4CounterHeapDescriptor new];
            d.type = MTL4CounterHeapTypeTimestamp; d.count = kTsFrames * 5;
            NSError* err = nil;   // the driver writes here on failure, so it must not be nil
            tsHeap = [device newCounterHeapWithDescriptor:d error:&err];
            if (!tsHeap) { fprintf(stderr, "neon: counter heap: %s\n", err.localizedDescription.UTF8String); return; }
        }
        [enc writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:tsHeap
                                   atIndex:(tsFrame % kTsFrames) * 5 + k];
    }
#endif

    id<MTLComputePipelineState> psoExposure           = nil;
    id<MTLComputePipelineState> psoScatter            = nil; // occlusion rebuild, depth as R32Float / R16Float ...
    id<MTLComputePipelineState> psoScatterDepthFmt    = nil; // occlusion rebuild, depth as a Depth* format
    id<MTLComputePipelineState> psoPrepare            = nil; // depth supplied as R32Float / R16Float ...
    id<MTLComputePipelineState> psoPrepareDepthFmt    = nil; // depth supplied as a Depth* format
    // Claude (71): the same two with the block pattern for a jitter that repeats (kQuadSides); the two
    // above serve a jitter that never repeats (nearMode). A variant, so the pass does no more work.
    id<MTLComputePipelineState> psoPrepareSides         = nil;
    id<MTLComputePipelineState> psoPrepareSidesDepthFmt = nil;
    // Claude (71): the first two without the pattern term (kQuadOff), for the one store of frames after
    // the switch to the nearest-jitter mode (see quadSame in encode)
    id<MTLComputePipelineState> psoPrepareNoQuad         = nil;
    id<MTLComputePipelineState> psoPrepareNoQuadDepthFmt = nil;
    id<MTLComputePipelineState> psoReconstructOut     = nil;
    id<MTLComputePipelineState> psoReconstructHist    = nil;
    // Claude (72): the same two with upright sample boxes (kBoxUpright), for a jitter that never repeats (nearMode)
    id<MTLComputePipelineState> psoReconstructOutUp   = nil;
    id<MTLComputePipelineState> psoReconstructHistUp  = nil;
    // Claude (75): the same two for a jitter with few sample places per display pixel at >= 2.5x (kLineFew)
    id<MTLComputePipelineState> psoReconstructOutFew  = nil;
    id<MTLComputePipelineState> psoReconstructHistFew = nil;
    id<MTLComputePipelineState> psoSharpen            = nil;
    id<MTLComputePipelineState> psoEdgeSmoothIndirect = nil;

    // 32-slot pre-bound Metal 4 argument tables (race-free even with 20+ batched upscales in flight)
    std::array<id<MTL4ArgumentTable>, kRingSlots> argExposure{};
    std::array<id<MTL4ArgumentTable>, kRingSlots> argPrepare{};
    std::array<id<MTL4ArgumentTable>, kRingSlots> argReconstruct{};
    std::array<id<MTL4ArgumentTable>, kRingSlots> argSharpen{};
    id<MTLResidencySet> residency = nil;

    id<MTLBuffer>  constBuf = nil;
    uint8_t*       constCPU = nullptr;

    id<MTLBuffer>  statBuf  = nil;     // Private: per stat slot: camera-cut votes, block log-luma sum, lighting hist
    MTLGPUAddress  statGPU  = 0;

    id<MTLBuffer>  expBuf   = nil;     // Private: per stat slot: exposure, ratio to previous, luma estimates
    MTLGPUAddress  expGPU   = 0;

    id<MTLBuffer>  reprojBuf = nil;    // render-res uint: last frame's occlusion rebuilt from this frame's depth
    id<MTLBuffer>  indirectBuf = nil;  // kRingSlots * 4 uints: MTLDispatchThreadgroupsIndirectArguments for edgeSmooth
    MTLGPUAddress  indirectGPU = 0;
    id<MTLBuffer>  edgeTileBuf[2]{};   // ping-pong packed (tx | ty<<16) list of active 16x8 display edge tiles

    id<MTLTexture> motionTex[2]{};      // render-res RG16Float    (plane-aware dilated MV)
    id<MTLTexture> depthTex[2]{};       // render-res RG16Float    (.r = +-w, .g = 3x3 nearest w; w = near / viewZ)
    id<MTLTexture> momMeanTex[2]{};     // render-res RGBA8Unorm   (temporally filtered YCoCg mu + validity)
    id<MTLTexture> momBoxTex[2]{};      // render-res RGBA8Unorm   (temporally filtered sigma*2 + stood counter)
    id<MTLTexture> edgeDirTex    = nil; // render-res RGBA8Snorm   (aniso*cos2n, aniso*sin2n, outline, receded)
    id<MTLTexture> historyTex[2]{};     // display-res RGBA16Float (perceptual HDR rgb + accum)
    id<MTLTexture> phaseStoreTex = nil; // 8x8-block same-jitter atlas RGBA8Unorm, one slice per jitter slot
    id<MTLTexture> blockSigTex[2]{};    // 8x8-block moving signature RGBA8Unorm
    id<MTLTexture> tileMemTex[2]{};     // Claude (78): 8x8-block change-vote memory R8Unorm (idea 36, kTileChange)
    id<MTLTexture> changeFlagTex = nil; // 8x8-block change map RGBA8Unorm (.r = change, .g = still counter)
    id<MTLTexture> dummyTex      = nil; // 1x1 R8Unorm bound when no reactive mask / exposure texture is supplied

    // Claude: render-size textures are allocated at allocW x allocH (blockW x blockH blocks) and hold
    // frames of any size up to that, in their top-left corner.
    uint32_t allocW           = 0;
    uint32_t allocH           = 0;
    uint32_t blockW           = 0;
    uint32_t blockH           = 0;
    uint32_t renderGrowths    = 0;
    uint32_t phases           = 32;   // jitter slots in the phase store
    uint64_t frameIndex       = 0;
    uint64_t framesSinceReset = 0;
    float    prevExposure     = 1.0f;
    float    prevJitterX      = 0.0f;
    float    prevJitterY      = 0.0f;
    uint32_t prevW            = 0;    // Claude: last frame's render size and block count
    uint32_t prevH            = 0;
    uint32_t prevBlocks       = 0;
    std::array<float, 2> prevRawToDisplay{};
    size_t   fixedBytes       = 0;
    size_t   totalBytes       = 0;

    // Claude: same-jitter slots, matched by value as MTSR does: a frame is compared with the last frame
    // that had the same jitter, whatever the caller's cycle (up to `phases` frames long).
    std::array<Jitter,   kMaxPhases> slotJitter{};
    std::array<uint64_t, kMaxPhases> slotFrame{};
    std::array<bool,     kMaxPhases> slotUsed{};
    std::array<bool,     kMaxPhases> slotSides{};   // Claude (71): the block pattern the slot's frame was written with (kQuadSides)
    uint32_t period       = 0;   // the caller's jitter cycle, last measured
    uint32_t prevMatchAge = 0;   // last frame's matched age (0: none)
    // Claude (63): a jitter that never repeats within the slots (see the match in encode)
    uint64_t lastExactFrame = 0; // the last frame whose jitter equalled a stored one
    uint32_t exactRun       = 0; // Claude (85): exact matches in a row (ends nearMode)
    bool     nearMode       = false;

    struct Retired {
        uint64_t frame;
        std::vector<id> objects;
        std::shared_ptr<std::atomic_bool> completed;
    };
    std::vector<Retired> retired;   // Claude: replaced textures, kept until frames using them are done
    bool warnedInputs = false;
    bool warnedAlloc  = false;
    bool warnedMask   = false;
    bool warnedNumbers = false;   // Claude (85)
    uint32_t stableFrames = 0;      // Claude: frames in a row at one render size (see Config::shrinkAfterFrames)
    // Claude: only the previous side survives prepare, with phase data on a same-grid shrink.
    enum class CopyHistory { None, Previous, SameGrid };
    struct ResizeCopy { id<MTLTexture> from, to; MTLSize size; };
    std::vector<ResizeCopy> copies;
    bool clearReproj = false;   // Claude (85): a new reprojBuf is zeroed before its first use (see encode)

    // Claude (34): storeW x storeH is the phase store's own size (0 = what w x h and slots need).
    bool allocRender(uint32_t w, uint32_t h, uint32_t slots, CopyHistory keep = CopyHistory::None,
                     uint32_t storeW = 0, uint32_t storeH = 0);
    bool allocPhaseStore(uint32_t storeW, uint32_t storeH, uint32_t slots, bool keepContents = false);
    void bindRender();
    void retire(std::vector<id> objects);
    void releaseRetired();
    void recount();
    void clearSlots() { slotUsed.fill(false); }
};

Upscaler::Upscaler() : impl_(std::make_unique<Impl>()) {}
// Claude (85): Metal 4 command buffers do not hold what they use, so frames still on the GPU may read
// this upscaler's buffers, textures and pipelines after it is destroyed. They are let go 2 s later.
Upscaler::~Upscaler() {
    if (!impl_) return;
    Impl* held = impl_.release();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * int64_t(NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ delete held; });
}

uint32_t Upscaler::jitterPhaseCount(uint32_t renderWidth, uint32_t displayWidth) {
    if (renderWidth == 0u || displayWidth == 0u) return 32u;
    const float ratio = float(displayWidth) / float(renderWidth);
    return std::clamp<uint32_t>(uint32_t(std::ceil(ratio * ratio * 8.0f)), 16u, kMaxPhases);
}

Jitter Upscaler::jitter(uint32_t frameIndex, uint32_t phases) {
    uint32_t idx = (frameIndex % std::max(phases, 1u)) + 1u;
    return { halton(idx, 2u) - 0.5f, halton(idx, 3u) - 0.5f };
}

uint32_t Upscaler::jitterPhaseCount() const {
    return impl_->phases;
}

uint32_t Upscaler::measuredJitterPeriod() const {
    return impl_ ? impl_->period : 0u;
}

bool Upscaler::comparesNearestJitter() const {
    return impl_ && impl_->nearMode;
}

Jitter Upscaler::jitterForFrame(uint64_t frameIndex) const {
    return jitter(uint32_t(frameIndex % impl_->phases), impl_->phases);
}

bool Upscaler::isValid() const {
    return impl_ && impl_->ready;
}

size_t Upscaler::allocatedMemoryBytes() const {
    return impl_ ? impl_->totalBytes : 0;
}

#ifdef NEON_PASS_TIMING
void Upscaler::passReset() { if (impl_) impl_->tsFrame = 0; }

void Upscaler::passTimes(uint32_t from, uint32_t to, double out[4]) const {
    for (int k = 0; k < 4; ++k) out[k] = 0.0;
    const Impl& s = *impl_;
    if (!s.tsHeap || to <= from || to > Impl::kTsFrames) return;
    NSData* d = [s.tsHeap resolveCounterRange:NSMakeRange(from * 5u, (to - from) * 5u)];
    if (!d) return;
    const auto* e = static_cast<const MTL4TimestampHeapEntry*>(d.bytes);
    const double msPerTick = 1e3 / double([s.device queryTimestampFrequency]);
    for (int k = 0; k < 4; ++k) {
        std::vector<double> v;
        for (uint32_t f = 0; f < to - from; ++f) v.push_back(std::max(double(int64_t(e[f * 5 + k + 1].timestamp - e[f * 5 + k].timestamp)), 0.0) * msPerTick);   // an empty pass may stamp first
        std::sort(v.begin(), v.end());
        out[k] = v[v.size() / 2];
    }
}
#endif

// Claude: for callers that encode into command buffers of a queue they do not own (useResidencySet:).
id<MTLResidencySet> Upscaler::residencySet() const {
    return impl_ ? impl_->residency : nil;
}

// Claude: keep replaced textures resident through the resize submission. Without confirmed
// completion retain the existing ring delay and two guard frames.
void Upscaler::Impl::retire(std::vector<id> objects) {
    retired.push_back({ frameIndex, std::move(objects), nullptr });
}

void Upscaler::Impl::releaseRetired() {
    bool any = false;
    for (auto it = retired.begin(); it != retired.end();) {
        if ((it->completed && it->completed->load(std::memory_order_acquire)) ||
            frameIndex - it->frame > kRingSlots + 2u) {
            for (id o : it->objects) [residency removeAllocation:(id<MTLAllocation>)o];
            it = retired.erase(it);
            any = true;
        } else {
            ++it;
        }
    }
    if (any) { [residency commit]; recount(); }
}

void Upscaler::Impl::recount() {
    totalBytes = fixedBytes + reprojBuf.allocatedSize;
    id<MTLTexture> all[] = { motionTex[0], motionTex[1], depthTex[0], depthTex[1], momMeanTex[0], momMeanTex[1],
                             momBoxTex[0], momBoxTex[1], edgeDirTex, phaseStoreTex, blockSigTex[0], blockSigTex[1], changeFlagTex,
                             tileMemTex[0], tileMemTex[1] };
    for (id<MTLTexture> t : all) totalBytes += t.allocatedSize;
    // Claude: replaced textures hold their memory until releaseRetired() lets them go.
    for (const Retired& r : retired) for (id o : r.objects) totalBytes += ((id<MTLAllocation>)o).allocatedSize;
}

// Claude: the render-size textures into every argument table (all 32 ring slots; slot parity = frame parity).
void Upscaler::Impl::bindRender() {
    for (uint32_t slot = 0; slot < kRingSlots; ++slot) {
        const uint32_t cur  = slot & 1u;
        const uint32_t prev = cur ^ 1u;

        id<MTL4ArgumentTable> tPrep = argPrepare[slot];
        [tPrep setTexture:motionTex[cur].gpuResourceID    atIndex:3];
        [tPrep setTexture:motionTex[prev].gpuResourceID   atIndex:4];
        [tPrep setTexture:depthTex[cur].gpuResourceID     atIndex:5];
        [tPrep setTexture:depthTex[prev].gpuResourceID    atIndex:6];
        [tPrep setTexture:momMeanTex[cur].gpuResourceID   atIndex:7];
        [tPrep setTexture:momMeanTex[prev].gpuResourceID  atIndex:8];
        [tPrep setTexture:momBoxTex[cur].gpuResourceID    atIndex:9];
        [tPrep setTexture:momBoxTex[prev].gpuResourceID   atIndex:10];
        [tPrep setTexture:edgeDirTex.gpuResourceID        atIndex:11];
        [tPrep setTexture:phaseStoreTex.gpuResourceID     atIndex:12];
        [tPrep setTexture:blockSigTex[prev].gpuResourceID atIndex:13];
        [tPrep setTexture:blockSigTex[cur].gpuResourceID  atIndex:14];
        [tPrep setTexture:changeFlagTex.gpuResourceID     atIndex:15];
        [tPrep setTexture:tileMemTex[prev].gpuResourceID  atIndex:18];
        [tPrep setTexture:tileMemTex[cur].gpuResourceID   atIndex:19];
        [tPrep setAddress:reprojBuf.gpuAddress            atIndex:3];

        id<MTL4ArgumentTable> tRec = argReconstruct[slot];
        [tRec setTexture:motionTex[cur].gpuResourceID     atIndex:1];
        [tRec setTexture:depthTex[cur].gpuResourceID      atIndex:2];
        [tRec setTexture:momMeanTex[cur].gpuResourceID    atIndex:3];
        [tRec setTexture:momBoxTex[cur].gpuResourceID     atIndex:4];
        [tRec setTexture:edgeDirTex.gpuResourceID         atIndex:5];
        [tRec setTexture:changeFlagTex.gpuResourceID      atIndex:9];
        [tRec setTexture:momMeanTex[prev].gpuResourceID   atIndex:11];  // Claude: last frame's local mean (relight)
        [tRec setAddress:reprojBuf.gpuAddress             atIndex:3];

        [argSharpen[slot] setTexture:edgeDirTex.gpuResourceID atIndex:2];   // outline for the edge smoothing
    }
}

// Claude: all render-size textures at w x h with `slots` jitter slots. On failure nothing changes.
bool Upscaler::Impl::allocRender(uint32_t w, uint32_t h, uint32_t slots, CopyHistory keep,
                                 uint32_t storeW, uint32_t storeH) {
    const uint32_t bw = divUp(w, 8u), bh = divUp(h, 8u);
    if (storeW == 0u || storeH == 0u) { storeW = bw * kPhaseCols; storeH = bh * divUp(slots, kPhaseCols); }
    id<MTLTexture> mot[2], dep[2], mean[2], box[2], sig[2], tmem[2];
    for (int i = 0; i < 2; ++i) {
        mot[i]  = makePrivateTexture(device, w, h, MTLPixelFormatRG16Float,   [NSString stringWithFormat:@"NeonMotion_%d", i]);
        dep[i]  = makePrivateTexture(device, w, h, MTLPixelFormatRG16Float,   [NSString stringWithFormat:@"NeonDepth_%d", i]);
        mean[i] = makePrivateTexture(device, w, h, MTLPixelFormatRGBA8Unorm,  [NSString stringWithFormat:@"NeonMomMean_%d", i]);
        box[i]  = makePrivateTexture(device, w, h, MTLPixelFormatRGBA8Unorm,  [NSString stringWithFormat:@"NeonMomBox_%d", i]);
        sig[i]  = makePrivateTexture(device, bw, bh, MTLPixelFormatRGBA8Unorm, [NSString stringWithFormat:@"NeonBlkSig_%d", i]);
        tmem[i] = makePrivateTexture(device, bw, bh, MTLPixelFormatR8Unorm,    [NSString stringWithFormat:@"NeonTileMem_%d", i]);
    }
    id<MTLTexture> edge  = makePrivateTexture(device, w, h, MTLPixelFormatRGBA8Snorm, @"NeonEdgeDir");
    id<MTLTexture> phase = makePrivateTexture(device, storeW, storeH, MTLPixelFormatRGBA8Unorm, @"NeonPhaseStore");
    id<MTLTexture> flag  = makePrivateTexture(device, bw, bh, MTLPixelFormatRGBA8Unorm, @"NeonChangeFlag"); // read_write: RGBA8 is a documented tier
    id<MTLBuffer>  rep   = [device newBufferWithLength:size_t(w) * h * sizeof(uint32_t)
                                               options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
    rep.label = @"NeonReprojDepth";
    std::vector<id> fresh{ mot[0], mot[1], dep[0], dep[1], mean[0], mean[1], box[0], box[1], sig[0], sig[1], tmem[0], tmem[1],
                           edge, phase, flag, rep };
    for (id o : fresh) if (!o) return false;

    copies.clear();
    if (keep != CopyHistory::None) {
        const uint32_t prev = uint32_t(frameIndex & 1u) ^ 1u;  // as in bindRender
        const auto pixels = MTLSizeMake(prevW, prevH, 1);
        const auto blocks = MTLSizeMake(divUp(prevW, 8u), divUp(prevH, 8u), 1);
        copies = { {motionTex[prev], mot[prev], pixels}, {depthTex[prev], dep[prev], pixels},
                   {momMeanTex[prev], mean[prev], pixels}, {momBoxTex[prev], box[prev], pixels},
                   {blockSigTex[prev], sig[prev], blocks}, {tileMemTex[prev], tmem[prev], blocks} };
        if (keep == CopyHistory::SameGrid) {
            // The atlas uses the active block grid as its stride. Preserve every live slot.
            copies.push_back({phaseStoreTex, phase, MTLSizeMake(std::min(phase.width, phaseStoreTex.width),
                                                                std::min(phase.height, phaseStoreTex.height), 1)});
            copies.push_back({changeFlagTex, flag, blocks});
        }
    }
    if (allocW != 0)
        retire({ motionTex[0], motionTex[1], depthTex[0], depthTex[1], momMeanTex[0], momMeanTex[1], momBoxTex[0], momBoxTex[1],
                 blockSigTex[0], blockSigTex[1], tileMemTex[0], tileMemTex[1], edgeDirTex, phaseStoreTex, changeFlagTex, reprojBuf });
    for (int i = 0; i < 2; ++i) {
        motionTex[i] = mot[i]; depthTex[i] = dep[i]; momMeanTex[i] = mean[i]; momBoxTex[i] = box[i]; blockSigTex[i] = sig[i]; tileMemTex[i] = tmem[i];
    }
    edgeDirTex = edge; phaseStoreTex = phase; changeFlagTex = flag; reprojBuf = rep;
    clearReproj = true;   // Claude (85): Metal does not promise new memory is zero; scatter max-merges into it
    for (id o : fresh) [residency addAllocation:(id<MTLAllocation>)o];
    [residency commit];
    bindRender();
    allocW = w; allocH = h; blockW = bw; blockH = bh; phases = slots;
    recount();
    return true;
}

// Claude: a larger phase store (a smaller render size has a longer jitter cycle: more rows of slots).
// (41) Or a smaller one, with keepContents: the live slots are copied (same block grid, same stride),
// as allocRender does on a same-grid shrink. On failure nothing changes.
bool Upscaler::Impl::allocPhaseStore(uint32_t storeW, uint32_t storeH, uint32_t slots, bool keepContents) {
    id<MTLTexture> phase = makePrivateTexture(device, storeW, storeH, MTLPixelFormatRGBA8Unorm, @"NeonPhaseStore");
    if (!phase) return false;
    if (keepContents)
        copies.push_back({phaseStoreTex, phase, MTLSizeMake(std::min(phase.width, phaseStoreTex.width),
                                                            std::min(phase.height, phaseStoreTex.height), 1)});
    retire({ phaseStoreTex });
    phaseStoreTex = phase;
    [residency addAllocation:phase];
    [residency commit];
    for (uint32_t slot = 0; slot < kRingSlots; ++slot)
        [argPrepare[slot] setTexture:phaseStoreTex.gpuResourceID atIndex:12];
    phases = slots;
    recount();
    return true;
}

bool Upscaler::init(id<MTLDevice> device, id<MTL4Compiler> compiler, const Config& cfgIn) {
    auto& s = *impl_;
    s.ready = false;
    if (!device || !compiler) return false;
    if (![device supportsFamily:MTLGPUFamilyMetal4]) {
        fprintf(stderr, "NeonUpscaler: device does not support MTLGPUFamilyMetal4\n");
        return false;
    }
    if (cfgIn.renderWidth == 0 || cfgIn.renderHeight == 0 ||
        cfgIn.displayWidth == 0 || cfgIn.displayHeight == 0) {
        return false;
    }
    // Claude (85): encode() refuses a render size above the display's (see there), so such a Config could
    // never draw a frame; it is refused here, where the caller sees it.
    if (cfgIn.renderWidth > cfgIn.displayWidth || cfgIn.renderHeight > cfgIn.displayHeight) {
        fprintf(stderr, "NeonUpscaler: render size %ux%u is above the display size %ux%u\n",
                cfgIn.renderWidth, cfgIn.renderHeight, cfgIn.displayWidth, cfgIn.displayHeight);
        return false;
    }

    // Claude (85): a second init() replaces every buffer, texture and pipeline while frames that use them
    // may still be on the GPU. A copy of the old state holds them 2 s; the old allocations stay in the
    // residency set (kept, so a queue it is attached to stays right) for a ring of frames of the new setup.
    if (s.residency) {
        std::vector<id> old;
        for (id o : std::initializer_list<id>{ s.historyTex[0], s.historyTex[1], s.dummyTex, s.constBuf, s.statBuf, s.expBuf,
                                              s.indirectBuf, s.edgeTileBuf[0], s.edgeTileBuf[1], s.motionTex[0], s.motionTex[1],
                                              s.depthTex[0], s.depthTex[1], s.momMeanTex[0], s.momMeanTex[1], s.momBoxTex[0],
                                              s.momBoxTex[1], s.blockSigTex[0], s.blockSigTex[1], s.tileMemTex[0], s.tileMemTex[1],
                                              s.edgeDirTex, s.phaseStoreTex, s.changeFlagTex, s.reprojBuf })
            if (o) old.push_back(o);
        for (const Impl::Retired& r : s.retired) old.insert(old.end(), r.objects.begin(), r.objects.end());
        Impl* held = new Impl(s);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * int64_t(NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ delete held; });
        s.retired.clear();
        if (s.residency.device == device) s.retired.push_back({ 0, std::move(old), nullptr });   // frameIndex restarts at 0 below
        else                              s.residency = nil;   // another device: a new set; the old one stays in `held`
    }

    Config cfg = cfgIn;
    cfg.maxRenderWidth  = std::min(std::max(cfg.maxRenderWidth,  cfg.renderWidth),  cfg.displayWidth);    // Claude (85): never usable above
    cfg.maxRenderHeight = std::min(std::max(cfg.maxRenderHeight, cfg.renderHeight), cfg.displayHeight);

    s.device           = device;
    s.cfg              = cfg;
    s.frameIndex       = 0;
    s.framesSinceReset = 0;
    s.prevExposure     = (cfg.exposureScale > 0.0f) ? cfg.exposureScale : 1.0f;
    s.prevJitterX      = 0.0f;
    s.prevJitterY      = 0.0f;
    s.prevW = s.prevH = s.prevBlocks = 0;
    s.prevRawToDisplay = {};
    s.allocW = s.allocH = s.renderGrowths = 0;
    s.period = s.prevMatchAge = 0;
    s.lastExactFrame   = 0;
    s.exactRun         = 0;
    s.nearMode         = false;
    s.warnedInputs     = false;
    s.warnedMask       = false;
    s.warnedNumbers    = false;
    s.stableFrames     = 0;
    s.copies.clear();
    s.clearSlots();

    NSError* err = nil;
    id<MTLLibrary> lib = nil;
#ifdef NEON_METALLIB_FILE
    dispatch_data_t libData = dispatch_data_create(kNeonMetallib, sizeof(kNeonMetallib), nullptr,
                                                   DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    lib = [device newLibraryWithData:libData error:&err];
#else
    MTLCompileOptions* opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion4_1;
    opts.mathMode        = MTLMathModeFast;
    lib = [device newLibraryWithSource:[NSString stringWithUTF8String:kNeonShaderSource] options:opts error:&err];
#endif
    if (!lib) {
        fprintf(stderr, "NeonUpscaler: shader library failed: %s\n", err.localizedDescription.UTF8String);
        return false;
    }

    // Claude: edge smoothing is fixed at init. With sharpening off, reconstruction
    // writes the output directly and optionally emits a sparse tile list.
    const bool smooth = cfg.edgeSmooth > 0.0f;
    auto pipeline = [&](NSString* name, NSUInteger threads, PipelineOptions options = {}) {
        return makeSpecializedPipeline(compiler, lib, name, threads, cfg, options);
    };
    s.psoExposure        = pipeline(@"neon_exposure", 64);
    s.psoScatter         = pipeline(@"neon_scatter", 64);
    s.psoScatterDepthFmt = pipeline(@"neon_scatter", 64, {.depthFormat = true});
    s.psoPrepare         = pipeline(@"neon_prepare", 64);
    s.psoPrepareDepthFmt = pipeline(@"neon_prepare", 64, {.depthFormat = true});
    s.psoPrepareSides         = pipeline(@"neon_prepare", 64, {.quadSides = true});
    s.psoPrepareSidesDepthFmt = pipeline(@"neon_prepare", 64, {.depthFormat = true, .quadSides = true});
    s.psoPrepareNoQuad         = pipeline(@"neon_prepare", 64, {.quadOff = true});
    s.psoPrepareNoQuadDepthFmt = pipeline(@"neon_prepare", 64, {.depthFormat = true, .quadOff = true});
    s.psoReconstructOut  = pipeline(@"neon_reconstruct", 128, {.writeOutput = true, .emitEdgeTiles = smooth});
    s.psoReconstructHist = pipeline(@"neon_reconstruct", 128, {.emitEdgeTiles = smooth});
    s.psoReconstructOutUp  = pipeline(@"neon_reconstruct", 128, {.writeOutput = true, .emitEdgeTiles = smooth, .boxUpright = true});
    s.psoReconstructHistUp = pipeline(@"neon_reconstruct", 128, {.emitEdgeTiles = smooth, .boxUpright = true});
    s.psoReconstructOutFew  = pipeline(@"neon_reconstruct", 128, {.writeOutput = true, .emitEdgeTiles = smooth, .lineFew = true});
    s.psoReconstructHistFew = pipeline(@"neon_reconstruct", 128, {.emitEdgeTiles = smooth, .lineFew = true});
    s.psoSharpen         = pipeline(@"neon_sharpen", 256, {.sharpen = true, .edgeSmooth = smooth});
    s.psoEdgeSmoothIndirect = smooth
        ? pipeline(@"neon_sharpen", 128, {.edgeSmooth = true, .indirectTiles = true}) : nil;
    if (!s.psoScatter || !s.psoScatterDepthFmt || !s.psoExposure || !s.psoPrepare || !s.psoPrepareDepthFmt ||
        !s.psoPrepareSides || !s.psoPrepareSidesDepthFmt || !s.psoPrepareNoQuad || !s.psoPrepareNoQuadDepthFmt ||
        !s.psoReconstructOut || !s.psoReconstructHist || !s.psoReconstructOutUp || !s.psoReconstructHistUp ||
        !s.psoReconstructOutFew || !s.psoReconstructHistFew ||
        !s.psoSharpen || (smooth && !s.psoEdgeSmoothIndirect))
        return false;

    // Both prepare reductions and reconstruction shuffles assume 32 lanes; so does the exposure pass
    // (its 64 threads are two groups of 32).
    for (id<MTLComputePipelineState> pso : {s.psoExposure, s.psoPrepare, s.psoPrepareDepthFmt, s.psoPrepareSides, s.psoPrepareSidesDepthFmt,
                                            s.psoPrepareNoQuad, s.psoPrepareNoQuadDepthFmt,
                                            s.psoReconstructOut, s.psoReconstructHist, s.psoReconstructOutUp, s.psoReconstructHistUp,
                                            s.psoReconstructOutFew, s.psoReconstructHistFew}) {
        if (pso.threadExecutionWidth != kExecWidth) {
            fprintf(stderr, "NeonUpscaler: GPU thread execution width is %lu, expected %u (block reduction assumes it)\n",
                    (unsigned long)pso.threadExecutionWidth, kExecWidth);
            return false;
        }
    }

    for (uint32_t i = 0; i < kRingSlots; ++i) {
        s.argExposure[i]    = makeArgTable(device, 4, 1,  [NSString stringWithFormat:@"NeonArgExp_%u",   i]);
        s.argPrepare[i]     = makeArgTable(device, 4, 20, [NSString stringWithFormat:@"NeonArgPrep_%u",  i]);
        s.argReconstruct[i] = makeArgTable(device, 6, 12, [NSString stringWithFormat:@"NeonArgRecon_%u", i]);
        s.argSharpen[i]     = makeArgTable(device, 3, 3,  [NSString stringWithFormat:@"NeonArgSharp_%u", i]);
        if (!s.argExposure[i] || !s.argPrepare[i] || !s.argReconstruct[i] || !s.argSharpen[i]) return false;
    }

    s.historyTex[0] = makePrivateTexture(device, cfg.displayWidth, cfg.displayHeight, MTLPixelFormatRGBA16Float, @"NeonHistory_0");
    s.historyTex[1] = makePrivateTexture(device, cfg.displayWidth, cfg.displayHeight, MTLPixelFormatRGBA16Float, @"NeonHistory_1");
    s.dummyTex      = makePrivateTexture(device, 1, 1, MTLPixelFormatR8Unorm, @"NeonNoReactive");

    const MTLResourceOptions sharedBufOpts  = MTLResourceStorageModeShared  | MTLResourceHazardTrackingModeUntracked;
    const MTLResourceOptions privateBufOpts = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;

    const size_t constBytes = kRingSlots * sizeof(FrameConstants);
    s.constBuf = [device newBufferWithLength:constBytes options:sharedBufOpts];
    s.constBuf.label = @"NeonConstants";
    s.constCPU = reinterpret_cast<uint8_t*>(s.constBuf.contents);

    s.statBuf = [device newBufferWithLength:size_t(kStatSlots) * kStatStride * sizeof(uint32_t) options:privateBufOpts];
    s.statBuf.label = @"NeonFrameStats";
    s.statGPU = s.statBuf.gpuAddress;

    s.expBuf = [device newBufferWithLength:size_t(kStatSlots) * kExpStride * sizeof(float) options:privateBufOpts];
    s.expBuf.label = @"NeonExposure";
    s.expGPU = s.expBuf.gpuAddress;

    s.indirectBuf = [device newBufferWithLength:size_t(kRingSlots) * kIndStride * sizeof(uint32_t)
                                        options:privateBufOpts];
    s.indirectBuf.label = @"NeonEdgeIndirect";
    s.indirectGPU = s.indirectBuf.gpuAddress;

    const size_t maxEdgeTiles = size_t(divUp(cfg.displayWidth, 16u)) * divUp(cfg.displayHeight, 8u);
    const size_t edgeTileBytes = std::max<size_t>(maxEdgeTiles, 1u) * sizeof(uint32_t);
    s.edgeTileBuf[0] = [device newBufferWithLength:edgeTileBytes options:privateBufOpts];
    s.edgeTileBuf[1] = [device newBufferWithLength:edgeTileBytes options:privateBufOpts];
    s.edgeTileBuf[0].label = @"NeonEdgeTiles_0";
    s.edgeTileBuf[1].label = @"NeonEdgeTiles_1";

    if (!s.historyTex[0] || !s.historyTex[1] || !s.dummyTex || !s.constBuf || !s.statBuf || !s.expBuf ||
        !s.indirectBuf || !s.edgeTileBuf[0] || !s.edgeTileBuf[1]) return false;

    // Pre-bind the fixed textures + shared buffers once across all 32 ring-slotted argument tables
    for (uint32_t slot = 0; slot < kRingSlots; ++slot) {
        const uint32_t cur  = slot & 1u;
        const uint32_t prev = cur ^ 1u;

        const MTLGPUAddress constants = s.constBuf.gpuAddress + slot * sizeof(FrameConstants);
        id<MTL4ArgumentTable> tExp = s.argExposure[slot];
        [tExp setAddress:constants + offsetof(FrameConstants, exposure) atIndex:0];
        [tExp setAddress:s.statGPU                          atIndex:1];
        [tExp setAddress:s.expGPU                           atIndex:2];
        [tExp setAddress:s.indirectGPU                      atIndex:3];
        [tExp setTexture:s.dummyTex.gpuResourceID           atIndex:0];   // Claude: no exposure texture

        id<MTL4ArgumentTable> tPrep = s.argPrepare[slot];
        [tPrep setAddress:constants + offsetof(FrameConstants, prepare) atIndex:0];
        [tPrep setTexture:s.dummyTex.gpuResourceID          atIndex:16];
        [tPrep setAddress:s.statGPU                         atIndex:1];
        [tPrep setAddress:s.expGPU                          atIndex:2];

        id<MTL4ArgumentTable> tRec = s.argReconstruct[slot];
        [tRec setAddress:constants + offsetof(FrameConstants, reconstruct) atIndex:0];
        [tRec setTexture:s.historyTex[prev].gpuResourceID   atIndex:6];
        [tRec setTexture:s.historyTex[cur].gpuResourceID    atIndex:7];
        [tRec setAddress:s.statGPU                          atIndex:1];
        [tRec setAddress:s.expGPU                           atIndex:2];
        [tRec setAddress:s.indirectGPU + size_t(slot) * kIndStride * sizeof(uint32_t) atIndex:4];
        [tRec setAddress:s.edgeTileBuf[cur].gpuAddress      atIndex:5];

        id<MTL4ArgumentTable> tShp = s.argSharpen[slot];
        [tShp setAddress:constants + offsetof(FrameConstants, sharpen) atIndex:0];
        [tShp setTexture:s.historyTex[cur].gpuResourceID    atIndex:0];
        [tShp setAddress:s.expGPU                           atIndex:1];
        [tShp setAddress:s.edgeTileBuf[cur].gpuAddress      atIndex:2];
    }

    if (!s.residency) {   // Claude (85): kept on a second init (see above)
        MTLResidencySetDescriptor* rsd = [MTLResidencySetDescriptor new];
        rsd.label           = @"NeonUpscalerResidency";
        rsd.initialCapacity = 32;
        s.residency = [device newResidencySetWithDescriptor:rsd error:&err];
    }
    if (!s.residency) {
        fprintf(stderr, "NeonUpscaler: residency set failed: %s\n",
                err.localizedDescription.UTF8String);
        return false;
    }

    id<MTLAllocation> fixed[] = { s.historyTex[0], s.historyTex[1], s.dummyTex, s.constBuf, s.statBuf, s.expBuf,
                                  s.indirectBuf, s.edgeTileBuf[0], s.edgeTileBuf[1] };
    s.fixedBytes = 0;
    for (id<MTLAllocation> a : fixed) {
        [s.residency addAllocation:a];
        s.fixedBytes += a.allocatedSize;
    }
    // Claude: the render-size textures at the first render size (allocRender commits the set).
    if (!s.allocRender(cfg.renderWidth, cfg.renderHeight, jitterPhaseCount(cfg.renderWidth, cfg.displayWidth))) return false;
    s.ready = true;
    return true;
}

void Upscaler::attachResidency(id<MTL4CommandQueue> queue) {
    if (impl_ && impl_->residency && queue) {
        [queue addResidencySet:impl_->residency];
    }
}

void Upscaler::detachResidency(id<MTL4CommandQueue> queue) {
    if (impl_ && impl_->residency && queue) {
        [queue removeResidencySet:impl_->residency];
    }
}

bool Upscaler::encode(id<MTL4CommandBuffer> cmd, const FrameParams& fpIn) {
    auto& s = *impl_;
    if (!s.ready || !cmd) return false;
    FrameParams fp = fpIn;
    if (!fp.colorTexture || !fp.depthTexture || !fp.motionTexture || !fp.outputTexture) {
        if (!s.warnedInputs) {
            fprintf(stderr, "NeonUpscaler: encode() skipped, color/depth/motion/output textures are all required\n");
            s.warnedInputs = true;
        }
        return false;
    }
    // Claude (85): textures the passes cannot use (a texture array, multisampled, no read or write use)
    // were recorded anyway and the frame reported as drawn.
    auto usable = [](id<MTLTexture> t, MTLTextureUsage need) {
        return !t || (t.textureType == MTLTextureType2D && t.sampleCount == 1 && (t.usage & need) == need);
    };
    if (!usable(fp.colorTexture, MTLTextureUsageShaderRead) || !usable(fp.depthTexture, MTLTextureUsageShaderRead) ||
        !usable(fp.motionTexture, MTLTextureUsageShaderRead) || !usable(fp.outputTexture, MTLTextureUsageShaderWrite) ||
        !usable(fp.reactiveTexture, MTLTextureUsageShaderRead) || !usable(fp.exposureTexture, MTLTextureUsageShaderRead)) {
        if (!s.warnedInputs) {
            fprintf(stderr, "NeonUpscaler: encode() skipped, a texture is not a single-sample 2D texture with read "
                            "(inputs) or write (output) use\n");
            s.warnedInputs = true;
        }
        return false;
    }
    // Claude (85): numbers that are not finite. A broken jitter or vector scale starts the frame afresh
    // (reset) with none; a broken exposure is left to the next source (see manualExposure); an exposure is
    // kept to the range the auto exposure uses (1e-6 .. 1e6).
    if (!std::isfinite(fp.jitterX) || !std::isfinite(fp.jitterY) ||
        !std::isfinite(fp.motionVectorScaleX) || !std::isfinite(fp.motionVectorScaleY)) {
        if (!s.warnedNumbers) {
            fprintf(stderr, "NeonUpscaler: a jitter or motion vector scale is not a finite number; that frame is a reset\n");
            s.warnedNumbers = true;
        }
        fp.jitterX = std::isfinite(fp.jitterX) ? fp.jitterX : 0.0f;
        fp.jitterY = std::isfinite(fp.jitterY) ? fp.jitterY : 0.0f;
        fp.motionVectorScaleX = std::isfinite(fp.motionVectorScaleX) ? fp.motionVectorScaleX : 0.0f;
        fp.motionVectorScaleY = std::isfinite(fp.motionVectorScaleY) ? fp.motionVectorScaleY : 0.0f;
        fp.reset = true;
    }
    fp.preExposure = std::isfinite(fp.preExposure) ? std::min(fp.preExposure, 1.0e6f) : 0.0f;
    if (!std::isfinite(fp.cameraNear)) fp.cameraNear = 0.0f;
    if (!std::isfinite(fp.cameraFar))  fp.cameraFar  = 0.0f;
    // Claude: this frame's render size (dynamic resolution), in the top-left of the input textures.
    // Textures may be larger than it (games and D3DMetal allocate for dynamic resolution).
    const uint32_t cw = fp.renderWidth  ? fp.renderWidth  : s.cfg.renderWidth;
    const uint32_t ch = fp.renderHeight ? fp.renderHeight : s.cfg.renderHeight;
    // Claude: a render size above the display's is refused: pass 2 clears the occlusion buffer over the
    // display grid, so cells outside it would keep stale depth and never accumulate.
    if (cw > s.cfg.maxRenderWidth || ch > s.cfg.maxRenderHeight || cw > s.cfg.displayWidth || ch > s.cfg.displayHeight ||
        fp.colorTexture.width  < cw || fp.colorTexture.height  < ch ||
        fp.depthTexture.width  < cw || fp.depthTexture.height  < ch ||
        fp.motionTexture.width  < (s.cfg.motionAtDisplayRes ? s.cfg.displayWidth  : cw) ||
        fp.motionTexture.height < (s.cfg.motionAtDisplayRes ? s.cfg.displayHeight : ch) ||
        fp.outputTexture.width < s.cfg.displayWidth || fp.outputTexture.height < s.cfg.displayHeight) {
        if (!s.warnedInputs) {
            fprintf(stderr, "NeonUpscaler: encode() skipped, render size or texture dimensions do not match Config\n");
            s.warnedInputs = true;
        }
        return false;
    }

    // Claude: a reactive mask smaller than the render size would be read outside its area: it is left out.
    id<MTLTexture> reactive = fp.reactiveTexture;
    if (reactive && (reactive.width < cw || reactive.height < ch)) {
        if (!s.warnedMask) {
            fprintf(stderr, "NeonUpscaler: reactive mask %lux%lu is smaller than the render size %ux%u; it is ignored\n",
                    (unsigned long)reactive.width, (unsigned long)reactive.height, cw, ch);
            s.warnedMask = true;
        }
        reactive = nil;
    }

    // Claude: grow the render-size textures as MTSR does: the first growth rounds up to 64 pixels, any
    // later one goes to the configured maximum, so a moving size reallocates at most twice. The old
    // contents are copied over, so a growth keeps the history (as a new size inside the textures does).
    s.releaseRetired();
    const bool isReset = fp.reset || s.frameIndex == 0;
    const bool sizeChanged = !isReset && (cw != s.prevW || ch != s.prevH);
    const auto keep = isReset ? Impl::CopyHistory::None :
                      sizeChanged ? Impl::CopyHistory::Previous : Impl::CopyHistory::SameGrid;
    const uint32_t needSlots = jitterPhaseCount(cw, s.cfg.displayWidth);
    // Claude (34): the phase store is 8 columns of the ACTIVE block grid wide (the shader's stride) and one
    // such grid high per 8 slots. It was sized from the allocated grid and the most slots ever needed: after
    // one visit to a small render size the store of a large one kept 9 rows (1512x982 on a 3x display:
    // 6.7 MB for 0.7 to 1.5 MB of use). Now the slot count follows the render size both ways (the slots are
    // emptied on every size change anyway) and the store grows only to the largest width and height any
    // size has needed, so a size that keeps changing settles after a few small allocations.
    const uint32_t needSW = divUp(cw, 8u) * kPhaseCols, needSH = divUp(ch, 8u) * divUp(needSlots, kPhaseCols);
    const uint32_t haveSW = uint32_t(s.phaseStoreTex.width), haveSH = uint32_t(s.phaseStoreTex.height);
    s.stableFrames = (cw == s.prevW && ch == s.prevH) ? s.stableFrames + 1u : 0u;
    if (cw > s.allocW || ch > s.allocH) {
        const bool moving = s.renderGrowths >= 1u;
        auto grow = [moving](uint32_t want, uint32_t have, uint32_t cap) {
            return moving ? cap : std::min(std::max(have, (want + 63u) & ~63u), cap);
        };
        const uint32_t nw = std::max(grow(cw, s.allocW, s.cfg.maxRenderWidth),  s.allocW);
        const uint32_t nh = std::max(grow(ch, s.allocH, s.cfg.maxRenderHeight), s.allocH);
        // Claude (34): this frame is a reset or a new size, so the slots restart: needSlots, not the most ever.
        if (!s.allocRender(nw, nh, needSlots, keep, std::max(haveSW, needSW), std::max(haveSH, needSH))) {   // keeps the old ones; frame skipped
            if (!s.warnedAlloc) {
                fprintf(stderr, "NeonUpscaler: encode() skipped, textures for render size %ux%u could not be made\n", nw, nh);
                s.warnedAlloc = true;
            }
            return false;
        }
        ++s.renderGrowths;
    } else if (s.cfg.shrinkAfterFrames && s.stableFrames >= s.cfg.shrinkAfterFrames &&
               (cw < s.allocW || ch < s.allocH || haveSW > needSW || haveSH > needSH)) {
        // Claude: the render size has not changed for shrinkAfterFrames frames and the textures are
        // larger than it (the game rendered larger before): they are remade at this size, contents
        // copied, so the memory of the larger size is given back. A size that keeps changing (dynamic
        // resolution) never gets here. If the textures cannot be made, the larger ones stay.
        // (34: also when only the store is larger than this size needs.)
        // (41) When only the store is larger, the store alone is remade. It went through allocRender:
        // every render-size texture was made again and copied to give back the store's few MB (3x to
        // Native at 4K: about 318 MB held twice until the old set was let go, and 128 MB copied).
        if (cw < s.allocW || ch < s.allocH) s.allocRender(cw, ch, needSlots, keep);
        else s.allocPhaseStore(needSW, needSH, needSlots, keep == Impl::CopyHistory::SameGrid);
        s.stableFrames = 0;
    } else if (needSW > haveSW || needSH > haveSH) {
        if (!s.allocPhaseStore(std::max(haveSW, needSW), std::max(haveSH, needSH), needSlots)) {   // frame skipped
            if (!s.warnedAlloc) {
                fprintf(stderr, "NeonUpscaler: encode() skipped, the jitter store for render size %ux%u could not be made\n", cw, ch);
                s.warnedAlloc = true;
            }
            return false;
        }
        s.clearSlots();   // the new store holds nothing
    } else if (needSlots != s.phases) {
        s.phases = needSlots;   // the store has the room
        s.clearSlots();
    }

    const uint32_t ring     = uint32_t(s.frameIndex % kRingSlots);
    const uint32_t statSlot = uint32_t(s.frameIndex % kStatSlots);
    const uint32_t prevStat = uint32_t((s.frameIndex + kStatSlots - 1u) % kStatSlots);
    if (isReset) s.framesSinceReset = 0;
    // Claude: a new size inside the textures keeps the history: last frame's grid is mapped (prevScale).
    // Its 8x8 blocks no longer line up, so stillness and the same-jitter slots restart.
    // Claude (85): the wait for a repeat starts again too, so a run of resets (loading screens) or of
    // size changes, which empty the slots, is not taken for a jitter that never repeats.
    if (isReset || sizeChanged) { s.clearSlots(); s.lastExactFrame = s.frameIndex; s.exactRun = 0; }

    const uint32_t bw = divUp(cw, 8u), bh = divUp(ch, 8u);
    const uint32_t pw = sizeChanged ? s.prevW : cw, ph = sizeChanged ? s.prevH : ch;

    const float sharp           = std::clamp((fp.sharpness >= 0.0f) ? fp.sharpness : s.cfg.sharpness, 0.0f, 1.0f);
    const bool  wantSharpen     = sharp > 0.001f;
    const bool  wantEdgeSmooth  = s.cfg.edgeSmooth > 0.0f;
    const bool  indirectEdge    = !wantSharpen && wantEdgeSmooth;
    const bool  doPostPass      = wantSharpen || wantEdgeSmooth;

    const float sx = float(s.cfg.displayWidth)  / float(cw);
    const float sy = float(s.cfg.displayHeight) / float(ch);
    // Claude: display-resolution motion vectors: motionVectorScale gives display pixels (as MTSR).
    const float mvToRender[2] = { s.cfg.motionAtDisplayRes ? 1.0f / sx : 1.0f, s.cfg.motionAtDisplayRes ? 1.0f / sy : 1.0f };
    // Claude: compare units in display pixels. Avoid a reciprocal round trip for display vectors.
    const std::array<float, 2> rawToDisplay = {
        s.cfg.motionAtDisplayRes ? fp.motionVectorScaleX : fp.motionVectorScaleX * sx,
        s.cfg.motionAtDisplayRes ? fp.motionVectorScaleY : fp.motionVectorScaleY * sy
    };

    // Claude: jittered vectors (Config::jitteredMotion). A surface at p is drawn at p - jitter, so the
    // game's vector carries this frame's jitter minus the last one's. It is taken out in the vector's own
    // units, before the scale (as MTSR's motionFix); 0 on a reset, when there is no last frame.
    float mvFix[2] = { 0.0f, 0.0f };
    if (s.cfg.jitteredMotion && !isReset) {
        const float pwF = float((cw != s.prevW || ch != s.prevH) ? s.prevW : cw), phF = float((cw != s.prevW || ch != s.prevH) ? s.prevH : ch);
        const float dj[2] = { s.prevJitterX * float(cw) / pwF - fp.jitterX, s.prevJitterY * float(ch) / phF - fp.jitterY };
        const float toRender[2] = { fp.motionVectorScaleX * mvToRender[0], fp.motionVectorScaleY * mvToRender[1] };
        for (int i = 0; i < 2; ++i) {
            const float f = toRender[i] != 0.0f ? dj[i] / toRender[i] : 0.0f;
            mvFix[i] = std::isfinite(f) ? f : 0.0f;
        }
    }

    // Claude: same-jitter slots matched by value (as MTSR): this frame is compared with the last one that
    // had the same jitter, within `phases` frames, so the caller's own cycle is found, whatever it is.
    // One slot per distinct jitter: a match reuses its slot, a new jitter takes the next one.
    int      match = -1;
    uint32_t age   = 0;
    for (uint32_t i = 0; i < s.phases; ++i) {
        if (!s.slotUsed[i]) continue;
        const uint64_t a = s.frameIndex - s.slotFrame[i];
        if (a >= 1u && a <= kMaxAge &&
            std::fabs(s.slotJitter[i].x - fp.jitterX) < 1e-4f && std::fabs(s.slotJitter[i].y - fp.jitterY) < 1e-4f) {
            match = int(i);
            age   = uint32_t(a);
            break;
        }
    }
    // Claude (63): a caller whose jitter never comes back within the slots (a long or endless
    // sequence; Cyberpunk 2077 gives no repeat at any preset) had no comparison frame at all, so
    // nothing that needs one ever ran there: the still-view holds, the proof that a block did not
    // change, the thin-line hold. Once a whole store of frames has passed with no equal jitter (an
    // equal one could no longer be in the store), the frame is compared with the stored frame whose
    // jitter is nearest. The distance between the two jitters goes to the change test as a shift of
    // the picture by that much (phaseOff), so it is never read as a change. Such a frame is written
    // to the slot written longest ago, not to the one it was compared with: the store then always
    // holds the last `phases` frames, none of them too old to use. A caller whose jitter repeats
    // never gets here: its frames match by value and reuse their slot, as before.
    float phaseOff = 0.0f;
    if (match >= 0) {
        s.lastExactFrame = s.frameIndex;
        s.period = age;
        // Claude (85): a jitter that repeats again (8 exact matches in a row) leaves the nearest-jitter
        // mode; it stayed on until init. The pattern switch back is covered as the one into it (quadSame).
        if (s.nearMode && ++s.exactRun >= 8u) s.nearMode = false;
    } else {
        s.exactRun = 0;
        if (!s.nearMode && s.frameIndex - s.lastExactFrame > uint64_t(s.phases) + 8u) {
            s.nearMode = true;
            s.period   = 0;   // Claude (85): no cycle (boxAll then 1, as for a cycle never measured)
        }
        if (s.nearMode) {
            float best = 1e9f;
            for (uint32_t i = 0; i < s.phases; ++i) {
                if (!s.slotUsed[i]) continue;
                const uint64_t a = s.frameIndex - s.slotFrame[i];
                if (a < 1u || a > kMaxAge) continue;
                const float dx = s.slotJitter[i].x - fp.jitterX, dy = s.slotJitter[i].y - fp.jitterY;
                const float d2 = dx * dx + dy * dy;
                if (d2 < best) { best = d2; match = int(i); age = uint32_t(a); }
            }
            if (match >= 0) phaseOff = std::sqrt(best);
        }
    }
    const bool phaseValid = match >= 0;
    uint32_t phaseIdx;        // the slot this frame is written to
    if (phaseValid && phaseOff == 0.0f) {
        phaseIdx = uint32_t(match);
    } else {
        // Claude: a new jitter takes a free slot, else the one written longest ago, so one frame off the
        // caller's cycle never pushes a jitter that is still in use out of its slot.
        phaseIdx = 0;
        for (uint32_t i = 0; i < s.phases; ++i) {
            if (!s.slotUsed[i]) { phaseIdx = i; break; }
            if (s.slotFrame[i] < s.slotFrame[phaseIdx]) phaseIdx = i;
        }
    }
    const uint32_t phaseReadIdx  = phaseValid ? uint32_t(match) : phaseIdx;   // the slot it is compared with
    const uint32_t phaseStatSlot = phaseValid ? uint32_t(s.slotFrame[phaseReadIdx] % kStatSlots) : statSlot;
    s.slotJitter[phaseIdx] = { fp.jitterX, fp.jitterY };
    // Claude (71): the block pattern follows the jitter mode. For one store of frames after the switch
    // to the nearest-jitter mode the compared frame still holds the other pattern: the pattern term is
    // then left out of that comparison (the kQuadOff variant), level and colour still count.
    const bool quadSides = !s.nearMode;
    const bool quadSame  = !phaseValid || s.slotSides[phaseReadIdx] == quadSides;
    s.slotFrame[phaseIdx]  = s.frameIndex;
    s.slotUsed[phaseIdx]   = true;
    s.slotSides[phaseIdx]  = quadSides;

    // Depth -> w = (near / viewZ) * kWScale so full FP16 normal precision extends 32768x deeper.
    const float nearOverFar = (fp.cameraNear > 0.0f && fp.cameraFar > fp.cameraNear) ? (fp.cameraNear / fp.cameraFar) : 0.0f;
    const float depthA = (s.cfg.reversedDepth ? (1.0f - nearOverFar) : -(1.0f - nearOverFar)) * kWScale;
    const float depthB = (s.cfg.reversedDepth ? nearOverFar : 1.0f) * kWScale;

    // Exposure: HDR tracks auto-exposure & global lighting; LDR still runs the 64-thread pass to
    // clear private frameStats and indirect dispatch args concurrently with neon_scatter.
    const float cfgExposure = (s.cfg.exposureScale > 0.0f) ? s.cfg.exposureScale : 1.0f;
    const bool  autoExp     = s.cfg.autoExposure && s.cfg.hdrInput;
    const bool  texExposure = s.cfg.hdrInput && fp.exposureTexture != nil;   // Claude: the game's exposure
    float manualExposure    = 0.0f;
    if (!s.cfg.hdrInput)            manualExposure = 1.0f;
    else if (fp.preExposure > 0.0f) manualExposure = fp.preExposure;
    else if (!autoExp)              manualExposure = cfgExposure;

    uint8_t* constants = s.constCPU + ring * sizeof(FrameConstants);

    id<MTL4ComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    [enc pushDebugGroup:@"NeonUpscaler"];

    const MTLStages kOutsideStages = MTLStageFragment | MTLStageDispatch | MTLStageBlit;
    const bool copying = !s.copies.empty() || s.clearReproj;
    if (s.cfg.emitQueueBarriers || copying) {
        // Inputs rendered earlier on this queue, and last frame's history/statistics, must be visible.
        [enc barrierAfterQueueStages:kOutsideStages
                        beforeStages:(copying ? MTLStageDispatch | MTLStageBlit : MTLStageDispatch)
                   visibilityOptions:MTL4VisibilityOptionDevice];
    }
    if (copying) {
        for (const auto& copy : s.copies) {
            [enc copyFromTexture:copy.from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:copy.size
                       toTexture:copy.to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        s.copies.clear();
        if (s.clearReproj) {
            [enc fillBuffer:s.reprojBuf range:NSMakeRange(0, s.reprojBuf.length) value:0];
            s.clearReproj = false;
        }
        [enc barrierAfterEncoderStages:MTLStageBlit
                   beforeEncoderStages:MTLStageDispatch
                     visibilityOptions:MTL4VisibilityOptionDevice];
    }

    // Pass 0 (64 threads): parallel lighting histogram + exposure + zero private frameStats & indirect args.
    // Overlaps concurrently with neon_scatter (no barrier between them — disjoint memory!).
    {
        ExposureParams ep{};
        ep.manualExposure = manualExposure;
        ep.initExposure   = s.prevExposure;
        ep.keyLog2        = std::log2(kAutoExposureKey);
        ep.invBlockCount  = 1.0f / float(s.prevBlocks ? s.prevBlocks : bw * bh);   // Claude: last frame's statistics
        ep.phases         = float(s.prevMatchAge ? s.prevMatchAge : s.phases);      // Claude: last frame's comparison span
        ep.statSlot       = statSlot;
        ep.prevStatSlot   = prevStat;
        ep.ringSlot       = ring;
        ep.hasStats       = (s.framesSinceReset > 0) ? 1u : 0u;
        ep.snap           = (s.framesSinceReset >= 1 && s.framesSinceReset <= 2) ? 1u : 0u;
        ep.reset          = isReset ? 1u : 0u;
        ep.isFirstFrame   = (s.frameIndex == 0) ? 1u : 0u;
        ep.hasExposureTex = texExposure ? 1u : 0u;
        const float texScale = fp.exposureTextureScale;
        ep.exposureTexScale = (texScale > 0.0f && texScale < 1e6f) ? texScale : 1.0f;

        std::memcpy(constants + offsetof(FrameConstants, exposure), &ep, sizeof(ep));
        id<MTL4ArgumentTable> tbl = s.argExposure[ring];
        [tbl setTexture:(texExposure ? fp.exposureTexture : s.dummyTex).gpuResourceID atIndex:0];
#ifdef NEON_PASS_TIMING
        s.ts(enc, 0);
#endif
        [enc setComputePipelineState:s.psoExposure];
        [enc setArgumentTable:tbl];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    }

    // Pass 0.5 + Pass 1: Occlusion rebuild (concurrent with Pass 0!) -> barrier -> Render-res 3x3 analysis
    {
        PrepareParams pp{};
        pp.renderSize[0]     = cw;
        pp.renderSize[1]     = ch;
        pp.blockGrid[0]      = bw;
        pp.blockGrid[1]      = bh;
        pp.mvScaleRender[0]  = fp.motionVectorScaleX * mvToRender[0];
        pp.mvScaleRender[1]  = fp.motionVectorScaleY * mvToRender[1];
        pp.mvScaleDisplay[0] = fp.motionVectorScaleX * mvToRender[0] * sx;
        pp.mvScaleDisplay[1] = fp.motionVectorScaleY * mvToRender[1] * sy;
        pp.mvReadScale[0]    = s.cfg.motionAtDisplayRes ? sx : 1.0f;
        pp.mvReadScale[1]    = s.cfg.motionAtDisplayRes ? sy : 1.0f;
        pp.mvMax[0]          = uint32_t(fp.motionTexture.width)  - 1u;
        pp.mvMax[1]          = uint32_t(fp.motionTexture.height) - 1u;
        pp.invRenderSize[0]  = 1.0f / float(cw);
        pp.invRenderSize[1]  = 1.0f / float(ch);
        pp.curJitter[0]      = fp.jitterX;
        pp.curJitter[1]      = fp.jitterY;
        // Claude: last frame's jitter in this frame's render pixels (as is everything else here).
        pp.prevJitter[0]     = isReset ? fp.jitterX : s.prevJitterX * float(cw) / float(pw);
        pp.prevJitter[1]     = isReset ? fp.jitterY : s.prevJitterY * float(ch) / float(ph);
        pp.mvFix[0]          = mvFix[0];
        pp.mvFix[1]          = mvFix[1];
        pp.depthA            = depthA;
        pp.depthB            = depthB;
        pp.phaseIdx          = phaseReadIdx | (phaseIdx << 16);   // Claude (63): read slot, write slot
        pp.phaseCols         = kPhaseCols;
        // Claude: a block is compared once it has stood still since before the matched frame (age + 1
        // frames), so that frame's slice was written while it stood; none when nothing matched.
        pp.phases            = phaseValid ? age + 1u : 0xFFFFFFFFu;
        pp.reset             = isReset ? 1u : 0u;
        pp.statSlot          = statSlot;
        pp.phaseStatSlot     = phaseStatSlot;
        pp.phaseValid        = phaseValid ? 1u : 0u;
        pp.phaseOff          = phaseOff;
        pp.hasReactive       = reactive ? 1u : 0u;
        pp.prevScale[0]      = float(pw) / float(cw);
        pp.prevScale[1]      = float(ph) / float(ch);
        pp.invTexRender[0]   = 1.0f / float(s.allocW);
        pp.invTexRender[1]   = 1.0f / float(s.allocH);
        pp.prevRenderMax[0]  = pw - 1u;
        pp.prevRenderMax[1]  = ph - 1u;
        pp.prevBlockMax[0]   = divUp(pw, 8u) - 1u;
        pp.prevBlockMax[1]   = divUp(ph, 8u) - 1u;
        pp.sizeChanged       = sizeChanged ? 1u : 0u;
        pp.prevStatSlot      = prevStat;
        pp.motionUnitsChanged = !isReset && s.prevRawToDisplay != rawToDisplay;
        pp.prevToCurrentRender[0] = pp.motionUnitsChanged ? s.prevRawToDisplay[0] / sx : pp.mvScaleRender[0];
        pp.prevToCurrentRender[1] = pp.motionUnitsChanged ? s.prevRawToDisplay[1] / sy : pp.mvScaleRender[1];

        std::memcpy(constants + offsetof(FrameConstants, prepare), &pp, sizeof(pp));
        id<MTL4ArgumentTable> tbl = s.argPrepare[ring];
        [tbl setTexture:fp.colorTexture.gpuResourceID  atIndex:0];
        [tbl setTexture:fp.motionTexture.gpuResourceID atIndex:1];
        // a Depth* texture has to be read through depth2d<>, which lives at its own binding
        const bool depthFmt = isDepthPixelFormat(fp.depthTexture.pixelFormat);
        [tbl setTexture:fp.depthTexture.gpuResourceID  atIndex:(depthFmt ? 17 : 2)];
        [tbl setTexture:(reactive ? reactive : s.dummyTex).gpuResourceID atIndex:16];

        // Skip scatter completely on reset frames (reproj is unread when reset != 0).
        if (!isReset) {
            [enc setComputePipelineState:(depthFmt ? s.psoScatterDepthFmt : s.psoScatter)];
            [enc setArgumentTable:tbl];
            [enc dispatchThreadgroups:MTLSizeMake(bw, bh, 1)
                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        }
        // Single barrier synchronizes BOTH neon_exposure and neon_scatter before neon_prepare.
        [enc barrierAfterEncoderStages:MTLStageDispatch
                   beforeEncoderStages:MTLStageDispatch
                     visibilityOptions:MTL4VisibilityOptionDevice];
#ifdef NEON_PASS_TIMING
        s.ts(enc, 1);
#endif

        // Claude (71): the block pattern follows the jitter mode (see quadSides)
        [enc setComputePipelineState:(quadSides ? (depthFmt ? s.psoPrepareSidesDepthFmt : s.psoPrepareSides)
                                      : quadSame ? (depthFmt ? s.psoPrepareDepthFmt : s.psoPrepare)
                                                 : (depthFmt ? s.psoPrepareNoQuadDepthFmt : s.psoPrepareNoQuad))];
        [enc setArgumentTable:tbl];
        [enc dispatchThreadgroups:MTLSizeMake(bw, bh, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }

    [enc barrierAfterEncoderStages:MTLStageDispatch
               beforeEncoderStages:MTLStageDispatch
                 visibilityOptions:MTL4VisibilityOptionDevice];
#ifdef NEON_PASS_TIMING
    s.ts(enc, 2);
#endif

    // Pass 2: Display-res 16x8 resolve (latency-hidden barrier, 1:1 tile match with Pass 3)
    {
        ReconstructParams rp{};
        rp.renderSize[0]     = cw;
        rp.renderSize[1]     = ch;
        rp.displaySize[0]    = s.cfg.displayWidth;
        rp.displaySize[1]    = s.cfg.displayHeight;
        rp.scale[0]          = sx;
        rp.scale[1]          = sy;
        rp.invScale[0]       = 1.0f / sx;
        rp.invScale[1]       = 1.0f / sy;
        rp.invRenderSize[0]  = 1.0f / float(cw);
        rp.invRenderSize[1]  = 1.0f / float(ch);
        rp.invDisplaySize[0] = 1.0f / float(s.cfg.displayWidth);
        rp.invDisplaySize[1] = 1.0f / float(s.cfg.displayHeight);
        rp.jitterOffset[0]   = -fp.jitterX;
        rp.jitterOffset[1]   = -fp.jitterY;
        rp.mvScale[0]        = fp.motionVectorScaleX * mvToRender[0] * sx;
        rp.mvScale[1]        = fp.motionVectorScaleY * mvToRender[1] * sy;
        rp.mvScaleRender[0]  = fp.motionVectorScaleX * mvToRender[0];
        rp.mvScaleRender[1]  = fp.motionVectorScaleY * mvToRender[1];
        rp.mvFix[0]          = mvFix[0];
        rp.mvFix[1]          = mvFix[1];
        rp.maxAccum          = std::clamp(sx * sy * 12.0f, 24.0f, 108.0f);
        rp.skyW              = (nearOverFar * 1.002f + 3.0e-7f) * kWScale;
        rp.reset             = isReset ? 1u : 0u;
        rp.statSlot          = statSlot;
        rp.sceneCutThreshold = uint32_t(float(bw * bh) * 0.72f);
        rp.invTexRender[0]   = 1.0f / float(s.allocW);
        rp.invTexRender[1]   = 1.0f / float(s.allocH);
        rp.invBlkTex[0]      = 1.0f / float(s.blockW);
        rp.invBlkTex[1]      = 1.0f / float(s.blockH);
        rp.phaseLive         = phaseValid ? 1u : 0u;
        // Claude (70): the settled box on edges, bright pixels and marked lines needs kBoxAllMinPos
        // different sample places inside one display pixel: the jitter cycle / scale^2. A cycle that
        // was not measured, or a jitter that never repeats, has more than enough.
        rp.boxAll            = (s.period == 0u || float(s.period) >= kBoxAllMinPos * sx * sy) ? 1u : 0u;
        rp.prevJitterX       = (isReset || pw != cw || ph != ch) ? 1.0e6f : s.prevJitterX;   // Claude: relight
        rp.prevJitterY       = s.prevJitterY;
        rp.mvMax[0]          = uint32_t(fp.motionTexture.width)  - 1u;
        rp.mvMax[1]          = uint32_t(fp.motionTexture.height) - 1u;

        std::memcpy(constants + offsetof(FrameConstants, reconstruct), &rp, sizeof(rp));
        id<MTL4ArgumentTable> tbl = s.argReconstruct[ring];
        [tbl setTexture:fp.colorTexture.gpuResourceID  atIndex:0];
        [tbl setTexture:fp.outputTexture.gpuResourceID atIndex:8];
        [tbl setTexture:fp.motionTexture.gpuResourceID atIndex:10];   // Claude: outline motion, undilated
        // Claude (75): few sample places per display pixel (boxAll 0) at >= 2.5x: the along-line box variant
        const bool lineFew = !s.nearMode && rp.boxAll == 0u && std::max(sx, sy) > 2.5f;
        [enc setComputePipelineState:(s.nearMode ? (wantSharpen ? s.psoReconstructHistUp : s.psoReconstructOutUp)
                                      : lineFew  ? (wantSharpen ? s.psoReconstructHistFew : s.psoReconstructOutFew)
                                                 : (wantSharpen ? s.psoReconstructHist : s.psoReconstructOut))];
        [enc setArgumentTable:tbl];
        [enc dispatchThreadgroups:MTLSizeMake(divUp(s.cfg.displayWidth,  16u),
                                              divUp(s.cfg.displayHeight,  8u), 1)
            threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
    }

    // Pass 3 (Optional): Full-screen 2px/thread FP16 sharpen (32x16 tiles) or indirect edgeSmooth (16x8 tiles)
    if (doPostPass) {
        [enc barrierAfterEncoderStages:MTLStageDispatch
                   beforeEncoderStages:MTLStageDispatch
                     visibilityOptions:MTL4VisibilityOptionDevice];
#ifdef NEON_PASS_TIMING
        s.ts(enc, 3);
#endif

        SharpenParams sp{};
        sp.displaySize[0] = s.cfg.displayWidth;
        sp.displaySize[1] = s.cfg.displayHeight;
        // Claude: MTSR's sharpening constants (MTSR.h Tuning defaults, MTSR.mm's derivations).
        const float up    = std::max(sx, sy);
        const float share = std::clamp(std::max(0.2f + 0.8f * (up - 1.0f),                          // nativeSharpen ramp to 2x
                                                0.5f * std::clamp((1.3f - up) / 0.3f, 0.0f, 1.0f)),  // nativeSharpenAA
                                       0.0f, 1.0f);
        sp.sharpness      = sharp * share;
        sp.statSlot       = statSlot;
        sp.maxAccum       = std::clamp(sx * sy * 12.0f, 24.0f, 108.0f);   // as pass 2 (rp.maxAccum)
        sp.gainMoving     = 1.15f;
        sp.gainStill      = 1.38f * (1.0f + std::max(up / 1.5f - 1.0f, 0.0f));
        sp.blurFresh      = up * up;                                          // (softSigma x up / sharpSigma)^2, both 0.45
        sp.ringLimit      = 0.25f * std::clamp((up - 1.75f) / 0.2f, 0.0f, 1.0f);
        sp.edgeSmooth     = std::clamp(s.cfg.edgeSmooth, 0.0f, 1.0f) * std::clamp(0.5f + 0.5f * (up - 1.0f), 0.0f, 1.0f);   // edgeSmoothNative 0.5
        sp.edgeSmoothTex  = 0.35f;
        sp.upscale        = up;
        sp.invScale[0]    = 1.0f / sx;
        sp.invScale[1]    = 1.0f / sy;
        sp.jitterOffset[0] = -fp.jitterX;
        sp.jitterOffset[1] = -fp.jitterY;
        sp.renderMax[0]   = cw - 1u;
        sp.renderMax[1]   = ch - 1u;
        // Only remap from kAutoExposureKey (0.22) to MTSR's 0.5 key when internal auto-exposure is active;
        // do not double-scale when the game supplies exposureTexture, preExposure, or manual exposure.
        sp.shKey          = (autoExp && !texExposure && fp.preExposure <= 0.0f) ? (0.5f / kAutoExposureKey) : 1.0f;

        std::memcpy(constants + offsetof(FrameConstants, sharpen), &sp, sizeof(sp));
        id<MTL4ArgumentTable> tbl = s.argSharpen[ring];
        [tbl setTexture:fp.outputTexture.gpuResourceID atIndex:1];
        if (indirectEdge) {
            [enc setComputePipelineState:s.psoEdgeSmoothIndirect];
            [enc setArgumentTable:tbl];
            MTLGPUAddress indAddr = s.indirectGPU + size_t(ring) * kIndStride * sizeof(uint32_t);
            [enc dispatchThreadgroupsWithIndirectBuffer:indAddr
                                  threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
        } else {
            [enc setComputePipelineState:s.psoSharpen];
            [enc setArgumentTable:tbl];
            [enc dispatchThreadgroups:MTLSizeMake(divUp(s.cfg.displayWidth,  32u),
                                                  divUp(s.cfg.displayHeight, 16u), 1)
                threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        }
    }

    if (s.cfg.emitQueueBarriers) {
        // Whatever samples, copies or presents the output next must wait for these dispatches.
        [enc barrierAfterStages:MTLStageDispatch
              beforeQueueStages:kOutsideStages
              visibilityOptions:MTL4VisibilityOptionDevice];
    }

#ifdef NEON_PASS_TIMING
    if (!doPostPass) s.ts(enc, 3);
    s.ts(enc, 4);
    ++s.tsFrame;
#endif
    [enc popDebugGroup];
    [enc endEncoding];
    // Claude: the resize submission also reads the old generation during its blits. Its
    // opening queue barrier orders earlier uses. Only the encode thread changes residency.
    if (fp.commitOptions && s.cfg.emitQueueBarriers && !s.retired.empty() &&
        s.retired.back().frame == s.frameIndex) {
        auto done = std::make_shared<std::atomic_bool>(false);
        for (auto& batch : s.retired)
            if (batch.frame == s.frameIndex) batch.completed = done;
        [fp.commitOptions addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            if (!feedback.error) done->store(true, std::memory_order_release);
        }];
    }
    s.prevJitterX  = fp.jitterX;
    s.prevJitterY  = fp.jitterY;
    s.prevW        = cw;
    s.prevH        = ch;
    s.prevBlocks   = bw * bh;
    s.prevRawToDisplay = rawToDisplay;
    s.prevMatchAge = phaseValid ? age : 0u;
    ++s.frameIndex;
    ++s.framesSinceReset;
    return true;
}

} // namespace neon
