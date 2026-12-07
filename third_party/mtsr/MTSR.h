// MTSR.h — drop-in temporal super resolution for macOS / Metal 4.
//
// Integration is three calls:
//
//     auto tsr = mtsr::Upscaler::create(device, compiler, config);   // once
//     auto j   = mtsr::Upscaler::jitter(frameIndex, renderW, displayW);
//     ... offset the projection by mtsr::Upscaler::projectionOffset(j, renderW, renderH) ...
//     tsr->encode(commandBuffer, inputs);                               // every frame
//
// The header is plain C++23 and the ABI is the same from both languages: every Metal object
// crosses the API as a mtsr::Handle (one unretained pointer). Objective-C++ callers pass
// id<MTLTexture> etc. directly; C++ callers (metal-cpp) pass MTL::Texture* etc. directly.
// Requires macOS 26+ and a device in MTLGPUFamilyMetal4.

#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <string>

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

namespace mtsr {

// Borrowed, unretained reference to a Metal object. Deliberately one type in both languages:
// if the signatures used id<MTLTexture> under Objective-C++ and void* under C++, the two would
// mangle differently and a C++ engine could not link against the Objective-C++ object file.
struct Handle
{
    void* ptr = nullptr;

    constexpr Handle() noexcept = default;
    constexpr Handle(std::nullptr_t) noexcept {}
    constexpr Handle(void* p) noexcept : ptr(p) {}                              // metal-cpp pointers
    constexpr Handle(const void* p) noexcept : ptr(const_cast<void*>(p)) {}
#ifdef __OBJC__
    Handle(id object) noexcept : ptr((__bridge void*)object) {}                 // Objective-C objects
    template <class T> [[nodiscard]] T as() const noexcept { return (__bridge T)ptr; }
#else
    template <class T> [[nodiscard]] T* as() const noexcept { return static_cast<T*>(ptr); }
#endif
    [[nodiscard]] constexpr explicit operator bool() const noexcept { return ptr != nullptr; }
};

using DeviceRef         = Handle;   // id<MTLDevice>                  / MTL::Device*
using CompilerRef       = Handle;   // id<MTL4Compiler>               / MTL4::Compiler*
using TextureRef        = Handle;   // id<MTLTexture>                 / MTL::Texture*
using CommandBufferRef  = Handle;   // id<MTL4CommandBuffer>          / MTL4::CommandBuffer*
using ComputeEncoderRef = Handle;   // id<MTL4ComputeCommandEncoder>  / MTL4::ComputeCommandEncoder*
using ResidencySetRef   = Handle;   // id<MTLResidencySet>            / MTL::ResidencySet*

} // namespace mtsr

namespace mtsr {

enum class Error : std::uint8_t
{
    UnsupportedDevice,   // device is not MTLGPUFamilyMetal4
    InvalidConfig,       // zero sizes, render larger than display, ...
    ShaderCompile,       // MSL -> library failed (see log)
    PipelineCompile,     // pipeline creation failed (see log)
    ResourceAllocation,  // texture / buffer / argument table / residency set failed
};

// Standard quality modes for a game's settings menu. Each divides both sides of the display size
// by the same ratio as FSR and DLSS, so an existing menu maps one to one:
//     auto [renderW, renderH] = mtsr::renderSize(mtsr::QualityMode::Balanced, displayW, displayH);
// Use the result for Config::maxRenderWidth/Height and FrameInputs::renderWidth/Height.
enum class QualityMode : std::uint8_t
{
    NativeAA,           // 1.0x: anti-aliasing only, no upscale
    UltraQuality,       // 1.3x
    Quality,            // 1.5x
    Balanced,           // 1.7x
    Performance,        // 2.0x
    UltraPerformance,   // 3.0x
};

struct RenderSize { std::uint32_t width = 0, height = 0; };

[[nodiscard]] constexpr float upscaleRatio(QualityMode mode) noexcept
{
    switch (mode)
    {
        case QualityMode::NativeAA:         return 1.0f;
        case QualityMode::UltraQuality:     return 1.3f;
        case QualityMode::Quality:          return 1.5f;
        case QualityMode::Balanced:         return 1.7f;
        case QualityMode::Performance:      return 2.0f;
        case QualityMode::UltraPerformance: return 3.0f;
    }
    return 1.0f;
}

// Render size for a display size: each side divided by the mode's ratio, rounded down, at least 1.
[[nodiscard]] constexpr RenderSize renderSize(QualityMode mode, std::uint32_t displayWidth, std::uint32_t displayHeight) noexcept
{
    const float r = upscaleRatio(mode);
    const auto side = [r](std::uint32_t d) {
        const auto s = static_cast<std::uint32_t>(static_cast<float>(d) / r);
        return s > 0 ? s : (d > 0 ? 1u : 0u);
    };
    return { side(displayWidth), side(displayHeight) };
}

// Quality tuning. Defaults were chosen with bench/ and the AppleTAA taabench comparison (its
// synthetic scenes A, B, C and the Bistro exterior, at 1x-3x): re-tune on your own content if it
// differs much. Every value is a plain shader constant, so changing one costs nothing at run time.
// Values that would divide by zero (maxAccum < 1, a sigma below 0.05) are raised to that floor.
struct Tuning
{
    float maxAccum       = 12.0f;  // cap on accumulated sample weight; higher = steadier, slower to react
    float stillAccum     = 32.0f;  // the cap where nothing moves (history fetch texel-exact); >= maxAccum
    float stillWiden     = 0.6f;   // extra clip-box width (x boxGamma) on still pixels holding more than maxAccum
    float boxGamma       = 1.25f;  // clip box half-extent in standard deviations
    float momentBlend    = 0.5f;   // this frame's share in the temporal clip-box filter (1 = no filter)
    float varianceHold   = 0.75f;  // clip box may lose at most (1 - hold) of its variance per frame
    float depthTolerance = 0.03f;  // relative view-depth gap that counts as a different surface
    float clipDistrust   = 0.5f;   // how much accumulated weight a clipped history forfeits
    float sharpSigma     = 0.45f;  // converged reconstruction kernel sigma, output pixels
    float softSigma      = 0.45f;  // no-history reconstruction kernel sigma, render pixels
    // Weight cap when reprojection lands half-way between texels (in motion). 2 (was 1.5): the
    // deringed, sharper history fetch loses less detail per frame, so a moving pixel can carry a
    // little more history without it compounding into blur; more history = more real samples.
    float motionAccum    = 2.0f;
    float accumFalloff     = 0.2f; // exponent of the fetch-offset -> cap curve (1 = linear, lower = stricter)
    float kernelRampWeight = 4.0f; // accumulated weight at which the kernel reaches sharpSigma
    float divergenceFloor  = 0.5f; // history trust kept where dilated and own motion disagree
    // Squared mean shift between frames, in units of the 3x3 neighbourhood's variance, up to which
    // history is fully trusted (none at twice this). Catches content changes depth cannot see:
    // unflagged camera jumps, lighting changes. 0 = off.
    float changeTolerance  = 4.0f;
    // Change in motion between neighbouring render pixels on one surface, in output pixels, up to
    // which history is fully trusted (none at twice this). Drops history that an unflagged
    // camera jump or fast zoom would stretch. 0 = off.
    float stretchTolerance = 0.5f;
    // Relative motion (render px / frame) between a pixel and whatever was at its place last
    // frame at which the depth disocclusion test is fully applied. With none (static scene, pure
    // camera rotation) nothing can have been uncovered and the test is skipped.
    float parallaxTolerance = 0.25f;
    // History fetch cubic: 0.5 = Catmull-Rom, higher = sharper. It only acts in motion (a
    // texel-exact fetch returns the texel whatever this is). 0.75 (was 0.6): the fetch is deringed
    // to its central 2x2, as FSR's is, so the extra sharpness cannot overshoot into ringing.
    float historySharpness  = 0.75f;
    // Converged reconstruction footprint: a box of this half-width (output px) at native
    // resolution, growing by footprintGrowth per unit of upscale factor. 0 = Gaussian only.
    float footprint         = 0.5f;
    float footprintGrowth   = 0.15f;
    // Converged footprint half-width (output px) on proven-still pixels: those that have seen the
    // whole jitter cycle on a texel-exact history (stillAccum of weight), where enough samples
    // land inside the output pixel that the growth above only blends in neighbouring detail.
    // 0.5 = the output pixel itself (at 2x the normal box is 0.65, at 3x 0.8). It fades in as the
    // history grows from maxAccum to stillAccum and skips thin geometry (wires, fences), where
    // a narrow footprint shimmers. Never wider than the normal box. 0 = off.
    float stillFootprint    = 0.5f;
    float nativeSharpen     = 0.2f;  // upscaling modes: share of FrameInputs::sharpness, ramping from this at 1x to all of it at 2x
    // NativeAA (1x): share of FrameInputs::sharpness. Fades back to the nativeSharpen ramp by 1.3x,
    // so UltraQuality and every other upscaling mode are unchanged. Was 0.2 (the ramp's own value)
    // up to v26: NativeAA came out softer than MetalFX's native mode in Bloodlines.
    float nativeSharpenAA   = 0.5f;
    // Robustness to content that moves or changes without motion vectors (first-person weapons,
    // animated textures, particles). History may leave the colour range of this frame's samples
    // around the output pixel by at most rangeSlack local standard deviations, plus rangeHold
    // times the remembered (time-filtered) clip box. Where something nearer was at this pixel
    // last frame and is now gone, the remembered share drops to zero, so its old colour cannot
    // stay behind. rangeHold 1 keeps every sub-pixel detail elsewhere; lower values also remove
    // ghosts of content that changes without any depth change (animated textures) at the cost
    // of detail finer than the render grid. rangeSlack < 0 turns the whole check off.
    float rangeSlack        = 1.0f;
    float rangeHold         = 1.0f;
    float moveHold          = 0.0f;  // share of rangeHold kept while the image moves (1 = as when still)
    // Clip-box memory where a pixel is in motion or not proven static: this frame's share of the
    // box (>= momentBlend) and how much variance it may keep per frame (<= varianceHold). The
    // defaults equal momentBlend / varianceHold (no difference). 0.75 / 0.4 forgets faster:
    // measured +0.4 dB on animated screens and particles in motion, at -0.2 dB (worst frame
    // -0.7 dB) on moving detail thinner than a render pixel under dynamic resolution.
    float moveBlend         = 0.5f;
    float moveVarHold       = 0.75f;
    // In motion the remembered range is still granted where this frame's 3x3 spread is below the
    // remembered spread divided by missedRatio: the samples missed a feature thinner than the
    // render grid. Higher = stricter; 0 = grant everywhere (as when still).
    float missedRatio       = 4.0f;
    // Content that changes with no motion vector and no depth change (animated screens,
    // particles, flipbooks). Each 4x4 block of render pixels is compared with the frame taken one
    // jitter cycle ago with the same jitter offset, which is exact on static content however
    // fine its detail. phaseTolerance is the change in the block's mean tonemapped colour that
    // flags it (0 = off; raise it if your renderer has per-frame noise such as dithered shadows,
    // which is otherwise flagged as change). Flagged blocks keep at most unsettledAccum frames
    // of history until the change stops. Needs a repeating jitter sequence and a still camera;
    // costs about 4 MB at 1080p render size.
    float phaseTolerance    = 3.0f / 255.0f;  // full response at twice this; values below 1/255 are raised to it
    float unsettledAccum    = 4.0f;   // 4: thin animated detail (foam, sparks) stays steady; 1 drops history at once
    // Lighting that changes with no motion vector (a moving or flickering light). Per 8x8 tile
    // of render pixels the brightness ratio to the reprojected previous frame is measured, and
    // history is multiplied by it. lightTolerance is the per-frame change left alone (0 = off);
    // lightSlack scales the extra allowance for change that is not a uniform gain (jitter
    // aliasing, animated textures), which is what keeps a static image untouched.
    float lightTolerance    = 0.02f;
    float lightSlack        = 1.0f;
    // Edge-aligned reconstruction: where the local luma gradient has a clear direction, the
    // kernel that places this frame's samples is narrowed across the edge and widened along it
    // by this share (0 = round kernel, at most 0.95). It acts while history is short (motion,
    // disocclusion), where the kernel is a Gaussian; converged pixels use the box footprint.
    float edgeAniso         = 0.6f;
    float edgeFloor         = 1.0e-5f;  // squared tonemapped-luma gradient below which no orientation is used
    // Thin geometry in motion (wires, railings, cables thinner than a render pixel). Most frames'
    // samples miss such a feature, and in motion history is otherwise held to the colours this
    // frame's samples show, which erases it. Beside a depth edge seen within the last three
    // frames the remembered clip range is kept by this share (0 = off, 1 = as when still).
    // Animated screens and particles have no depth edge, so they keep the strict hold.
    float thinHold          = 1.0f;
    // ... and keeps its history in motion. The motion cap (motionAccum, ~2 frames) would forget a
    // wire two frames after the samples last hit it, so it breaks into dashes while the camera
    // turns. Beside such a depth edge, where this frame's samples are flatter than the remembered
    // range (they missed the feature), the cap rises towards maxAccum by this share (0 = off).
    // Where the frame shows the edge itself (the feature moved), the normal cap applies, so a
    // moving wire does not trail.
    float thinMotion        = 1.0f;
    // Still views (idea from an earlier upscaler's soft rectification, after FSR 3.1). A pixel proven static by
    // the same-jitter test, with a settled history (at least maxAccum), keeps this share of its
    // unclipped history. Each frame's clip box only sees this frame's few samples; on a still
    // image it keeps cutting detail they missed (string-light wires, railings) back out of a
    // history that has already converged on it. 0 = always clip.
    // Since v20 only where there is detail to protect (a remembered spread above a flat area's,
    // or thin geometry nearby) and only for near misses (up to 4 clip-box widths away, none from
    // 8): elsewhere faint drifting smoke over a flat sky was held in the blocks the change test
    // judged still and cleared in the others, leaving squares of stale smoke.
    // Measured at 3x, still-camera segment: Bistro +0.24 dB (string-light wires +0.95 / +0.62),
    // A +0.35, B +0.28; B screen and sparks unchanged; pans unchanged.
    float stillKeep         = 1.0f;
    // Only used when Config::autoExposure is on: the working-space brightness the scene's
    // log-average luminance is mapped to. 0.5 matched a correct preExposure on scene B; lower
    // keys keep a dark scene less compressed (see Config::autoExposure).
    float autoExposureKey   = 0.5f;

    // Sharpening (Config::sharpen) follows how blurred each pixel is likely to be, read from the
    // weight its history holds: a pixel with little history (motion, newly revealed, just changed)
    // was rebuilt from few, resampled samples and is soft; a settled still pixel is already close
    // to a supersampled image, and sharpening it mostly amplifies the jitter's residue (shimmer).
    // Strength = FrameInputs::sharpness x sharpenMoving (little history) .. sharpenStill (settled,
    // maxAccum or more), capped at the limiter's maximum.
    // Measured 1 Dec 2026 (taabench, sharpness 0.5): sharpening only settled pixels (moving 0)
    // was best on the synthetic bench but cost scene A 0.4-0.5 dB on pans, so moving stays at 1.
    // Still is 1.2: at sharpness 0.5 a settled pixel gets 0.6 of the limiter's maximum. It was
    // 1.4 before stillFootprint; the narrower still footprint now brings real detail back, so
    // less sharpening is needed and the two do not stack into a gritty look. Moving pixels
    // already sit near the maximum.
    // v33-v35 (3 Dec 2026) tried moving 0.5 and still 1.4 with a softer limiter; v36 returns to
    // v32's sharpening, which looked clearly better in games.
    float sharpenMoving     = 1.0f;
    float sharpenStill      = 1.2f;
    // Still strength also grows with the upscale factor past 1.5x: the game picks texture mip
    // levels for the render pixel, so a settled pixel carries more texture blur the coarser that
    // pixel is. sharpenStill is multiplied by 1 + sharpenStillGrowth x (upscale / 1.5 - 1):
    // unchanged at 1.5x and below, 1.33x at 2x, 2x at 3x (the limiter caps the result). Added
    // after Performance (2x) came out 2-8% softer than MetalFX on still detail while Quality led.
    // 0 = off.
    float sharpenStillGrowth = 1.0f;
    // Backs sharpening off on a pixel that stands out from all four neighbours (noise, a stray
    // jitter sample) rather than lying on an edge: 0 = off, 0.5 = up to half strength removed
    // (the same as RCAS's denoise option). At 0.5: temporal stability +0.15..0.19 dB on A, B and
    // Bistro (less shimmer), PSNR -0.15 (A), +0.04 (B), -0.03 (Bistro). On by default: it keeps
    // the stronger still sharpening from turning grain and rocky textures gritty.
    float sharpenNoise      = 0.5f;
    // 1 = sharpen brightness only: the limiter works on brightness and the change scales all three
    // channels together, so hue and saturation are kept exactly. 0 = each channel on its own.
    float sharpenLuma       = 1.0f;
    // Blur-matched strength. A pixel's softness comes from the reconstruction Gaussian: wide
    // (softSigma, in render pixels) with no history, narrowing to sharpSigma as history builds.
    // Undoing a Gaussian blur takes sharpening in proportion to its variance, so the strength is
    // multiplied by variance(this pixel's kernel) / variance(settled kernel): 1 on settled pixels,
    // up to (softSigma x upscale / sharpSigma)^2 on fresh and moving ones (4x at 2x upscale),
    // always within the limiter. 1 = full match, 0 = the same strength everywhere.
    float sharpenBlur       = 1.0f;
    // Edge smoothing (in pass 3, which runs for it even with Config::sharpen off). Where the 3x3
    // neighbourhood holds one clear, contrasted edge or line (its gradients agree in direction:
    // silhouettes, wires, railings, letter strokes; not texture, whose gradients point every
    // way), the pixel is blended with its neighbours along the edge, never across it: a stair
    // step becomes a slope and a broken wire a continuous line, while a straight edge, whose
    // neighbours along it already match, keeps its exact value. edgeSmooth is the share of the
    // average along the edge (0 = off, 1 = the plain average). The average reaches half a stair
    // each way, 1 to 4 pixels (up to 8 on clear outlines, v21): a near-horizontal or near-vertical edge has long stairs, and an
    // average over one stair turns it into an even slope; it stops at a corner or where the
    // image along the edge stops being a mix of its two sides. Its direction comes from both the
    // 3x3 and pass 1's wider estimate at render resolution, which is steadier on shallow edges.
    // 0.6: at 1 (v13) outlines came out 18% less crisp than v11 in game; 0.6 with tent weights
    // keeps the long reach's even slopes without giving up v11's edge crispness.
    float edgeSmooth        = 0.6f;
    // Stair steps grow with the upscale factor, so the strength does too: this share of it at
    // 1x, rising to all of it at 2x and above (0.75 at 1.5x).
    float edgeSmoothNative  = 0.5f;
    // Full strength applies on object outlines only (a depth step within a render pixel), where
    // stair steps come from. Painted lines (letters, texture detail) are already filtered by the
    // game's mip maps, but one thinner than a render pixel (a plank seam, a rim) is sampled as
    // beads one render pixel apart at 2x and above; they get this share of the smoothing, which
    // joins the beads without softening them across (0 = no smoothing on painted lines; 1 =
    // treated as outlines). 0.35 (v17; 0 before).
    float edgeSmoothTexture = 0.35f;
    // On every clear edge or line, outline or painted (v17; outlines only before), sharpening
    // works across it only, so it stays crisp without its steps or beads being picked out
    // (RCAS's cross-shaped ring has two taps along the line and would push each step or bead away
    // from its neighbours along it). 0 = the normal ring everywhere.
    float sharpenEdge       = 1.0f;
    // Object outlines in the resolve (pass 2), where the stair steps start. Point samples of an
    // edge are each wholly on one side, so with a short history (motion, fresh pixels) the
    // render grid's steps show. Where the 2x2 samples around an output pixel show one object
    // outline (a depth step, a clear direction) between two colours, this share of this
    // frame's value is rebuilt from a straight edge through them: each side's colour weighted by
    // how much of the output pixel lies on it (0 = point samples only).
    float edgeCoverage      = 1.0f;
    // ... and the clip box there always spans both sides' colours by this share: a history that
    // has converged on a smooth edge is a mix of the two, and clipping it towards this frame's
    // stepped samples is what re-steps it every frame (0 = the normal box). Not where content
    // changed without motion vectors.
    float edgeHistory       = 1.0f;
    // The same straight-edge rebuild on every clear edge between two colours, not only object
    // outlines (creases where two faces of an object meet, hard painted edges), while the pixel's
    // history is short: fully on a fresh pixel, fading out as history reaches maxAccum. That is
    // every pixel in motion (its history is a few frames) and every newly revealed one, where the
    // render grid's steps otherwise show; a settled still pixel has built the smooth edge itself
    // and is left alone. Soft edges and gradients are skipped (their samples are not two-tone).
    // 0 = object outlines only (v18 and before). v19.
    float edgeFresh         = 1.0f;
    // Clipping pulls a mismatched history to the edge of the clip box and forfeits clipDistrust of
    // its weight, so a history far outside the box (something that left without motion vectors:
    // smoke, a muzzle flash, a moving shadow) keeps most of its weight and smears for several
    // frames. Where it is more than twice the box's width away and more than 2% of brightness off
    // (so flat areas with a tiny box are not reset by noise), this share of the rest of its weight
    // goes too, fully at four box widths: the frame's own samples take over at once. Proven-still
    // pixels keep stillKeep's protection. 0 = clipDistrust alone (v18 and before). v19.
    float ghostReject       = 1.0f;
    // The next two act in Performance mode only: nothing below 1.75x upscale, in full from 1.95x
    // (so also Ultra Performance). Balanced, Quality and native are exactly as before. v24.
    // Beside thin geometry seen in the last few frames (wires, cables, railings: pass 1's depth
    // ridges), this share of ghostReject and of the straight-edge rebuild (edgeCoverage,
    // edgeFresh) is switched off. At 2x a wire is thinner than a render pixel, so most frames'
    // samples miss it: ghostReject then saw the wire's own history as a ghost against the sky and
    // dropped it, and the rebuild turned each sample that did hit into a hard-edged blob, which
    // together broke a moving wire into dots. 0 = v19 behaviour.
    float thinEdgeGuard     = 1.0f;
    // A sharpened pixel may not come out brighter than the brightest of itself and its four
    // neighbours (this share of the excess is removed). The limiter otherwise only stops at
    // white, so sky next to a dark dot or a thin wire was pushed 30-40% brighter: a white ring.
    // The dark side of an edge is sharpened as before. 0 = limiter alone. 1 removed the bright half
    // of every sharpened edge, which softened the image (bench FLIP 0.078 still vs 0.062 at 0);
    // 0.25 keeps most of the sharpness and still dims the brightest rings.
    float sharpenRingLimit  = 0.25f;
    // Share of the reactive mask (FrameInputs::reactive) that still applies to a proven-still
    // pixel: one whose history fetch is texel-exact and whose block has matched its same-jitter
    // frame for a whole jitter cycle. The mask is for see-through effects with no motion vectors
    // of their own, which only matters while they or the camera move; a light glow or glass that
    // sits still otherwise never holds more than a few frames and shows the render grid as a
    // fine pattern. Effects that animate in place fail the block test and keep the mask in full,
    // as does everything in motion. 1 = the mask always applies in full (v24 behaviour).
    float reactiveAtRest    = 0.0f;
};

struct Config
{
    // Largest render size you will ever submit. Only an upper bound: the render-resolution
    // textures are sized to what you actually submit (first frame, grown if a larger size comes).
    std::uint32_t maxRenderWidth  = 0;
    std::uint32_t maxRenderHeight = 0;
    std::uint32_t displayWidth    = 0;
    std::uint32_t displayHeight   = 0;

    bool depthIsDepthFormat = true;   // true: Depth32Float etc. false: R32Float / R16Float copy
    bool reversedZ          = true;   // near plane at depth 1
    bool reactiveMask       = false;  // FrameInputs::reactive will be supplied
    bool sharpen            = true;   // sharpening in pass 3 (set per-frame sharpness); off: pass 3 still smooths edges
    // Measure the scene's brightness on the GPU and set the internal exposure from it, ignoring
    // FrameInputs::preExposure (output brightness is unchanged either way: the exposure only
    // places the working space). For engines that pass no exposure or an unreliable one.
    // Off by default: with a correct preExposure it matched on scenes A and B but cost Bistro 3x
    // 1.26 dB (27.30 -> 26.04). A dark scene is brightened ~5x before the tonemap, so foliage is
    // averaged far up the compressive part of the curve and comes out dull. Turn it on only when
    // the engine's exposure is missing or wrong (then it is far better: scene B 20.24 -> 28.72).
    // Colour in a unorm format (RGBA8, BGRA8, sRGB, RGB10A2, RGBA16Unorm) is taken as already
    // tonemapped and always runs at exposure 1: this, preExposure and exposureTexture are ignored.
    bool autoExposure       = false;
    // The engine's motion vectors were computed with the jittered projections (current and
    // previous frame), so they include the change in jitter. MTSR removes it using
    // FrameInputs::jitterX/Y of this frame and the last one. Off: vectors must be unjittered.
    bool jitteredMotion     = false;
    // The motion texture is at display resolution (displayWidth x displayHeight) instead of the
    // render size, as some engines give it (MetalFX: outputResolutionMotionVectorsEnabled). Each
    // render pixel reads the motion texel under its centre, and FrameInputs::motionScale then
    // converts to display pixels instead of render pixels. No extra memory.
    bool motionAtDisplayRes = false;
    // Read the exposure from FrameInputs::exposure (a 1x1 GPU texture) instead of preExposure,
    // for engines whose eye adaptation runs on the GPU: no copy back to the CPU. MTSR picks the
    // value up a few frames late and follows it in half-stop steps, as autoExposure does; output
    // brightness is not affected, because the exposure is divided back out. Overrides autoExposure.
    bool exposureTexture    = false;

    // Add the module's residency set to every command buffer it encodes into. Turn this off if
    // you add residencySet() to your MTL4CommandQueue once (cheaper).
    bool attachResidencySet = true;
    // Emit queue barriers so the upscale waits for earlier passes that produced its inputs and
    // later fragment, compute and blit passes wait for its output (vertex work is not held, so
    // the next frame's geometry overlaps the upscale). Turn off if your frame graph already
    // emits them.
    bool queueBarriers      = true;

    std::uint32_t framesInFlight = 3; // constants ring size; >= your max queued frames

    // Compute threadgroup size. 0 = module default (see MTSR.mm for how it was chosen).
    std::uint32_t threadgroupWidth  = 0;
    std::uint32_t threadgroupHeight = 0;

    // Optional path to a precompiled MTSR.metallib. Empty: load MTSR.metallib from the app
    // bundle's Resources or from beside the executable if the title ships one there (a stale or
    // unloadable copy is logged and ignored), else compile the embedded MSL source through the
    // MTL4Compiler you pass in (which lets it use your pipeline cache).
    // The metallib must be built from the MTSR.metal of this exact version: the constants
    // layout is shared with MTSR.mm. create() checks a version stamp in the library and
    // fails with Error::ShaderCompile (and a log line) for one built from a different version.
    std::string metallibPath;

    Tuning tuning;
};

// Per-frame inputs. Textures are borrowed for the duration of encode() only; the engine keeps
// them alive until the command buffer completes and keeps them in one of its residency sets.
// encode() checks them every frame: a missing texture, one smaller than the render (or display)
// size, one that is not a plain 2D texture (multisampled: resolve it first; an array or cube), an
// input whose usage leaves out ShaderRead, a depth texture of the other kind than
// Config::depthIsDepthFormat says, an output without ShaderWrite usage, or a render size outside
// Config::maxRender* makes it skip the frame (nothing encoded, output untouched; asserts in debug builds) and restart
// history on the next good frame. Non-finite numbers (exposure, jitter, near plane, ...) are
// replaced with safe defaults, and NaN pixels in colour, depth or motion are treated as black,
// far and still, so one bad pixel cannot stay in the history.
struct FrameInputs
{
    TextureRef color;      // scene-linear HDR, render resolution
    TextureRef depth;
    TextureRef motion;     // RG, render resolution, NOT jittered (unless Config::jitteredMotion)
    TextureRef reactive;   // optional R8/R16, 1 = ignore history (not on proven-still pixels: Tuning::reactiveAtRest)
    TextureRef output;     // display resolution, usage ShaderWrite
    // Only with Config::exposureTexture: 1x1, any float or unorm format, red channel = the value
    // your tonemapper multiplies scene colour by (what preExposure would be). For the first few
    // frames after create(), before the first value has come back, preExposure is used.
    TextureRef exposure;

    std::uint32_t renderWidth  = 0;   // content size this frame (<= Config::maxRender*)
    std::uint32_t renderHeight = 0;

    // Sub-pixel jitter in render pixels: pixel (i,j) was shaded at its centre + (jitterX, jitterY),
    // x right, y down (texture space). Use Upscaler::jitter() / projectionOffset().
    // (MetalFX's jitterOffsetX/Y is the negation of this; bench/ verifies that empirically.)
    float jitterX = 0.0f;
    float jitterY = 0.0f;

    // motion texel * motionScale = offset in render pixels from where a surface is now to where
    // it was last frame. For motion stored as UV deltas pass (renderWidth, renderHeight); negate
    // if your vectors point previous -> current.
    float motionScaleX = 1.0f;
    float motionScaleY = 1.0f;

    float cameraNear  = 0.1f;
    float cameraFar   = 0.0f;   // 0 = infinite far plane
    float preExposure = 1.0f;   // the scalar your tonemapper multiplies scene colour by
    float sharpness   = 0.5f;   // 0..1, only used when Config::sharpen
    bool  reset       = false;  // camera cut / teleport: discard all history this frame
};

struct Jitter { float x, y; };

class Upscaler
{
public:
    // `log` (optional) receives compiler diagnostics on failure.
    [[nodiscard]] static std::expected<Upscaler, Error>
    create(DeviceRef device, CompilerRef compiler, const Config& config, std::string* log = nullptr);

    // Lifetime: the destructor releases the internal textures and buffers at once, and Metal 4
    // command buffers do not retain resources. Keep the Upscaler alive until the GPU has finished
    // the last command buffer it encoded into (wait on your frame fence / shared event first).
    // The same applies when you recreate it for a new display size: the old one must outlive its
    // in-flight frames. A display size change needs a new Upscaler; until then encode() skips
    // frames whose output texture is smaller than Config::displayWidth x displayHeight.
    Upscaler(Upscaler&&) noexcept;
    Upscaler& operator=(Upscaler&&) noexcept;
    ~Upscaler();

    // Opens one compute encoder on `commandBuffer`, encodes all passes, ends the encoder.
    // false: the frame was skipped and the output was not written (unusable FrameInputs, see
    // above, or a render-target allocation failure).
    // Waits (up to half a second) until frame N - framesInFlight has finished on the GPU, so the
    // constants ring and released textures are not reused early however far ahead you are; after
    // that it goes ahead rather than skip the frame.
    bool encode(CommandBufferRef commandBuffer, const FrameInputs& inputs);

    // Appends the passes to a compute encoder you already have open (no encoder boundary at
    // all). You are responsible for queue barriers and for the residency set in this path.
    // Same return value and wait as encode(). Ends with one 4-byte copy (behind a dispatch
    // barrier) that records the frame as done.
    bool encodeInto(ComputeEncoderRef encoder, const FrameInputs& inputs);

    // Internal textures + constants. Add to your queue once, or leave Config::attachResidencySet.
    [[nodiscard]] ResidencySetRef residencySet() const noexcept;

    // Halton(2,3) jitter in render pixels, range [-0.5, 0.5) when upscaling and [-0.25, 0.25)
    // at native (NativeAA, render size = display size), as MetalFX and FSR use at 1x. The
    // sequence length scales with the area ratio so every output pixel is visited at every
    // upscale factor. Ports must use this as it is: no extra scale, sign flip or own sequence.
    [[nodiscard]] static Jitter jitter(std::uint32_t frameIndex,
                                       std::uint32_t renderWidth,
                                       std::uint32_t displayWidth) noexcept;

    // NDC translation that realises `j`: clip.xy += offset * clip.w (i.e. pre-multiply the
    // projection by a translation of (offset.x, offset.y, 0)).
    [[nodiscard]] static Jitter projectionOffset(Jitter j,
                                                 std::uint32_t renderWidth,
                                                 std::uint32_t renderHeight) noexcept
    {
        // Sampling at centre + j is the same as moving the image by -j. Texture y is down,
        // NDC y is up, so the y sign flips back.
        return { -2.0f * j.x / static_cast<float>(renderWidth  ? renderWidth  : 1u),
                  2.0f * j.y / static_cast<float>(renderHeight ? renderHeight : 1u) };
    }

    // Bytes of GPU memory held by internal textures (display-resolution only until the first
    // frame, which adds the render-resolution ones at the size actually rendered).
    [[nodiscard]] std::uint64_t memoryFootprint() const noexcept;

    // True while the still-image change test (Tuning::phaseTolerance) is running: the jitter
    // sequence has repeated since the last reset, exposure step or render-size change, so still
    // blocks can be proven still. It turns true about one jitter cycle after any of those (32
    // frames at 2x, 72 at 3x) and stays false with a jitter sequence that never repeats or a
    // render size that keeps changing. For integration checks: with a still camera and a fixed
    // render size it must turn true; if it does not, the engine's jitter does not repeat.
    [[nodiscard]] bool changeTestLive() const noexcept;

private:
    struct Impl;
    explicit Upscaler(std::unique_ptr<Impl> impl) noexcept;
    std::unique_ptr<Impl> impl_;
};

} // namespace mtsr
