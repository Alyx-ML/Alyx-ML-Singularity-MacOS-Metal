// NeonUpscaler.metal — Pure Apple Silicon Metal 4 Temporal Upscaler
// Zero external weights, zero Catmull-Rom, zero bicubic, zero plain bilinear blur:
//   Pass 0 (one group of 64 threads, every frame):
//     - Auto-exposure with hysteresis + global lighting tracking from same-jitter block pairs;
//       result goes to a small ring buffer that every other pass reads
//   Pass 1 (render res, 8x8 TG — 9x fewer pixels at 3x):
//     - Cooperative 12x12 SRAM tile load (10x10 inner) of perceptual hue-preserving HDR-YCoCg + depth
//     - Depth of any convention (reversed / standard, finite / infinite far) linearised to near/viewZ
//     - 3x3 foreground depth dilation + 1px checkerboard dither flag
//     - 3x3 YCoCg mean/sigma + zero-trig algebraic edge tangent (cosT, sinT, aniso)
//     - Bidirectional MV + 2x2 farthest-depth disocclusion (catches static-camera object motion!)
//     - Optional reactive mask (drops history where the game says motion vectors are missing)
//     - 8x8 block same-jitter + 4-block-envelope moving change test + GPU camera-cut vote,
//       all compensated for exposure and global lighting changes
//   Pass 2 (display res, 16x8 TG — perceptual HDR history, latency-hidden barrier, 1920 B SRAM tile):
//     - Cooperative tgCol[12][20] SRAM tile overlapped with history fetch (barrier AFTER history!)
//     - Seam-aware smooth motion vectors + 5-tap hardware-combined Kaiser-4 history reprojection
//     - Split-frequency clipping (clips low-freq base, preserves 100% Kaiser-4 high-freq detail!)
//     - Soft-edged edge-aligned box footprint (narrow 0.50 px still, scale-aware in motion)
//     - 12-tap edge-directed depth-separated Kaiser-4 fresh filter (from SRAM, skipped when settled!)
//     - 2x2 sub-pixel straight-edge & depth-silhouette coverage reconstruction
//   Pass 3 (post pass, when sharpness > 0 or edge smoothing is on; 16x16 TG, 2 pixels per thread):
//     - MTSR's sharpening (ported) and its edge smoothing on outline tiles, in native 16-bit half ALU
#include <metal_stdlib>
using namespace metal;

constant bool kHdrInput           [[function_constant(0)]];
constant bool kDepthIsDepthFormat [[function_constant(1)]]; // depth input is a Depth* pixel format
constant bool kWriteOutput        [[function_constant(2)]];
constant bool kEmitEdgeTiles      [[function_constant(3)]]; // reconstruct: emit active 16x8 edge tiles for indirect edgeSmooth
constant bool kDoSharpen          [[function_constant(4)]]; // sharpen: run RCAS sharpening
constant bool kDoEdgeSmooth       [[function_constant(5)]]; // sharpen: run edge smoothing walk
constant bool kIndirectTiles      [[function_constant(6)]]; // sharpen: read tile coords from edgeTiles[]
constant bool kMotionAtDisplay    [[function_constant(7)]]; // Claude: discard the unused outline selection path
constant bool kQuadSides          [[function_constant(8)]]; // Claude (71): prepare: the block pattern for a jitter that repeats (see wPos)
constant bool kQuadOff            [[function_constant(9)]]; // Claude (71): prepare: no pattern term in the comparison (see dQ)
constant bool kBoxUpright         [[function_constant(10)]]; // Claude (72): reconstruct: upright sample box where it is square (see cB)
constant bool kLineFew           [[function_constant(11)]]; // Claude (75): reconstruct: few sample places per display pixel at >= 2.5x (boxAll 0): marked thin lines take the settled box, stretched along the line (see lineFew)
constant bool kDepthIsColorFormat = !kDepthIsDepthFormat;
constant bool kHasEdgeTiles       = kIndirectTiles || kDoEdgeSmooth;

// Claude: ten ideas taken from reading Unreal Engine 5.9's TSR as a reference. Every line of them is
// our own code, written from the idea; no engine code or constant is used. Each has a switch here, so
// one of them can be turned off alone (the compiler drops the unused path; no cost at run time).
constant bool kIdeaDitherStore  = true;   //  1: stored history colour is rounded at random, not to nearest
constant bool kIdeaSlopeDepth   = true;   //  2: depth tolerance follows the surface's own slope
constant bool kIdeaHoleFill     = true;   //  3: a revealed pixel takes the covering object's vector
constant bool kIdeaThinMemory   = true;   //  4: a thin line is remembered for some frames after it was seen
constant bool kIdeaBlurredTest  = true;   //  5: change test on low-passed values against their own range
constant bool kIdeaOneSided     = true;   //  6: detail that only one frame holds widens that test's tolerance
constant bool kIdeaEdgeHold     = true;   //  7: more history on strong edges when the fetch is between pixels
constant bool kIdeaAxisStretch  = true;   //  8: magnification measured per axis, not as area
constant bool kIdeaSqrtMean     = true;   //  9: stored mean luma on a square-root scale (finer in the dark)
constant bool kIdeaNoiseWiden   = true;   // 10: wider fresh filter on noisy pixels that have no history
constant bool kIdeaNoClipProven = true;   // 11: a settled history in a proven-unchanged block is not clipped on a near miss
constant bool kIdeaMedianSpread = true;   // 12: lone change-test rejections are removed, real ones widened by a pixel
constant bool kIdeaStairWalk    = true;   // 13: the outline's place along its depth stair picks the pixel's side
constant bool kSlowHold         = true;   // 14: still and slowly swaying views keep the remembered colour range (as MTSR)
// Claude: four changes ported from the MTSRGem folder (2026-12-11), rewritten for this copy.
// 15: the two "was hidden last frame" tests at reduced strength (1 = as before). Their 2x2 footprint cannot
//     tell a 1-px shift of a thin bar from a real reveal. Not where the hole fill (idea 3) found the
//     covering surface's vector: there the full test hands the pixel to the hole fill as before.
constant float kHidDepth        = 0.7f;
constant float kHidScatter      = 0.5f;
// 16: spark fill (see neon_reconstruct). 17: relight: a still block whose light changed by a clear step
//     (a shadow edge or a beam passing) relights its history instead of rejecting it for a jitter cycle.
//     kRelightTrust is the share of the block-change reject that is lifted (0 = off).
constant bool  kSparkFill       = true;
constant half  kRelightTrust    = 0.5h;
// 18: detail in motion, put back by the sharpen pass on the displayed image only (history unchanged).
//     kMotionDetail is the extra sharpening strength (0 = off); it goes through the sharpening's own
//     spike and noise-floor gates, so lone noisy pixels are not darkened (was: dark grain in steam).
constant half  kMotionDetail    = 0.5h;
// 19 (from the MTSRGem folder's session): a background pixel beside a nearer shape keeps its OWN vector when
//     that shape is solid (2 render pixels or more deep) and moves faster than this against it (display
//     pixels per frame). With the shape's vector its history came from the wrong place: a noisy strip
//     along the front of fast-moving edges. Thin things and slow relative movement keep the shape's vector,
//     which holds detail smaller than a render pixel there. 0 = off.
constant float kOwnMvRel        = 1.5f;
// 22 (from TSR, own code): edge smoothing also on pixels whose history was just cut (not only outlines).
constant bool  kCutSmooth       = true;
// Claude (59, from the user's corridor shots: stair steps left on window frames, ceiling lines, signs in
// MTSR2.2, MTSR and MetalFX alike): edge smoothing on every clear, straight edge (the render-res edge
// tensor's strength), not only outlines and cut pixels, and it stays on once the pixel has settled.
// kAllEdgeK is its strength there (times the usual edgeSmooth).
constant bool  kAllEdgeSmooth   = true;
constant half  kAllEdgeK        = 1.0h;
// 35: a block is still when the mean length of its vectors is near zero, not the length of their mean.
constant bool  kStillByLength   = true;
// 36 (on since 78): a change that most of an 8x8 tile shows in one direction is judged without the
// allowance for contrast that only one frame holds (see neon_prepare). Its memory is a block-sized R8 map.
constant bool  kTileChange      = true;
// 37: a light with no vectors of its own leaves no trail on a still view (see the hold in neon_prepare
// and relight_history).
constant bool  kLightLeft       = true;
// 38: a light with no vectors of its own in a view that moves, or that has just stopped (see the
// sure-change test in neon_prepare and the block's heat in currBlkSig.w).
constant bool  kSureChange      = true;
constant float kSureT           = 32.0f;
// 31 (audit): a thin line confirmed by depth keeps the sharp filter on a pixel with no history.
constant bool  kThinKeepsSharp  = true;
// 23: above 2x, the colour range a still, settled history is held to widens with the upscale (x1.75 at 3x).
constant bool  kWideStillClip   = true;
// 24: above 2x, a moving history keeps its full detail boost (it was cut to 2/upscale).
constant bool  kPanAbove2x      = true;
// 25: on still pixels that have not settled yet, a sample far from its pixel counts less (as on moving ones).
constant bool  kYoungHitWeight  = true;
// 27 (audit): auto-exposure after a black screen. A near-black frame gave no reading, so exposure kept
// rising (to 2^13); the next lit frame clipped in the stored range and came out dark for ~30 frames.
// Now a frame darker than 2^-5 on average counts as 2^-5 (exposure at most ~7), and an over-exposed
// picture (over 1 stop) drops to its measured exposure at once. 6 frames after 90 black ones: 12.85 ->
// 22.42 dB; with a reset 20.41 -> 23.50 (a fresh start: 23.47). 2^-6: 21.34 / 23.28; 2^-4 cost a dark scene.
constant bool  kExpBlackSafe    = true;
// 28 (audit): display-size vectors take the render-size path's outline choice. They were read at the
// display pixel itself, so at an outline each pixel took the surface of the render texel it falls in:
// the render grid's stairs, which the depth fit (idea 13's stair walk included) is there to remove.
// Now the depth fit picks the side and the vector is read for that texel (as prepare maps it); where the
// pixel's own vector already matches that side (within 1/4 render pixel) it is kept, so real
// display-size detail stays. No outline found in the 2x2 depths: the pixel's own vector, as before.
constant bool  kDispMvSide      = true;
// Claude, from GPT's review (ideas 51-56):
// 51b: the missed-detail hold is off on sky pixels (notSky); a pixel marked as a remembered thin line
// keeps it, so a power line against the sky stays whole on frames whose samples miss it.
constant bool  kSkyLineHold     = true;
// 51c: the remembered-line mark ends by chance once in max(12, 3 x upscale^2) frames, not once in 12:
// above 2x a thin line is hit by fewer frames, and the mark has to outlive the gaps between hits.
constant bool  kLongLineMark    = true;
constant bool  kNativeLineMtf   = true;   // Claude (73): see mtfGain in neon_reconstruct
// Claude (77): busy texture in a pan above 1.4x: the history loop is kept from sharpening (fetch side
// lobes x0.7, no detail boost, no crispness boost on this frame's samples) and, only there, keeps up to
// scale^2 frames (2 to 4) instead of 2. See panPassive in neon_reconstruct.
constant bool  kPanPassive      = true;
constant half  kPanLobeH        = 0.70h;
// 60: on a still view whose jitter repeats, a thin line (seen now or remembered) keeps its history. The
// receded test dropped the line's mark on every frame whose sample missed it, and on a block proven
// unchanged against its same-jitter frame the ghost test and 11's settled-weight need cut what was left:
// at 3x a power line against the sky showed as dots or not at all.
constant bool  kStillLineHold   = true;
constant bool  kFlatChange      = true;   // Claude (68): a block whose detail went flat (see neon_prepare)
// 61: a figure at the ground's depth (a person's legs and feet) gives the receded test no depth step where
// it has gone on, so the pixel kept its remembered colour range and the clip let the old figure stay: a
// pale copy and smeared legs. Where one of last frame's four texels sat on the same surface but carried
// another vector, and those four texels disagree among themselves (an object's edge, not a view that
// turns faster or slower), the pixel now counts as receded too. Texels a depth step nearer are left to the test
// above (with its standing-edge rule), so every other case is unchanged.
constant bool  kSameDepthLeft   = true;
// 55: blocks of 20% or more alpha-tested pixels (dither) also get the same-jitter change test, with a
// tolerance raised by what dither alone moves a block's signature; dither pixels take that flag.
constant bool  kDitherChange    = true;
// 56: the history filter's result may reach the exact nearest history texel (already read), not only
// the range of its five blurred reads, so a line one texel wide keeps its contrast at each re-fetch.
constant bool  kNearestClamp    = true;
// Claude (57, from the user's Still Wakes the Deep shots against TSR): the sharpening (always on at 0.5 in
// the game) pushed each edge past its own two sides: a bright line on the bright side and a dark line on the
// dark side, so edges looked doubled or moved and bright things bigger. It now stops at the brightest and
// darkest of the pixel's neighbours: edges still get steeper, but no line is drawn beside them and thin
// lines are not pushed past their own brightness. A pixel the history slid into place this frame keeps the
// old limits by the share of its slide (that push puts back the blur of the slide).
constant bool  kNoHalo          = true;
// Claude (58): how far a texture speck may be sharpened past its neighbours, in units of how far it
// already stands out from them
constant half   kTexOvershoot    = 2.0h;
// Claude (62, from the user's Cyberpunk shots: bark and building fronts grainy next to MetalFX, far worse
// under the game's own sharpening, which runs after the upscaler). New audit rows score it (busy texture,
// grain = fine detail that does not follow the reference's own).
// - kLinePushOnly: 58's push past the neighbours now acts on 1-px lines only, and only until the pixel has
//   settled (full below 16 frames of history, none from 24). On texture it multiplied every speck, real or
//   left by the samples: salt-and-pepper grain on still views. A settled still line already has its full
//   contrast; a line that drifts or pans has lost some, and gets it back.
// - kEdgeOffsets: a moving history texel keeps its own content and position (the stored offset) only on
//   clear edges and object outlines. On busy texture each texel's offset shrank by its own share of new
//   samples, so neighbours drifted apart and the nearest pick doubled or dropped texels: window grids and
//   bark came out scrambled in pans. Elsewhere the history is refetched with the sharp filter each frame.
// - kSharpSmallSlide: that refetch keeps the sharp filter on slides under 0.06 px too (was one bilinear
//   read, which blurred very slow drifts a little every frame).
constant bool   kLinePushOnly    = true;
constant bool   kSettledBox      = true;   // Claude (69): settled still pixels average the samples inside their own display pixel
// Claude (70): the box needs enough different sample places inside one display pixel: the jitter
// cycle / scale^2. With 8 (the usual cycle of 8 x scale^2 frames) it is closer to the true picture than
// the wide filter on every still row; with 3 (a 13-frame cycle at 2x) thin lines and slanted edges
// came out uneven, so there edges, bright pixels and marked lines keep their old paths. The host
// works this out once a frame (kBoxAllMinPos in NeonUpscaler.mm) and passes the answer as P.boxAll.
// Claude (70): shading noise. The settled box takes one sample in scale^2 frames, so where the game's
// shading has noise that is new every frame (stochastic shadows, reflections, film grain) it left
// more of it than the wide filter did. The change test sees that noise: at the same jitter a still
// block's level repeats exactly, and with noise it does not. It reports how much (changeFlag.a of a
// block with no change, which nothing read), and a settled pixel then also takes this frame's
// bilinear value on every frame, as far as it is no farther from the history than that noise explains.
// Without noise the report is 0 and nothing changes.
constant bool   kOwnStep         = true;   // Claude (70): see `ownStep` in neon_reconstruct
constant bool   kNoiseTell       = true;
constant half   kNoiseT          = 0.006h;   // accepted gap per noise step, tonemapped
constant half   kNoiseW          = 3.0h;   // weight of an accepted frame
constant half   kNoiseR          = 0.33h;   // share of the four samples' own range that counts as gap
constant bool   kYoungLineKeep   = true;   // Claude (74): see blockClean in neon_reconstruct
constant bool   kLinePlace       = true;   // Claude (71, on since 78): where a block's thin lines lie is part of its signature (see neon_prepare)
constant uint   kCleanBase       = 81u;    // Claude (74): kMaxAge + 1 in NeonUpscaler.mm, the longest comparison span
constant bool   kLineColour      = false;   // Claude (69): on in 79; off again in 81: in Alan Wake 2 at 3x it ringed every leaf dark and specked the sky (any pixel unlike both sides read as a line)
constant half   kLineStepMax     = 1.5h;   // Claude (69): a sharpened one-pixel line gets its colour as well as its contrast
constant half   kLineColourMax   = 1.5h;   // Claude (69): sharpening adds at most half of a one-pixel line's own contrast
constant bool   kEdgeOffsets     = true;
constant bool   kSharpSmallSlide = true;

struct PrepareParams {
    uint2  renderSize;
    uint2  blockGrid;      // ceil(renderSize / 8)
    float2 mvScaleRender;  // motionTexture -> render pixels
    float2 mvScaleDisplay; // motionTexture -> display pixels
    float2 invRenderSize;  // 1.0 / renderSize
    float2 curJitter;      // current frame jitter in render pixels (sample = center + jitter)
    float2 prevJitter;     // previous frame jitter in render pixels
    float  depthA;         // device depth -> w = near / viewZ:  w = depth * depthA + depthB
    float  depthB;
    uint   phaseIdx;       // this frame's jitter slots in the phase store: low 16 bits = the slot it is compared
                           // with (matched by jitter value on the host), high 16 = the slot it is written to
    uint   phaseCols;      // atlas columns (8)
    uint   phases;         // frames a block must have stood still to be compared (matched age + 1); 0xFFFFFFFF: no match
    uint   reset;
    uint   statSlot;       // ring slot in frameStats / exposure (0..127)
    uint   phaseStatSlot;  // statSlot of the frame one jitter cycle ago
    uint   phaseValid;     // 1 when this frame's jitter equals the jitter stored for phaseIdx
    uint   hasReactive;    // 1 when inputReactive is bound (ends at byte 96: mvReadScale is 8-aligned there)
    float2 mvReadScale;    // Claude: motion texel under a render pixel's centre: display / render size
                           // for display-resolution motion vectors (Config::motionAtDisplayRes), else 1
    uint2  mvMax;          // motion texture size - 1
    // Claude: dynamic resolution. Last frame's render-size textures hold last frame's grid.
    float2 prevScale;      // previous render size / this one (1 unless the size changed)
    float2 invTexRender;   // 1 / the render-size textures' allocated size (UVs of sampled reads)
    uint2  prevRenderMax;  // previous render size - 1
    uint2  prevBlockMax;   // previous 8x8 block grid - 1
    uint   sizeChanged;    // 1: the render size differs from last frame's (stillness restarts)
    uint   prevStatSlot;   // Claude: last frame's frameStats slot (its scene-cut vote restarts stillness)
    float2 mvFix;          // Claude: added to the raw vector: takes the jitter out of jittered vectors, else 0
    float2 prevToCurrentRender;
    uint   motionUnitsChanged;
    float  phaseOff;       // Claude (63): render pixels between this frame's jitter and the jitter of the frame it
                           // is compared with: 0 when the caller's jitter repeats, else the nearest stored one's
};

// Claude: the motion texel for render pixel rc (itself when the motion is at render size).
static inline uint2 mv_texel(uint2 rc, constant PrepareParams& P) {
    return min(uint2((float2(rc) + 0.5f) * P.mvReadScale), P.mvMax);
}

struct ReconstructParams {
    uint2  renderSize;
    uint2  displaySize;
    float2 scale;          // displaySize / renderSize
    float2 invScale;       // renderSize / displaySize
    float2 invRenderSize;  // 1.0 / renderSize
    float2 invDisplaySize; // 1.0 / displaySize
    float2 jitterOffset;   // -jitter (in render pixels)
    float2 mvScale;        // motionTexture -> display pixels
    float2 mvScaleRender;  // motionTexture -> render pixels
    float  maxAccum;       // target accumulation horizon
    float  skyW;           // w at or below this is the far plane / sky
    uint   reset;
    uint   statSlot;       // ring slot in frameStats / exposure (0..127)
    uint   sceneCutThreshold;
    float  prevJitterX;    // Claude: last frame's jitter in render pixels (relight); 1e6 = no relight this frame
    float2 invTexRender;   // 1 / the render-size textures' allocated size
    float2 invBlkTex;      // 1 / the block textures' allocated size
    uint   boxAll;         // Claude (70): 1 where the caller's jitter gives each display pixel enough sample places (see kSettledBox)
    uint   phaseLive;      // Claude: 1 when this frame's jitter repeats a stored one, so the change test can see a change
    uint2  mvMax;          // the game's motion texture size - 1
    float2 mvFix;          // Claude: as PrepareParams
    float  prevJitterY;    // Claude: as prevJitterX
    float  pad2;
};

struct SharpenParams {
    uint2  displaySize;
    float  sharpness;      // Claude: x MTSR's share by upscale factor (all of it from 2x)
    uint   statSlot;
    float  maxAccum;       // history alpha -> accumulated weight
    float  gainMoving;     // MTSR's sharpenMoving
    float  gainStill;      // MTSR's sharpenStill, grown with the upscale factor
    float  blurFresh;      // a fresh pixel's blur over a settled one's (Gaussian variance ratio)
    float  ringLimit;      // bright-ring limit, 0 below Balanced, MTSR's 0.25 from 2x
    float  edgeSmooth;     // Claude: MTSR's edge smoothing strength (grows to all of it at 2x)
    float  edgeSmoothTex;  // its share on painted lines (off object outlines)
    float  upscale;        // max(display / render)
    float2 invScale;       // render / display
    float2 jitterOffset;   // -jitter (render pixels)
    uint2  renderMax;      // render size - 1
    float  shKey;          // 0.5 / kAutoExposureKey when auto-exposure owns key, else 1.0
    float  pad0;
};

struct ExposureParams {
    float manualExposure;  // > 0: use this exposure for the frame
    float initExposure;    // initial exposure on frame 0 (private expBuf has no CPU init)
    float keyLog2;         // log2 of the scene luma that auto-exposure maps to exposure 1
    float invBlockCount;   // 1 / number of 8x8 blocks
    float phases;          // last frame's comparison span in frames (its matched age), else the slot count
    uint  statSlot;        // this frame (t)
    uint  prevStatSlot;    // frame t-1: the newest complete statistics
    uint  ringSlot;        // ring slot in indirectArgs (0..31)
    uint  hasStats;        // frame t-1 statistics exist for the current scene
    uint  snap;            // jump straight to the target (first frames after a reset)
    uint  reset;
    uint  isFirstFrame;
    uint  hasExposureTex;   // Claude: 1: exposure = the game's exposure texture x exposureTexScale
    float exposureTexScale;
};

// frameStats: kStatStride counters per ring slot
//   [0] blocks that voted "camera cut"
//   [1] sum over blocks of (log2(scene luma) + 20) * 64
//   [8 + 2b], [9 + 2b]  lighting histogram bin b: block count, sum of (d + 1) * 4096, where
//       d = log2(scene luma now / scene luma one jitter cycle ago) of a block that stood still
// exposure: two float4 per ring slot
//   [2*slot + 0] = (exposure, history rescale ratio, tracking flag, -)
//   [2*slot + 1] = (smoothed log2 scene luma, lighting change over one cycle used by the
//                   same-jitter test, measured lighting change, measurement valid)
constant uint  kStatStride  = 136u;
// Claude: history alpha holds the accumulated frames on a fixed scale (see hist_pack), not / P.maxAccum,
// which follows the render size and re-read last frame's weight on a different scale after a resize.

// Claude: lossless history. A history texel keeps its colour unfiltered, so repeated reprojection never
// softens it; its alpha says how many frames it holds (60 log steps, 0.5..128, dithered rounding) and
// where its colour really sits (x, y offset from the texel centre, 1/32 px, -0.5..+0.47, dithered
// rounding: plain rounding lost any change under 1/64 px a frame, so a slowly drifting image kept an
// offset of 0 and its detail lagged; a whole number of steps is stored exactly, as before). Only normal
// half bit patterns are written (exponent 1..30), so the texture keeps them exactly. No extra memory.
static inline half hist_pack(float accum, float2 off, float dither) {
    const float t    = log2(max(accum, 0.5f) * 2.0f) * (59.0f / 8.0f);
    const uint  idx  = uint(clamp(floor(t + dither), 0.0f, 59.0f));
    const uint2 o    = uint2(clamp(floor(off * 32.0f + fract(dither + float2(0.61803f, 0.38197f))) + 16.0f, float2(0.0f), float2(31.0f)));
    // 49: the same bits as from code = idx * 1024 + o.x * 32 + o.y (o is 0..31): sign = idx & 1,
    // exponent = idx / 2 + 1, mantissa = o.x * 32 + o.y; shifts and masks only
    return as_type<half>(ushort(((idx & 1u) << 15u) | (((idx >> 1u) + 1u) << 10u) | (o.x << 5u) | o.y));
}
// Alpha uses the mantissa for two biased 5-bit offsets and the sign
// and exponent for the logarithmic weight. Only the selected tap needs exp2.
static inline bool history_centered(half alpha) {
    return (as_type<ushort>(alpha) & 1023u) == (16u * 32u + 16u);
}

static inline float2 history_offset(half alpha) {
    const uint bits = as_type<ushort>(alpha);
    const uint exponent = (bits >> 10u) & 31u;
    if (exponent - 1u >= 30u) return float2(0.0f);
    return float2((bits >> 5u) & 31u, bits & 31u) * (1.0f / 32.0f) - 0.5f;
}

static inline float history_weight(half alpha) {
    const uint bits = as_type<ushort>(alpha);
    const uint exponent = (bits >> 10u) & 31u;
    if (exponent - 1u >= 30u) return 0.5f;
    const uint index = (exponent - 1u) * 2u + (bits >> 15u);
    return 0.5f * exp2(float(index) * (8.0f / 59.0f));
}

// Display value of a history texel: lined up at its pixel from its stored offset (one bilinear, never stored).
static inline half4 sh_hist_px(texture2d<half, access::sample> t, int2 c, int2 maxC, float2 invDisp) {
    const int2  cc = clamp(c, int2(0), maxC);
    half4 v = t.read(uint2(cc));
    if (history_centered(v.a)) return v;
    const float2 o = history_offset(v.a);
    if (any(o != 0.0f)) {
        constexpr sampler ls(coord::normalized, address::clamp_to_edge, filter::linear);
        v.rgb = t.sample(ls, (float2(cc) + 0.5f - o) * invDisp, level(0)).rgb;
    }
    return v;
}
constant uint  kLightBins   = 64u;
constant float kLightBinsPerStop = 32.0f;   // histogram covers -1 .. +1 stops

// ---------------------------------------------------------------------------
// Hue-Preserving HDR Peak Transfer + Native 16-bit Half YCoCg + Kaiser-4 Sinc
//   c / (1 + max(r, g, b)) keeps ALL colors strictly in [0, 1) with exact inverse,
//   preventing bright HDR sky from bleeding into dark foliage & edges during blending!
// ---------------------------------------------------------------------------

// Bit-level finite test: mathMode fast is allowed to fold isnan()/isinf() away.
static inline bool is_finite_bits(float x) {
    return (as_type<uint>(x) & 0x7f800000u) != 0x7f800000u;
}

static inline float3 sanitize_nonneg(float3 c) {
    bool3 ok = bool3(is_finite_bits(c.r), is_finite_bits(c.g), is_finite_bits(c.b));
    // Claude (85): capped too: a 32-bit input times the exposure (up to 1e6) could overflow to inf, and the
    // tonemap made that NaN. 1e30 is far past anything a game shows and leaves room for any exposure.
    return clamp(select(float3(0.0f), c, ok), 0.0f, 1.0e30f);
}

static inline float2 sanitize_mv(float2 v) {
    // Claude: also a finite value too large for the half-float store (a sentinel such as 1e30).
    return select(float2(0.0f), v, bool2(is_finite_bits(v.x) && abs(v.x) < 32000.0f, is_finite_bits(v.y) && abs(v.y) < 32000.0f));
}

static inline float3 tonemap_hdr(float3 linExposed) {
    float3 c = max(linExposed, 0.0f);
    float peak = max(c.r, max(c.g, c.b));
    return c / (1.0f + peak);
}

static inline half3 tonemap_hdr_h(float3 linExposed) {
    return half3(tonemap_hdr(linExposed));
}

static inline float3 inv_tonemap_hdr(float3 tm) {
    float3 c = max(tm, 0.0f);
    float peak = max(c.r, max(c.g, c.b));
    return min(c / max(1.0f - peak, 1.5e-5f), 65504.0f);
}

static inline half3 rgb_to_ycocg_h(half3 c) {
    half co = c.r - c.b;
    half t  = c.b + 0.5h * co;
    half cg = c.g - t;
    half y  = t + 0.5h * cg;
    return half3(y, co, cg);
}

static inline half3 ycocg_to_rgb_h(half3 ycc) {
    half t = ycc.x - 0.5h * ycc.z;
    half g = ycc.z + t;
    half b = t - 0.5h * ycc.y;
    half r = b + ycc.y;
    return half3(r, g, b);
}

// Keep Y clamped independently (never let chroma blur luma!) while ray-clipping (Co, Cg) together to preserve hue.
static inline half3 clip_ycocg_hue_h(half3 pt, half3 ctr, half3 bMin, half3 bMax) {
    half  y  = clamp(pt.x, bMin.x, bMax.x);
    half2 c  = clamp(ctr.yz, bMin.yz, bMax.yz);
    half2 d  = pt.yz - c;
    half2 tHi = (bMax.yz - c) / select(d, half2(1.0h), abs(d) < 1e-5h);
    half2 tLo = (bMin.yz - c) / select(d, half2(1.0h), abs(d) < 1e-5h);
    half2 t   = select(tLo, tHi, d >= 0.0h);
    t         = select(t, half2(1.0h), abs(d) < 1e-5h);
    half  a   = min(1.0h, min(t.x, t.y));
    half2 cc  = clamp(c + d * max(a, 0.0h), bMin.yz, bMax.yz);
    return half3(y, cc);
}

// Device depth -> w = (near / viewZ) * kWScale in [0, 32768] so FP16 stores full 10-bit normal
// precision 32768x farther than unscaled [0, 1] (all relative depth tests are scale-invariant).
constant float kWScale = 32768.0f;
constant float kWEps   = 2.0e-7f * kWScale;
static inline float depth_to_w(float d, float a, float b) {
    float w = d * a + b;
    return is_finite_bits(w) ? clamp(w, 0.0f, kWScale) : 0.0f;
}

// Claude (idea 3): the rebuilt-occlusion word. High 15 bits: the depth w (5 bits of exponent for
// 2^-8 .. 2^15, 10 bits of mantissa, so it orders like w and is exact to 0.1%). Low 17 bits: the vector
// of the pixel that wrote it, in render pixels, quarter-pixel steps (x +-63, y +-31; 0 = out of range).
// The nearest surface still wins the atomic max, and now says where it came from. Same buffer, same reads.
static inline uint occ_pack(float w, float2 mvR) {
    const uint b   = as_type<uint>(w);
    // Claude: scatter only packs kWEps < w <= kWScale, so the exponent is already in 119..142.
    const uint key = (b >> 13u) - (118u << 10u);
    const bool ok  = (abs(mvR.x) < 63.5f) && (abs(mvR.y) < 31.5f);
    const int2 q   = int2(round(clamp(mvR, float2(-64.0f), float2(64.0f)) * 4.0f));
    return (key << 17u) | (ok ? ((uint(q.x + 256) << 8u) | uint(q.y + 128)) : 0u);
}
static inline float occ_depth_for_compare(uint v) {
    // Claude: restore exponent and mantissa together. Empty maps to 2^-9, below every rRef.
    return as_type<float>(((v >> 4u) & 0x0fffe000u) + (118u << 23u));
}
static inline bool occ_vector(uint v, thread float2& mvR) {
    const uint xc = (v >> 8u) & 511u;
    mvR = float2(float(int(xc) - 256), float(int(v & 255u) - 128)) * 0.25f;
    return xc != 0u;
}

// Factor that moves a tonemapped luma-like value y from one exposure to another (ratio = new / old),
// treating the transfer as y = x / (1 + x). Exact for greys, a close approximation for colours.
static inline float exposure_rescale(float y, float ratio) {
    float yc = clamp(y, 0.0f, 0.9999f);
    return ratio / ((1.0f - yc) + yc * ratio);
}

// Same, for a packed 8x8 block signature (meanY, Co*0.5+kMeanBias, Cg*0.5+kMeanBias, quadY*0.5+kMeanBias).
constant float kMeanBias = 128.0f / 255.0f;
// Claude (68): the brightest channel of a signature's mean colour. The tonemap divides a colour by
// 1 + its brightest channel, so that channel, not the luma, is what takes a tonemapped value back to
// scene light or to another exposure. With the luma a blue sky read 0.12 stops brighter than the same
// sky stored at another exposure.
static inline float sig_peak(float4 sg) {
    const float co = (sg.y - kMeanBias) * 2.0f, cg = (sg.z - kMeanBias) * 2.0f;
    const float t  = sg.x - 0.5f * cg;
    const float b  = t - 0.5f * co;
    return clamp(max(cg + t, max(b, b + co)), min(sg.x, 0.9995f), 0.9995f);   // Claude (85): bounds in order
}
static inline float4 rescale_sig(float4 sg, float ratio) {
    float f = exposure_rescale(sig_peak(sg), ratio);
    return float4(sg.x * f, (sg.yzw - kMeanBias) * f + kMeanBias);
}

// Exact grey-centered RGBA8Unorm packing for YCoCg mean (Co,Cg in [-1,+1], saves 50% VRAM vs RGBA16F!)
// Claude (idea 9): luma is stored as its square root. In 8 bits a linear luma had steps of 0.004
// everywhere; the square root gives steps of 0.0008 at luma 0.01 and the same 0.004 at 0.25, so the
// history clip's precision floor can follow it down in dark areas. Readers square the sampled value.
static inline half3 pack_mean(float3 m) {
    return half3(kIdeaSqrtMean ? sqrt(clamp(m.x, 0.0f, 1.0f)) : clamp(m.x, 0.0f, 1.0f),
                 clamp(m.y * 0.5f + kMeanBias, 0.0f, 1.0f),
                 clamp(m.z * 0.5f + kMeanBias, 0.0f, 1.0f));
}
static inline float3 unpack_mean(float3 p) {
    return float3(kIdeaSqrtMean ? p.x * p.x : p.x, (p.y - kMeanBias) * 2.0f, (p.z - kMeanBias) * 2.0f);
}

// Claude: MTSR's Lanczos-2 weight from the squared distance (x in output pixels), degree-6 polynomial,
// within 1.8e-4 of sinc(x) sinc(x/2) on the whole support: no sqrt, sinpi or divide.
static inline float lanczos2Sq(float t) {
    if (t >= 4.0f) return 0.0f;
    float p = 0.000826190400402993f;
    p = fma(p, t, -0.015523925423622131f);
    p = fma(p, t,  0.12719231843948364f);
    p = fma(p, t, -0.5806260108947754f);
    p = fma(p, t,  1.5198864936828613f);
    p = fma(p, t, -2.0516440868377686f);
    return fma(p, t, 0.9998238682746887f);
}

// Vectorized FP16 Lanczos-2 polynomial (same degree-6 fit as lanczos2Sq) for scale >= 2.0 fast path.
static inline half4 lanczos2Sq_h(half4 t) {
    half4 p = half4(0.00082619h);
    p = fma(p, t, half4(-0.01552393h));
    p = fma(p, t, half4( 0.12719232h));
    p = fma(p, t, half4(-0.58062601h));
    p = fma(p, t, half4( 1.51988649h));
    p = fma(p, t, half4(-2.05164409h));
    p = fma(p, t, half4( 0.99982387h));
    return select(p, half4(0.0h), t >= 4.0h);
}

// Vectorized branchless FP16 Kaiser-4 polynomial for r^2 in [0, 4] (2x ALU throughput on Apple M4).
static inline half4 kaiser_sinc4_h(half4 r2) {
    half4 env = (1.0h - r2) * (1.0h - 0.25h * r2);
    half4 p   = fma(r2, -0.00020008h,  0.00387960h);
    p         = fma(r2, p,            -0.03608409h);
    p         = fma(r2, p,             0.20320596h);
    p         = fma(r2, p,            -0.67259450h);
    p         = fma(r2, p,             1.0h);
    return select(env * p, half4(0.0h), r2 >= 4.0h);
}

// ---------------------------------------------------------------------------
// Claude: occlusion rebuild (Render Resolution): last frame's occlusion rebuilt from THIS frame's depth.
//   Every pixel writes its w (nearest wins) at the spot it held last frame. In pass 1 a pixel whose
//   last-frame spot is claimed by a clearly nearer surface was hidden then: newly revealed.
//   Both depths are seen from the current camera, so this holds under any camera move (teleports,
//   dollies), where comparing against last frame's own depth buffer cannot.
// ---------------------------------------------------------------------------

kernel void neon_scatter(
    texture2d<float, access::read>       inputMotion [[texture(1)]],
    texture2d<float, access::read>       inputDepth  [[texture(2), function_constant(kDepthIsColorFormat)]],
    depth2d<float,   access::read>       inputDepthD [[texture(17), function_constant(kDepthIsDepthFormat)]],
    constant PrepareParams&              P           [[buffer(0)]],
    device atomic_uint*                  reproj      [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= P.renderSize.x || gid.y >= P.renderSize.y || P.reset != 0u) return;
    float  dRaw = kDepthIsDepthFormat ? inputDepthD.read(gid) : inputDepth.read(gid).r;
    float  w    = depth_to_w(dRaw, P.depthA, P.depthB);
    if (w <= kWEps) return; // sky / far plane: reproj is already 0u
    float2 mv   = sanitize_mv(inputMotion.read(mv_texel(gid, P)).rg) + P.mvFix;
    const float2 mvR = mv * P.mvScaleRender;
    float2 p    = float2(gid) + 0.5f + P.curJitter + mvR - P.prevJitter;
    if (p.x < 0.0f || p.y < 0.0f || p.x >= float(P.renderSize.x) || p.y >= float(P.renderSize.y)) return;
    uint2  t    = uint2(p);
    // w is in [0, 32768]: non-negative IEEE754 bit pattern orders like the value, larger = nearer
    atomic_fetch_max_explicit(&reproj[t.y * P.renderSize.x + t.x], kIdeaHoleFill ? occ_pack(w, mvR) : as_type<uint>(w),
                              memory_order_relaxed);
}

// ---------------------------------------------------------------------------
// Pass 1 (Render Resolution, 8x8 TG):
//   - 3x3 foreground depth dilation + dither flag
//   - 3x3 YCoCg mean/sigma + zero-trig algebraic edge tangent (cosT, sinT, aniso)
//   - Bidirectional MV + 2x2 farthest-depth disocclusion (works even when camera is still!)
//   - 8x8 block same-jitter + 4-block-envelope moving change test + GPU camera-cut vote
// ---------------------------------------------------------------------------

// Claude: filter shading changes separately from depth and reactive rejection.
// Clamp both stages to active pixels, including the last partial 8x8 tile.
// All threads in a participating group must call this function.
// Claude (36): a tile's summed votes (see chgBits in neon_prepare) and its memory byte from last
// frame -> what the tile rule does this frame. Whole numbers only: every thread of the tile runs it.
struct TileVote { int n; int net; bool up; bool voted; bool active; bool against; bool accept; };
static inline TileVote tile_vote(uint b, uint st)
{
    TileVote t;
    t.n   = int(b >> 24);                           // pixels that take part
    t.net = int(b & 255u) - t.n;                    // votes for lighter minus votes for darker
    const int d = int((b >> 8) & 255u) - t.n;       // the same for the small votes
    t.up      = d > 0;
    t.voted   = t.n >= 16 && abs(d) * 20 >= t.n * 11;                 // 0.55 of the tile, one direction
    t.active  = int((b >> 16) & 255u) * 4 >= max(t.n, 16);            // a quarter of the tile shifted at all
    const uint quiet = st & 15u;
    t.against = t.voted && quiet < 15u && (t.up != ((st & 16u) != 0u));
    t.accept  = t.n >= 16 && abs(t.net) * 20 >= t.n * 11 && (st >> 6) == 0u && !t.against &&
                (quiet >= 8u || (st & 32u) != 0u);
    return t;
}
// The tile's next memory byte: quiet frames (4 bits), last small vote's direction, run, flicker mark (2 bits).
static inline uint tile_memory(TileVote t, uint st)
{
    const uint quiet  = st & 15u, flut = st >> 6;
    const uint quiet2 = t.active ? 0u : min(quiet + 1u, 15u);
    const bool run2   = t.accept || ((st & 32u) != 0u && !t.against && (t.voted || quiet < 2u));
    uint flut2 = t.against ? 3u : ((t.voted && flut > 0u) ? flut - 1u : flut);
    if (quiet2 == 15u) flut2 = 0u;
    return quiet2 | (uint(t.voted ? t.up : ((st & 16u) != 0u)) << 4) | (uint(run2) << 5) | (flut2 << 6);
}

static inline half spread_rejection(threadgroup half (&tgRej)[8][8],
                                    threadgroup half (&tgMed)[8][8], int2 li, int2 hiC)
{
    half v[9];
    for (int j = 0; j < 3; ++j) {
        for (int i = 0; i < 3; ++i) {
            const int2 c = clamp(li + int2(i - 1, j - 1), int2(0), hiC);
            v[j * 3 + i] = abs(tgRej[c.y][c.x]);   // Claude (71): the sign marks a thin-line pixel (see kLinePlace)
        }
    }
    // A selection network places the median at index 4. The other eight
    // elements need no final sort. All inputs are already stored as half.
    auto order = [&](int a, int b) {
        const half lo = min(v[a], v[b]);
        v[b] = max(v[a], v[b]);
        v[a] = lo;
    };
    order(0, 3); order(1, 4); order(2, 5); order(0, 1); order(0, 2); order(4, 5); order(3, 5);
    order(1, 2); order(3, 4); order(1, 3); order(1, 6); order(4, 6); order(2, 6);
    order(2, 3); order(4, 7); order(2, 4); order(3, 7);
    order(4, 8); order(3, 8); order(3, 4);
    tgMed[li.y][li.x] = v[4];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    half rej = 0.0h;
    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            const int2 c = clamp(li + int2(i, j), int2(0), hiC);
            rej = max(rej, tgMed[c.y][c.x]);
        }
    }
    return rej;
}

kernel void neon_prepare(
    texture2d<float, access::read>       inputColor  [[texture(0)]],
    texture2d<float, access::read>       inputMotion [[texture(1)]],
    texture2d<float, access::read>       inputDepth  [[texture(2), function_constant(kDepthIsColorFormat)]],
    texture2d<half,  access::write>      currMotion  [[texture(3)]],
    texture2d<half,  access::sample>     prevMotion  [[texture(4)]],
    texture2d<half,  access::write>      currDepth   [[texture(5)]],
    texture2d<half,  access::sample>     prevDepth   [[texture(6)]],
    texture2d<half,  access::write>      currMomMean [[texture(7)]],
    texture2d<half,  access::sample>     prevMomMean [[texture(8)]],
    texture2d<half,  access::write>      currMomBox  [[texture(9)]],
    texture2d<half,  access::sample>     prevMomBox  [[texture(10)]],
    texture2d<half,  access::write>      edgeDir     [[texture(11)]],
    texture2d<half,  access::read_write> phaseStore  [[texture(12)]],
    texture2d<half,  access::read>       prevBlkSig  [[texture(13)]],
    texture2d<half,  access::write>      currBlkSig  [[texture(14)]],
    texture2d<half,  access::read_write> changeFlag  [[texture(15)]],
    texture2d<float, access::read>       inputReactive [[texture(16)]],
    depth2d<float,   access::read>       inputDepthD [[texture(17), function_constant(kDepthIsDepthFormat)]],
    texture2d<half,  access::read>       prevTileMem [[texture(18)]],   // Claude (36): see kTileChange
    texture2d<half,  access::write>      currTileMem [[texture(19)]],
    constant PrepareParams&              P           [[buffer(0)]],
    device atomic_uint*                  frameStats  [[buffer(1)]],
    const device float4*                 exposure    [[buffer(2)]],
    const device uint*                   reproj      [[buffer(3)]],
    uint2 gid      [[thread_position_in_grid]],
    uint2 lid      [[thread_position_in_threadgroup]],
    uint2 tgid     [[threadgroup_position_in_grid]],
    uint  sgIdx    [[simdgroup_index_in_threadgroup]],
    uint  laneIdx  [[thread_index_in_simdgroup]])
{
    // 12x12 YCoCg+Z tile (2-px halo, 1152 B) feeds a seamless 10x10 3x3 structure tensor (400 B),
    // which is then depth-masked Gaussian-smoothed over 3x3 -> effective 5x5 edge direction with zero
    // 8x8 block seams and zero extra VRAM.
    threadgroup half4 tgYccZ[12][12]; // .xyz = YCoCg, .w = near / viewZ
    threadgroup half2 tgEdge[10][10]; // double-angle aniso*(cos2n, sin2n)
    threadgroup half4 tgMu[10][10];   // Claude (idea 5): .xyz = 3x3 mean of YCoCg (the low-passed frame)
    const int2 rMax    = int2(P.renderSize) - 1;
    const int2 base    = int2(tgid * 8u) - 2;
    const uint flatTid = lid.y * 8u + lid.x;
    const float4 expo     = kHdrInput ? exposure[2u * P.statSlot] : float4(1.0f, 1.0f, 0.0f, 0.0f);
    const float  expScale = expo.x;
    const float  expRatio = expo.y;

    for (uint i = flatTid; i < 144u; i += 64u) {
        uint ty = i / 12u;
        uint tx = i - ty * 12u;
        int2 c  = clamp(base + int2(int(tx), int(ty)), int2(0), rMax);
        float3 raw = sanitize_nonneg(inputColor.read(uint2(c)).rgb);
        half3  tm  = kHdrInput ? tonemap_hdr_h(raw * expScale)
                               : half3(clamp(raw, 0.0f, 1.0f));
        half3  ycc = rgb_to_ycocg_h(tm);
        float  dRaw = kDepthIsDepthFormat ? inputDepthD.read(uint2(c)) : inputDepth.read(uint2(c)).r;
        float  z    = depth_to_w(dRaw, P.depthA, P.depthB);
        tgYccZ[ty][tx] = half4(ycc, half(z));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Stage 1b: 3x3 Scharr + ridge-gated Sobel-smoothed Hessian across the 10x10 inner tile.
    for (uint i = flatTid; i < 100u; i += 64u) {
        uint ey = i / 10u;
        uint ex = i - ey * 10u;
        uint cy = ey + 1u;
        uint cx = ex + 1u;
        half3 t00 = tgYccZ[cy - 1u][cx - 1u].xyz, t10 = tgYccZ[cy - 1u][cx].xyz, t20 = tgYccZ[cy - 1u][cx + 1u].xyz;
        half3 t01 = tgYccZ[cy     ][cx - 1u].xyz, t11 = tgYccZ[cy     ][cx].xyz, t21 = tgYccZ[cy     ][cx + 1u].xyz;
        half3 t02 = tgYccZ[cy + 1u][cx - 1u].xyz, t12 = tgYccZ[cy + 1u][cx].xyz, t22 = tgYccZ[cy + 1u][cx + 1u].xyz;

        half3 gx3 = (3.0h * (t20 - t00 + t22 - t02) + 10.0h * (t21 - t01)) * 0.0625h;
        half3 gy3 = (3.0h * (t02 - t00 + t22 - t20) + 10.0h * (t12 - t10)) * 0.0625h;

        float Jxx = float(gx3.x * gx3.x + 0.5h * (gx3.y * gx3.y + gx3.z * gx3.z));
        float Jyy = float(gy3.x * gy3.x + 0.5h * (gy3.y * gy3.y + gy3.z * gy3.z));
        float Jxy = float(gx3.x * gy3.x + 0.5h * (gx3.y * gy3.y + gx3.z * gy3.z));
        {
            const half3 hxx = 0.25h * (t00 + t20 - 2.0h * t10 + t02 + t22 - 2.0h * t12)
                            + 0.50h * (t01 + t21 - 2.0h * t11);
            const half3 hyy = 0.25h * (t00 + t02 - 2.0h * t01 + t20 + t22 - 2.0h * t21)
                            + 0.50h * (t10 + t12 - 2.0h * t11);
            const half3 hxy = 0.25h * (t22 - t20 - t02 + t00);
            const float3 kW  = float3(0.35f, 0.175f, 0.175f);
            const float3 hxF = float3(hxx), hyF = float3(hyy), hxyF = float3(hxy);
            const float hJxx = dot(kW, hxF * hxF + hxyF * hxyF);
            const float hJyy = dot(kW, hyF * hyF + hxyF * hxyF);
            const float hJxy = dot(kW, hxyF * (hxF + hyF));
            const float trG  = Jxx + Jyy;
            const float trH  = hJxx + hJyy;
            const float ridgeW = trH / (trH + 2.0f * trG + 1e-4f);
            Jxx += ridgeW * hJxx;
            Jyy += ridgeW * hJyy;
            Jxy += ridgeW * hJxy;
        }
        float trace = Jxx + Jyy;
        float invD  = saturate(sqrt(trace) * 6.0f) / (trace + 1e-5f);
        tgEdge[ey][ex] = half2(half((Jxx - Jyy) * invD), half((2.0f * Jxy) * invD));
        if (kIdeaBlurredTest) {
            tgMu[ey][ex] = half4(half3((float3(t00) + float3(t10) + float3(t20) + float3(t01) + float3(t11) +
                                        float3(t21) + float3(t02) + float3(t12) + float3(t22)) * (1.0f / 9.0f)), 0.0h);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const bool inside = (gid.x < P.renderSize.x) && (gid.y < P.renderSize.y);
    float3 ownYcc     = float3(0.0f);
    float2 mvRender   = float2(0.0f);
    float  ditherFlag = 0.0f;
    bool   thinLine   = false;   // Claude: a 1-px wire / bar, told apart from 2-D dither (see below)
    float  ownG2      = 0.0f;    // Claude: squared luma gradient (change test's drift allowance)
    // Claude (idea 12): the mean and validity are written after the change test's result is filtered
    float3 wMu     = float3(0.0f);
    float  wVal    = 0.0f;   // validity as computed (used as it is when the filter is off or the pixel is a hole fill)
    float  wGeo    = 0.0f;   // validity without the change tests
    float  chgKeep = 1.0f;   // the change tests' own factor
    // Claude (36): this pixel's vote on the direction of its change of brightness, as four counts
    // of 8 bits that one sum adds over the tile: 1 + the vote (-1 darker, 0, 1 lighter), 1 + the
    // same vote at 0.4 of the limit, the pixel shifted at all, the pixel takes part.
    uint   chgBits = 0u;
    bool   chgSure = false;  // Claude (38): two flat 3x3 areas that differ strongly, away from an outline
    bool   wentFlat = false; // Claude (68): this frame's 3x3 is flat where a contrast was remembered
    bool   edgeHere = false; // Claude (38): the pixel is on a depth outline
    bool   wHole   = false;

    if (inside) {
        const uint lx = lid.x + 2u;
        const uint ly = lid.y + 2u;

        half4  cC   = tgYccZ[ly][lx];
        ownYcc      = float3(cC.xyz);
        float  rawZ = float(cC.w);

        // Load 3x3 neighborhood once into registers
        half4 n00 = tgYccZ[ly - 1u][lx - 1u], n10 = tgYccZ[ly - 1u][lx], n20 = tgYccZ[ly - 1u][lx + 1u];
        half4 n01 = tgYccZ[ly     ][lx - 1u],                            n21 = tgYccZ[ly     ][lx + 1u];
        half4 n02 = tgYccZ[ly + 1u][lx - 1u], n12 = tgYccZ[ly + 1u][lx], n22 = tgYccZ[ly + 1u][lx + 1u];
        {
            const float gx = float(n21.x - n01.x) * 0.5f, gy = float(n12.x - n10.x) * 0.5f;
            ownG2 = gx * gx + gy * gy;
        }

        float z00 = float(n00.w), z10 = float(n10.w), z20 = float(n20.w);
        float z01 = float(n01.w),                     z21 = float(n21.w);
        float z02 = float(n02.w), z12 = float(n12.w), z22 = float(n22.w);

        // Claude (idea 2): this surface's own depth slope per pixel, as a share of its depth. w is linear
        // across the screen on a flat surface, so the smaller one-sided step on each axis is the slope
        // (the larger one may cross an outline). A fixed 3.5% judged a floor seen at a flat angle as two
        // surfaces (its depth changes more than that per pixel) and history was dropped beside anything
        // that moved over it.
        float slopeRel = 0.0f;
        if (kIdeaSlopeDepth) {
            const float sx = min(abs(z21 - rawZ), abs(rawZ - z01));
            const float sy = min(abs(z12 - rawZ), abs(rawZ - z10));
            slopeRel = min((sx + sy) / max(rawZ, kWEps), 0.25f);
        }

        // 3x3 nearest depth dilation
        int2  bestOff = int2(0, 0);
        float bestZ   = rawZ;
        auto checkNear = [&](float z, int ox, int oy) {
            if (z > bestZ) { bestZ = z; bestOff = int2(ox, oy); }
        };
        checkNear(z00, -1, -1); checkNear(z10, 0, -1); checkNear(z20, 1, -1);
        checkNear(z01, -1,  0);                        checkNear(z21, 1,  0);
        checkNear(z02, -1,  1); checkNear(z12, 0,  1); checkNear(z22, 1,  1);

        // 1px depth-spike / dither-alpha flag (protects thin fence bars, wires & dithered hair from false resets)
        float dRef = max(max(rawZ, max(max(z01, z21), max(z10, z12))), kWEps);
        float hSpike = ((rawZ - z01) * (rawZ - z21) > 0.0f && min(abs(rawZ - z01), abs(rawZ - z21)) > 0.08f * dRef) ? 1.0f : 0.0f;
        float vSpike = ((rawZ - z10) * (rawZ - z12) > 0.0f && min(abs(rawZ - z10), abs(rawZ - z12)) > 0.08f * dRef) ? 1.0f : 0.0f;
        float diagMin = min(min(z00, z20), min(z02, z22));
        float diagMax = max(max(z00, z20), max(z02, z22));
        float cardMin = min(min(z01, z21), min(z10, z12));
        float cardMax = max(max(z01, z21), max(z10, z12));
        // Claude (15, from MTSRGem): both ends of a diagonal must differ from the centre by the spike
        // margin. Without it the sign of a wall's own depth slope passed the test, so plain silhouettes
        // were flagged as dither: no edge logic and no reveal test there (dotted trails on pillar edges,
        // ragged fence bars).
        const float dMargin = 0.08f * dRef;
        ditherFlag = max(max(hSpike, vSpike),
                         ((diagMax - diagMin > 0.10f * dRef) && (cardMax - cardMin > 0.10f * dRef) &&
                          (abs(z01 - z21) > 0.08f * dRef || abs(z10 - z12) > 0.08f * dRef) &&
                          (((z00 - rawZ) * (z22 - rawZ) > 0.0f && min(abs(z00 - rawZ), abs(z22 - rawZ)) > dMargin) ||
                           ((z20 - rawZ) * (z02 - rawZ) > 0.0f && min(abs(z20 - rawZ), abs(z02 - rawZ)) > dMargin))) ? 1.0f : 0.0f);
        // Separate 1-px thin wires/bars (1-D continuity along H, V, or a single diagonal) from 2-D
        // checkerboard dither and isolated 1-px alpha-stipple dots (0 matching neighbors or both diagonals).
        const float sameTol = 0.08f * dRef;
        const bool  s01 = abs(z01 - rawZ) <= sameTol, s21 = abs(z21 - rawZ) <= sameTol;
        const bool  s10 = abs(z10 - rawZ) <= sameTol, s12 = abs(z12 - rawZ) <= sameTol;
        const bool  s00 = abs(z00 - rawZ) <= sameTol, s22 = abs(z22 - rawZ) <= sameTol;
        const bool  s20 = abs(z20 - rawZ) <= sameTol, s02 = abs(z02 - rawZ) <= sameTol;
        const bool  axisH = (vSpike > 0.0f && hSpike == 0.0f) && (s01 || s21);
        const bool  axisV = (hSpike > 0.0f && vSpike == 0.0f) && (s10 || s12);
        const bool  diagA = (s00 || s22), diagB = (s20 || s02);
        const bool  axisD = (hSpike > 0.0f && vSpike > 0.0f) && (diagA != diagB);
        thinLine = axisH || axisV || axisD;

        // Plane-aware second difference of 1/z along all 4 axes: zero on smooth slanted planes!
        bool isDepthEdge = false;
        bool isNearSide  = false;
        {
            float4 wa   = float4(z01, z10, z00, z20);
            float4 wb   = float4(z21, z12, z22, z02);
            float4 kink = wa + wb - 2.0f * rawZ;
            float  maxK = max(max(kink.x, kink.y), max(kink.z, kink.w));
            float  minK = min(min(kink.x, kink.y), min(kink.z, kink.w));
            float  minZ = min(diagMin, cardMin);
            isDepthEdge = (bestZ > rawZ + kWEps) && (maxK > 0.032f * rawZ + kWEps || bestZ > 1.25f * rawZ);
            isNearSide  = (minK < -0.032f * rawZ - kWEps) || (minZ < 0.80f * rawZ - kWEps);
        }
        edgeHere = isDepthEdge || isNearSide;
        float isOutline = edgeHere ? 1.0f : 0.0f;

        // Unweighted 3x3 moments (preserves full anti-aliased silhouette range on static edges)
        // plus depth-masked background-only moments used strictly when newly disoccluded!
        // Claude: summed in float. In half the 9-tap sums reach 4-8 (step 0.004), so E[x^2] - E[x]^2
        // gave a false sigma of 0.025-0.032 on perfectly flat areas above Y 0.6 (loose clip box, ghosts
        // kept in highlights).
        const float3 f00 = float3(n00.xyz), f10 = float3(n10.xyz), f20 = float3(n20.xyz);
        const float3 f01 = float3(n01.xyz), fCC = float3(cC.xyz),  f21 = float3(n21.xyz);
        const float3 f02 = float3(n02.xyz), f12 = float3(n12.xyz), f22 = float3(n22.xyz);
        const float3 m1All = (f00 + f10 + f20 + f01 + fCC + f21 + f02 + f12 + f22) * (1.0f / 9.0f);
        const float3 m2All = (f00 * f00 + f10 * f10 + f20 * f20 + f01 * f01 + fCC * fCC + f21 * f21 +
                              f02 * f02 + f12 * f12 + f22 * f22) * (1.0f / 9.0f);

        // Effective 5x5 depth-masked double-angle structure tensor (stops cleanly at depth edges,
        // stabilizes shallow slopes without diluting crisp edge anisotropy against flat neighbors).
        const uint ex = lid.x + 1u;
        const uint ey = lid.y + 1u;
        float2 eC   = float2(tgEdge[ey][ex]);
        float  magC = length(eC);
        float2 sumE = 4.0f * eC;
        float  sumM = 4.0f * magC;
        float  wSum = 4.0f;
        auto accEdge = [&](uint x, uint y, float zN, float gW) {
            float relZ = abs(zN - rawZ) / max(max(zN, rawZ), kWEps);
            float w    = gW * (1.0f - smoothstep(0.04f, 0.08f, relZ));
            float2 eN  = float2(tgEdge[y][x]);
            sumE += w * eN;
            sumM += w * length(eN);
            wSum += w;
        };
        accEdge(ex - 1u, ey - 1u, z00, 1.0f); accEdge(ex, ey - 1u, z10, 2.0f); accEdge(ex + 1u, ey - 1u, z20, 1.0f);
        accEdge(ex - 1u, ey,      z01, 2.0f);                                   accEdge(ex + 1u, ey,      z21, 2.0f);
        accEdge(ex - 1u, ey + 1u, z02, 1.0f); accEdge(ex, ey + 1u, z12, 2.0f); accEdge(ex + 1u, ey + 1u, z22, 1.0f);
        float  avgMag   = length(sumE) / max(wSum, 1.0f);
        float2 eSmooth  = (sumM > 1e-4f) ? (sumE * (max(magC, avgMag) / sumM)) : float2(0.0f);
        float  eDirX    = clamp(eSmooth.x, -1.0f, 1.0f);
        float  eDirY    = clamp(eSmooth.y, -1.0f, 1.0f);

        float2 ownMv = sanitize_mv(inputMotion.read(mv_texel(gid, P)).rg) + P.mvFix;

        float2 dilatedMv = ownMv;
        bool   ownMvWins = false;   // Claude (19): see kOwnMvRel
        if (isDepthEdge && (bestOff.x != 0 || bestOff.y != 0)) {
            int2 mvCoord = clamp(int2(gid) + bestOff, int2(0), rMax);
            dilatedMv = sanitize_mv(inputMotion.read(mv_texel(uint2(mvCoord), P)).rg) + P.mvFix;
            if (kOwnMvRel > 0.0f) {
                const float2 relMv = (dilatedMv - ownMv) * P.mvScaleDisplay;
                ownMvWins = (dot(relMv, relMv) > kOwnMvRel * kOwnMvRel) &&
                            (float(tgYccZ[uint(int(ly) + 2 * bestOff.y)][uint(int(lx) + 2 * bestOff.x)].w) >= bestZ * 0.92f);
            }
        }
        mvRender = ownMv * P.mvScaleRender;

        // Parallax-gated 2x2 depth disocclusion + 3x3-nearest receded-foreground detector:
        //   - Receded works WITHOUT needing motion vectors (catches swaying foliage & moving objects
        //     on a still camera too!), while background-filtered stoodWas cleanly ignores standing edges!
        float  validity    = 1.0f;
        float  receded     = 0.0f;
        float  stood       = 0.0f;
        float2 ownPrevUV   = float2(0.0f);
        float3 prevSigPre  = float3(0.0f);
        bool   prevValidUV = false;
        bool   prevThinNear = false;   // Claude (idea 4): the nearest last-frame texel was a thin line, seen or remembered
        bool   lineStill    = false;   // Claude (60): still view, repeating jitter, no vector here or on last frame's 2x2
        bool   lineAsOne    = false;   // Claude (68): this pixel and last frame's 2x2 move as one (to a sixteenth of a pixel)
        float2 holeMv       = float2(0.0f);   // Claude (idea 3): the covering object's vector (motion texture units)
        float  holeK        = 0.0f;           //   and the validity a revealed pixel gets with it
        if (P.reset != 0u) {
            validity = 0.0f;
        } else {
            const float2 rawPrevR = float2(gid) + 0.5f + P.curJitter + mvRender - P.prevJitter;
            float2 ownPrevR  = clamp(rawPrevR, float2(0.5f), float2(P.renderSize) - 0.5f);
            float2 rawPrevUV = (float2(gid) + 0.5f + P.curJitter + mvRender) * P.invRenderSize;
            // Claude: last frame's textures are in last frame's grid (dynamic resolution); identical when it is unchanged.
            // Claude (33): scaled from the unclamped position. Scaling the position clamped to this frame's
            // grid moved border reads inwards in last frame's grid (by up to a quarter of a texel when that
            // grid was 1.5 times larger). The same value as before when the two grids are the same.
            const float2 ownPrevP = clamp(rawPrevR * P.prevScale, float2(0.5f), float2(P.prevRenderMax) + 0.5f);
            ownPrevUV        = ownPrevP * P.invTexRender;
            prevValidUV      = (rawPrevUV.x > 0.0f && rawPrevUV.x < 1.0f &&
                                rawPrevUV.y > 0.0f && rawPrevUV.y < 1.0f);
            if (!prevValidUV) {
                validity = 0.0f;
            } else {
                float2 qP   = ownPrevR - 0.5f;
                float2 pf   = fract(qP);
                int2   p0   = clamp(int2(floor(qP)), int2(0), rMax);
                int2   p1   = clamp(p0 + 1, int2(0), rMax);
                float4 pw   = float4((1.0f - pf.x) * (1.0f - pf.y), pf.x * (1.0f - pf.y),
                                     (1.0f - pf.x) * pf.y,          pf.x * pf.y);
                // Claude: the same 2x2 in last frame's grid (q0 and q0 + 1, pwP): all reads of last frame's textures.
                const float2 qPp = ownPrevP - 0.5f;
                const float2 pfP = fract(qPp);
                const int2   pMx = int2(P.prevRenderMax);
                const int2   q0  = clamp(int2(floor(qPp)), int2(0), pMx);
                const float4 pwP = float4((1.0f - pfP.x) * (1.0f - pfP.y), pfP.x * (1.0f - pfP.y),
                                          (1.0f - pfP.x) * pfP.y,           pfP.x * pfP.y);

                // Hardware 2x2 gather at exact cell center (p0 + 1.0) avoids TMU rounding mismatch vs floor(qP).
                // Metal gather order: .w = (p0.x,p0.y), .z = (p1.x,p0.y), .x = (p0.x,p1.y), .y = (p1.x,p1.y).
                constexpr sampler gSamp(coord::normalized, address::clamp_to_edge, filter::nearest);
                float2 gUV  = (float2(q0) + 1.0f) * P.invTexRender;
                float4 pmx  = float4(prevMotion.gather(gSamp, gUV, int2(0), component::x).wzxy);
                float4 pmy  = float4(prevMotion.gather(gSamp, gUV, int2(0), component::y).wzxy);
                float4 az   = abs(float4(prevDepth.gather(gSamp, gUV, int2(0), component::x).wzxy));
                float4 azN  = float4(prevDepth.gather(gSamp, gUV, int2(0), component::y).wzxy);   // signed: see below
                // Dynamic resolution: clamp gather lanes to active previous render rect (prevRenderMax)
                // so border reads never sample stale/unwritten texels outside (pw, ph).
                if (q0.x >= pMx.x) { pmx.yw = pmx.xz; pmy.yw = pmy.xz; az.yw = az.xz; azN.yw = azN.xz; }
                if (q0.y >= pMx.y) { pmx.zw = pmx.xy; pmy.zw = pmy.xy; az.zw = az.xy; azN.zw = azN.xy; }
                {
                    // Claude (idea 4): the sign of last frame's .g says "thin line here, seen or remembered".
                    // Only the nearest of the four texels counts, so a remembered line moves with the
                    // picture and never spreads.
                    const float4 thinPrev = select(float4(0.0f), float4(1.0f), azN < float4(0.0f));
                    const float  wMax     = max(max(pwP.x, pwP.y), max(pwP.z, pwP.w));
                    prevThinNear = dot(thinPrev, step(float4(wMax), pwP)) > 0.5f;
                    azN = abs(azN);
                }
                // Claude: prevMotion holds jitter-corrected raw vectors. Compare both in current
                // render pixels, using the conversion already chosen on the CPU for this frame.
                float4 dmx = pmx * P.prevToCurrentRender.x - mvRender.x;
                float4 dmy = pmy * P.prevToCurrentRender.y - mvRender.y;
                float4 par2 = dmx * dmx + dmy * dmy;
                float  maxParallax = sqrt(max(max(par2.x, par2.y), max(par2.z, par2.w)));
                float  strict      = saturate(maxParallax * 4.0f);
                // Claude: across grids, use full depth evidence on a moving silhouette once
                // parallax already triggers the near-side scatter test below.
                if (P.motionUnitsChanged && P.sizeChanged && isDepthEdge && strict > 0.25f) strict = 1.0f;

                // Claude (idea 2): the tolerance grows with the surface's slope, and has a soft edge. On a
                // surface that faces the camera it starts at 2.5% and is complete at the old 3.5%.
                float4 sameSurf = kIdeaSlopeDepth
                    ? (1.0f - smoothstep(float4(rawZ * (1.025f + 1.5f * slopeRel) + kWEps),
                                         float4(rawZ * (1.035f + 2.0f * slopeRel) + kWEps), az))
                    : step(az, float4(rawZ * 1.035f + kWEps));
                float  depthVal = (ditherFlag < 0.5f) ? mix(1.0f, dot(pwP, sameSurf), strict * kHidDepth) : 1.0f;   // 15

                // Receded detector using 3x3-nearest prev depth (azN) + background-only stoodWas:
                //   Catches swaying leaves & unvectored departing objects even when camera is still!
                float4 wasNear4 = 1.0f - step(azN, float4(rawZ * (1.035f + 2.0f * slopeRel) + kWEps));   // slopeRel: idea 2 (0 when off)
                float  wasNear  = dot(pwP, wasNear4);

                // 1x hardware bilinear sample of prevMomBox (ownPrevUV is already clamped to prevRenderMax)
                // replaces 4x scalar reads on ~95% of pixels; only depth edges gather .w for heldW masking.
                constexpr sampler boxSamp(coord::normalized, address::clamp_to_edge, filter::linear);
                half4 pBoxLin = prevMomBox.sample(boxSamp, ownPrevUV, level(0));
                prevSigPre    = float3(pBoxLin.xyz) * 0.5f;
                float stoodWas = float(pBoxLin.w);
                if (isDepthEdge) {
                    float4 heldW = pwP * sameSurf * wasNear4;
                    float  hSum  = heldW.x + heldW.y + heldW.z + heldW.w;
                    if (hSum > 1e-4f) {
                        float4 pCount = float4(prevMomBox.gather(gSamp, gUV, int2(0), component::w).wzxy);
                        if (q0.x >= pMx.x) pCount.yw = pCount.xz;
                        if (q0.y >= pMx.y) pCount.zw = pCount.xy;
                        stoodWas = dot(heldW, pCount) / hSum;
                    }
                }
                float  stoodStep = (wasNear > 0.50f) ? (1.0f / 3.0f) : (isNearSide ? (-1.0f / 3.0f) : 0.0f);
                stood   = (wasNear > 0.05f || isDepthEdge || isNearSide) ? saturate(stoodWas + stoodStep) : 0.0f;
                receded = (ditherFlag < 0.5f) ? (wasNear * (1.0f - step(0.50f, stoodWas))) : 0.0f;
                if (kSameDepthLeft && ditherFlag < 0.5f && maxParallax > 0.0625f) {   // Claude (61); below a sixteenth nothing counts
                    const float4 sameZ = step(float4(rawZ * 0.965f), az) * (1.0f - wasNear4);
                    const float4 gone  = saturate(par2 * 16.0f) * sameZ;   // full from a quarter render pixel apart
                    // only where last frame's four texels disagree among themselves: an object's own edge.
                    // A view that turns faster or slower changes every vector alike, and is no departure.
                    const float4 pvx = pmx * P.prevToCurrentRender.x, pvy = pmy * P.prevToCurrentRender.y;
                    const float  spx = max(max(pvx.x, pvx.y), max(pvx.z, pvx.w)) - min(min(pvx.x, pvx.y), min(pvx.z, pvx.w));
                    const float  spy = max(max(pvy.x, pvy.y), max(pvy.z, pvy.w)) - min(min(pvy.x, pvy.y), min(pvy.z, pvy.w));
                    const float  edge = saturate((spx * spx + spy * spy) * 16.0f);
                    receded = max(receded, edge * max(max(gone.x, gone.y), max(gone.z, gone.w)));
                }
                // Claude (60): on a still view whose jitter repeats, what "receded" from a remembered thin
                // line is the line itself, missed by this frame's sample: it keeps its mark (which ends by
                // chance, see 51c). Not where any of last frame's four texels had a vector: a line that
                // moved on has left.
                lineStill = kStillLineHold && P.phaseValid != 0u && dot(mvRender, mvRender) < 1e-6f && maxParallax < 1e-4f;
                // Claude (65): the same holds in a view that drifts as one (the idle sway of a held camera):
                // where last frame's four texels and this pixel agree to a sixteenth of a pixel, nothing left
                // the line, the sample missed it. Without this an antenna lost its mark on most frames of a
                // slow sway and came out at a fifth of its contrast, in pieces.
                lineAsOne = maxParallax < 0.0625f;
                if ((lineStill || lineAsOne) && prevThinNear) receded = 0.0f;
                // Claude (68): the same for the sky beside the line. Its stored nearest depth was the line's
                // (the nearest of 3x3), so it "receded" on every frame whose samples missed the line, and its
                // history, which holds the line's soft rim, was cut. A marked thin line among last frame's
                // texels around this place says what the near thing was. Only read where receded is set.
                if (receded > 0.0f && (lineStill || lineAsOne)) {
                    const float2 tx = P.invTexRender;
                    // Claude (85): kept inside last frame's render area (as the lane clamps above): with a
                    // smaller last frame the +1 texel side reached stale texels past (pw, ph)
                    const float2 uHi = float2(P.prevRenderMax) * tx;
                    const half4 gA = prevDepth.gather(gSamp, min(gUV - tx, uHi), int2(0), component::y);
                    const half4 gB = prevDepth.gather(gSamp, min(gUV + float2(tx.x, -tx.y), uHi), int2(0), component::y);
                    const half4 gC = prevDepth.gather(gSamp, min(gUV + float2(-tx.x, tx.y), uHi), int2(0), component::y);
                    const half4 gD = prevDepth.gather(gSamp, min(gUV + tx, uHi), int2(0), component::y);
                    if (min(min(min(gA.x, gA.y), min(gA.z, gA.w)), min(min(gB.x, gB.y), min(gB.z, gB.w))) < 0.0h ||
                        min(min(min(gC.x, gC.y), min(gC.z, gC.w)), min(min(gD.x, gD.y), min(gD.z, gD.w))) < 0.0h) receded = 0.0f;
                }

                float  dmvLen = length((dilatedMv - ownMv) * P.mvScaleDisplay);
                float  divVal = max(saturate(1.5f - 0.5f * dmvLen), 0.50f);

                // Rebuilt occlusion (neon_scatter): only tighten to rawZ when actual parallax is present
                // so static jittered silhouettes never suffer false invalidation!
                // Claude (audit): a dither pixel uses neither result, so it skips the four reads.
                float  reprojVal = 1.0f;
                if (ditherFlag < 0.5f) {
                    const uint RW = P.renderSize.x;
                    const uint4 rw = uint4(reproj[uint(p0.y) * RW + uint(p0.x)], reproj[uint(p0.y) * RW + uint(p1.x)],
                                           reproj[uint(p1.y) * RW + uint(p0.x)], reproj[uint(p1.y) * RW + uint(p1.x)]);
                    float4 rz = kIdeaHoleFill ? float4(occ_depth_for_compare(rw.x), occ_depth_for_compare(rw.y),
                                                       occ_depth_for_compare(rw.z), occ_depth_for_compare(rw.w))
                                              : as_type<float4>(rw);
                    float  rRef   = (isDepthEdge && strict > 0.25f) ? (rawZ * (1.05f + slopeRel) + kWEps)
                                                                    : (bestZ * (1.035f + slopeRel) + kWEps);   // slopeRel: idea 2
                    float4 nearer = step(float4(rRef), rz);
                    const float revealK = dot(pw, nearer);
                    if (kIdeaHoleFill && revealK > 0.6f) {
                        // Claude (idea 3): this pixel was hidden last frame. The surface that hid it says where
                        // it came from; that step from here lands just behind its trailing edge last frame,
                        // where the background was in view. The pixel takes that vector and a small validity:
                        // a settled neighbouring history, clipped to this frame, instead of none.
                        const float4 wn  = pw * nearer;
                        const float  wnM = max(max(wn.x, wn.y), max(wn.z, wn.w));
                        const uint   sel = (wn.x >= wnM) ? rw.x : ((wn.y >= wnM) ? rw.y : ((wn.z >= wnM) ? rw.z : rw.w));
                        float2 occR;
                        const float2 dOcc = (occ_vector(sel, occR) ? occR : mvRender) - mvRender;
                        if (dot(dOcc, dOcc) > 0.25f) {   // the same vector as mine would fetch the hidden spot again
                            holeMv = occR / select(P.mvScaleRender, float2(1.0f), abs(P.mvScaleRender) < float2(1e-12f));
                            holeK  = 0.25f * smoothstep(0.6f, 0.9f, revealK);
                        }
                    }
                    // Claude (15): reduced strength, except where the hole fill has the covering vector
                    reprojVal = 1.0f - ((holeK > 0.0f) ? 1.0f : kHidScatter) * revealK;
                }

                validity = depthVal * divVal * reprojVal;
            }
        }

        // Content-change & temporally stabilized YCoCg mean/variance:
        //   - Tests dm0^2 / (curVar + prevVar + floor): thin wires stay <= 1 (untouched!), while
        //     swaying leaves uncovering sky, orbiting pillars leaving dark walls, and moving shadows
        //     score 20..200 and reset validity & moments cleanly on frame 1!
        // Optional reactive mask: 1 = trust only the current frame here (particles, animated
        // textures, anything without motion vectors or depth).
        if (P.hasReactive != 0u) {
            const float keepR = 1.0f - saturate(inputReactive.read(gid).r);
            validity *= keepR;
            holeK    *= keepR;   // Claude: the mask also rules the covering object's history (idea 3)
        }

        float3 curMu  = float3(m1All);
        float3 curVar = max(float3(m2All) - curMu * curMu, 0.0f);
        // On newly disoccluded / receded background pixels next to a foreground occluder, mask
        // foreground neighbors out of moments and edgeDir so background reconstructs cleanly without
        // clipping anti-aliased static silhouettes!
        float disoccK = max(receded, 1.0f - validity);
        if (isDepthEdge && ditherFlag < 0.5f && disoccK > 0.25f) {
            auto depthW = [&](float z) -> half {
                float rel = abs(z - rawZ) / max(max(z, rawZ), kWEps);
                return half(1.0f - smoothstep(0.05f, 0.12f, rel));
            };
            half w00 = depthW(z00), w10 = depthW(z10), w20 = depthW(z20);
            half w01 = depthW(z01), w11 = 1.0h,        w21 = depthW(z21);
            half w02 = depthW(z02), w12 = depthW(z12), w22 = depthW(z22);
            half invW = 1.0h / max((w00 + w20 + w02 + w22) + (w10 + w01 + w21 + w12) + w11, 1.0h);
            half3 bg1 = (n00.xyz * w00 + n10.xyz * w10 + n20.xyz * w20 +
                         n01.xyz * w01 + cC.xyz  * w11 + n21.xyz * w21 +
                         n02.xyz * w02 + n12.xyz * w12 + n22.xyz * w22) * invW;
            curMu = mix(curMu, float3(bg1), disoccK * 0.65f);

            auto gradTap = [&](half3 y, float z) -> half3 {
                return (z > rawZ * 1.06f + kWEps) ? cC.xyz : y;
            };
            half3 g00 = gradTap(n00.xyz, z00), g10 = gradTap(n10.xyz, z10), g20 = gradTap(n20.xyz, z20);
            half3 g01 = gradTap(n01.xyz, z01),                              g21 = gradTap(n21.xyz, z21);
            half3 g02 = gradTap(n02.xyz, z02), g12 = gradTap(n12.xyz, z12), g22 = gradTap(n22.xyz, z22);
            half3 bgx = (3.0h * (g20 - g00 + g22 - g02) + 10.0h * (g21 - g01)) * 0.0625h;
            half3 bgy = (3.0h * (g02 - g00 + g22 - g20) + 10.0h * (g12 - g10)) * 0.0625h;
            float bJxx = float(bgx.x * bgx.x + 0.5h * (bgx.y * bgx.y + bgx.z * bgx.z));
            float bJyy = float(bgy.x * bgy.x + 0.5h * (bgy.y * bgy.y + bgy.z * bgy.z));
            float bJxy = float(bgx.x * bgy.x + 0.5h * (bgx.y * bgy.y + bgx.z * bgy.z));
            float bTr  = bJxx + bJyy;
            float bInv = saturate(sqrt(bTr) * 6.0f) / (bTr + 1e-5f);
            eDirX = mix(eDirX, (bJxx - bJyy) * bInv, disoccK);
            eDirY = mix(eDirY, (2.0f * bJxy) * bInv, disoccK);
        }
        float3 curSig   = sqrt(curVar);
        float3 mu       = curMu;
        float3 sigma    = curSig;
        wGeo = validity;
        if (P.reset == 0u && prevValidUV && validity > 0.01f) {
            constexpr sampler momSamp(coord::normalized, address::clamp_to_edge, filter::linear);
            float3 prevMu  = unpack_mean(float3(prevMomMean.sample(momSamp, ownPrevUV, level(0)).xyz));
            float3 prevSig = prevSigPre;
            if (expRatio != 1.0f && kHdrInput) {
                float f = exposure_rescale(prevMu.x, expRatio);
                prevMu  *= f;
                prevSig *= f;
            }
            float3 prevVar = prevSig * prevSig;

            if (ditherFlag < 0.5f) {
                float3 dm0 = curMu - prevMu;
                float3 v0  = curVar + prevVar + float3(1.0f / 1024.0f, 1.0f / 4096.0f, 1.0f / 4096.0f);
                float3 rat = (dm0 * dm0) / v0;
                float  t   = max(rat.x, max(rat.y, rat.z));
                chgKeep    = saturate(2.0f - t * (1.0f / 6.0f));
                // (68) this frame's 3x3 is flat where a contrast was remembered (see the block rule below)
                wentFlat   = kFlatChange && prevSig.x > 0.012f && curVar.x < 0.01f * prevVar.x;
                chgSure    = kSureChange && t >= kSureT;

                // Claude (idea 5): a second test, on low-passed values. The test above divides by the raw
                // 3x3 variance, which is large on busy texture, so a wide change there (a shadow, a light,
                // a reflection) passed until it was 3.5 sigma. Here last frame's mean is held against the
                // range of this frame's 3x3 means around the pixel (a shift of up to a pixel stays inside
                // it), and the share of the difference that lies outside is the rejection.
                // The range is widened by the stored precision and by the local contrast both frames
                // share; (idea 6) also by contrast only one of them holds: a thin line this frame's
                // samples missed, or one that has just appeared, is not a change.
                // Only on pixels that move: on a still pixel a fine pattern's low-passed level follows the
                // jitter, and the same-jitter block test already finds a wide change there.
                const float moveGate = kIdeaBlurredTest ? saturate((length(mvRender) - 0.05f) * 10.0f) : 0.0f;
                // Claude (36): the pixel's votes (used after the barrier, where the tile's votes agree).
                // Never on a thin line, and only on pixels that move: on a still pixel a fine pattern's
                // level follows the jitter over whole tiles. A vote needs a shift of the mean beyond 0.75
                // of the larger of the two spreads: more than a line one frame's samples missed can give.
                if (kTileChange && !thinLine && !prevThinNear && moveGate > 0.0f) {
                    const float lim = 0.75f * max(curSig.x, prevSig.x) + 0.012f;
                    const float ad  = abs(dm0.x);
                    const uint  dir = (dm0.x > 0.0f) ? 2u : 0u;
                    const bool  sm  = ad >= 0.4f * lim;
                    chgBits = ((ad >= lim) ? dir : 1u) | ((sm ? dir : 1u) << 8) | (uint(sm) << 16) | (1u << 24);
                }
                if (moveGate > 0.0f) {
                    float3 bLo = float3(1.0e9f), bHi = float3(-1.0e9f);
                    for (uint j = 0u; j < 3u; ++j) {
                        for (uint i = 0u; i < 3u; ++i) {
                            const float3 m = float3(tgMu[lid.y + j][lid.x + i].xyz);
                            bLo = min(bLo, m);
                            bHi = max(bHi, m);
                        }
                    }
                    const float3 cSig   = sqrt(curVar);
                    const float3 shared = min(cSig, prevSig);
                    const float3 oneSd  = kIdeaOneSided ? abs(cSig - prevSig) : float3(0.0f);
                    const float3 pad    = 1.25f * (shared + oneSd) + float3(0.004f, 0.008f, 0.008f);
                    const float3 outE   = abs(prevMu - clamp(prevMu, bLo - pad, bHi + pad));
                    const float3 r3     = outE / (max(abs(dm0), bHi - bLo) + 0.02f);
                    const float  ratio  = max(r3.x, max(r3.y, r3.z));
                    chgKeep *= 1.0f - moveGate * saturate((ratio - 0.10f) * 1.25f);
                }
                validity *= chgKeep;
            }

            float momTrust = validity * (1.0f - receded);
            if (momTrust > 0.05f) {
                float  keep     = 0.50f * momTrust;
                float3 dm       = curMu - prevMu;
                float3 blendVar = mix(curVar, prevVar, keep) + (keep * (1.0f - keep)) * (dm * dm);
                mu    = mix(curMu, prevMu, keep);
                sigma = max(sqrt(max(blendVar, 0.0f)), prevSig * (0.75f * momTrust));
            }
        }

        // currDepth.r sign flags any depth spike (wire or 2-D dither); currDepth.g sign flags thinLine
        // specifically, keeping edgeDir.w purely [0,1] for receded with zero bilinear cancellation.
        // Claude (idea 4): a thin line is remembered. A line under a pixel wide is not hit by every
        // frame's samples; on the frames that miss it, the pixel showed no line and its history was cut
        // to the flat samples: dashes. The mark (.g sign without the .r sign; a line seen now always has
        // both) follows the picture, is dropped at once where the pixel is revealed, changed or receded,
        // and otherwise ends by chance, one frame in twelve, so it never outlives the line for long.
        bool thinKept = false;
        if (kIdeaThinMemory && !thinLine && prevThinNear && ditherFlag < 0.5f && validity > 0.9f && receded < 0.1f) {
            const float h = fract(52.9829189f * fract(dot(float2(gid), float2(0.06711056f, 0.00583715f))
                                                      + float(P.statSlot) * 0.61803399f));
            // Claude (51c): the upscale from the two vector scales (display / render); 0 / 1e-6 gives 12
            float endK = 1.0f / 12.0f;
            if (kLongLineMark) {
                const float2 sc = abs(P.mvScaleDisplay) / max(abs(P.mvScaleRender), float2(1e-6f));
                const float  s  = max(sc.x, sc.y);
                endK = 1.0f / max(12.0f, 3.0f * s * s);
            }
            thinKept = (h >= endK);
        }
        // Claude (idea 3): a revealed pixel with a covering object's vector (see holeK above)
        float2 outMv = ownMvWins ? ownMv : dilatedMv;   // 19
        if (holeK > validity) { validity = holeK; outMv = holeMv; wHole = true; }

        float packedZ    = (ditherFlag > 0.5f) ? -max(rawZ, kWEps) : rawZ;
        float packedBest = (thinLine || thinKept) ? -max(bestZ, kWEps) : bestZ;
        currMotion.write(half4(half2(outMv), 0.0h, 0.0h), gid);
        currDepth.write(half4(half(packedZ), half(packedBest), 0.0h, 0.0h), gid);
        // Claude (63): where the comparison frame's jitter is only near this one's, the block's allowance
        // comes from the remembered spread too, not only from this frame's gradient: a frame whose
        // samples all miss a fine pattern (thin stripes, a grille) has no gradient at all, and the
        // pattern in the compared frame then read as a change.
        if (P.phaseOff > 0.0f) ownG2 = max(ownG2, sigma.x * sigma.x + 4.0f * (sigma.y * sigma.y + sigma.z * sigma.z));
        wMu  = mu;
        wVal = validity;
        if (!kIdeaMedianSpread) currMomMean.write(half4(pack_mean(mu), half(validity)), gid);
        currMomBox.write(half4(half3(clamp(sigma * 2.0f, 0.0f, 1.0f)), half(stood)), gid);
        // Claude (60): .w below zero marks a thin line (seen now or remembered) held on a still view; it is
        // never receded there, and reconstruct reads the sign with the edge sample it already takes.
        // Claude (68): also in a view that drifts as one. The sky next to the line "receded" on every frame
        // whose sample missed the line (its stored nearest depth was the line's), and reconstruct blends
        // that with the line's own zero: the line's pixels lost a part of their history each frame and the
        // line came out at 0.65 to 0.8 of its contrast. The mark below zero cancels it in the same blend.
        const float wOut = ((lineStill || lineAsOne) && (thinLine || thinKept)) ? -1.0f : receded;
        edgeDir.write(half4(half(eDirX), half(eDirY), half(isOutline), half(wOut)), gid);
    }

    // Publish the block signature and change votes at the same barrier.
    threadgroup float4 tgSig[2];
    threadgroup float4 tgAux[2];
    threadgroup float  tgG2[2];   // Claude: block luma gradient energy
    threadgroup float  tgMvLen[2];   // Claude (35): the sum of the block's vector lengths
    threadgroup float2 tgVotes[2];   // Claude (36): the tile's summed change votes (chgBits, low and high 16 bits)
    threadgroup uint   tgTileMem[1]; // Claude (36): the tile's vote memory from last frame
    threadgroup half   tgRej[8][8];   // Claude (idea 12): each pixel's change-test rejection, then its 3x3 median
    threadgroup half   tgMed[8][8];
    // Claude (71): below zero on a thin-line pixel, for the block's line count (see kLinePlace).
    if (kIdeaMedianSpread) tgRej[lid.y][lid.x] = inside ? ((kLinePlace && thinLine) ? -max(half(1.0f - chgKeep), 6.2e-5h) : half(1.0f - chgKeep)) : 0.0h;

    // Claude (71): left against right, and half as much top against bottom: the four quarters weigh
    // 1.5, 0.5, -0.5 and -1.5. The pattern before (+ - / - +) summed to zero along any upright or
    // level line, so a thin bar that slid across a block changed nothing here (and the block's mean
    // by an eighth of the bar's contrast at most): a fence that slid with no vectors read as
    // unchanged in three blocks of four, kept its long history and came out as a grey smear. It also
    // gave two opposite quarters the same weight.
    // Not with a jitter that never repeats (phaseOff): the compared frame's samples then sit a little
    // apart, a wire under a pixel wide is hit in one frame and missed in the other, and this pattern
    // reads that as a change (3x still thin lines fell 5 dB). The old pattern stays there: the host
    // picks the variant (kQuadSides), so neither does more work than before (a test on phaseOff here
    // cost 0.01 ms at 4K, four weights from the host 0.04 ms).
    const float wpx = (lid.x < 4u) ? 1.0f : -1.0f;
    float wPos = kQuadSides ? wpx + ((lid.y < 4u) ? 0.5f : -0.5f) : wpx * ((lid.y < 4u) ? 1.0f : -1.0f);
    float4 mySig = inside ? float4(ownYcc.x, ownYcc.y, ownYcc.z, ownYcc.x * wPos) : float4(0.0f);
    // Claude (38): the dither count's sum also carries two flags, at no extra group reduction:
    // +1/128 for an outline pixel, +1/16384 for a sure change. The dither count is a whole number and
    // a block has 64 pixels, so the three parts never overlap and the sum stays exact in a float.
    float4 myAux = inside ? float4(mvRender.x, mvRender.y,
                                   ditherFlag + (edgeHere ? (1.0f / 128.0f) : (chgSure ? (1.0f / 16384.0f) : 0.0f)),
                                   // the pixel count carries idea 12's "a change test fired" the same way
                                   1.0f + ((kIdeaMedianSpread && chgKeep != 1.0f) ? (1.0f / 128.0f) : 0.0f)
                                   // Claude (68): and "went flat", in the part under 1/128 (64 x 1/16384 = 1/256)
                                        + (wentFlat ? (1.0f / 16384.0f) : 0.0f))
                          : float4(0.0f);

    float4 sgSig = simd_sum(mySig);
    float4 sgAux = simd_sum(myAux);
    // Claude (38): one group reduction for the two scalar sums, and none for the change flag (it
    // rides in myAux.w). Same sums as before.
    const float2 sgG2Mv = simd_sum(float2(ownG2, length(mvRender)));
    // Claude (36): whole numbers a float sum keeps exact (at most 64 x 2 per byte)
    const float2 sgVotes = kTileChange ? simd_sum(float2(float(chgBits & 0xFFFFu), float(chgBits >> 16))) : float2(0.0f);
    if (kTileChange && sgIdx == 0u && laneIdx == 0u) {
        // one read per tile, of the block the tile's picture came from (this SIMD group's mean vector)
        uint st = 0u;
        if (P.reset == 0u && P.sizeChanged == 0u) {
            const int2 pb = int2(floor((float2(tgid * 8u) + 4.0f + sgAux.xy / max(floor(sgAux.w), 1.0f)) * P.prevScale * 0.125f));
            if (all(pb >= int2(0)) && all(pb <= int2(P.prevBlockMax)))
                st = uint(round(float(prevTileMem.read(uint2(pb)).r) * 255.0f));
        }
        tgTileMem[0] = st;
    }
    if (laneIdx == 0u) {
        tgVotes[sgIdx] = sgVotes;
        tgSig[sgIdx] = sgSig;
        tgAux[sgIdx] = sgAux;
        tgG2[sgIdx]  = sgG2Mv.x;
        tgMvLen[sgIdx] = sgG2Mv.y;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (kIdeaMedianSpread) {
        // Claude: both SIMD groups see the same votes after the signature barrier.
        // A zero tile stays zero through both filters, including partial tiles.
        float rej = 0.0f;
        const float cntAll = tgAux[0].w + tgAux[1].w;   // pixel count + 1/128 for each pixel a change test hit
        if (cntAll - floor(cntAll) > 0.006f) {   // (68) the part under 1/128 is the went-flat count
            const int2 last = int2(min(P.renderSize - tgid * 8u, uint2(8u))) - 1;
            rej = spread_rejection(tgRej, tgMed, int2(lid), last);
        }
        // Claude (36): a real change of shading (a shadow, a light, a screen) passed both tests on a busy
        // surface, whose tolerance is the larger of the two frames' spreads. Where most of the tile's
        // moving pixels vote for a shift of brightness in one direction, the change is wide, and the
        // pixels that voted with the tile drop their history. A pan over steady detail gives few votes in
        // mixed directions; a pattern as fine as the render grid shifts back and forth and is marked as
        // flicker in the tile's memory (quiet frames, last direction, run, flicker mark), which follows
        // the picture in its own block map.
        if (kTileChange && chgBits != 0u && (chgBits & 255u) != 1u) {   // only a pixel that voted asks the tile
            const float2 tb = tgVotes[0] + tgVotes[1];
            const TileVote tv = tile_vote(uint(tb.x) | (uint(tb.y) << 16), tgTileMem[0]);
            if (tv.accept && (chgBits & 255u) == ((tv.net > 0) ? 2u : 0u)) {   // and voted with it
                const float tileRej = smoothstep(0.55f, 0.80f, float(abs(tv.net)) / float(tv.n));
                rej = 1.0f - (1.0f - rej) * (1.0f - tileRej);
                wMu = mix(float3(tgMu[lid.y + 1u][lid.x + 1u].xyz), wMu, 1.0f - tileRej);
            }
        }
        if (inside) currMomMean.write(half4(pack_mean(wMu), half(wHole ? wVal : wGeo * (1.0f - rej))), gid);
    }

    if (sgIdx == 0u && laneIdx == 0u) {
        float4 totSig = tgSig[0] + tgSig[1];
        float4 totAux = tgAux[0] + tgAux[1];
        // Claude (68): the count of pixels that went flat (see myAux)
        const float flagW  = (totAux.w - floor(totAux.w)) * 128.0f;
        const float flatCnt = (flagW - floor(flagW + 0.002f)) * 128.0f;
        totAux.w = floor(totAux.w);   // Claude (38): drop the change flags (see myAux)
        float  invN   = 1.0f / max(totAux.w, 1.0f);
        // Claude (38): take the flags back out of the dither sum (see myAux). A sure change with no
        // outline in the block leaves a part above zero and under 1/128.
        const float ditherCnt = floor(totAux.z);
        const float flagPart  = totAux.z - ditherCnt;
        totAux.z = ditherCnt;

        // Scene-referred log-luma for auto-exposure (one sample per 8x8 block, summed with atomics)
        if (kHdrInput) {
            float yTm  = clamp(totSig.x * invN, 0.0f, 0.9995f);
            // Claude (78, from Neon): the tonemap divides by 1 + the brightest channel, so that channel
            // (not the luma) takes the tonemapped luma back to scene light (see sig_peak).
            const float pTm = sig_peak(float4(yTm, totSig.y * invN * 0.5f + kMeanBias,
                                              totSig.z * invN * 0.5f + kMeanBias, 0.0f));
            float yLin = yTm / ((1.0f - pTm) * max(expScale, 1e-6f));
            float lg   = clamp(log2(yLin + 1e-5f), -20.0f, 20.0f);   // Claude (82): was 12 (scene luma 4096); Alan Wake 2 outdoors runs near 10000 (its exposure 0.000093)
            atomic_fetch_add_explicit(&frameStats[kStatStride * P.statSlot + 1u], uint((lg + 20.0f) * 64.0f + 0.5f),
                                      memory_order_relaxed);
        }

        float  meanY  = clamp(totSig.x * invN, 0.0f, 1.0f);
        float  meanCo = clamp(totSig.y * invN * 0.5f + kMeanBias, 0.0f, 1.0f);
        float  meanCg = clamp(totSig.z * invN * 0.5f + kMeanBias, 0.0f, 1.0f);
        // Claude (84): the pattern weights sum to 0 over a full block only. A block cut by the right or
        // bottom edge kept the mean of its inside weights (1 with 1-4 columns), so a bright cut block
        // read above the line mark (0.765) and the line rule fired on it. Centred on the inside pixels'
        // own weight sum it stays in the full block's range (at most 0.752); full blocks do not change.
        const uint2 nIn  = min(P.renderSize - tgid * 8u, uint2(8u));
        const float wsx  = float(min(nIn.x, 4u)) - float(max(nIn.x, 4u) - 4u);
        const float wsy  = float(min(nIn.y, 4u)) - float(max(nIn.y, 4u) - 4u);
        const float wSum = kQuadSides ? wsx * float(nIn.y) + 0.5f * wsy * float(nIn.x) : wsx * wsy;
        float  quadY  = clamp((totSig.w - wSum * invN * totSig.x) * invN * 0.5f + kMeanBias, 0.0f, 1.0f);
        float4 curSig = float4(meanY, meanCo, meanCg, quadY);

        float2 avgMv      = totAux.xy * invN;
        // Claude (35): stillness from the mean LENGTH of the block's vectors. The length of the mean
        // vector was used: two halves of a block with opposite vectors gave zero, and the block counted
        // as still (same-jitter comparison, jitter store, light histogram). The mean vector itself still
        // places the block in last frame's grid. Both values are equal where the vectors agree.
        float  avgMvLen   = kStillByLength ? (tgMvLen[0] + tgMvLen[1]) * invN : length(avgMv);
        float  ditherFrac = totAux.z * invN;

        // Claude (63): the slot read and the slot written differ where the caller's jitter never repeats
        const uint pRd = P.phaseIdx & 0xFFFFu, pWr = P.phaseIdx >> 16u;
        uint2 atlasCoord = uint2((pRd % P.phaseCols) * P.blockGrid.x + tgid.x, (pRd / P.phaseCols) * P.blockGrid.y + tgid.y);
        const uint2 atlasWrite = uint2((pWr % P.phaseCols) * P.blockGrid.x + tgid.x, (pWr / P.phaseCols) * P.blockGrid.y + tgid.y);

        // Claude: last frame was an automatic scene cut (same vote and threshold as reconstruct's
        // autoSceneCut): restart stillness as on a reset, or every still block would compare against
        // pre-cut same-jitter signatures for a whole cycle and keep history at ~1 frame (shimmer).
        const bool cutLast = (P.reset == 0u) &&
            (atomic_load_explicit(&frameStats[kStatStride * P.prevStatSlot], memory_order_relaxed) >
             uint(float(P.blockGrid.x * P.blockGrid.y) * 0.72f));
        const half4 prevFlag = changeFlag.read(tgid);   // Claude (37): one read; .r and .b are last frame's flag and proof
        uint prevStill = (P.reset != 0u || P.sizeChanged != 0u || cutLast) ? 0u : uint(round(float(prevFlag.g) * 255.0f));
        uint curStill  = (avgMvLen < 0.04f) ? min(prevStill + 1u, 255u) : 0u;
        // Claude (71, on since 78): a thin bar's place. The pattern (+ - / - +) is blind to an upright or
        // level line's place, and a bar that moved changes the block's mean by an eighth of its contrast
        // at most: a fence that slid with no vectors read as unchanged and came out as a grey smear. The
        // place (the mean of x + y/2 over the line pixels) is stored above the pattern's range (0.25 ..
        // 0.75), only in a view that is exactly still with a jitter that repeats, and only where the block
        // held lines last frame too (a bar a render pixel wide is hit by every frame; a thinner wire now
        // and then, and its block keeps the pattern). Last frame's line mark rides in changeFlag.b:
        // 0 / 1 (not proven) and 254 / 255 (proven), in 255ths (see blockProven in neon_reconstruct).
        const uint prevB    = (P.reset != 0u || P.sizeChanged != 0u || cutLast) ? 0u : uint(round(float(prevFlag.b) * 255.0f));
        const bool linesWas = (prevB == 1u || prevB == 255u);
        bool linesNow = false;
        if (kLinePlace && kIdeaMedianSpread && ditherCnt >= 3.0f && avgMvLen < 1e-3f && P.phaseOff <= 0.0f) {
            float lc = 0.0f, lp = 0.0f;
            for (uint ly = 0u; ly < 8u; ++ly) {
                for (uint lx = 0u; lx < 8u; ++lx) {
                    const float on = (tgRej[ly][lx] < 0.0h) ? 1.0f : 0.0f;
                    lc += on;
                    lp += on * (float(lx) + 0.5f * float(ly));
                }
            }
            linesNow = lc >= 3.0f;
            if (linesNow && linesWas) curSig.w = 0.78f + 0.2f * saturate(lp / (10.5f * lc));
        }
        float proven   = 0.0f;

        float chg = 0.0f;
        // Claude (38): the block's heat, kept in currBlkSig.w (nothing read that channel of last frame's
        // texture). 0 = calm. 0.5 and under = cooling, one step of 1/32 a frame. 1.0 down to 0.8 = a
        // trusted change is in the block. 0.7 = the frame after it.
        float heat = 0.0f, heatNear = 0.0f;
        const bool sureNow = kSureChange && flagPart > 0.0f && flagPart < (1.0f / 128.0f);
        float lightA = 0.5f;   // Claude (17): this block's light change over one jitter cycle, stops / 4 + 0.5
        float noiseNow = 0.0f;   // Claude (70): see kNoiseTell
        if (P.reset == 0u) {
            float2 blkPos  = (float2(tgid * 8u) + 4.0f + avgMv) * P.prevScale * 0.125f - 0.5f;   // Claude: last frame's block grid
            int2   bMax    = int2(P.prevBlockMax);
            // Claude (39): both ends are clamped from the floor itself. b1 was b0 + 1 after the clamp, so a
            // position just left of or above the first block (floor -1) read blocks 0 and 1, not 0 and 0:
            // the range got a block from inside the picture and the heat came from the wrong neighbour.
            const int2 bFl = int2(floor(blkPos));
            int2   b0      = clamp(bFl, int2(0), bMax);
            int2   b1      = clamp(bFl + 1, int2(0), bMax);
            float4 s00     = float4(prevBlkSig.read(uint2(b0.x, b0.y)));
            float4 s10     = float4(prevBlkSig.read(uint2(b1.x, b0.y)));
            float4 s01     = float4(prevBlkSig.read(uint2(b0.x, b1.y)));
            float4 s11     = float4(prevBlkSig.read(uint2(b1.x, b1.y)));
            const float4 heat4 = float4(s00.w, s10.w, s01.w, s11.w);   // before the exposure rescale below
            heatNear = max(max(heat4.x, heat4.y), max(heat4.z, heat4.w));
            if (expRatio != 1.0f && kHdrInput) {
                s00 = rescale_sig(s00, expRatio);
                s10 = rescale_sig(s10, expRatio);
                s01 = rescale_sig(s01, expRatio);
                s11 = rescale_sig(s11, expRatio);
            }
            float3 envMin  = min(min(s00.xyz, s10.xyz), min(s01.xyz, s11.xyz));
            float3 envMax  = max(max(s00.xyz, s10.xyz), max(s01.xyz, s11.xyz));
            float3 excess  = max(float3(0.0f), max(envMin - curSig.xyz, curSig.xyz - envMax));

            float cutDiff = excess.x + length(excess.yz * 2.0f);
            // Claude (38): a sure change (two flat 3x3 areas that differ strongly, no outline in the
            // block) in a calm block is trusted: it is a light, or another thing with no vectors of its
            // own, that has come into the block. The per-pixel test does not see it leave: the bilinear
            // read of last frame's mean blurs the light's small flat middle, so the old place kept its
            // history and the light's colour for two frames or more. While the change is trusted, and
            // for one frame after, a moving block reads as changed (see the moving branch below); so
            // does a block next to one that held a trusted change last frame (the light's rim, or the
            // place it has just left). Then the block cools for 16 frames.
            // Fine patterns near the render grid's period also give sure changes, with every jitter
            // step. Their blocks are restless (the signature leaves the range of last frame's four
            // nearest blocks) frame after frame, so they are never calm. One restless frame still
            // counts as calm: a light's rim enters a block one frame before its flat middle does.
            // The work runs only in a block where something happened.
            if (kSureChange && (sureNow || heatNear > 0.0f || cutDiff > 0.008f)) {
                const float2 bf = blkPos - floor(blkPos);
                const float heatPrev = (bf.y < 0.5f) ? ((bf.x < 0.5f) ? heat4.x : heat4.y)
                                                     : ((bf.x < 0.5f) ? heat4.z : heat4.w);
                const bool  armed = heatPrev > 0.51f && heatPrev < 0.79f;
                const bool  trust = sureNow && (heatPrev < 0.11f || armed || heatNear > 0.83f);
                const float hT = (heatNear > 0.83f) ? heatNear - 0.03125f : 1.0f;
                const float hC = (heatPrev >= 0.79f) ? (sureNow ? 0.5f : 0.75f)
                               : max(((heatPrev > 0.51f) ? heatPrev : min(heatPrev, 0.28125f)) - 0.03125f, 0.0f);
                const float hR = (cutDiff > 0.008f) ? min(heatPrev + 0.09375f, 0.25f) : 0.0f;
                heat = trust ? hT : max(hC, sureNow ? 0.5f : hR);
            }
            if (cutDiff > 0.24f) {
                atomic_fetch_add_explicit(&frameStats[kStatStride * P.statSlot], 1u, memory_order_relaxed);
            }

            // Claude (55): a block of alpha-tested leaves, grass or hair (dither) had no change test at all,
            // so when it changed without vectors its pixels kept their old colour. It now gets the
            // same-jitter test (the moving test stays off: its four-block range is too noisy for dither).
            const bool ditherBlock = (ditherFrac >= 0.20f);
            if (!ditherBlock || (kDitherChange && avgMvLen < 0.04f)) {
                if (avgMvLen < 0.04f) {
                    // ONLY compare against same-jitter phaseStore once THIS block has actually
                    // stood still for a full jitter cycle (never compare against pre-pan frames!)
                    // ...and only when the caller's jitter really repeats with this period.
                    if (curStill >= P.phases && P.phaseValid != 0u) {
                        proven = 1.0f;   // Claude: compared against its same-jitter frame (see changeFlag.b)
                        float4 oldSig = float4(phaseStore.read(atlasCoord));
                        const float oldW = oldSig.w;   // Claude (71): before any exposure rescale (see kLinePlace)
                        const float oldRaw = oldSig.x; float curAtOld = curSig.x;   // Claude (70): see kNoiseTell
                        if (kHdrInput) {
                            float eOld = max(exposure[2u * P.phaseStatSlot].x, 1e-6f);
                            if (eOld != expScale) curAtOld = -1.0f;   // not across an exposure step
                            // this block's scene-luma change over one jitter cycle feeds the global
                            // lighting estimate (see neon_exposure)
                            // Claude (68): three errors made a picture that does not change read as a
                            // light change, and each one rescaled the whole history a little: a flat sky
                            // came out 0.4 % too bright for seconds. This frame's value is now rounded as
                            // the 8-bit store rounded the old one; the old one is first moved to this
                            // frame's exposure by its brightest channel (see sig_peak; by its luma a blue
                            // sky stored before an exposure step read as a light change for a whole
                            // cycle); and the bin of no change is centred on zero (it was 0 .. 1/32 stop,
                            // so the five bins read leaned to the bright side).
                            const float4 curQ = floor(float4(half4(curSig)) * 255.0f + 0.5f) * (1.0f / 255.0f);
                            // Claude (78, from Neon): the ratio of two tonemapped values is a light ratio
                            // only through the brightest channel (y / (1 - y) with y = the peak gives the
                            // scene peak exactly); by the luma a saturated sky read a false light step.
                            float yc = sig_peak(curQ);
                            float yo = sig_peak((eOld != expScale) ? rescale_sig(oldSig, expScale / eOld) : oldSig);
                            if (yc > 0.004f && yo > 0.004f) {
                                float d = log2((yc * (1.0f - yo)) / (yo * (1.0f - yc)));
                                if (abs(d) < 1.0f) {
                                    uint bin  = min(uint((d + 1.0f) * kLightBinsPerStop + 0.5f), kLightBins - 1u);
                                    uint slot = kStatStride * P.statSlot + 8u + 2u * bin;
                                    atomic_fetch_add_explicit(&frameStats[slot], 1u, memory_order_relaxed);
                                    atomic_fetch_add_explicit(&frameStats[slot + 1u],
                                                              uint((d + 1.0f) * 4096.0f + 0.5f), memory_order_relaxed);
                                }
                            }
                            float lightPhase = exposure[2u * P.statSlot + 1u].y;
                            if (eOld != expScale || lightPhase != 0.0f) {
                                oldSig = rescale_sig(oldSig, (expScale / eOld) * exp2(lightPhase));
                            }
                        }
                        // Claude (70): 8-bit steps between this frame's level and the same-jitter frame's,
                        // both rounded alike; 3 report steps each. Not with a jitter that is only near (the
                        // picture's own detail differs then).
                        if (kNoiseTell && P.phaseOff <= 0.0f && curAtOld >= 0.0f)
                            noiseNow = min(3.0f * abs(floor(curAtOld * 255.0f + 0.5f) - floor(oldRaw * 255.0f + 0.5f)), 15.0f);
                        const float gRms  = sqrt((tgG2[0] + tgG2[1]) * invN);
                        {
                            // Claude (17): same jitter on both sides, so this ratio has no aliasing noise
                            const float yc2 = clamp(curSig.x, 0.004f, 0.99f), yo2 = clamp(oldSig.x, 0.004f, 0.99f);
                            const float rat = kHdrInput ? (yc2 * (1.0f - yo2)) / (yo2 * (1.0f - yc2)) : yc2 / yo2;
                            lightA = saturate(log2(rat) * 0.25f + 0.5f);
                            // Claude (63): with a jitter that is only near, it has: a light step counts only
                            // where it is clearly larger than the block's own spread
                            if (P.phaseOff > 0.0f && abs(yc2 - yo2) < 4.0f * gRms) lightA = 0.5f;
                        }
                        float  dY = abs(curSig.x - oldSig.x);
                        float  dC = length((curSig.yz - oldSig.yz) * 2.0f);
                        // Claude (71): kQuadOff: the compared frame was written with the other block
                        // pattern (see wPos), so the pattern term says nothing this frame
                        float  dQ = kQuadOff ? 0.0f : abs(curSig.w - oldSig.w) * 2.0f;
                        // Claude (71): a line's place. Both frames hit a line that has not moved on the same
                        // pixels, so the place equals the store's rounding (half a step x 6 x 1.15 stays under
                        // the threshold). One pixel of shift is a full change. A place in one of the two frames
                        // only says nothing (the first frame after a stop has no last frame to hold lines).
                        if (kLinePlace && max(curSig.w, oldW) > 0.765f)
                            dQ = (avgMvLen < 1e-3f && P.phaseOff <= 0.0f && min(curSig.w, oldW) > 0.765f) ? abs(curSig.w - oldW) * 6.0f : 0.0f;
                        float  metric = max(dY, max(dC * 1.35f, dQ * 1.15f));
                        // Claude: a camera drifting under the stillness threshold (idle sway while standing
                        // still) has shifted the block by up to a jitter cycle of that drift since the compared
                        // signature; fine aliased detail (vents, grilles, ribbed glass) then read as changed,
                        // lost its history and fizzled. The tolerance widens by what that shift can change
                        // the signature (8x the gradient: aliased detail changes it more), as MTSR v60 does.
                        // It grows from zero (vectors that are only float residue add nothing) and stops at
                        // twice the gradient: a shift of a pixel or more cannot change a block's signature
                        // by more, and past that a real change (a shadow, a light) must still be seen.
                        // Claude (63): a comparison frame whose jitter is only near this one's (a caller whose
                        // jitter never repeats) is the same picture shifted by that distance. That shift is known
                        // exactly, so it gets 4x the gradient, not 8x: with 8x a light that had left a block was
                        // seen late and trailed.
                        const float drift = min(max(avgMvLen, 0.002f * saturate(avgMvLen * 2000.0f)) * float(P.phases), 1.0f);
                        // Claude (55): dither whose pattern does not repeat with the jitter moves the block's
                        // signature by about contrast x sqrt(dither share) / 16 (a share of 64 pixels flipping
                        // between two colours); the tolerance takes three times that, with gRms as contrast.
                        const float ditherTol = ditherBlock ? 0.3f * gRms * sqrt(ditherFrac) : 0.0f;
                        chg = saturate((metric - 0.018f - min(8.0f * drift + 4.0f * P.phaseOff, 2.0f) * gRms - ditherTol) * 18.0f);
                    }
                } else {
                    float2 prevUV = (float2(tgid * 8u) + 4.0f + avgMv) * P.invRenderSize;
                    if (prevUV.x > 0.02f && prevUV.x < 0.98f && prevUV.y > 0.02f && prevUV.y < 0.98f) {
                        float metric = max(excess.x * 0.65f, length(excess.yz * 2.0f) * 1.40f);
                        chg = saturate((metric - 0.045f) * 14.0f);
                        // Claude (68): a block that moves also reports its light change: how far its level
                        // left the range of last frame's four nearest blocks, as a ratio of scene light.
                        // Reconstruct relights the history by it (relight_history), as it does in a still
                        // view; before, the old light was only cut to this frame's local range, and on a
                        // busy surface that range is wide: a shadow that came over a wall in a pan stayed
                        // too bright for six frames or more.
                        // Only in a block that moves by 0.4 of a render pixel or more: a pattern as fine as
                        // the render grid also jumps in level as the samples slide over it, and in a slow
                        // drift its history holds the pattern itself (relit, 2x stripes fell 3.5 dB).
                        if (chg > 0.0f && excess.x > 0.0f && avgMvLen > 0.4f) {
                            const float yo2 = clamp((curSig.x < envMin.x) ? envMin.x : envMax.x, 0.004f, 0.99f);
                            const float yc2 = clamp(curSig.x, 0.004f, 0.99f);
                            const float rat = kHdrInput ? (yc2 * (1.0f - yo2)) / (yo2 * (1.0f - yc2)) : yc2 / yo2;
                            lightA = saturate(log2(rat) * 0.25f + 0.5f);
                        }
                        if (heat > 0.73f || heatNear >= 0.79f) chg = 1.0f;   // Claude (38)
                        // Claude (68): detail that is gone. Where this frame's samples are flat, the
                        // remembered colour range is kept, for a line thinner than the render grid that
                        // the samples did not hit. A surface whose detail has really gone (a screen that
                        // switched off, a panel drawn over a wall, leaves that blew away) reads the same in
                        // one pixel, so its old texture stayed for six frames or more in a sliding view.
                        // The two differ over a block: a missed line holds contrast in three of its eight
                        // rows (two lines that cross: 61 % of it), a texture in all of it. A block where
                        // nine pixels in ten went flat has changed. Only in a calm block: a pattern as
                        // fine as the render grid also goes flat all at once, but at a level that jumps
                        // from frame to frame, and that keeps its block restless (heat).
                        // The block only proposes (a flag of 10/255): reconstruct checks each group of
                        // display pixels against its history before it cuts (see `open` there).
                        if (kFlatChange && heatNear < 0.11f && flatCnt >= 0.9f * totAux.w) chg = max(chg, 10.0f / 255.0f);
                    }
                }
            }
        }

        // Claude (37): the flag is held for four frames after a change ends, in a block that stood still
        // and was compared with its same-jitter frame both now and last frame. A light with no vectors
        // of its own (a missile flare, a laser, a spark) raises the flag only while it is in the block.
        // When it left, the flag fell at once, and the remembered colour range (which keeps detail finer
        // than the render grid) held the light's colour at the rim of where it had been: a chain of
        // rings behind the light, fading over about six frames. While the flag is held the range is this
        // frame's samples only (open in neon_reconstruct), so that colour goes. Not after an object with
        // vectors: its block was not still last frame, so it had no proof.
        if (kLightLeft && proven > 0.5f && float(prevFlag.b) > 0.5f) chg = max(chg, float(prevFlag.r) - 0.25f);
        // Claude (74): a change sets a still block's count back to kCleanBase, the longest span the proof
        // test (count >= phases) can ask for, so the proof is kept. The count stops at kCleanBase + 16: a full
        // count then means 16 frames with no change past a whole store of frames (blockClean in reconstruct).
        if (kYoungLineKeep) {
            if (chg > 0.0f) curStill = min(curStill, kCleanBase);
            curStill = min(curStill, kCleanBase + 16u);
        }
        if (curStill > 0u) phaseStore.write(half4(curSig), atlasWrite);
        if (kTileChange) {   // Claude (36): the tile's next vote memory (see tile_memory)
            const float2 tb = tgVotes[0] + tgVotes[1];
            const uint tileBits = uint(tb.x) | (uint(tb.y) << 16);
            const uint st = tgTileMem[0];
            currTileMem.write(half4(half((tileBits != 0u) ? float(tile_memory(tile_vote(tileBits, st), st)) * (1.0f / 255.0f) : 0.0f)), tgid);
        }
        currBlkSig.write(kSureChange ? half4(half3(curSig.xyz), half(heat)) : half4(curSig), tgid);
        // Claude: .b = 1 where the block stood still for a whole jitter cycle and was compared against
        // its same-jitter frame; with .r near 0 that proves nothing in it changed.
        // Claude (70): a block with no change reports its shading noise in .a instead of a light change
        // (reconstruct reads the light change only where the flag is over 0.05): 128 = none, up to 143.
        // Each frame it loses a quarter (rounded up or down at random, so small values fall too) and
        // gains this frame's steps: it settles at 12x the mean step, steady from frame to frame.
        if (kNoiseTell && chg <= 0.0f) {
            const float prevN = (float(prevFlag.r) <= 0.0f) ? max(round(float(prevFlag.a) * 255.0f) - 128.0f, 0.0f) : 0.0f;
            const float rnd   = fract(sin(dot(float2(tgid), float2(12.9898f, 78.233f)) + float(P.statSlot) * 0.61803f) * 43758.5453f);
            lightA = (128.0f + ((proven > 0.5f) ? clamp(prevN + noiseNow - floor(prevN * 0.25f + rnd), 0.0f, 15.0f) : 0.0f)) * (1.0f / 255.0f);
        }
        const float bOut = (proven > 0.5f) ? (linesNow ? 1.0f : 254.0f / 255.0f) : (linesNow ? 1.0f / 255.0f : 0.0f);   // Claude (78): see linesWas
        changeFlag.write(half4(half(chg), half(float(curStill) * (1.0f / 255.0f)), half(bOut), half(lightA)), tgid);
    }
}

// ---------------------------------------------------------------------------
// Claude: share one history lookup for moving and still pixels.
// The filtered pair feeds clipping. The unfiltered sample and its position
// survive reprojection so a pan doesn't blur the stored colour every frame.
struct HistorySample {
    half3 sharp;
    half3 low;
    half3 nearest;
    half resampleOff;
    float weight;
    float2 storeOffset;
};

// Five bilinear reads cover the 12-tap Kaiser cross. Exact and smooth
// regions only need one sample. Alpha contains metadata, never filter it.
static inline void filter_history(
    texture2d<half, access::sample> tex, float2 prevPx, uint2 texSize,
    float2 invTexSize, bool lowVarUniform, int2 nearest, thread HistorySample& h, bool nearOK, half lobeK)
{
    int2 maxC = int2(texSize) - 1;
    float2 p = clamp(prevPx - 0.5f, float2(0.0f), float2(maxC));
    float2 distToInt = abs(p - round(p));
    if (distToInt.x < 1e-3f && distToInt.y < 1e-3f) {
        const int2 c = int2(round(p));
        h.sharp = all(c == nearest) ? h.nearest : max(tex.read(uint2(c)).rgb, half3(0.0h));
        h.low = h.sharp;
        h.resampleOff = 0.0h;
        return;
    }

    constexpr sampler tmuSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    h.resampleOff = half(saturate(max(distToInt.x, distToInt.y) * 2.0f));
    if (lowVarUniform || (!kSharpSmallSlide && simd_all(h.resampleOff < 0.12h))) {   // Claude (62)
        h.sharp = max(tex.sample(tmuSamp, (p + 0.5f) * invTexSize, level(0)).rgb, half3(0.0h));
        h.low = h.sharp;
        return;
    }

    float2 pFloor = floor(p);
    half2  f      = half2(p - pFloor);

    half4 dx = half4(f.x + 1.0h, f.x, 1.0h - f.x, 2.0h - f.x);
    half4 dy = half4(f.y + 1.0h, f.y, 1.0h - f.y, 2.0h - f.y);
    half4 wx = kaiser_sinc4_h(dx * dx);
    half4 wy = kaiser_sinc4_h(dy * dy);

    half  wx12 = wx.y + wx.z;
    half  wy12 = wy.y + wy.z;
    float offX = float(wx.z / max(wx12, 1e-4h));
    float offY = float(wy.z / max(wy12, 1e-4h));

    float2 tcC = (pFloor + 0.5f + float2(offX, offY)) * invTexSize;
    float2 tcL = (pFloor + 0.5f + float2(-1.0f, offY)) * invTexSize;
    float2 tcR = (pFloor + 0.5f + float2( 2.0f, offY)) * invTexSize;
    float2 tcT = (pFloor + 0.5f + float2(offX, -1.0f)) * invTexSize;
    float2 tcB = (pFloor + 0.5f + float2(offX,  2.0f)) * invTexSize;

    half3 sC = tex.sample(tmuSamp, tcC, level(0)).rgb;
    half3 sL = tex.sample(tmuSamp, tcL, level(0)).rgb;
    half3 sR = tex.sample(tmuSamp, tcR, level(0)).rgb;
    half3 sT = tex.sample(tmuSamp, tcT, level(0)).rgb;
    half3 sB = tex.sample(tmuSamp, tcB, level(0)).rgb;

    h.low = max((sC + sL + sR + sT + sB) * 0.20h, half3(0.0h));

    half wC   = wx12 * wy12;
    half wL   = wx.x * wy12 * lobeK;   // 77
    half wR   = wx.w * wy12 * lobeK;
    half wT   = wx12 * wy.x * lobeK;
    half wB   = wx12 * wy.w * lobeK;
    half wSum = wC + wL + wR + wT + wB;

    half3 res = (sC * wC + sL * wL + sR * wR + sT * wT + sB * wB) / max(wSum, 1e-4h);
    half3 lo  = min(sC, min(min(sL, sR), min(sT, sB)));
    half3 hi  = max(sC, max(max(sL, sR), max(sT, sB)));
    // Claude (56): only on a trusted history (2+ frames, block unchanged); elsewhere today's narrower
    // range. Not tied to the sharpen setting: post-processing must never change the stored history.
    if (kNearestClamp && nearOK && h.weight >= 2.0f) { lo = min(lo, h.nearest); hi = max(hi, h.nearest); }
    h.sharp = clamp(res, max(lo, half3(0.0h)), hi);
}

static inline HistorySample fetch_history(texture2d<half, access::sample> tex,
                                          constant ReconstructParams& P, float2 prevPx,
                                          bool still, bool lowVarUniform, bool nearOK, half lobeK = 1.0h)
{
    const int2 maxC = int2(P.displaySize) - 1;
    const float2 p = clamp(prevPx - 0.5f, float2(0.0f), float2(maxC));
    int2 n = int2(round(p));
    half4 tap = tex.read(uint2(n));
    if (still && history_centered(tap.a)) {
        const half3 rgb = max(tap.rgb, half3(0.0h));
        return {rgb, rgb, rgb, 0.0h, history_weight(tap.a), float2(0.0f)};
    }

    // An offset can move the closest sample across a texel boundary.
    // Check actual distances, retaining the original texel on ties.
    float2 offset = history_offset(tap.a);
    float2 delta = (float2(n) + offset) - p;
    const int2 other = clamp(int2(round(p - offset)), int2(0), maxC);
    if (any(other != n)) {
        const half4 candidate = tex.read(uint2(other));
        const float2 candidateOffset = history_offset(candidate.a);
        const float2 candidateDelta = (float2(other) + candidateOffset) - p;
        if (dot(candidateDelta, candidateDelta) < dot(delta, delta)) {
            n = other;
            tap = candidate;
            offset = candidateOffset;
            delta = candidateDelta;
        }
    }

    HistorySample h;
    h.nearest = max(tap.rgb, half3(0.0h));
    h.weight = history_weight(tap.a);
    h.storeOffset = delta;
    filter_history(tex, prevPx - offset, P.displaySize, P.invDisplaySize, lowVarUniform, n, h, nearOK, lobeK);
    return h;
}

// A 16-wide row makes lane xor 1 and 16 the horizontal and vertical neighbours.
static inline half zoom_weight(float2 mvDisp, uint2 tid) {
    float2 nX  = simd_shuffle_xor(mvDisp, ushort(1));
    float2 nY  = simd_shuffle_xor(mvDisp, ushort(16));
    float2 dX  = (tid.x & 1u) ? (mvDisp - nX) : (nX - mvDisp);
    float2 dY  = (tid.y & 1u) ? (mvDisp - nY) : (nY - mvDisp);
    bool   smoothField = max(abs(dX.x) + abs(dX.y), abs(dY.x) + abs(dY.y)) < 0.9f;
    if (!smoothField) return 1.0h;
    // Claude (audit): a smooth field has a positive determinant (over 0.01: with both sums under 0.9,
    // (1 - |dX.x|)(1 - |dY.y|) > (0.1 + |dX.y|)(0.1 + |dY.x|)), so only the area path needs it.
    if (!kIdeaAxisStretch) {
        const float det = (1.0f + dX.x) * (1.0f + dY.y) - dX.y * dY.x;
        return (det > 0.0f) ? half(min(det, 1.0f)) : 1.0h;
    }

    // An area-preserving warp can still stretch one axis and blur detail.
    const float lx = length(float2(1.0f + dX.x, dX.y));
    const float ly = length(float2(dY.x, 1.0f + dY.y));
    return half(min(lx, 1.0f) * min(ly, 1.0f));
}

// A local mean may jump with jitter. Restrict its gain to the direction
// and magnitude of the lighting change measured over a full jitter cycle.
static inline void relight_history(thread HistorySample& h, thread half& blockChange,
                                    texture2d<half, access::sample> prevMomMean,
                                    constant ReconstructParams& P, float2 pr, float2 mv,
                                    half currentLuma, half blockLight, float expRatio, half proven, half keepK, half spread)
{
    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 prPrev = clamp(pr - P.jitterOffset - float2(P.prevJitterX, P.prevJitterY) + mv * P.mvScaleRender,
                                float2(0.5f), float2(P.renderSize) - 0.5f);
    float yhF = float(prevMomMean.sample(linSamp, prPrev * P.invTexRender, level(0)).x);
    if (kIdeaSqrtMean) yhF *= yhF;   // idea 9: the mean is stored on a square-root scale
    if (expRatio != 1.0f && kHdrInput) yhF *= exposure_rescale(yhF, expRatio);
    const half yh = half(clamp(yhF, 0.004f, 0.99f));
    // Claude (68): in a block that moves the change is seen for one frame only, and the mean read here is
    // half last frame's (keepK of it): this frame's own level is taken back out of the blend.
    const half yc = clamp((currentLuma - keepK * yh) / (1.0h - keepK), 0.004h, 0.99h);
    half  lg      = log2(clamp(kHdrInput ? (yc * (1.0h - yh)) / (yh * (1.0h - yc)) : yc / yh, 0.2h, 5.0h));
    // Claude (37): how far this pixel's own mean moved AGAINST the block's light change, in stops.
    const half opp = (blockLight > 0.0h) ? min(lg, 0.0h) : -max(lg, 0.0h);
    lg            = (blockLight > 0.0h) ? clamp(lg, 0.0h, blockLight) : clamp(lg, blockLight, 0.0h);
    half stepK = smoothstep(0.4h, 0.7h, abs(blockLight));
    // Claude (68): in a block that moves, only where this pixel's own level moved by more than the spread
    // remembered around it. Thin lines that this frame's samples hit after a miss, or miss after a hit
    // (blinds on a thing that moves), also shift the block's level, but each pixel's by less than its
    // spread; relit, their history lost a part of the lines every time.
    if (keepK > 0.0h) stepK *= smoothstep(0.9h, 1.2h, abs(yc - yh) / max(spread, 0.004h));
    const half g     = exp2(lg * stepK);
    auto relit = [&](half3 c) {
        return kHdrInput ? c * (g / (1.0h + (g - 1.0h) * max(c.r, max(c.g, c.b)))) : min(c * g, half3(1.0h));
    };
    h.sharp = relit(h.sharp);
    h.low = relit(h.low);
    h.nearest = relit(h.nearest);
    // Claude (37): the reject is lifted only where the pixel follows the block. The block reads brighter
    // while a small light is in it; a pixel the light has just left got darker (opp under -0.05 stop,
    // none of the lift at -0.25). It is not part of a lighting change: its history holds the light, and
    // with half the reject lifted it kept half of the remembered range, so the light stayed as a ghost.
    // (68) only in a block that stood still and was compared at the same jitter: a block that moves keeps
    // its reject, so the relit history is still cut to this frame's local range.
    blockChange *= 1.0h - proven * kRelightTrust * stepK * (kLightLeft ? saturate(1.25h + 5.0h * opp) : 1.0h);
}

// ---------------------------------------------------------------------------
// Pass 2 (Display Resolution, 16x8 TG):
//   Perceptual HDR history, soft-edged box footprint, 12-tap SRAM Kaiser-4 fresh filter,
//   split-frequency clipping, and 2x2 sub-pixel edge/depth silhouette coverage.
// ---------------------------------------------------------------------------

kernel void neon_reconstruct(
    texture2d<float, access::read>   inputColor    [[texture(0)]],
    texture2d<half,  access::sample> currMotion    [[texture(1)]],
    texture2d<half,  access::sample> currDepth     [[texture(2)]],   // Claude: sample access for the gathers of idea 13
    texture2d<half,  access::sample> momMean       [[texture(3)]], // .xyz = YCoCg mu, .w = validity
    texture2d<half,  access::sample> momBox        [[texture(4)]], // .xyz = sigma*2, .w = stood (how long the near surface has stood at the pixel, in steps of 1/3; for the receded test)
    texture2d<half,  access::sample> edgeDir       [[texture(5)]], // .xy = aniso*(cos2n,sin2n), .z = outline, .w = receded
    texture2d<half,  access::sample> prevHistory   [[texture(6)]], // perceptual HDR rgb + accumA
    texture2d<half,  access::write>  currHistory   [[texture(7)]], // perceptual HDR rgb + accumA
    texture2d<half,  access::write>  outputColor   [[texture(8)]], // linear HDR output
    texture2d<half,  access::sample> changeFlagTex [[texture(9)]],
    texture2d<float, access::read>   inputMotionRaw [[texture(10)]], // Claude: the game's motion texture, undilated
    texture2d<half,  access::sample> prevMomMean   [[texture(11)]], // Claude (17): last frame's local mean (relight)
    constant ReconstructParams&      P             [[buffer(0)]],
    const device uint*               frameStats    [[buffer(1)]],
    const device float4*             exposure      [[buffer(2)]],
    device uint*                     reprojClr     [[buffer(3)]],
    device atomic_uint*              indirectArgs  [[buffer(4), function_constant(kEmitEdgeTiles)]],
    device uint*                     edgeTiles     [[buffer(5), function_constant(kEmitEdgeTiles)]],
    uint2 gid  [[thread_position_in_grid]],
    uint2 tid  [[thread_position_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]])
{
    // Pass 1 has read the rebuilt occlusion; clear it for next frame's neon_scatter.
    if (gid.x < P.renderSize.x && gid.y < P.renderSize.y) reprojClr[gid.y * P.renderSize.x + gid.x] = 0u;

    // 16x8 display TG (128 threads): tgCol[12][20] (1920 B) maximizes M4 wave occupancy while
    // covering ALL scales down to 1.0x Native (19x11)!
    threadgroup half4 tgCol[12][20];
    threadgroup uint  tgEdgeVote[4];   // Claude: one outline vote per 32-wide SIMD group (rows 2k, 2k+1)

    const int2   rMax       = int2(P.renderSize) - 1;
    const float2 rSizeF     = float2(P.renderSize);
    const float4 expo       = kHdrInput ? exposure[2u * P.statSlot] : float4(1.0f, 1.0f, 0.0f, 0.0f);
    const float  expScale   = expo.x;
    const float  expRatio   = expo.y;
    const float2 tgBaseDisp = float2(tgid * uint2(16u, 8u));
    const float2 prA        = clamp((tgBaseDisp + 0.5f) * P.invScale + P.jitterOffset, float2(0.5f), rSizeF - 0.5f);
    const float2 prB        = clamp((tgBaseDisp + float2(15.5f, 7.5f)) * P.invScale + P.jitterOffset, float2(0.5f), rSizeF - 0.5f);
    const int2   oA         = int2(floor(prA - 0.5f));
    const int2   oB         = int2(floor(prB - 0.5f));
    const int2   tO         = oA - 1;
    const uint   tileW      = uint(max(oB.x - oA.x + 4, 1));
    const uint   tileH      = uint(max(oB.y - oA.y + 4, 1));
    const bool   useTile    = (tileW <= 20u && tileH <= 12u);

    if (useTile) {
        const uint flatTid = tid.y * 16u + tid.x;
        const uint tileN   = tileW * tileH;
        // Claude (47): the row without an integer divide (none in the hardware: a long instruction sequence).
        // Exact: i < 240 and tileW <= 20, so (i + 0.5) / tileW is at least 0.025 from a whole number, far
        // beyond the 1e-4 error of the multiply by the rounded reciprocal.
        const float invTileW = 1.0f / float(tileW);
        for (uint i = flatTid; i < tileN; i += 128u) {
            uint ty = uint((float(i) + 0.5f) * invTileW);
            uint tx = i - ty * tileW;
            int2 rc = clamp(tO + int2(int(tx), int(ty)), int2(0), rMax);
            float3 raw = sanitize_nonneg(inputColor.read(uint2(rc)).rgb);
            half3  tm  = kHdrInput ? tonemap_hdr_h(raw * expScale) : half3(clamp(raw, 0.0f, 1.0f));
            half   pz  = currDepth.read(uint2(rc)).r;
            tgCol[ty][tx] = half4(tm, pz);
        }
    }

    // Overlap Pass 0 metadata & prevHistory fetches BEFORE tile barrier (hides memory latency!)
    const bool   inDisp  = (gid.x < P.displaySize.x) && (gid.y < P.displaySize.y);
    const float2 dCenter = float2(gid) + 0.5f;
    const float2 pr      = clamp(dCenter * P.invScale + P.jitterOffset, float2(0.5f), rSizeF - 0.5f);
    const float2 prUV    = pr * P.invTexRender;   // Claude: textures may be larger than the render size
    const int2   rNear   = clamp(int2(floor(pr)), int2(0), rMax);

    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);

    // Issue all 5 render/block-res metadata samples up front so they fly in parallel in the TMU queue
    // before ANY simd_any() scoreboard wait!
    float2 mv      = float2(currMotion.sample(linSamp, prUV, level(0)).rg);
    half4  eDirVal = edgeDir.sample(linSamp, prUV, level(0));
    half4  meanVal = momMean.sample(linSamp, prUV, level(0));
    half4  boxVal  = momBox.sample(linSamp, prUV, level(0));
    // Clamp block UV high end to active block grid (clamp_to_edge already handles the 0 border).
    float2 blkPos      = min(pr * 0.125f, float2((P.renderSize + 7u) >> 3) - 0.5f);
    const half4 blkFlag4 = changeFlagTex.sample(linSamp, blkPos * P.invBlkTex, level(0));
    const half2 blkFlag  = blkFlag4.rb;
    const half  blockLight = (blkFlag4.a - 0.5h) * 4.0h;   // Claude (17): the block's light change over a jitter cycle, in stops
    half   blockChange = blkFlag.x;
    const half blockNoise = kNoiseTell ? max(blkFlag4.a * 255.0h - 128.0h, 0.0h) : 0.0h;   // Claude (70): only read where blockChange is 0
    // Claude (78): .b carries a line mark one 255th off the proof (0 / 1 and 254 / 255, see linesWas).
    const half provenFrac  = saturate((blkFlag.y * 255.0h - 1.0h) * (1.0h / 253.0h));
    const half blockProven = saturate(2.0h * provenFrac - 1.0h);   // Claude: well inside proven-static blocks
    // Claude (74): the block count is full (see curStill in neon_prepare): this block has had no change for
    // 16 frames since it stood still a whole store of frames. Its own count weighs at least a quarter in this
    // blended read, so a block changed in the last 16 frames can never read full. Only below 2.5x
    // and where settled pixels take the samples in their own pixel (boxAll): see boxKept.
    const bool blockClean  = kYoungLineKeep && kSettledBox && P.boxAll != 0u && max(P.scale.x, P.scale.y) < 2.5f &&
                             float(blkFlag4.g) * 255.0f >= float(kCleanBase + 16u) - 0.1f;

    bool nbrApart = false;   // Claude (66): this pixel and a lane neighbour slide apart by a sixteenth of a display pixel or more
    bool thinNear = false;
    bool spikeNear = false;   // 28: a 1-px depth spike (wire, thin bar or dither) under this pixel
    const bool anyMv = simd_any(any(mv != 0.0f));
    if (anyMv || simd_any(eDirVal.z > 0.01h)) {
        if (eDirVal.z > 0.01h) {
            const half2 zf = currDepth.read(uint2(rNear)).rg;
            thinNear  = (zf.y < 0.0h);
            spikeNear = (zf.x < 0.0h);
        }
        if (anyMv || kMotionAtDisplay) {
        float2 mvDx = (mv - simd_shuffle_xor(mv, ushort(1)))  * P.mvScaleRender;
        float2 mvDy = (mv - simd_shuffle_xor(mv, ushort(16))) * P.mvScaleRender;
        float  gradThresh = 0.04f * P.invScale.x * P.invScale.x;
        const float mvNbr2 = max(dot(mvDx, mvDx), dot(mvDy, mvDy));
        nbrApart = mvNbr2 > gradThresh * 0.09765625f;   // (1/16 px)^2 against gradThresh's (1/5 px)^2
        bool   needMvNear = (eDirVal.z > 0.01h) || (mvNbr2 > gradThresh);
        if (simd_any(needMvNear) && needMvNear) {
            bool picked = false;
            if (eDirVal.z > 0.01h && inDisp) {
                // 28: a 1-px wire or bar has no side for a 2x2 fit to find: its own vector, as before
                if (kMotionAtDisplay && (!kDispMvSide || thinNear || spikeNear)) {
                    mv     = sanitize_mv(inputMotionRaw.read(min(gid, P.mvMax)).rg) + P.mvFix;
                    picked = true;
                } else {
                    const float2 qm = pr - 0.5f;
                    const float2 fm = qm - floor(qm);
                    const int2   m0 = clamp(int2(floor(qm)), int2(0), rMax);
                    const int2   m1 = clamp(m0 + 1, int2(0), rMax);
                    const int2   tq[4] = { m0, int2(m1.x, m0.y), int2(m0.x, m1.y), m1 };
                    const float2 pq[4] = { float2(0.0f), float2(1.0f, 0.0f), float2(0.0f, 1.0f), float2(1.0f) };
                    float zq[4];
                    float zHi = 0.0f, zLo = 3.0e38f;
                    bool  spike4 = false;   // 28: a depth spike (signed negative) among the 2x2
                    constexpr sampler zGather(coord::normalized, address::clamp_to_edge, filter::nearest);
                    if (kIdeaStairWalk) {
                        // Claude (idea 13): the 2x2 depths in one gather (was four reads)
                        float4 zs = float4(currDepth.gather(zGather, (float2(m0) + 1.0f) * P.invTexRender, int2(0), component::x).wzxy);
                        // 30 (audit): the border clamp first, so the wire test never sees old depth
                        // past the last render column or row (a texture larger than the picture)
                        if (m1.x == m0.x) zs.yw = zs.xz;
                        if (m1.y == m0.y) zs.zw = zs.xy;
                        spike4 = any(zs < 0.0f);
                        const float4 zc = abs(zs);
                        zq[0] = zc.x; zq[1] = zc.y; zq[2] = zc.z; zq[3] = zc.w;
                    } else {
                        for (int i = 0; i < 4; ++i) {
                            const float zr = float(currDepth.read(uint2(tq[i])).r);
                            spike4 = spike4 || (zr < 0.0f);   // 30: the same wire test as the gather path
                            zq[i] = abs(zr);
                        }
                    }
                    for (int i = 0; i < 4; ++i) {
                        zHi = max(zHi, zq[i]);
                        zLo = min(zLo, zq[i]);
                    }
                    if (zLo < zHi * 0.92f && !(kMotionAtDisplay && spike4)) {   // 28: no fit beside a wire
                        const float zMid = 0.5f * (zLo + zHi);
                        float2 cf = float2(0.0f), cb = float2(0.0f);
                        float  nf = 0.0f, nb = 0.0f;
                        for (int i = 0; i < 4; ++i) {
                            if (zq[i] >= zMid) { cf += pq[i]; nf += 1.0f; } else { cb += pq[i]; nb += 1.0f; }
                        }
                        const float2 dFB  = cf / nf - cb / nb;
                        const float  d2FB = dot(dFB, dFB);
                        // Guard 2x2 diagonal depth saddles (dFB == 0 -> normalize would NaN).
                        if (d2FB > 1e-6f) {
                            float2 n = dFB * rsqrt(d2FB);
                            const float an = saturate(length(float2(eDirVal.xy)));
                            if (an > 0.35f) {
                                const float c2 = clamp(float(eDirVal.x) / an, -1.0f, 1.0f);
                                float2 ne = float2(sqrt(saturate(0.5f + 0.5f * c2)),
                                                   (eDirVal.y < 0.0h ? -1.0f : 1.0f) * sqrt(saturate(0.5f - 0.5f * c2)));
                                if (dot(ne, n) < 0.0f) ne = -ne;
                                // Theorem: for all 12 non-saddle 2x2 binary partitions, dot(ne, n) > 0.75
                                // (> 1/sqrt(2)) guarantees strict separation sF > sB without flipping sides.
                                if (dot(ne, n) > 0.75f) n = ne;
                            }
                            float sF = 3.0e38f, sB = -3.0e38f;
                            for (int i = 0; i < 4; ++i) {
                                const float sp = dot(pq[i], n);
                                if (zq[i] >= zMid) sF = min(sF, sp); else sB = max(sB, sp);
                            }
                            bool onNear = dot(fm, n) >= 0.5f * (sF + sB);
                            // Claude (idea 13): where along its stair is this cell? The rule above puts the
                            // outline through the middle of the cell, at the edge's tilt. A shallow outline
                            // is a stair on the render grid: it stays on one row for some texels, then steps.
                            // Beside the step the true outline is near one row, in the middle of the run it
                            // is halfway. With the line always in the middle, the side choice (and so the
                            // history each display pixel takes) kept the render grid's stair. Two texels are
                            // read each way along the run (two gathers; with the one above, three fetches
                            // where there were four). A step found on one or both sides places the line;
                            // none within two texels leaves the rule above.
                            const bool n0 = zq[0] >= zMid, n1 = zq[1] >= zMid, n2 = zq[2] >= zMid, n3 = zq[3] >= zMid;
                            const bool rowSplit = (n0 == n1) && (n2 == n3) && (n0 != n2);   // run along x
                            const bool colSplit = (n0 == n2) && (n1 == n3) && (n0 != n1);   // run along y
                            if (kIdeaStairWalk && (rowSplit || colSplit) && all(m1 == m0 + 1)) {
                                const int2 dA  = rowSplit ? int2(2, 0) : int2(0, 2);
                                const bool lOK = rowSplit ? (m0.x >= 2) : (m0.y >= 2);
                                const bool rOK = rowSplit ? (m0.x + 3 <= rMax.x) : (m0.y + 3 <= rMax.y);
                                // a column of the run: 0 = as this cell, +1 = both near, -1 = both far, 2 = neither
                                auto colType = [&](float2 zz) -> int {
                                    const bool a = zz.x >= zMid, b = zz.y >= zMid;
                                    return (a == n0 && b != n0) ? 0 : ((a && b) ? 1 : ((!a && !b) ? -1 : 2));
                                };
                                int   tL = 0, tR = 0;        // the step found on each side (0 = none)
                                float xL = 0.0f, xR = 0.0f;  // where the outline crosses a row there (cell columns are 0 and 1)
                                if (lOK) {
                                    const float4 g = abs(float4(currDepth.gather(zGather, (float2(m0 - dA) + 1.0f) * P.invTexRender, int2(0), component::x).wzxy));
                                    const int t1 = colType(rowSplit ? g.yw : g.zw);
                                    const int t2 = (t1 == 0) ? colType(rowSplit ? g.xz : g.xy) : 2;
                                    if (abs(t1) == 1)      { tL = t1; xL = -0.5f; }
                                    else if (abs(t2) == 1) { tL = t2; xL = -1.5f; }
                                }
                                if (rOK) {
                                    const float4 g = abs(float4(currDepth.gather(zGather, (float2(m0 + dA) + 1.0f) * P.invTexRender, int2(0), component::x).wzxy));
                                    const int t1 = colType(rowSplit ? g.xz : g.xy);
                                    const int t2 = (t1 == 0) ? colType(rowSplit ? g.yw : g.zw) : 2;
                                    if (abs(t1) == 1)      { tR = t1; xR = 1.5f; }
                                    else if (abs(t2) == 1) { tR = t2; xR = 2.5f; }
                                }
                                // The near side's share of the cell across the run: 1 where a column turns all
                                // near, 0 where it turns all far, straight between. One step only: the other is
                                // taken as just past the two texels looked at.
                                const float u  = rowSplit ? fm.x : fm.y;
                                float       ln = -1.0f;
                                if (tL * tR == -1)   ln = (tL == 1) ? (xR - u) / (xR - xL) : (u - xL) / (xR - xL);
                                else if (tR == 0 && tL != 0) ln = (tL == 1) ? (3.5f - u) / (3.5f - xL) : (u - xL) / (3.5f - xL);
                                else if (tL == 0 && tR != 0) ln = (tR == 1) ? (u + 2.5f) / (xR + 2.5f) : (xR - u) / (xR + 2.5f);
                                if (ln >= 0.0f) {
                                    const float vAcross = rowSplit ? fm.y : fm.x;
                                    onNear = (n0 ? vAcross : 1.0f - vAcross) < ln;
                                }
                            }
                            const float4 bw = float4((1.0f - fm.x) * (1.0f - fm.y), fm.x * (1.0f - fm.y),
                                                     (1.0f - fm.x) * fm.y,          fm.x * fm.y);
                            int   best = 0;
                            float bwBest = -1.0f;
                            for (int i = 0; i < 4; ++i) {
                                if ((zq[i] >= zMid) == onNear && bw[i] > bwBest) { best = i; bwBest = bw[i]; }
                            }
                            if (kMotionAtDisplay) {   // 28: that texel's vector, from the display-size texture
                                const float2 dq  = (float2(tq[best]) + 0.5f) * P.scale;   // as prepare's mv_texel
                                const float2 vS  = sanitize_mv(inputMotionRaw.read(min(uint2(dq), P.mvMax)).rg) + P.mvFix;
                                const float2 vL  = sanitize_mv(inputMotionRaw.read(min(gid, P.mvMax)).rg) + P.mvFix;
                                const float2 dLS = (vL - vS) * P.mvScaleRender;
                                mv = (dot(dLS, dLS) < 0.0625f) ? vL : vS;
                            } else {
                                mv = sanitize_mv(inputMotionRaw.read(min(uint2(tq[best]), P.mvMax)).rg) + P.mvFix;
                            }
                            picked = true;
                        }
                    }
                    if (kMotionAtDisplay && !picked) {   // 28: no outline in the 2x2 depths
                        mv     = sanitize_mv(inputMotionRaw.read(min(gid, P.mvMax)).rg) + P.mvFix;
                        picked = true;
                    }
                }
            }
            if (!picked) {
                float2 mvN = float2(currMotion.read(uint2(rNear)).rg);
                float2 dm  = (mv - mvN) * P.mvScaleRender;
                float  d2  = dot(dm, dm);
                if (d2 > 0.25f) {
                    mv = mix(mv, mvN, smoothstep(0.5f, 1.0f, sqrt(d2)));
                }
            }
        }
        }
    }

    half3 mu       = half3(kIdeaSqrtMean ? meanVal.x * meanVal.x : meanVal.x,   // Claude: idea 9, see pack_mean
                           (meanVal.y - half(kMeanBias)) * 2.0h, (meanVal.z - half(kMeanBias)) * 2.0h);
    half  validity = meanVal.w;
    if (validity < 0.99h) {
        half vNear = momMean.read(uint2(rNear)).w;
        half seam  = saturate(abs(validity - vNear) * 3.0h);
        // Claude (78, from Neon): a display pixel whose own render pixel keeps no history (reactive or
        // revealed) keeps none either; the blend left 5-8 % on the rim of sparks and flashes.
        validity   = (vNear < 0.02h) ? 0.0h : mix(validity, vNear, seam);
    }

    half3 sigma  = boxVal.xyz * 0.5h;
    half  sigMax = max(sigma.x, max(sigma.y, sigma.z));
    half  aniso  = saturate(length(eDirVal.xy));
    half  cosT   = 1.0h;
    half  sinT   = 0.0h;
    if (aniso > 1e-3h) {
        half c2 = clamp(eDirVal.x / aniso, -1.0h, 1.0h);
        half nx = sqrt(saturate(0.5h + 0.5h * c2));
        half ny = ((eDirVal.y < 0.0h) ? -1.0h : 1.0h) * sqrt(saturate(0.5h - 0.5h * c2));
        cosT = -ny;
        sinT =  nx;
    }
    half outline = saturate(eDirVal.z);
    half receded = saturate(eDirVal.w);
    const bool lineFlag = kStillLineHold && eDirVal.w < -0.05h;   // Claude (60): a held thin line under this pixel

    const bool autoSceneCut   = (P.reset == 0u) && (frameStats[kStatStride * P.statSlot] > P.sceneCutThreshold);
    const bool effectiveReset = (P.reset != 0u) || autoSceneCut;
    const half disoccEdge     = 1.0h - validity;

    // Claude: still groups skip the motion Jacobian and bounds test. They may still
    // need filtering on the first frame after motion (stored subpixel offset).
    const bool stable = disoccEdge < 1e-3h && blockChange < 1e-3h;
    const bool groupStill = !anyMv && (!kMotionAtDisplay || !simd_any(outline > 0.01h))
                         && simd_all(stable);
    float2 prevPx = dCenter;
    float mvLen = 0.0f;
    half magK = 1.0h;
    bool hasHist = !effectiveReset && inDisp;
    bool lowVarUniform = false;
    if (!groupStill) {
        const float2 mvDisp = mv * P.mvScale;
        mvLen = length(mvDisp);
        if (simd_any(mvLen > 1e-3f)) magK = zoom_weight(mvDisp, tid);
        prevPx += mvDisp;
        const float2 uv = prevPx * P.invDisplaySize;
        hasHist = hasHist && all(uv >= 0.0f) && all(uv <= 1.0f) && validity > 1e-3h;
        lowVarUniform = simd_all(sigMax < 0.005h && disoccEdge < 0.05h);
    }

    const half moveT = half(saturate(mvLen * 0.45f));
    const bool still = mvLen < 1e-3f && stable;
    HistorySample history = {};
    // Claude (77): a moving pixel off a marked thin line above 1.4x fetches its history with lighter side
    // lobes. With the full Kaiser lobes the fetch alone answers about 1.16x at a quarter cycle per pixel;
    // with the 6 % detail boost and a 2-frame cap the loop held it at 1.84x, and any longer memory let it
    // build further (that is why caps of 4 and 8 gave more grain). At x0.7 the fetch answers under 1.
    // Not on an outline, a depth spike or a held wire under the pixel, nor on a clear straight edge (the
    // render-res tensor): those keep the full fetch, as they keep the boosts and the cap below.
    const bool panTexFetch = kPanPassive && mvLen >= 1e-3f && !lineFlag && !spikeNear && !thinNear &&
                             outline <= 0.05h && aniso < 0.75h && max(P.scale.x, P.scale.y) > 1.4f;
    if (hasHist) {
        history = fetch_history(prevHistory, P, still ? dCenter : prevPx, still, lowVarUniform,
                                blockChange < 0.01h, panTexFetch ? kPanLobeH : 1.0h);
        if (kHdrInput && expRatio != 1.0f) {
            auto rescale = [&](half3 c) { return tonemap_hdr_h(inv_tonemap_hdr(float3(c)) * expRatio); };
            history.sharp = rescale(history.sharp);
            history.low = rescale(history.low);
            history.nearest = rescale(history.nearest);
        }
        if (kRelightTrust > 0.0h && blockChange > 0.05h && abs(blockLight) > 0.4h && abs(P.prevJitterX) < 64.0f) {
            relight_history(history, blockChange, prevMomMean, P, pr, mv, mu.x, blockLight, expRatio, blockProven,
                            (provenFrac > 0.0h) ? 0.0h : 0.5h * validity, sigma.x);
        }
    }
    const half resampleOff = history.resampleOff;

    if (kEmitEdgeTiles) {
        // Claude: the outline flag only needs edgeDir, read above, so each SIMD group votes here and the
        // tile barrier below publishes the votes. It replaced a shared atomic and a second barrier for all
        // 128 threads at the end of the pass. The 16x8 group is four 32-wide SIMD groups (the shuffles
        // above rely on that width too).
        const bool hit = simd_any(inDisp && eDirVal.z > 0.01h);
        if (((tid.y * 16u + tid.x) & 31u) == 0u) tgEdgeVote[tid.y >> 1] = uint(hit);
    }
    if (useTile || kEmitEdgeTiles) threadgroup_barrier(mem_flags::mem_threadgroup);

    bool cutVote = false;   // 29: this pixel's history was just cut, on a clear edge (see the tile list below)
    if (inDisp) {
    const float2 q  = pr - 0.5f;
    const float2 qb = floor(q);
    const float2 qf = q - qb;
    const int2   i0 = int2(qb);

    half4 s00, s10, s01, s11;
    uint  txBase = 0u, tyBase = 0u;
    if (useTile) {
        txBase = uint(i0.x - tO.x);
        tyBase = uint(i0.y - tO.y);
        s00 = tgCol[tyBase][txBase];
        s10 = tgCol[tyBase][txBase + 1u];
        s01 = tgCol[tyBase + 1u][txBase];
        s11 = tgCol[tyBase + 1u][txBase + 1u];
    } else {
        auto fetchTap = [&](int ox, int oy) -> half4 {
            int2 cc = clamp(i0 + int2(ox, oy), int2(0), rMax);
            float3 raw = sanitize_nonneg(inputColor.read(uint2(cc)).rgb);
            half3  tm  = kHdrInput ? tonemap_hdr_h(raw * expScale) : half3(clamp(raw, 0.0f, 1.0f));
            return half4(tm, currDepth.read(uint2(cc)).r);
        };
        s00 = fetchTap(0, 0);
        s10 = fetchTap(1, 0);
        s01 = fetchTap(0, 1);
        s11 = fetchTap(1, 1);
    }

    half3 f00 = s00.rgb;
    half3 f10 = s10.rgb;
    half3 f01 = s01.rgb;
    half3 f11 = s11.rgb;

    half  pzNear   = (qf.y < 0.5f) ? ((qf.x < 0.5f) ? s00.a : s10.a)
                                   : ((qf.x < 0.5f) ? s01.a : s11.a);
    float curZ     = abs(float(pzNear));
    // Flagged spike: currDepth.r < 0 = wire or 2-D dither; thinNear (currDepth.g < 0) = 1-px thin wire.
    const bool isSpike    = (pzNear < 0.0h);
    const bool isThinLine = isSpike && thinNear;
    bool  isDither = isSpike && !isThinLine;
    if (isSpike) {
        // Claude (55): dither pixels now take the block's change flag (see neon_prepare); thin lines
        // still do not, so a wire's own hits and misses never reset it.
        // Claude (71): except in a block compared with its same-jitter frame (blockProven): there a
        // wire that stands still has the same hits and misses in both frames and raises no flag, and
        // a flag means the block's content did change. A bar that slid with no vectors kept its long
        // history on the pixels it now covers, and never showed.
        if ((!kDitherChange || !isDither) && blockProven <= 0.5h) blockChange = 0.0h;
        receded     = 0.0h;
    }

    half  reject    = max(disoccEdge, blockChange);
    const float prevAccum = history.weight;

    half3 y00 = rgb_to_ycocg_h(f00);
    half3 y10 = rgb_to_ycocg_h(f10);
    half3 y01 = rgb_to_ycocg_h(f01);
    half3 y11 = rgb_to_ycocg_h(f11);
    half3 sLo = min(min(y00, y10), min(y01, y11));
    half3 sHi = max(max(y00, y10), max(y01, y11));

    // 1) Sub-pixel straight-edge, thin-wire profile, & depth-silhouette coverage (native FP16)
    half  edgeCovW  = 0.0h;
    half3 curEdge   = half3(0.0h);
    half  zSideConf = 0.0h;
    half3 zSideLo   = sLo;
    half3 zSideHi   = sHi;
    half  freshK    = hasHist ? half(saturate(1.0f - prevAccum * 0.25f)) : 1.0h;
    bool  needEdge  = (!isDither) && (outline > 0.05h || ((freshK > 0.30h || reject > 0.15h) && aniso > 0.35h));
    if (needEdge) {
        half  colGate = max(outline, max(freshK, reject));
        half2 qfh     = half2(qf);
        if (aniso > 0.35h) {
            half4 v4  = half4(y00.x, y10.x, y01.x, y11.x);
            half  yHi = max(max(v4.x, v4.y), max(v4.z, v4.w));
            if (yHi - min(min(v4.x, v4.y), min(v4.z, v4.w)) <= 0.08h * (yHi + 0.02h)) {
                half4 co4 = half4(y00.y, y10.y, y01.y, y11.y);
                half4 cg4 = half4(y00.z, y10.z, y01.z, y11.z);
                half  rCo = max(max(co4.x, co4.y), max(co4.z, co4.w)) - min(min(co4.x, co4.y), min(co4.z, co4.w));
                half  rCg = max(max(cg4.x, cg4.y), max(cg4.z, cg4.w)) - min(min(cg4.x, cg4.y), min(cg4.z, cg4.w));
                v4 = (rCo > rCg) ? co4 : cg4;
            }
            half lo  = min(min(v4.x, v4.y), min(v4.z, v4.w));
            half hi  = max(max(v4.x, v4.y), max(v4.z, v4.w));
            half rng = hi - lo;
            half rel = rng / (yHi + 0.02h);
            if (rel > 0.08h) {
                half4 p    = (v4 - lo) / rng;
                half  tone = saturate(1.0h - 3.0h * dot(min(p, 1.0h - p), half4(0.25h)));
                half  eStr = tone * smoothstep(0.35h, 0.75h, aniso) * smoothstep(0.08h, 0.20h, rel) * colGate;
                if (eStr > 0.05h) {
                    half gx = mix(v4.y - v4.x, v4.w - v4.z, qfh.y);
                    half gy = mix(v4.z - v4.x, v4.w - v4.y, qfh.x);
                    half g  = length(half2(gx, gy));
                    half saddle = abs((v4.x + v4.w) - (v4.y + v4.z));
                    if (g > 1e-4h && saddle <= 1.2h * rng) {
                        half2 nrm = half2(gx, gy) / g;
                        half  lc  = mix(mix(v4.x, v4.y, qfh.x), mix(v4.z, v4.w, qfh.x), qfh.y);
                        half  wn  = abs(nrm.x) * half(P.invScale.x) + abs(nrm.y) * half(P.invScale.y);
                        half  cov = saturate(0.5h + (lc - 0.5h * (lo + hi)) / max(g * wn, 1e-4h));
                        half4 sh  = step(0.5h, p);
                        half  nh  = clamp(sh.x + sh.y + sh.z + sh.w, 1.0h, 3.0h);
                        half3 cHi = (f00 * sh.x + f10 * sh.y + f01 * sh.z + f11 * sh.w) / nh;
                        half3 cLo = (f00 * (1.0h - sh.x) + f10 * (1.0h - sh.y) +
                                     f01 * (1.0h - sh.z) + f11 * (1.0h - sh.w)) / (4.0h - nh);
                        curEdge  = mix(cLo, cHi, cov);
                        edgeCovW = eStr;
                    } else if (saddle > 0.8h * rng && aniso > 0.50h) {
                        // 2nd-order diagonal ridge recovery for 1-px thin diagonal wires / fences
                        // where 1st-order gradients cancel at the 2x2 saddle center!
                        bool  mainDiag = ((v4.x + v4.w) > (v4.y + v4.z));
                        half3 cDiagA   = 0.5h * (f00 + f11);
                        half3 cDiagB   = 0.5h * (f10 + f01);
                        half  distDiag = mainDiag ? abs(qfh.x - qfh.y) : abs(qfh.x + qfh.y - 1.0h);
                        half  ridgeCov = saturate(1.0h - distDiag * half(min(P.scale.x, 3.0f)) * 0.75h);
                        curEdge  = mainDiag ? mix(cDiagB, cDiagA, ridgeCov) : mix(cDiagA, cDiagB, ridgeCov);
                        edgeCovW = eStr * 0.85h;
                    }
                }
            }
        }

        if (outline > 0.05h && ((s00.a >= 0.0h && s10.a >= 0.0h && s01.a >= 0.0h && s11.a >= 0.0h) || isThinLine)) {   // Claude: a line seen now (as before idea 4)
            float4 z4  = abs(float4(float(s00.a), float(s10.a), float(s01.a), float(s11.a)));
            float  zLo = min(min(z4.x, z4.y), min(z4.z, z4.w));
            float  zHi = max(max(z4.x, z4.y), max(z4.z, z4.w));
            float  rel = (zHi - zLo) / max(zHi, kWEps);
            if (rel > 0.08f) {
                half  zConf = half(smoothstep(0.08f, 0.18f, rel)) * outline;
                half4 p     = half4((z4 - zLo) / (zHi - zLo));
                half4 sh    = step(0.5h, p);
                half  nNear = sh.x + sh.y + sh.z + sh.w;
                half  gx    = mix(p.y - p.x, p.w - p.z, qfh.y);
                half  gy    = mix(p.z - p.x, p.w - p.y, qfh.x);
                half  g     = length(half2(gx, gy));
                // Arbitrary-angle 1-D wire cross-section profile for thin 1-px wires/bars (also works
                // on 45-deg depth saddles where the 2x2 step gradient g vanishes).
                // Claude: only for a wire nearer than its surroundings. isThinLine says this pixel's nearest
                // texel is the wire; if that texel is on the far side, the "wire" is a gap (a crack, sky
                // between two objects) and the near texels are its surroundings: the step fit handles it.
                const half shOwn = (qfh.y < 0.5h) ? ((qfh.x < 0.5h) ? sh.x : sh.y) : ((qfh.x < 0.5h) ? sh.z : sh.w);
                const bool useWireProfile = isThinLine && (shOwn > 0.5h) && (aniso > 0.45h) && (nNear >= 0.5h) && (nNear <= 2.5h);
                if (useWireProfile || g > 1e-4h) {
                    half cov;
                    if (useWireProfile) {
                        half2 nWire    = half2(sinT, -cosT);
                        half  wireProj = (sh.y * nWire.x + sh.z * nWire.y + sh.w * (nWire.x + nWire.y)) / nNear;
                        half  distR    = abs(dot(qfh, nWire) - wireProj);
                        half  distD    = distR * (abs(nWire.x) * half(P.scale.x) + abs(nWire.y) * half(P.scale.y));
                        half  halfW    = half(max(0.55f, 0.42f * min(P.scale.x, 2.5f)));
                        cov            = saturate(1.0h - max(distD - halfW * 0.35h, 0.0h) / max(halfW, 0.5h));
                    } else {
                        half2 nrm = half2(gx, gy) / g;
                        half  lc  = mix(mix(p.x, p.y, qfh.x), mix(p.z, p.w, qfh.x), qfh.y);
                        half  wn  = abs(nrm.x) * half(P.invScale.x) + abs(nrm.y) * half(P.invScale.y);
                        cov       = saturate(0.5h + (lc - 0.5h) / max(g * wn, 1e-4h));
                    }
                    // Claude: each side's colour weighted by nearness to this pixel (bilinear), not a flat
                    // average, so texture on either side stays sharp up to the silhouette.
                    half4 bwq   = half4((1.0h - qfh.x) * (1.0h - qfh.y), qfh.x * (1.0h - qfh.y),
                                        (1.0h - qfh.x) * qfh.y,           qfh.x * qfh.y) + 0.05h;
                    half4 wN    = sh * bwq;
                    half4 wF    = (1.0h - sh) * bwq;
                    half3 cNear = (f00 * wN.x + f10 * wN.y + f01 * wN.z + f11 * wN.w) / max(wN.x + wN.y + wN.z + wN.w, 1e-3h);
                    half3 cFar  = (f00 * wF.x + f10 * wF.y + f01 * wF.z + f11 * wF.w) / max(wF.x + wF.y + wF.z + wF.w, 1e-3h);
                    half3 zEdge = mix(cFar, cNear, cov);
                    curEdge  = (edgeCovW + zConf > 1e-4h) ? (curEdge * edgeCovW + zEdge * zConf) / (edgeCovW + zConf) : zEdge;
                    edgeCovW = max(edgeCovW, zConf);

                    // Depth-partitioned YCoCg bounds for moving-silhouette history clipping (#5).
                    half3 nLo = half3( 65504.0h), nHi = half3(-65504.0h);
                    half3 fLo = half3( 65504.0h), fHi = half3(-65504.0h);
                    if (sh.x > 0.5h) { nLo = min(nLo, y00); nHi = max(nHi, y00); } else { fLo = min(fLo, y00); fHi = max(fHi, y00); }
                    if (sh.y > 0.5h) { nLo = min(nLo, y10); nHi = max(nHi, y10); } else { fLo = min(fLo, y10); fHi = max(fHi, y10); }
                    if (sh.z > 0.5h) { nLo = min(nLo, y01); nHi = max(nHi, y01); } else { fLo = min(fLo, y01); fHi = max(fHi, y01); }
                    if (sh.w > 0.5h) { nLo = min(nLo, y11); nHi = max(nHi, y11); } else { fLo = min(fLo, y11); fHi = max(fHi, y11); }
                    half3 yzEdge = rgb_to_ycocg_h(zEdge);
                    zSideLo   = min(mix(fLo, nLo, cov), yzEdge);
                    zSideHi   = max(mix(fHi, nHi, cov), yzEdge);
                    zSideConf = zConf;
                }
            }
        }
    }

    // Claude (77): the pixels the passive loop is for: the lighter fetch above, off any edge or bar this
    // frame's samples show (the edge fit, a depth spike, dither). Edges keep the full fetch, boosts and cap.
    const bool panPassive = panTexFetch && !isSpike && !isDither && edgeCovW <= 0.05h;

    // Missed thin-feature detector
    half3 curSpan = sHi - sLo;
    half  spanMax = max(curSpan.x, max(curSpan.y, curSpan.z));
    half  notSky  = (curZ > P.skyW) ? 1.0h : 0.0h;
    // Claude (51b): a sky pixel marked as a remembered thin line keeps the hold (thinNear is read only
    // at outlines; elsewhere one read of the mark, only on sky pixels whose remembered range holds detail:
    // flat sky has none, and there the hold would change nothing)
    if (kSkyLineHold && notSky == 0.0h && sigMax * 2.5h > 0.012h) {
        const bool mark = (eDirVal.z > 0.01h) ? thinNear : (currDepth.read(uint2(rNear)).g < 0.0h);
        if (mark) notSky = 1.0h;
    }
    // Claude (70): a light that enters a block without vectors (a flare, a beam, a muzzle flash) moves
    // the block's level by its share of the block, so the flag is small at first (0.2 for a tenth of
    // it), and the range stayed four fifths open: the pixels under the light kept the dark history
    // (at 3x a 32 px light came out at x0.86 of its brightness for two frames), and where it had left
    // they kept the light (a trail). The block cannot say which of its pixels changed; each pixel can:
    // its own local level, against last frame's at the same place, moves by stops under such a light and
    // hardly at all on a surface that only the jitter moved. In a block compared at the same jitter,
    // a pixel whose level stepped closes the range in full from a flag of 1/8; the others keep theirs,
    // so the detail around the light stays.
    half  open    = (1.0h - receded) * validity * (1.0h - blockChange);
    if (kOwnStep && blockProven > 0.0h && blockChange > 0.12h && mvLen < 1e-3f && hasHist && abs(P.prevJitterX) < 64.0f) {
        const float2 prPrev = clamp(pr - P.jitterOffset - float2(P.prevJitterX, P.prevJitterY), float2(0.5f), float2(P.renderSize) - 0.5f);
        float yhF = float(prevMomMean.sample(linSamp, prPrev * P.invTexRender, level(0)).x);
        if (kIdeaSqrtMean) yhF *= yhF;
        if (expRatio != 1.0f && kHdrInput) yhF *= exposure_rescale(yhF, expRatio);
        const half yh = half(clamp(yhF, 0.004f, 0.99f)), yc = clamp(mu.x, 0.004h, 0.99h);
        const half ownStep = blockProven * smoothstep(0.12h, 0.40h, abs(log2(clamp(kHdrInput ? (yc * (1.0h - yh)) / (yh * (1.0h - yc)) : yc / yh, 0.0625h, 16.0h))));
        open = (1.0h - receded) * validity * (1.0h - max(blockChange, ownStep * saturate((blockChange - 0.12h) * 8.0h)));
    }
    // Claude (68): detail that is gone (kFlatChange, see neon_prepare). The block's flag is a proposal,
    // and it arrives blended in the blocks around it (the block at the rim of a panel is only partly
    // covered, so it does not pass the block rule itself). A pixel whose own samples are flat against a
    // remembered contrast, in a sliding view, asks its group of display pixels: where the history of
    // two in three of them is off this frame's flat level (by a quarter of the remembered spread or more),
    // the old detail was a texture and is gone, and the remembered range is dropped. A pattern as fine
    // as the render grid (stripes, a grille, blinds) leaves half of the history or more at the flat level,
    // and a missed line most of it: those keep their range. So do lines that run along the group's two
    // rows (blinds): their history is off the flat level by the same amount from one pixel to the next,
    // where a texture's changes (a third of the pixels or more must differ from their neighbour by half
    // the remembered spread).
    // Claude (85): the neighbour's value is read outside the per-pixel test: a lane that skipped it gave an
    // undefined value. A neighbour that does not take part (or lies past the display edge) casts no
    // "differs" vote.
    if (kFlatChange) {
    const bool flatQ = blockChange > 0.012h && hasHist && mvLen > 0.25f && !isSpike &&
                       spanMax * 3.375h < max(sigMax * 2.5h, 0.012h);
    half dev = 0.0h;
    if (flatQ) {
        const half hY = dot(history.sharp, half3(0.25h, 0.5h, 0.25h));
        dev = hY - clamp(hY, sLo.x, sHi.x);
    }
    const half devN = simd_shuffle_xor(dev, ushort(1));   // the pixel beside this one in its row
    const bool nQ   = simd_shuffle_xor(ushort(flatQ ? 1u : 0u), ushort(1)) != 0u && (gid.x ^ 1u) < P.displaySize.x;
    if (flatQ) {
        const half padG = 2.0h * (0.0012h + 0.0022h * sqrt(max(mu.x, 0.0h)));
        const float3 vote = simd_sum(float3(1.0f, (abs(dev) > max(padG, 0.25h * sigMax)) ? 1.0f : 0.0f,
                                            (nQ && abs(dev - devN) > max(padG, 0.35h * sigMax)) ? 1.0f : 0.0f));
        if (vote.x >= 8.0f && vote.y >= 0.65f * vote.x && vote.z >= 0.30f * vote.x) open = 0.0h;
    }
    }
    // Low contrast in the current four taps can hide fine detail seen
    // on other jitter phases. Keep it only while the surface stays valid.
    const half missed = saturate(1.0h - 1.35h * spanMax / max(sigMax * 2.5h, 0.012h)) * open * notSky;
    half staticK = (mvLen < 1e-3f) ? blockProven * (1.0h - saturate(resampleOff * 25.0h)) * half(saturate(prevAccum * 0.08f)) : 0.0h;

    // 2) Split-frequency perceptual history clipping + MTF recovery + hue-preserving ray-clip
    half  atRestPre  = hasHist ? ((1.0h - saturate(resampleOff * 25.0h)) * validity * (1.0h - blockChange)) : 0.0h;
    half3 clippedTm  = half3(0.0h);
    float effAccum   = 0.0f;
    bool  wasClipped = false;
    if (hasHist) {
        half3 histTm    = history.sharp;
        half3 histLowTm = history.low;

        half3 hySharp0 = rgb_to_ycocg_h(histTm);
        const bool sharpTested = (mvLen < 1e-3f && reject < 1e-3h);   // Claude: m below already tests the sharp history
        half3 hyLow    = sharpTested ? hySharp0 : rgb_to_ycocg_h(histLowTm);
        half3 hDet     = hySharp0 - hyLow;

        // Gentle history-only MTF recovery: scaled down at 3x to prevent aliasing boost while
        // counteracting 5-tap Kaiser-4 sub-pixel attenuation during pans.
        // Claude (24): above 2x the boost is no longer cut (it was 2/upscale, 0.67 at 3x): each re-fetch of a
        // moving history softens it, and at 3x a frame adds a sample for only 1 of 9 pixels.
        half  mtfScale = kPanAbove2x ? 1.0h : half(saturate(2.0f / max(P.scale.x, 1.0f)));
        half  mtfGain  = (resampleOff > 0.05h && !isDither && !panPassive) ? (0.06h * mtfScale * resampleOff * (1.0h - max(reject, receded))) : 0.0h;
        // Claude (73): at Native without the sharpen pass, a marked thin line that runs along the pixel grid
        // (its direction seen this frame) gets six times that recovery. Each frame's re-fetch in a slow drift
        // spread its darkness past the pixel beside it: kept x0.95 (MetalFX x1.02), now x1.00. Only where
        // the line's direction is seen: on frames without it a 45-degree line passed too and came out too
        // strong. With sharpening on, the sharpen pass already gives a drifting line its contrast back.
        if (kWriteOutput && kNativeLineMtf && lineFlag && max(P.scale.x, P.scale.y) < 1.25f &&
            aniso > 0.05h && abs(eDirVal.y) < 0.12h * aniso) mtfGain *= 6.0h;
        half3 hySharp  = hySharp0 + hDet * mtfGain;

        // Perceptual sqrt(Y) variance floor: tighter in dark shadows, gentler in brights.
        half  pFloor = 0.0012h + 0.0022h * sqrt(max(mu.x, 0.0h));
        half  gamma  = mix(1.30h, 0.85h, reject);
        // Claude: the mean is stored in 8 bits (luma +-0.002, chroma +-0.004). On a flat dark or coloured
        // surface the box was narrower than that error, so it could miss the true colour and clip every
        // frame; its half-width is never under the stored precision.
        // Claude (idea 9): with the square-root store the luma error is 0.004 x sqrt(luma), under pFloor in
        // the dark, so the luma half-width follows pFloor there instead of a flat 0.002.
        const half lumaPrec = kIdeaSqrtMean ? (0.0041h * sqrt(max(mu.x, 0.0h)) + 0.0002h) : 0.0020h;
        half3 ext    = sigma * gamma + max(half3(pFloor), half3(lumaPrec, 0.0040h, 0.0040h));
        // Claude (23): above 2x one frame has a render sample for every 9 display pixels, so its range
        // misses real detail finer than the render grid and the clip pulled a settled history back each
        // frame: soft 3x. On still, settled pixels the range widens with the upscale; changed blocks,
        // reveals and rejected pixels (atRestPre 0) keep today's range.
        const half wideK = (kWideStillClip && mvLen < 1e-3f)
                         ? 1.0h + half(0.75f * max(max(P.scale.x, P.scale.y) - 2.0f, 0.0f)) * atRestPre : 1.0h;
        ext *= wideK;
        half3 boxMin = mu - ext;
        half3 boxMax = mu + ext;

        // Sub-pixel wire persistence (#3 part 1): strictly still, undisoccluded pixels only (zero
        // motion ghosting). Preserves <1-px wires (incl. powerlines against sky) across missed jitters.
        half stillWireHold = 0.0h;
        if (mvLen < 1e-3f && atRestPre > 0.95h && receded < 0.01h && blockChange < 0.01h &&
            validity > 0.99h && !isDither && prevAccum > 4.0f && aniso > 0.45h) {
            stillWireHold = saturate(1.0h - 1.35h * spanMax / max(sigMax * 2.5h, 0.012h))
                          * smoothstep(0.45h, 0.75h, aniso)
                          * smoothstep(0.015h, 0.04h, sigMax);
        }

        half3 off0   = abs(mu - clamp(mu, sLo, sHi));
        // Claude (14): where the view is still or sways by under half a display pixel a frame, the
        // remembered colour range (mu +- ext) is kept whole, as MTSR does (rangeHold 1, slowK). Before,
        // it was cut to this frame's four render samples plus a little, unless those samples were flat.
        // Detail finer than the render grid (ribbed glass, vent slats) shows only part of its contrast
        // in any one frame's samples, so its converged history was cut every frame: broken ribs. Noise
        // the game draws differently each frame (rough ceiling tiles) moved the cut every frame, so the
        // history followed the noise: grain. Anything that changed without vectors is still cut: open
        // carries the block change test, the reveal and receded tests. Only where the jitter repeats,
        // because without that the change test cannot see a change (as MTSR's memOK).
        // Claude (67): at Native the render grid is the display grid, so each frame's own samples show a
        // clear edge whole (a fence bar, a railing). Keeping the remembered range there in a sliding view
        // only kept the softness of the re-fetched history: fence bars softer than MetalFX's. The range
        // is no longer kept on a clear edge in a sliding view at Native (fading out by 1.5x, where an
        // edge's place inside a render pixel is again finer than the grid). Detail with no clear edge
        // (a line thinner than a pixel, shown as dots by any one frame) keeps it, and so does a still view.
        const float nativeK = saturate(2.0f * (max(P.scale.x, P.scale.y) - 1.0f));   // 0 at Native, 1 from 1.5x
        half slowHold = (kSlowHold && P.phaseLive != 0u) ? half(1.0f - smoothstep(0.5f, 2.0f, mvLen)) : 0.0h;
        if (nativeK < 1.0f && mvLen >= 1e-3f && aniso > 0.45h) slowHold *= half(nativeK);
        half3 slack  = (sigma * 0.55h + (ext + off0) * max(max(missed, stillWireHold), slowHold)) * open + pFloor;
        slack *= wideK;
        half3 locMin = sLo - slack;
        half3 locMax = sHi + slack;
        boxMin = clamp(boxMin, locMin, locMax);
        boxMax = clamp(boxMax, locMin, locMax);
        if (edgeCovW > 0.05h && blockChange < 0.25h && receded < 0.25h) {
            boxMin = mix(boxMin, min(boxMin, sLo), edgeCovW);
            boxMax = mix(boxMax, max(boxMax, sHi), edgeCovW);
        }
        // Moving-silhouette depth-conditioned clipping (#5): strictly off on static edges so still
        // outlines never flicker; blended by zSideConf on moving/disoccluding outlines.
        half silMove = zSideConf * max(moveT, max(reject, receded)) * (1.0h - atRestPre * (1.0h - max(moveT, receded)));
        if (silMove > 0.05h) {
            half3 silPad = sigma * 0.35h + pFloor;
            half3 sMid   = 0.5h * (zSideLo + zSideHi);
            half3 sMin   = min(max(boxMin, zSideLo - silPad), sMid - pFloor);
            half3 sMax   = max(min(boxMax, zSideHi + silPad), sMid + pFloor);
            boxMin = mix(boxMin, sMin, silMove);
            boxMax = mix(boxMax, sMax, silMove);
            half3 lMin   = min(max(locMin, zSideLo - silPad * 1.5h), sMid - pFloor);
            half3 lMax   = max(min(locMax, zSideHi + silPad * 1.5h), sMid + pFloor);
            locMin = mix(locMin, lMin, silMove);
            locMax = mix(locMax, lMax, silMove);
        }

        half3 boxCtr = 0.5h * (boxMin + boxMax);
        half3 boxExt = 0.5h * (boxMax - boxMin) + 1e-4h;
        half3 dlt    = hyLow - boxCtr;
        half3 aUnit  = abs(dlt) / boxExt;
        half  mBox   = max(aUnit.x, max(aUnit.y, aUnit.z));
        // Claude: the clip surface is an ellipsoid, not the box (as FSR 3.1.2). A box lets through a
        // history that is at the limit in luma and both chroma axes at once, a colour the neighbourhood
        // never held, and cuts one that is only a little over in luma alone. The ellipsoid has the box's
        // volume (semi-axes x (6/pi)^(1/3) = 1.2407), so it is rounder, not tighter: fine luma detail is
        // clipped less often, mixed-colour ghosts sooner. Summed in float (aUnit^2 overflows half).
        half  m      = half(min(length(float3(aUnit)) * 0.80600f, 4096.0f));

        if (m > 1.0h) {
            wasClipped = true;
            half3 clippedLow = boxCtr + dlt / m;
            half  absDlt     = max(abs(dlt.x), max(abs(dlt.y), abs(dlt.z)));
            half  ghost      = saturate(0.5h * (mBox - 2.2h)) * saturate(40.0h * absDlt - 1.0h) * (isSpike ? 0.0h : 1.0h);   // ghost test unchanged (box units)

            if (mvLen < 1e-3f && reject < 1e-3h && receded < 1e-3h) {
                half3 hyKeep = clip_ycocg_hue_h(hySharp0, boxCtr, locMin, locMax);
                half3 outU   = abs(hySharp0 - hyKeep) / boxExt;
                half  outM   = max(outU.x, max(outU.y, outU.z));
                if (kIdeaNoClipProven) {
                    // Claude (idea 11): no clip where there is proof that nothing changed. This pixel is
                    // still, valid and unrejected (this branch), its block stood still a whole jitter
                    // cycle and matches its same-jitter frame (staticK, which also needs a settled,
                    // texel-exact history), and the history is only a near miss of the box (not the far
                    // miss the ghost test finds). Such a history is detail finer than the render grid
                    // that has converged: this frame's four samples do not hold it, so the clip cut it
                    // and the next frames built it again. It is kept whole, with its full weight.
                    // Claude (60): a held thin line in a block proven unchanged is no ghost, and needs no
                // settled weight (a cut history never gets one back).
                // Claude (69): the same for a pixel that is box-settled (kSettledBox): only one frame in
                // scale^2 brings it a sample of its own, so a cut on the frames between took fine lines
                // without a mark away faster than they came back.
                // Claude (74): from 3.5 frames in a clean block (blockClean). Below 12.5 frames the proof
                // (staticK) counted only in part, so a thin line without depth that this frame's samples missed
                // was cut a little and lost weight each frame: a fifth of a slanted 2x wire's pixels sat at 4 to 8
                // frames for good and never settled (blue wire kept x0.76 of its contrast, x0.67 of its colour).
                // A young history far off the box (ghost) still goes: a light that passed between two compared
                // frames left no change behind. Above 2.5x a young history is mostly the neighbours' samples,
                // and the cut brings the line back there.
                const bool boxKept = kSettledBox && prevAccum >= (blockClean ? 3.5f : 13.5f) && edgeCovW <= 0.001h && atRestPre >= 0.999h;
                if ((lineFlag || boxKept) && blockProven > 0.5h) {   // this branch is unrejected: no same-jitter change here
                    if (lineFlag || prevAccum >= 13.5f) ghost = 0.0h;
                    staticK = max(staticK, blockProven * (1.0h - saturate(resampleOff * 25.0h)));
                }
                const half agreeK = staticK * (1.0h - ghost);
                    hyKeep = mix(hyKeep, hySharp0, agreeK);
                    outM  *= 1.0h - agreeK;
                    if (agreeK > 0.99h) wasClipped = false;
                }
                clippedTm = clamp(ycocg_to_rgb_h(mix(hyKeep, clippedLow, ghost)), half3(0.0h), half3(0.9995h));
                effAccum  = prevAccum * float(1.0h - ghost) / (1.0f + float(outM));
            } else {
                half detail    = max(smoothstep(0.012h, 0.035h, sigMax), isSpike ? 1.0h : 0.0h);
                half nearMiss  = saturate(2.0h - 0.25h * m);
                half stillKeep = 0.85h * atRestPre * half(saturate(prevAccum * 0.08f)) * detail * nearMiss * (1.0h - receded);
                half detKeep   = (1.0h - smoothstep(1.0h, 2.5h, m)) * (1.0h - max(reject, receded));

                half3 rectYcc  = clip_ycocg_hue_h(mix(clippedLow + hDet * detKeep, hySharp0, stillKeep), boxCtr, locMin, locMax);
                clippedTm = clamp(ycocg_to_rgb_h(rectYcc), half3(0.0h), half3(0.9995h));

                half drop  = mix(mix(0.35h, 0.85h, reject), 1.0h, ghost);
                half keepW = max(1.0h - drop * (1.0h - 1.0h / m) * (1.0h - stillKeep), 0.0h);
                effAccum = prevAccum * float(keepW) * float(1.0h - 0.55h * blockChange) * float(mix(1.0h, 0.97h, max(moveT, blockChange)));
            }
            // Claude: a rejected history is not thrown away. Its colour has just been clipped into this
            // frame's box, so about 2 samples of it are kept (Unreal TSR's r.TSR.ShadingRejection.SampleCount
            // default): the pixel then blends with it instead of restarting from this frame's noisy sample.
            // Not where the ghost test fired: those histories are far outside the box and still drop.
            effAccum = max(effAccum, min(prevAccum, 2.0f) * float(1.0h - ghost));
        } else {
            // Unclipped (m <= 1) tests only the 5-tap low-pass history, where a 1-2 px speck (dust, an
            // old thin edge) all but vanishes. Claude: the sharp history is also held to the current
            // frame's local hull; detail the current frame doesn't have there is cut and its weight
            // dropped, so stale specks and edges leave no trail. Real texture lies inside the hull.
            // Only where m tested the low-pass history: on still pixels m already used the sharp history,
            // and clipping converged detail to the current 4 samples there cut it every frame.
            const half3 hyKeep = sharpTested ? clamp(hySharp, min(locMin, hySharp0), max(locMax, hySharp0))   // as before
                                             : clip_ycocg_hue_h(hySharp, boxCtr, locMin, locMax);
            const half3 outU   = abs(hySharp0 - hyKeep) / boxExt;
            const half  outM   = sharpTested ? 0.0h : max(outU.x, max(outU.y, outU.z));
            clippedTm  = (mtfGain > 0.0h || outM > 1e-3h) ? clamp(ycocg_to_rgb_h(hyKeep), half3(0.0h), half3(0.9995h)) : histTm;
            wasClipped = (outM > 0.05h);
            effAccum   = prevAccum * float(1.0h - 0.55h * blockChange) * float(mix(1.0h, 0.97h, max(moveT, blockChange)))
                       / (1.0f + 2.0f * float(outM));
        }
    }

    // 3) Fast-ramping Gaussian -> Edge-Aligned Box footprint + settled fast-path!
    effAccum       *= float(magK);
    float ramp      = hasHist ? saturate(effAccum * 0.60f) : 0.0f;
    half  atRest    = atRestPre;
    half  stillR    = half(saturate((effAccum - 5.0f) * 0.12f)) * atRest;

    half  p00 = max(f00.r, max(f00.g, f00.b));
    half  p10 = max(f10.r, max(f10.g, f10.b));
    half  p01 = max(f01.r, max(f01.g, f01.b));
    half  p11 = max(f11.r, max(f11.g, f11.b));
    half  peakHi = max(max(p00, p10), max(p01, p11));
    half  rawHistPeak = max(history.sharp.r, max(history.sharp.g, history.sharp.b));
    bool  hasBright = (peakHi >= 0.60h || rawHistPeak >= 0.60h);
    // Claude: a spark/glint is one bright sample on its own; at an edge against a bright surface two or
    // more of the 4 samples are bright, and the jitter flips the edge pixel bright/dark each frame. Treating
    // that as a spark reset its history and lifted it in linear light: fizzing white pixels on edges.
    half  peak2nd   = max(min(max(p00, p10), max(p01, p11)), max(min(p00, p10), min(p01, p11)));
    half  isoK      = smoothstep(0.10h, 0.20h, peakHi - peak2nd);

    // Fast path for settled still pixels off outlines/sparks: once effAccum >= 13.5f, stillR == 1.0
    // and histW >= 12.0 -> sL == 1.0 discards curTm completely, so skip box/crispness/spark work!
    // Claude (70): one weight for every sample of a settled still pixel. Before, a frame whose samples
    // showed an edge or a bright value (edgeCovW, hasBright) left this path, and its sample then counted
    // 1 where a plain one counted scale^2 / 2: a thin line or a small light, seen only on such frames,
    // came out at 1 / 2 to 1 / 4 of its strength next to its background. Now those pixels stay on
    // this path, marked thin lines included (boxAll, see kSettledBox).
    const bool boxAll = kSettledBox && P.boxAll != 0u;
    // Claude (75): with few sample places per display pixel (boxAll 0, >= 2.5x) a sub-pixel line gets 1-2 hits
    // per render cell, and the Lanczos main lobe (1 display px) left rows of it blank between them (3x, 13 places:
    // 18 % of crossings, uneven 0.89 vs MetalFX 0.77). There marked lines take the settled box too, hits included,
    // with the box stretched along the line the stored picture shows (see the box below). Host variant only.
    // Only a thin line over a plain background, or the pixel right beside one, counts: of three pixel lines across
    // it in the stored picture one is darker or brighter than both neighbours and the others are even (busy
    // texture, edges, crossings, dots and lights keep their path). A 3x3 with nothing in it, in every channel, takes
    // a round +-0.95 box (lineRound): a blank stretch of a dashed line then collects its neighbours' hits.
    // Over busy texture with wires (13-phase 3x) every part of the picture came out closer to the reference
    // (+0.2 to +1.6 dB); an ungated box spread texture there.
    bool lineFew = false, lineRound = false;
    half lineCa = 1.0h, lineSa = 0.0h;   // across the line
    if (kLineFew && kSettledBox && lineFlag && stillR > 0.0h) {
        const int2 hm = int2(P.displaySize) - 1, hc = clamp(int2(floor(prevPx)), int2(0), hm);   // the texel the history came from
        half3 cMn = half3(65504.0h), cMx = half3(0.0h);   // colour range of the 3x3: a wire of the same brightness is not "nothing"
        auto hy = [&](int ox, int oy) -> half {
            const half3 c = prevHistory.read(uint2(clamp(hc + int2(ox, oy), int2(0), hm))).rgb;
            cMn = min(cMn, c); cMx = max(cMx, c);
            return dot(c, half3(0.25h, 0.5h, 0.25h));
        };
        const half yTL = hy(-1, -1), yT = hy(0, -1), yTR = hy(1, -1);
        const half yL  = hy(-1,  0), yC = hy(0,  0), yR  = hy(1,  0);
        const half yBL = hy(-1,  1), yB = hy(0,  1), yBR = hy(1,  1);
        // direction: structure tensor of the four 2x2 gradients; a line needs its main axis to hold over half the energy
        const half4 gx = 0.5h * half4(yT + yC - yTL - yL, yTR + yR - yT - yC, yC + yB - yL - yBL, yR + yBR - yC - yB);
        const half4 gy = 0.5h * half4(yL + yC - yTL - yT, yC + yR - yT - yTR, yBL + yB - yL - yC, yB + yBR - yC - yR);
        const float ta = float(dot(gx, gx) - dot(gy, gy)), tb = float(2.0h * dot(gx, gy)), te = float(dot(gx, gx) + dot(gy, gy));
        const float tr = sqrt(ta * ta + tb * tb);
        if (te > 1e-5f && tr > 0.5f * te) {
            const float c2 = ta / tr;
            lineCa = half(sqrt(saturate(0.5f + 0.5f * c2)));
            lineSa = half((tb < 0.0f ? -1.0f : 1.0f) * sqrt(saturate(0.5f - 0.5f * c2)));
            const bool acrossX = abs(lineCa) >= abs(lineSa) * 2.414h, acrossY = abs(lineSa) >= abs(lineCa) * 2.414h;
            const bool diagP = lineCa * lineSa > 0.0h;   // across (1,1): the line runs along (-1,1)
            // three pixel lines along the line, each at one distance across: upright, flat, or diagonal (the two
            // diagonal neighbour lines have two pixels each, one pixel step across from the centre line)
            const half3 cL = acrossX ? half3(yT, yC, yB)   : acrossY ? half3(yL, yC, yR)   : diagP ? half3(yTR, yC, yBL) : half3(yTL, yC, yBR);
            const half2 lD = diagP ? half2(yT, yL) : half2(yT, yR), rD = diagP ? half2(yB, yR) : half2(yB, yL);
            const bool  ax = acrossX || acrossY;
            const half3 lL = acrossX ? half3(yTL, yL, yBL) : acrossY ? half3(yTL, yT, yTR) : half3(lD, lD.x);
            const half3 rL = acrossX ? half3(yTR, yR, yBR) : acrossY ? half3(yBL, yB, yBR) : half3(rD, rD.x);
            auto spr = [](half3 v) { return max(v.x, max(v.y, v.z)) - min(v.x, min(v.y, v.z)); };
            const half cA = (cL.x + cL.y + cL.z) * (1.0h / 3.0h);
            const half lA = ax ? (lL.x + lL.y + lL.z) * (1.0h / 3.0h) : 0.5h * (lD.x + lD.y);
            const half rA = ax ? (rL.x + rL.y + rL.z) * (1.0h / 3.0h) : 0.5h * (rD.x + rD.y);
            const half sC = spr(cL), sLl = spr(lL), sRl = spr(rL);
            const bool onC = (cA - lA) * (cA - rA) > 0.0h && sLl + sRl < half(1.0) * abs(cA - 0.5h * (lA + rA));
            const bool onL = (lA - cA) * (lA - rA) >= 0.0h && sC + sRl < half(1.0) * abs(lA - 0.5h * (cA + rA)) && abs(lA - cA) > 2.0h * abs(cA - rA);
            const bool onR = (rA - cA) * (rA - lA) >= 0.0h && sC + sLl < half(1.0) * abs(rA - 0.5h * (cA + lA)) && abs(rA - cA) > 2.0h * abs(cA - lA);
            lineFew = onC || onL || onR;
        } else {
            // nothing in the 3x3 in any channel (under one display level), and no bright sample this frame (a light
            // arriving would spread 1 px round); a dot or a light keeps its path
            const half3 cR = cMx - cMn;
            lineRound = lineFew = !hasBright && te <= 1e-5f && max(cR.r, max(cR.g, cR.b)) < half(1.0f / 255.0f);
        }
    }
    const bool boxPart = kSettledBox && (boxAll || !lineFlag || lineFew);
    bool fullSettledLanczos = hasHist && !isDither && (boxAll || lineFew || (!hasBright && edgeCovW <= 0.001h)) &&
                              (stillR >= 0.999h) &&
                              (effAccum >= 13.5f) && (validity >= 0.999h) && (blockChange <= 0.001h) && max(P.scale.x, P.scale.y) >= 1.25f;

    half3 curTm    = half3(0.0h);
    half  sumW     = 0.0h;
    half  glintK   = 0.0h;
    half  hitMask  = 0.0h;
    half  brightLine = 0.0h;
    half  arrive   = 0.0h;   // Claude (16): spark fill share

    if (!fullSettledLanczos) {
        // Tight 0.50 px un-jittering box at Native 1x (DLAA-class sharpness); 0.80 px at 2x, 0.95 px at 3x.
        half boxMove = half(mix(0.50f, 0.50f + 0.15f * P.scale.x, saturate((P.scale.x - 1.0f) * 2.0f)));
        // Claude (81): a moving pixel keeps 2 to 4 frames, and the box takes this frame's sample only when
        // one lands in it: (2 x box / scale)^2 of the frames. Up to 2x that is 0.64 or more (2x: 0.8 px);
        // at 3x the 0.95 px box caught one on 0.4 of the frames, so a moving pixel held about one point
        // sample: busy texture came out as hard dots (dark marks on skin in Alan Wake 2 at Ultra
        // Performance) where MetalFX shows soft marks. Above 2x the box grows with the scale (0.4 x scale,
        // 3x: 1.2 px) so it is hit as often as at 2x. Across a clear edge or line (aK) it keeps the old
        // width (bn below), so edges and wires are drawn as before; 2x and below do not change.
        const half boxMoveW = max(boxMove, half(0.40f * P.scale.x));
        half boxR    = mix(boxMoveW, 0.50h, stillR);
        const half boxRAcross = mix(boxMove, 0.50h, stillR);

        const half natK     = half(1.0f - saturate(4.0f * (max(P.scale.x, P.scale.y) - 1.0f)));
        half aK = smoothstep(0.35h, 0.75h, aniso) * (isDither ? 0.0h : 1.0h) * (1.0h - stillR * ((aniso > 0.01h) ? max(natK, smoothstep(0.08h, 0.20h, abs(eDirVal.y) / aniso)) : 1.0h));
        const half natStill = stillR * natK;
        const half kB       = mix(4.0h, 32.0h, natStill);
        half bn = mix(boxR, boxRAcross, aK) * (1.0h - 0.45h * aK);   // 81
        half bt = boxR * (1.0h + 0.55h * aK);

        const bool boxOnly = (ramp >= 0.999f);
        half cU = 0.0h, cV = 0.0h;
        if (!boxOnly) {
            float gaussSig = mix(0.45f * P.scale.x, 0.48f, ramp);
            float sigU     = gaussSig * mix(1.0f, 1.30f, float(aK));
            float sigV     = gaussSig * mix(1.0f, 0.72f, float(aK));
            cU = half(-0.721347511f / (sigU * sigU));
            cV = half(-0.721347511f / (sigV * sigV));
        }

        // Precompute incremental rotated coordinates once instead of 4 redundant 2D rotations!
        half2 qfh = half2(qf);
        half  sxH = half(P.scale.x), syH = half(P.scale.y);
        half  dx0 = qfh.x * sxH,  dy0 = qfh.y * syH;
        // Claude (72): the box is turned along the local edge so that it can be stretched along it (aK).
        // Where it is not stretched (a settled still pixel, a plain area) it is a square, and squares
        // turned about their pixel centres do not tile: at 45 degrees a sample in a corner of the pixel
        // (17 % of the pixel) lies in no box, and one near a side lies in two. A jitter that never
        // repeats puts samples everywhere in the pixel, so a thin slanted wire then lost a tenth of
        // its strength at Native (x0.90 of the reference's summed contrast; x1.00 with upright boxes,
        // which tile). A jitter that repeats is left as it was: its few places are the same for every
        // pixel, and the host picks the variant, so that case does no more work than before.
        const bool upB = kBoxUpright && aK <= 0.0h;
        const half cB = upB ? 1.0h : cosT, sB = upB ? 0.0h : sinT;
        half  u00 =  cB * dx0 + sB * dy0;
        half  v00 = -sB * dx0 + cB * dy0;
        half  duX =  cB * sxH,  duY =  sB * syH;
        half  dvX = -sB * sxH,  dvY =  cB * syH;

        half  btOff = bt + 0.5h / kB, bnOff = bn + 0.5h / kB;
        half  rampH = half(ramp);
        auto evalW = [&](half uSigned, half vSigned) -> half {
            half u    = abs(uSigned);
            half v    = abs(vSigned);
            half wBox = saturate((btOff - u) * kB) * saturate((bnOff - v) * kB);
            if (boxOnly) return wBox;
            half wG = exp2(u * u * cU + v * v * cV);
            return mix(wG, wBox, rampH);
        };

        half w00 = evalW(u00,              v00);
        half w10 = evalW(u00 - duX,        v00 - dvX);
        half w01 = evalW(u00 - duY,        v00 - dvY);
        half w11 = evalW(u00 - duX - duY,  v00 - dvX - dvY);

        sumW = w00 + w10 + w01 + w11;
        half b00 = (1.0h - qfh.x) * (1.0h - qfh.y);
        half b10 = qfh.x * (1.0h - qfh.y);
        half b01 = (1.0h - qfh.x) * qfh.y;
        half b11 = qfh.x * qfh.y;
        half3 wideTm = f00 * b00 + f10 * b10 + f01 * b01 + f11 * b11;
        curTm = (sumW > 1e-4h)
            ? ((f00 * w00 + f10 * w10 + f01 * w01 + f11 * w11) / sumW)
            : wideTm;

        // Tight linear-light HDR spark & glint energy preservation (skipped on >95% of pixels!)
        if (hasBright) {
            half peakLo     = min(min(p00, p10), min(p01, p11));
            half curPeakPre = max(curTm.r, max(curTm.g, curTm.b));
            hitMask         = smoothstep(0.25h, 0.75h, sumW);
            brightLine      = smoothstep(0.30h, 0.60h, (peakHi - peakLo) / (peakHi + 0.02h)) * smoothstep(0.55h, 0.85h, aniso);
            glintK          = kHdrInput ? (smoothstep(0.60h, 0.74h, curPeakPre) * hitMask * (1.0h - brightLine) * isoK) : 0.0h;   // Claude: x isoK
            if (glintK > 0.01h) {
                float invSum = 1.0f / float(sumW);
                float3 linCur = inv_tonemap_hdr(float3(f00)) * (float(w00) * invSum) +
                                inv_tonemap_hdr(float3(f10)) * (float(w10) * invSum) +
                                inv_tonemap_hdr(float3(f01)) * (float(w01) * invSum) +
                                inv_tonemap_hdr(float3(f11)) * (float(w11) * invSum);
                curTm = mix(curTm, tonemap_hdr_h(linCur), glintK);
            }
            if (kSparkFill) {
                // Claude (16, from MTSRGem): a spark that arrives without vectors was taken up only on the
                // display pixels a sample landed on; the pixels between kept the dark history (torn,
                // speckled sparks). Where the smooth estimate of this frame (the four nearest samples) is
                // bright, the history much darker, and at most two of the four are bright (so not a dark
                // wire on a bright sky), the pixel takes the smooth estimate. Not on settled still pixels,
                // lines, dither or the pixels a sample hit.
                const half minorK    = smoothstep(0.10h, 0.20h, peakHi - (p00 + p10 + p01 + p11 - peakHi - peak2nd - peakLo));
                const half sparkGate = (1.0h - brightLine) * (1.0h - smoothstep(0.65h, 0.85h, aniso)) * (isSpike ? 0.0h : 1.0h);
                const half widePeak  = max(wideTm.r, max(wideTm.g, wideTm.b));
                arrive = smoothstep(0.40h, 0.60h, widePeak) * smoothstep(0.16h, 0.32h, widePeak - rawHistPeak)
                       * sparkGate * minorK * (1.0h - hitMask) * (1.0h - stillR);
                curTm  = mix(curTm, wideTm, arrive);
            }
        }

        // 12-tap edge-directed depth-separated Kaiser-4 fresh filter from SRAM:
        //   Fires strictly on Frame 0, post-cut, and newly disoccluded pixels (ramp < 0.55) so
        //   steady pans with enough history skip these taps.
        const bool anyFresh = simd_any(ramp < 0.55f);
        if (useTile && anyFresh && ramp < 0.55f && sumW > 1e-4h) {
            // Elongate fresh filter up to 3.2:1 on clear non-dither edges (#6).
            half  clearEdge = smoothstep(0.50h, 0.85h, aniso) * (isDither ? 0.0h : 1.0h);
            half  sT   = 1.0h / (1.0h + mix(1.40h, 2.20h, clearEdge) * aniso);
            half2 nD   = half2(sinT, -cosT);
            half2 tD   = half2(cosT,  sinT) * sT;
            half2 d00  = half2(float2(i0) + 0.5f - pr);
            half  dn00 = fma(d00.y, nD.y, d00.x * nD.x);
            half  dt00 = fma(d00.y, tD.y, d00.x * tD.x);
            half3 numD = half3(0.0h);
            half  denD = 0.0h;

            // Claude (idea 10): a lone bright or dark render pixel (a spike on both axes: a firefly, a
            // grain of noise) on a pixel with no history. The sharp filter drew it at full strength with
            // dark rings; there the filter is up to 1.5x wider, so the spike is shared out. A line is a
            // spike on one axis only and an edge on neither, so both keep the sharp filter.
            // Claude (31): a diagonal line is a spike on both of these axes too (its four neighbours here
            // are all background), so it was widened like a grain of noise. A thin line the depth confirms
            // keeps the sharp filter.
            half wide2 = 1.0h;
            if (kIdeaNoiseWiden && !isDither && !(kThinKeepsSharp && isThinLine)) {
                const uint nx = txBase + ((qf.x < 0.5f) ? 0u : 1u), ny = tyBase + ((qf.y < 0.5f) ? 0u : 1u);
                const half3 kY = half3(0.25h, 0.5h, 0.25h);
                const half yC = dot(tgCol[ny][nx].rgb, kY);
                const half yW = dot(tgCol[ny][nx - 1u].rgb, kY), yE = dot(tgCol[ny][nx + 1u].rgb, kY);
                const half yN = dot(tgCol[ny - 1u][nx].rgb, kY), yS = dot(tgCol[ny + 1u][nx].rgb, kY);
                const half nH = abs(yW + yE - 2.0h * yC) - max(abs(yW - yC), abs(yE - yC));
                const half nV = abs(yN + yS - 2.0h * yC) - max(abs(yN - yC), abs(yS - yC));
                const half f  = 1.0h - (1.0h / 3.0h) * saturate(4.0h * min(nH, nV));
                wide2 = f * f;
            }

            auto eval4Taps = [&](half4 t0, half4 t1, half4 t2, half4 t3, half4 ox4, half4 oy4) {
                half4 dn = dn00 + ox4 * nD.x + oy4 * nD.y;
                half4 dt = dt00 + ox4 * tD.x + oy4 * tD.y;
                half4 w  = kaiser_sinc4_h((dn * dn + dt * dt) * wide2);
                if (!isDither) {
                    float4 tz   = abs(float4(float(t0.a), float(t1.a), float(t2.a), float(t3.a)));
                    float4 relZ = abs(tz - curZ) / max(max(tz, float4(curZ)), float4(kWEps));
                    w *= half4(1.0f - smoothstep(float4(0.04f), float4(0.08f), relZ));
                }
                numD += t0.rgb * w.x + t1.rgb * w.y + t2.rgb * w.z + t3.rgb * w.w;
                denD += (w.x + w.y) + (w.z + w.w);
            };
            eval4Taps(tgCol[tyBase - 1u][txBase],      tgCol[tyBase - 1u][txBase + 1u],
                      tgCol[tyBase + 2u][txBase],      tgCol[tyBase + 2u][txBase + 1u],
                      half4( 0.0h, 1.0h, 0.0h, 1.0h),  half4(-1.0h, -1.0h, 2.0h, 2.0h));
            eval4Taps(tgCol[tyBase][txBase - 1u],      s00,
                      s10,                             tgCol[tyBase][txBase + 2u],
                      half4(-1.0h, 0.0h, 1.0h, 2.0h),  half4( 0.0h,  0.0h, 0.0h, 0.0h));
            eval4Taps(tgCol[tyBase + 1u][txBase - 1u], s01,
                      s11,                             tgCol[tyBase + 1u][txBase + 2u],
                      half4(-1.0h, 0.0h, 1.0h, 2.0h),  half4( 1.0h,  1.0h, 1.0h, 1.0h));

            if (denD > 0.25h) {
                half3 lo4 = half3(65504.0h), hi4 = half3(0.0h);
                auto hullTap = [&](half3 col, half pz) {
                    float tz   = abs(float(pz));
                    bool  same = isDither || (abs(tz - curZ) <= 0.08f * max(max(tz, curZ), kWEps));
                    lo4 = same ? min(lo4, col) : lo4;
                    hi4 = same ? max(hi4, col) : hi4;
                };
                hullTap(f00, s00.a); hullTap(f10, s10.a); hullTap(f01, s01.a); hullTap(f11, s11.a);
                curTm = mix(curTm, clamp(numD / denD, lo4, hi4), half(saturate((0.55f - ramp) * (1.0f / 0.55f))));
            }
        }

        // Range-clamped sub-pixel crispness boost
        if (ramp > 0.05f && sumW > 1e-4h && edgeCovW < 0.5h && !isDither) {
            half3 loRgb = min(min(f00, f10), min(f01, f11));
            half3 hiRgb = max(max(f00, f10), max(f01, f11));
            half  crisp = mix(panPassive ? 0.0h : 0.22h * half(ramp), 0.65h, stillR) * (1.0h - edgeCovW);   // 77
            curTm = clamp(curTm + crisp * (curTm - wideTm), loRgb, hiRgb);
        }

        // Full sub-pixel straight-edge & depth-silhouette coverage on moving & fresh outlines
        if (edgeCovW > 0.05h) {
            // Claude (68): where one of the four texels is a flagged depth spike (a wire under a pixel wide,
            // seen now) the fit counts as on a settled pixel. It is for a border between two areas; with one
            // texel on a wire it painted the wire's colour over a corner of the render pixel on the frames
            // that hit it, and in a slow drift the line lost up to a fifth of its contrast and colour.
            // Claude (76): only where the pixel holds history to fall back on (68 was for settled and
            // slowly drifting pixels). With none, or a pan's two frames, the fit is the wire's only sharp
            // shape: cut to 15 % it left wires soft for the first frames of a pan. A pan's cap of 2 plus this
            // frame's sample comes back as about 2.9 (x0.97), so the cut starts above 3; a drift's cap is 5+.
            const half spike4 = (min(min(s00.a, s10.a), min(s01.a, s11.a)) < 0.0h) ? half(saturate(effAccum - 3.0f)) : 0.0h;
            half edgeBlend = edgeCovW * (1.0h - max(stillR, spike4) * mix(0.85h, 1.0h, half(1.0f - saturate(4.0f * (max(P.scale.x, P.scale.y) - 1.0f)))));
            curTm = mix(curTm, curEdge, edgeBlend * 0.90h);
        }
    }

    // 4) Temporal accumulation
    half3 outTm;
    float3 storeF  = float3(0.0f);
    bool  storeFOK = false;
    float newAccum;
    half3  storeDelta = half3(0.0h);
    float2 storeOffW  = float2(0.0f);
    if (hasHist && effAccum > 1e-3f) {
        float histW;
        float curW;
        if (fullSettledLanczos) {
            histW = min(effAccum, boxPart ? 128.0f : P.maxAccum);
            curW  = 0.0f;
        } else {
            float offK      = (resampleOff > 0.02h) ? float(exp2(0.22h * log2(resampleOff))) : 0.0f;
            float cleanM    = (1.0f - float(reject)) * (1.0f - float(receded)) * (wasClipped ? 0.0f : 1.0f);
            // Claude (77): with the loop passive, a clean busy texture keeps up to scale^2 frames, at most 4
            // (2x and 3x: 4, 1.5x: 2.25). The sharpen pass then sees the longer history (settle) and gives the
            // texture its strength back, once, outside the loop: at a cap of 4 about 0.85 of its strength
            // before 68's pan cut. A cap of 6 at 3x took it to the still-view gain (x1.6 of that).
            float moveCapM  = mix(1.8f, panPassive ? clamp(float(P.scale.x * P.scale.y), 2.0f, 4.0f) : 2.0f, cleanM);
            float moveBase  = mix(12.0f, moveCapM, offK);
            // Claude (71): not where this frame's nearest sample is a flagged wire (isSpike). A wire under a
            // pixel wide is hit on a share of the frames only; each hit differs from the history by nearly
            // the wire's whole contrast, so the hold below took the hits in at a tenth of the weight the
            // misses got, and in a slow drift the wire kept x0.86 of its contrast at 1.5x (x0.92 at
            // Native). An edge between two areas flips both ways alike; a wire's hits are all one way.
            if (kIdeaEdgeHold && !isSpike) {
                // Claude (idea 7): on a strong edge this frame's sample flips between the two sides with
                // the jitter, and a short history follows it: shimmer. Where this frame's
                // colour and the history differ in brightness, the cap is at least that relative gap of
                // the on-grid 12 frames. Only for a history that passed the clip unchanged and is not
                // rejected or receded (cleanM), so a wrong history is never held by it.
                const float yH  = dot(float3(clippedTm), float3(0.25f, 0.5f, 0.25f));
                const float yC  = dot(float3(curTm),     float3(0.25f, 0.5f, 0.25f));
                const float gap = abs(yH - yC) / (max(yH, yC) + 0.02f);
                moveBase = max(moveBase, 12.0f * gap * cleanM);
            }
            float targetCap = moveBase + (P.maxAccum - 12.0f) * float(atRest);
            float capAccum  = mix(targetCap, 2.0f, float(blockChange));   // Claude: a changed block keeps 2 samples, not 1

            // Claude: no history reset on one bright sample. On a dark history a lone bright sample is a
            // jitter hit on a small highlight (wood grain, ribbed glass); the reset showed it at full
            // brightness for one frame and threw the settled history away: white dots that came and went.
            // It now blends in like any other sample; the history clip removes a light that has gone.

            histW = min(effAccum, capAccum) * float(validity);
            // Scale-consistent render-space proximity modulation: direct hits stamp full weight 1.0,
            // off-center pixels gently preserve crisp reprojected history without quadratic 3x starvation.
            float2 dNearR  = min(qf, 1.0f - qf);
            float  hitProx = exp2(-dot(dNearR, dNearR) * 2.5f);
            float  proxK   = float(moveT) * saturate((P.scale.x - 1.0f) * 0.5f) * cleanM * saturate(histW - 0.8f);
            // Claude (25): a still pixel that has not settled (stillR < 1) blends with this frame's samples
            // at full weight wherever they land, so a sample up to 1.5 px away at 3x pulled it as hard as
            // a direct hit. It now gets the same hit-distance weight as a moving pixel. Not where the
            // pixel has vectors (slow pans lost 0.08 dB).
            if (kYoungHitWeight) proxK = max(proxK, saturate((P.scale.x - 1.0f) * 0.5f) * saturate(histW - 0.8f) * (1.0f - float(stillR)) * (mvLen < 1e-3f ? 1.0f : 0.0f));
            float  baseCurW = min(float(sumW), 1.0f) * mix(1.0f, hitProx, proxK);
            curW  = max(baseCurW, max(float(arrive) * 0.85f, float(1.0h - validity) * 0.80f));   // arrive: 16
            histW = mix(histW, min(histW, 0.25f), float(arrive));                                   // 16: as a spark's short cap
        }

        // Native 1x (DLAA) hits every display pixel every frame, so ramp Lanczos over 6 frames at 1x
        // and scale smoothly up to 12 frames from 2x onward.
        const float lFull = mix(6.0f, 12.0f, saturate(max(P.scale.x, P.scale.y) - 1.0f));
        float sL = fullSettledLanczos ? 1.0f
                 : (float(stillR) * float(1.0h - edgeCovW) * float(1.0h - glintK)
                    * saturate(histW * (2.0f / lFull) - 1.0f)) * saturate(4.0f * (max(P.scale.x, P.scale.y) - 1.0f));
        half3 numC = curTm * half(curW);
        float denC = curW;
        if (sL > 0.0f && !isDither) {
            half3 numL = half3(0.0h);
            float denL = 0.0f;
            if (boxPart) {
                // Claude (69): a settled still pixel takes only the sample that falls inside its own
                // display pixel, at full weight, and nothing on the frames with none. Its history is then
                // the plain average of the scene over that pixel, which is what a supersampled picture
                // holds. The Lanczos below reaches two display pixels each way: it mixed in the
                // neighbours' samples (still busy texture lost a fifth of its fine detail) and its
                // negative lobes added grain (2x still texture 39.6 -> 44.2 dB, grain 1.50 -> 0.95).
                // Not under a marked thin line (lineFlag): there the samples in the pixel alone gave the
                // line 1 / scale of its contrast, so those pixels keep the Lanczos.
                const half4 d = half4(half(qf.x * P.scale.x), half((1.0f - qf.x) * P.scale.x),
                                      half(qf.y * P.scale.y), half((1.0f - qf.y) * P.scale.y));
                // One sample in scale^2 frames lands in the pixel, so it counts as that many frames:
                // the history then turns over as fast as before (maxAccum is 12 such samples).
                const half  hitW0 = fullSettledLanczos ? half(max(0.5f * P.scale.x * P.scale.y, 1.0f)) : 1.0h;   // off edges only: on a thin line that weight took the line away (kept x0.44)
                if (lineFew) {   // Claude (75): +-1.5 px along the line, +-0.5 across; +-0.95 round on a plain area (lineRound)
                    const half4 ox = half4(-d.x, d.y, -d.x, d.y), oy = half4(-d.z, -d.z, d.w, d.w);
                    half4 w; half hitW;
                    if (!lineRound) {
                        const half4 v = ox * lineCa + oy * lineSa, u = oy * lineCa - ox * lineSa;
                        // along up to +-1.5 px, with the box's diagonal under the sample spacing at any angle: at most
                        // one sample in it, so the linear-light weight (wcL, from the mean) stays that sample's own
                        const float sMin = min(P.scale.x, P.scale.y);
                        const float aL = min(1.5f, 0.5f * sqrt(max(sMin * sMin - 1.0f, 0.0f)) - 1e-3f);
                        w = select(half4(0.0h), half4(1.0h), abs(v) < half4(0.5h) && abs(u) < half4(half(aL)));
                        hitW = fullSettledLanczos ? half(max(0.5f * P.scale.x * P.scale.y / (2.0f * aL), 1.0f)) : 1.0h;   // the box is 2 aL px^2: a sample lands in it that much more often
                    } else {
                        const half4 lI = select(half4(0.0h), half4(1.0h), d < half4(0.95h));
                        w = half4(lI.x * lI.z, lI.y * lI.z, lI.x * lI.w, lI.y * lI.w);
                        hitW = fullSettledLanczos ? half(max(0.5f * P.scale.x * P.scale.y * (0.25f / (0.95f * 0.95f)), 1.0f)) : 1.0h;
                    }
                    numL = (f00 * w.x + f10 * w.y + f01 * w.z + f11 * w.w) * hitW;
                    denL = float(w.x + w.y + w.z + w.w) * float(hitW);
                } else {
                const half4 l = select(half4(0.0h), half4(1.0h), d < half4(0.5h));
                numL = (f00 * (l.x * l.z) + f10 * (l.y * l.z) + f01 * (l.x * l.w) + f11 * (l.y * l.w)) * hitW0;
                denL = float(l.x + l.y) * float(l.z + l.w) * float(hitW0);
                }

                if (kNoiseTell && fullSettledLanczos && blockNoise > 0.0h && !lineFlag) {   // Claude (70): see kNoiseTell; not under a marked thin line
                    const half2 q  = half2(qf);
                    const half3 wC = mix(mix(f00, f10, q.x), mix(f01, f11, q.x), q.y);
                    const half3 dN = abs(wC - clippedTm);
                    const half  gN = max(dN.r, max(dN.g, dN.b));   // by channel: a blue wire on a blue sky differs little in brightness
                    // the four samples must also agree with each other: where they straddle an edge or a
                    // thin bar their mix is not a sample of this pixel, however near the history it lands
                    const half4 yN = half4(dot(f00, half3(0.25h, 0.5h, 0.25h)), dot(f10, half3(0.25h, 0.5h, 0.25h)),
                                           dot(f01, half3(0.25h, 0.5h, 0.25h)), dot(f11, half3(0.25h, 0.5h, 0.25h)));
                    const half  rN = max(max(yN.x, yN.y), max(yN.z, yN.w)) - min(min(yN.x, yN.y), min(yN.z, yN.w));
                    const half  aN = saturate(1.0h - max(gN, kNoiseR * rN) / (kNoiseT * blockNoise));
                    const half  wN = kNoiseW * aN * aN;
                    numL += wC * wN; denL += float(wN);
                }
            } else if (P.scale.x >= 2.0f && P.scale.y >= 2.0f) {
                half4 d = half4(half(qf.x * P.scale.x), half((1.0f - qf.x) * P.scale.x),
                                half(qf.y * P.scale.y), half((1.0f - qf.y) * P.scale.y));
                half4 l = lanczos2Sq_h(d * d);
                numL = f00 * (l.x * l.z) + f10 * (l.y * l.z) + f01 * (l.x * l.w) + f11 * (l.y * l.w);
                denL = float(l.x + l.y) * float(l.z + l.w);
            } else {
                float lx[4], ly[4];
                for (int o = -1; o <= 2; ++o) {
                    float dx = (float(o) - qf.x) * P.scale.x;
                    float dy = (float(o) - qf.y) * P.scale.y;
                    lx[o + 1] = lanczos2Sq(dx * dx);
                    ly[o + 1] = lanczos2Sq(dy * dy);
                }
                for (int oy = -1; oy <= 2; ++oy) {
                    if (ly[oy + 1] == 0.0f) continue;
                    for (int ox = -1; ox <= 2; ++ox) {
                        float w = ly[oy + 1] * lx[ox + 1];
                        if (w == 0.0f) continue;
                        half3 c;
                        if (useTile) {
                            c = tgCol[uint(int(tyBase) + oy)][uint(int(txBase) + ox)].rgb;
                        } else {
                            float3 raw = sanitize_nonneg(inputColor.read(uint2(clamp(i0 + int2(ox, oy), int2(0), rMax))).rgb);
                            c = kHdrInput ? tonemap_hdr_h(raw * expScale) : half3(clamp(raw, 0.0f, 1.0f));
                        }
                        numL += c * half(w);
                        denL += w;
                    }
                }
            }
            denC = max(mix(curW, denL, sL), -0.25f * histW);
            numC = mix(curTm * half(curW), numL, half(sL));
        }
        float totalW = histW + denC;

        // Claude (68): at Native every display pixel gets its own sample each frame, so the settled average
        // is exact when it is taken in linear light, as the eye and a supersampled picture do. Averaged in
        // the tonemapped space a thin dark line on a bright sky came out 1.3x too strong. In that space a
        // linear average is the same average with each side weighted by 1 / (1 - its peak).
        float whL = 1.0f, wcL = 1.0f;
        // Claude (69): above Native the same holds once a settled pixel takes only the samples inside
        // its own display pixel (kSettledBox): that average is exact too, in linear light. This frame's
        // side is weighted by the peak of what it adds (the sample in the pixel), not of the filtered value.
        if (kHdrInput && (sL > 0.0f || max(P.scale.x, P.scale.y) < 1.25f)) {   // one test in a pan (sL is 0 there)
            const float nat = 1.0f - saturate(4.0f * (max(P.scale.x, P.scale.y) - 1.0f));
            const float kL  = float(stillR) * max(nat, boxPart ? sL : 0.0f);
            if (kL > 0.0f) {
                const float3 addC = denC > 1e-4f ? float3(numC) * (1.0f / denC) : float3(curTm);
                // Claude (84): capped as wcL: a history at the 0.9995 ceiling brightened 2x or more (exposure
                // rescale, relight) rounds to 1.0 in 16 bits and made this weight infinite
                whL = mix(1.0f, 1.0f / (1.0f - min(float(max(clippedTm.r, max(clippedTm.g, clippedTm.b))), 0.9995f)), kL);
                wcL = mix(1.0f, 1.0f / (1.0f - min(max(addC.r, max(addC.g, addC.b)), 0.9995f)), kL);
            }
        }
        const float3 blendF = (float3(clippedTm) * (histW * whL) + float3(numC) * wcL) / max(histW * whL + denC * wcL, 1e-5f);
        outTm    = half3(blendF);
        storeF   = blendF;   // Claude (idea 1): the blend before it is rounded to 16 bits
        storeFOK = true;
        // Claude: the linear-light blend only where the history is bright too, and this frame's value adds
        // at most 8x the history's brightness (as MTSR). Against a dark history one bright sample weighed
        // hundreds of times more in linear light than tonemapped, so the pixel flashed for a frame.
        const half histPk = max(clippedTm.r, max(clippedTm.g, clippedTm.b));
        const half linK   = glintK * smoothstep(0.40h, 0.60h, histPk);
        if (kHdrInput && linK > 0.01h) {
            const float3 hL = inv_tonemap_hdr(float3(clippedTm));
            float3 cL = inv_tonemap_hdr(float3(curTm));
            cL *= min(1.0f, 8.0f * max(hL.r, max(hL.g, hL.b)) / max(max(cL.r, max(cL.g, cL.b)), 1e-6f));
            float3 linBlend = (hL * histW + cL * curW) / max(histW + curW, 1e-5f);
            outTm = mix(outTm, tonemap_hdr_h(linBlend), linK);
            storeFOK = false;
        }
        newAccum = min(max(histW + denC, 0.5f), (fullSettledLanczos && boxPart) ? 128.0f : P.maxAccum);
        // Claude: the stored copy blends the unfiltered texel with the same weights; this frame's samples
        // sit at the pixel centre, so the stored offset shrinks by their share.
        // Claude (66): in a slide under half a pixel a frame (the idle sway of a held camera) only edges that
        // run along the pixel grid keep it. Along a slanted edge each texel meets the edge at its own place
        // in the pixel, so the texels' offsets drift apart and the nearest pick steps at a different frame
        // for each: notches along a railing beam, dark blobs on its underside. Those are refetched with the
        // sharp filter instead, as everything off an edge is. Faster slides, pixels that do not slide at
        // all, and the rim of something that moves against its background (the neighbours' vectors
        // differ there) keep the offset as before.
        const bool gridEdge = aniso > 0.45h && abs(eDirVal.y) < 0.12h * aniso;
        if (!still && !wasClipped && (!kEdgeOffsets || aniso > 0.45h || eDirVal.z > 0.01h) && (mvLen < 1e-3f || mvLen > 0.5f || gridEdge || nbrApart)) {   // Claude (62)
            const float hk = saturate(histW / max(totalW, 1e-5f));
            storeDelta = (history.nearest - history.sharp) * half(hk);
            storeOffW  = history.storeOffset * hk;
        }
    } else {
        outTm    = curTm;
        newAccum = max(min(float(sumW), 1.0f), 0.5f);
    }

    outTm = clamp(outTm, half3(0.0h), half3(0.9995h));
    {   // Claude: lossless store (see hist_pack)
        const float dith = fract(52.9829189f * fract(dot(float2(gid), float2(0.06711056f, 0.00583715f))
                                                     + dot(P.jitterOffset, float2(7.13f, 3.71f))));
        half3 storeTm = clamp(outTm + storeDelta, half3(0.0h), half3(0.9995h));
        if (kIdeaDitherStore) {
            // Claude (idea 1): the stored colour is rounded up or down at random, in proportion to where
            // the exact value lies between the two 16-bit steps. Rounded to the nearest step, a settled
            // pixel (24 to 108 frames of weight) ignored every new sample that moved it under half a
            // step, 1 to 5% of its value: neighbours froze at different levels, as fixed grain. Now the
            // average over frames is the exact value. One number for the three channels, new each frame.
            // Only the stored copy; the output below is written from the unrounded blend as before.
            const float3 sF  = clamp((storeFOK ? storeF : float3(outTm)) + float3(storeDelta), float3(0.0f), float3(0.9995f));
            const uint3  eb  = as_type<uint3>(max(sF, float3(6.2e-5f))) & uint3(0x7f800000u);   // 2^-14: the smallest normal half
            const float3 ulp = as_type<float3>(eb - uint3(10u << 23u));                            // one 16-bit step at this value
            const float  dC  = fract(dith + float(P.statSlot) * 0.61803399f);
            storeTm = half3(clamp(sF + (dC - 0.5f) * 0.996f * ulp, float3(0.0f), float3(0.9995f)));
        }
        currHistory.write(half4(storeTm, hist_pack(newAccum, storeOffW, dith)), gid);
        // 29: the smoothing pass's own test (cutK, cutEdge). 30 (audit): on the same values it reads:
        // the render texel under the pixel (rNear is its rc), not this bilinear edge, and a stored weight
        // that may round up one log step (x1.099). Only cut pixels read it, only at sharpness 0.
        if (kCutSmooth && kEmitEdgeTiles && kWriteOutput && newAccum < 1.55f)
            cutVote = length(float2(edgeDir.read(uint2(rNear)).xy)) > 0.5f;
    }

    if (kWriteOutput) {
        float3 outLin   = kHdrInput ? inv_tonemap_hdr(float3(outTm)) : float3(outTm);
        float3 outFinal = min(outLin / max(expScale, 1e-6f), 65504.0f);
        outputColor.write(half4(half3(outFinal), 1.0h), gid);
    }
    } // end if (inDisp)

    if (kEmitEdgeTiles && kWriteOutput && kCutSmooth) {
        // Claude (29, audit): with sharpness 0 the smoothing pass only visits listed tiles, and only
        // outline tiles were listed, so idea 22 never reached a cut edge away from an outline. A tile
        // with one is listed too. Only this pipeline (sharpness 0) pays the barrier; the full-screen
        // pass already visits every pixel.
        if (simd_any(cutVote) && ((tid.y * 16u + tid.x) & 31u) == 0u) tgEdgeVote[tid.y >> 1] = 1u;
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (kEmitEdgeTiles) {
        // When sharpness == 0, indirect edgeSmooth runs exclusively on 3D object outline tiles
        // (eliminating the +1.1ms full-screen post pass on painted panning textures!).
        if (tid.x == 0u && tid.y == 0u) {
            const uint anyE = tgEdgeVote[0] | tgEdgeVote[1] | tgEdgeVote[2] | tgEdgeVote[3];
            if (kWriteOutput) {
                // Indirect edgeSmooth-only mode (sharpness == 0): append active outline tile to list.
                if (anyE != 0u) {
                    uint idx = atomic_fetch_add_explicit(&indirectArgs[0], 1u, memory_order_relaxed);
                    edgeTiles[idx] = (tgid.x & 0xFFFFu) | (tgid.y << 16);
                }
            } else {
                // Full-screen sharpen mode (sharpness > 0): write 1-word per-tile outline flag (no atomics!).
                uint tileCols = (P.displaySize.x + 15u) >> 4;
                edgeTiles[tgid.y * tileCols + tgid.x] = anyE;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Pass 3 (post pass): MTSR's sharpening and edge smoothing (16x16 TG, 2 pixels per thread)
// Claude: ported from MTSR's tsr_sharpen (its brightness-only path, v37-v77), replacing the
// motion-aligned RCAS. Reads historyTex[cur], which is already tonemapped (the same c / (1 + max)
// tonemap as MTSR's), so every value below is MTSR's to the same scale. MTSR's edge
// smoothing runs here too, on outline tiles, along the 3x3's direction joined with pass 1's
// render-resolution one.
//   - strength follows how settled the pixel is (moving .. still gain) and the blur the
//     reconstruction left on it (a fresh pixel is up to upscale^2 blurrier)
//   - nothing under the noise floor (grain), more on faint texture, less on strong edges
//   - lone spikes and bright sparks are not sharpened
//   - eight-tap ring; across a clear line only its two sides count, and the push across is worked
//     out on the line's own average, so detail along the line is not multiplied
//   - AMD's RCAS limiter on brightness, then bright-ring (2x and up) and dark-rim limits, and a
//     ceiling so no channel is pushed into a firefly; hue kept, each channel scaled in linear light
// ---------------------------------------------------------------------------

constant half kShCeilH     = 0.99h;
constant half kShDiagH     = 0.5h;
// Claude: the sharpen noise floor now scales with brightness (noiseLo / noiseHi in sh_process_pixel).
constant half kShTexBoostH = 0.7h,  kShEdgeCutH = 0.75h;   // Claude (62, 68): was 1.35, then 1.15: more than the reference's texture; 1.15 still drew settled busy texture 8 % too strong
constant half kShBoxTexH = 0.2h;    // Claude (69): texture on a box-settled history (detail kept x1.00 at 2x and 3x)
constant half kShPanTexH   = 0.25h;                           // Claude (68): strength left on texture over a short history
constant half kShFaintH    = 0.35h;                          // Claude (64): strength left on faint fine grain
constant half kShEdgeLoH   = 0.2h,   kShEdgeHiH  = 0.5h;
constant half kShDarkRimH  = 0.5h;
constant half kShSpikeH    = 0.5h;

// Native FP16 brightness remap from auto-exposure key (0.22) to MTSR's 0.5 working key.
// Un-remapped rawOwn is preserved for flat / ratio==1 pass-through so bright HDR highlights never
// suffer unnecessary 2.27x FP16 compression near 1.0h.
static inline half3 sh_toMtsr(half3 t, half k, half km1)
{
    return (kHdrInput && k != 1.0h) ? t * (k / fma(km1, max(t.r, max(t.g, t.b)), 1.0h)) : t;
}

// Scalar-scaled (luma, peak) remap for tile loads: avoids scaling all 3 RGB channels twice.
static inline half2 sh_ymToMtsr(half3 raw, half3 kYh, half k, half km1)
{
    const half  m  = max(raw.r, max(raw.g, raw.b));
    const half2 ym = half2(dot(raw, kYh), m);
    return (kHdrInput && k != 1.0h) ? (ym * (k / fma(km1, m, 1.0h))) : ym;
}

static inline void sh_writeTm(texture2d<half, access::write> out, uint2 gid, half3 tm, float expScale)
{
    float3 lin = kHdrInput ? inv_tonemap_hdr(float3(tm)) : float3(tm);
    out.write(half4(half3(min(lin / max(expScale, 1e-6f), 65504.0f)), 1.0h), gid);
}

static inline void sh_process_pixel(
    uint2 gid,
    half4 rawOwn4,
    half2 ymOwn,
    half2 ymN, half2 ymS, half2 ymW, half2 ymE,
    half  yNW, half  yNE, half  ySW, half  ySE,
    bool  tgHasOutline,
    float expScale,
    float expScaleRaw,
    half  shKeyH,
    half  shKeyM1H,
    float2 invDisp,
    texture2d<half, access::sample> inTm,
    texture2d<half, access::write>  outputColor,
    texture2d<half, access::sample> edgeDir,
    constant SharpenParams&         P)
{
    const half3 kYh = half3(0.25h, 0.5h, 0.25h);
    const half3 rawOwn = rawOwn4.rgb;
    const float2 ownOff = history_offset(rawOwn4.a);
    const float nAccDec = history_weight(rawOwn4.a);
    half  yc   = ymOwn.x;
    half  mOwn = ymOwn.y;

    const half yN = ymN.x, yS = ymS.x, yW = ymW.x, yE = ymE.x;
    half yn = yN, ys = yS, yw = yW, ye = yE;

    // Flat early-out: under noise floor with no edge contrast, or a spread the output cannot show.
    const half hi5 = max(max(max(yN, yS), max(yW, yE)), yc);
    const half lo5 = min(min(min(yN, yS), min(yW, yE)), yc);
    const half ySpread = hi5 - lo5;
    // Claude: noise floor scaled with brightness (Weber); equals the old 0.003/0.008 at yc = 0.34.
    // Dither and banding noise also grow with brightness here, so dark detail is no longer muted
    // as noise and grain on bright surfaces is no longer boosted.
    const half noiseLo = 0.0018h + 0.0035h * yc;
    const half noiseHi = 0.0045h + 0.0090h * yc;
    {
        const bool quiet = (ySpread <= noiseLo) &&!(tgHasOutline && ySpread > 0.08h * (hi5 + 0.02h));
        if (quiet || float(ySpread) <= float(yc) * ((1.0f / 16384.0f) * (1.0f - float(yc)))) {
            if (!kIndirectTiles) sh_writeTm(outputColor, gid, rawOwn, expScaleRaw);
            return;
        }
    }
    half3 c = half3(0.0h);
    half3 cRaw = rawOwn;   // Claude (84): the smoothed colour in the history's own key (see the walk)

    // Clear line or edge: pre-check 3x3 contrast before SH_CELL + zero-sqrt half-angle trig identity!
    half acrossK = 0.0h, lineK = 0.0h, yAl = 0.0h, yBl = 0.0h, stairCalm = 0.0h;
    bool smoothedPixel = false;
    bool ridge = false;   // Claude: 1-px line (both across-stroke sides on the same side of yc)
    bool ridgeX = false;  // Claude (69): the line runs up and down (its two sides are the pixels left and right)
    half yAcross = 0.0h;  // Claude (69): mean brightness of the two pixels across a one-pixel line
    half clearLn = 0.0h;  // Claude (68): how clear and straight the edge is over a wider window (pass 1's tensor)
    if (ySpread > 0.08h * (hi5 + 0.02h))
    {
        const half hi = max(hi5, max(max(yNW, yNE), max(ySW, ySE)));
        const half lo = min(lo5, min(min(yNW, yNE), min(ySW, ySE)));
        const half relEdge = (hi - lo) / (hi + 0.02h);
        if (relEdge > 0.12h)
        {
            const half dW = yc - yW, dE = yE - yc, dN = yc - yN, dS = yS - yc;
            // Claude: gradients in units of the local contrast (was x8): coh and tRatio don't depend on
            // scale, but x8 overflowed half in diff*diff + b2*b2 on edges above ~0.71 contrast (inf ->
            // tRatio 0, every strong diagonal read as axis-aligned). Now |g| <= 2, the sum <= 1280.
            const half gS  = 1.0h / max(hi - lo, 1.0e-3h);
            const half gx0 = gS * ((yN - yNW) + dW), gy0 = gS * ((yW - yNW) + dN);
            const half gx1 = gS * ((yNE - yN) + dE), gy1 = gS * (dN + (yE - yNE));
            const half gx2 = gS * (dW + (yS - ySW)), gy2 = gS * ((ySW - yW) + dS);
            const half gx3 = gS * (dE + (ySE - yS)), gy3 = gS * (dS + (ySE - yE));
            const half jxx = gx0 * gx0 + gx1 * gx1 + gx2 * gx2 + gx3 * gx3;
            const half jyy = gy0 * gy0 + gy1 * gy1 + gy2 * gy2 + gy3 * gy3;
            const half jxy = gx0 * gy0 + gx1 * gy1 + gx2 * gy2 + gx3 * gy3;

            const half diff   = jxx - jyy;
            const half b2     = 2.0h * jxy;
            const half tr     = jxx + jyy + 1.0e-4h;
            const half rawLen = sqrt(diff * diff + b2 * b2);
            const half coh    = rawLen / tr;
            const half edge   = smoothstep(0.45h, 0.85h, coh) * smoothstep(0.12h, 0.35h, relEdge);
            if (edge > 0.0h)
            {
                // Exact half-angle identity: |tan theta| (or |cot theta|) = |b2| / (rawLen + |diff|),
                // eliminating 2 sqrts, copysign, and invMaxN division!
                const half tRatio = abs(b2) / max(rawLen + abs(diff), 1.0e-4h);
                const bool xDom   = (diff >= 0.0h);
                const bool posY   = (b2 > 0.0h);

                half yA, yB;
                if (xDom) {
                    yA = mix(yE, posY ? ySE : yNE, tRatio);
                    yB = mix(yW, posY ? yNW : ySW, tRatio);
                    if (kDoSharpen) {
                        yAl = mix(yS, posY ? ySW : ySE, tRatio);
                        yBl = mix(yN, posY ? yNE : yNW, tRatio);
                    }
                } else {
                    yA = posY ? mix(yS, ySE, tRatio) : mix(yN, yNE, tRatio);
                    yB = posY ? mix(yN, yNW, tRatio) : mix(yS, ySW, tRatio);
                    if (kDoSharpen) {
                        yAl = posY ? mix(yW, ySW, tRatio) : mix(yE, ySE, tRatio);
                        yBl = posY ? mix(yE, yNE, tRatio) : mix(yW, yNW, tRatio);
                    }
                }
                if (kDoSharpen) {
                    lineK   = edge;
                    acrossK = edge;
                    // Calm painted-line sharpening with 1 multiply (zero texture reads / zero walk!)
                    if (kDoEdgeSmooth && P.edgeSmooth > 0.0f) {
                        stairCalm = 0.8h * half(P.edgeSmoothTex) * edge;
                    }
                }

                // Outline-gated edge smoothing: 100% uniform skip on non-outline tiles!
                // Claude (22, from TSR's anti-aliasing of rejected pixels): a pixel whose history was just cut
                // holds one frame of render-grid samples, so its edges show the render grid's stairs for the
                // next few frames, on any edge, not only outlines. It gets the same walk, at full strength.
                // A cut stores about 1 frame (history weight 0 plus this frame's); a pan's capped history
                // stores about 3 and a changed block's at least 2, so neither is touched.
                const half cutK = kCutSmooth ? half(1.0f - smoothstep(1.05f, 1.4f, nAccDec)) : 0.0h;
                if (kDoEdgeSmooth && (tgHasOutline || cutK > 0.0h || (kAllEdgeSmooth && kDoSharpen)) && P.edgeSmooth > 0.0f) {
                    // Claude (68): read between the four render texels around the pixel, at its own place in
                    // the render picture. The nearest texel changes with the jitter, so on busy texture the
                    // clear-edge walk came and went from frame to frame in a still view: flicker.
                    // At Native the pixel has one texel of its own, which is read as it is.
                    constexpr sampler edgeSamp(coord::pixel, address::clamp_to_edge, filter::linear);
                    const half4 eAux    = edgeDir.sample(edgeSamp, clamp((float2(gid) + 0.5f) * P.invScale + P.jitterOffset * saturate(4.0f * (P.upscale - 1.0f)), float2(0.5f), float2(P.renderMax) + 0.5f), level(0));   // .xy: render-res edge tensor, .z: outline
                    const half  outlineRaw = tgHasOutline ? saturate(eAux.z) : 0.0h;
                    // 22: only clear, straight edges (the render-res tensor's strength, .xy length): fine texture
                    // in a cut area has weak, scattered direction and was worn down by the walk.
                    const half  cutEdge    = cutK * smoothstep(0.5h, 0.8h, length(eAux.xy));
                    const half  outline    = max((outlineRaw >= 0.5h) ? outlineRaw : 0.0h, cutEdge);   // 22: or a cut
                    // 59: any clear, straight edge (same strength test as 22's). Only with sharpening (always on
                    // in the game hook): without it the walk alone dimmed the bright side of settled edges.
                    clearLn = smoothstep(0.5h, 0.8h, length(eAux.xy));
                    const half  clearEdge  = (kAllEdgeSmooth && kDoSharpen) ? kAllEdgeK * clearLn : 0.0h;
                    if (outline > 0.0h || clearEdge > 0.0h) {
                        // Claude (MTSR v66): settled still pixels already have edges built from real samples;
                        // smoothing them every frame only wore outlines down. Fades out over the last quarter
                        // of the accumulation cap (only resting pixels reach it). The sharpening still gives
                        // up its share (stairCalm).
                        // The stored frame count is dithered between two levels 10% apart, so a pixel at
                        // the cap counts as settled on both of them (the fade does not flip frame to frame).
                        const float histK = saturate(nAccDec * 1.11f / P.maxAccum);
                        // 59: the clear-edge share comes in after about 5 frames of history (full by 13 at 2x); short
                        // history (a cut, a capped history) keeps the outline and cut walks alone, as before.
                        const half  settledK = half(saturate((histK - 0.1f) * 5.0f));
                        const half  sm    = half(P.edgeSmooth) * edge * max(outline * half(1.0f - saturate((histK - 0.75f) * 4.0f)), clearEdge * settledK);
                        stairCalm = max(stairCalm, 0.8h * outline * edge);
                        if (sm > 0.0h) {
                            // Claude (MTSR): direction from this 3x3 plus pass 1's render-res tensor, whose wider
                            // window is steadier on shallow edges. Both are double-angle vectors, so they add.
                            // It joins in only where it agrees with the 3x3's own (full within 30 degrees, none
                            // from 45): the stop band below is built from the 3x3's edge, so a walk along another
                            // edge (a line meeting the outline, a corner) crossed this one and was never stopped.
                            const float  lx    = float(diff) / float(tr), ly = float(b2) / float(tr);
                            const float  ex    = float(eAux.x), ey = float(eAux.y);
                            const float  agree = saturate(4.0f * (lx * ex + ly * ey) / max(lx * lx + ly * ly + ex * ex + ey * ey, 1.0e-4f));
                            const float  vx    = lx + ex * agree;
                            const float  vy    = ly + ey * agree;
                            const float  tRw   = abs(vy) / max(sqrt(vx * vx + vy * vy) + abs(vx), 1.0e-4f);
                            const float  sgnB  = (vy > 0.0f) ? 1.0f : -1.0f;
                            const float2 ta    = (vx >= 0.0f) ? float2(-sgnB * tRw, 1.0f) : float2(-sgnB, tRw);
                            const float  rMaxR = (edge > 0.75h) ? 8.0f : 4.0f;
                            // Claude (MTSR v61): only outlines with little history still show the render grid's
                            // stairs (upscale x longer); settled ones reach half a display stair as before.
                            const float  grid  = 1.0f + (P.upscale - 1.0f) * (1.0f - histK);
                            const int    reach = int(clamp(rint(0.5f * grid / max(min(abs(ta.x), abs(ta.y)), 0.0625f)), 1.0f, rMaxR));
                            const half   bLo   = min(min(yA, yB), yc), bHi = max(max(yA, yB), yc);
                            const half   margin = 0.25h * (bHi - bLo) + 0.01h;
                            const half   tent  = half(1.0f / float(reach + 1));
                            constexpr sampler walkSamp(coord::normalized, address::clamp_to_edge, filter::linear);
                            const half3 cOwn = sh_toMtsr(rawOwn, shKeyH, shKeyM1H);
                            half3 sum = cOwn;
                            half3 sumRaw = rawOwn;   // Claude (84): the same average in the history's own key
                            half  cnt = 1.0h;
                            int   stepsNeg = 0, stepsPos = 0;
                            for (int side = -1; side <= 1; side += 2) {
                                int steps = 0;
                                for (int k = 1; k <= reach; ++k) {
                                    const float2 q  = float2(gid) + float(side * k) * ta;
                                    const half3  tR = inTm.sample(walkSamp, (q + 0.5f - ownOff) * invDisp, level(0)).rgb;
                                    const half3  t  = sh_toMtsr(tR, shKeyH, shKeyM1H);
                                    const half   yt = dot(t, kYh);
                                    if (yt < bLo - margin || yt > bHi + margin) break;
                                    const half wt = 1.0h - half(k) * tent;
                                    sum += t * wt;
                                    sumRaw += tR * wt;
                                    cnt += wt;
                                    ++steps;
                                }
                                if (side < 0) stepsNeg = steps; else stepsPos = steps;
                            }
                            // Preserve sharp 90-deg corners / T-junctions where one walk side terminates immediately.
                            const half cornerK = (min(stepsNeg, stepsPos) == 0) ? 0.25h : 1.0h;
                            c    = mix(cOwn, sum / cnt, sm * cornerK);
                            // Claude (84): written from this one. With the game-key remap (shKey 2.27) a history
                            // at its 0.9995 ceiling becomes 0.99979 and rounds to 1.0 in 16 bits, so the light
                            // rebuilt from c was up to 14x too bright (sparkles on lamp and sun edges)
                            cRaw = mix(rawOwn, sumRaw / cnt, sm * cornerK);
                            yc   = dot(c, kYh);
                            mOwn = max(c.r, max(c.g, c.b));
                            smoothedPixel = true;
                        }
                    }
                }
                if (kDoSharpen) {
                    yn = mix(yN, yA, edge); yw = mix(yW, yA, edge);
                    ys = mix(yS, yB, edge); ye = mix(yE, yB, edge);
                    ridge = (yA - yc) * (yB - yc) > 0.0h;
                    ridgeX = xDom;
                    yAcross = 0.5h * (yA + yB);
                }
            }
        }
    }

    if (!kDoSharpen) {
        if (smoothedPixel) {
            sh_writeTm(outputColor, gid, cRaw, expScaleRaw);
        } else if (!kIndirectTiles) {
            sh_writeTm(outputColor, gid, rawOwn, expScaleRaw);
        }
        return;
    }

    // Native FP16 RCAS sharpening (2x ALU rate on Apple M4; only final HDR divide in FP32!)
    const float nAcc   = nAccDec;
    const half  settle = half(saturate((nAcc - 3.0f) * (1.0f / 9.0f)));
    const half  ramp   = half(saturate(max(nAcc - 1.0f, 0.0f) * 0.25f));
    const half  blur   = 1.0h / mix(half(1.0f / P.blurFresh), 1.0h, ramp);
    half gain = half(P.sharpness) * mix(half(P.gainMoving), half(P.gainStill), settle) * blur;
    if (kMotionDetail > 0.0h && !ridge) {
        // Claude (18, from MTSRGem; there it ran only with sharpening off, here sharpening is always on):
        // the displayed history is lined up from its stored offset by one bilinear fetch, which blurs it
        // by that offset (a texel on the grid, still or whole-pixel moves, is not blurred). That share is
        // put back as extra sharpening strength, so it passes the spike, noise-floor and fresh-jag gates
        // below. As a separate push it skipped them and drove lone noisy pixels in see-through steam
        // to the 3x3 minimum: dark grain.
        const half resOff = half(saturate(2.0f * max(abs(ownOff.x), abs(ownOff.y))));
        gain *= 1.0h + kMotionDetail * resOff * ramp;
    }

    const half lineT = ridge ? 1.0h : smoothstep(0.5h, 0.95h, lineK) * clearLn;   // a one-pixel line or a clear straight edge
    const half mn9 = min(min(yn, ys), min(yw, ye));
    const half mx9 = max(max(yn, ys), max(yw, ye));
    const half hi9 = max(mx9, yc);
    const half lo9 = min(mn9, yc);
    const half r9  = hi9 - lo9;
    {
        // Claude: on a 1-px line the swapped-in across-stroke neighbours make it look like a lone dot
        // (spike 1). Test lines on the original neighbours instead: a line scores 0.5, a dot still 1;
        // step edges keep the swapped test, as before.
        const half spike = ridge ? saturate(abs(0.25h * (yN + yS + yW + yE) - yc) / max(ySpread, 1.0e-4h))
                                 : saturate(abs(0.25h * (yn + ys + yw + ye) - yc) / max(r9, 1.0e-4h));
        gain *= 1.0h - max(kShSpikeH, smoothstep(0.45h, 0.7h, mOwn)) * spike;
        const half tE = saturate((r9 - kShEdgeLoH * (hi9 + 0.02h)) / ((kShEdgeHiH - kShEdgeLoH) * (hi9 + 0.02h)));
        // Claude (69): a history long enough to be box-settled (kSettledBox) already holds nine tenths of
        // the true picture's fine detail, so texture there needs a third of the strength to reach it.
        const half texH = mix(kShTexBoostH, kShBoxTexH, half(saturate((nAcc - 12.0f) * (1.0f / 3.0f))));
        gain *= saturate((r9 - noiseLo) / (noiseHi - noiseLo)) * mix(mix(texH, 1.0h, lineT), kShEdgeCutH, tE);
        // Back off blurFresh boost on jagged/unaligned fresh pixels (#6); settled & clean lines untouched.
        // Claude (76): also on very bright edges (lights, beams), straight ones too: there the boost drew
        // each frame's own jitter steps at full strength on pixels that keep no history: flicker.
        const half brightFresh = smoothstep(0.65h, 0.82h, max(mOwn, hi9));
        const half jagFresh = (1.0h - ramp) * saturate(max(max(spike * 1.5h, tE * (1.0h - lineK)), tE * brightFresh));
        gain *= mix(1.0h, 1.0h / max(blur, 1.0h), jagFresh * 0.75h);
    }
    // Claude (68): texture on a history that is still short (a sliding view holds about three frames of
    // it) is half picture, half the grain of too few samples, and sharpening draws both stronger: busy
    // walls and bark came out with more fine contrast than the true picture has (1.13 of it), most of it
    // grain. There the strength falls to kShPanTexH. Clear lines and edges (lineK) keep all of it, and so
    // does a settled history.
    gain *= mix(kShPanTexH, 1.0h, max(saturate(3.0h * settle), lineT));
    gain = min(gain, 1.0h) * (1.0h - stairCalm);
    {
        // Claude (64): faint fine grain (a lit concrete wall, plaster: a spread under a tenth of the
        // brightness) got the strongest sharpening of all, because the limiter below allows the full
        // lobe where nothing is near black or white. That drew the grain a sixth stronger than it is and
        // tripled the reconstruction's own small errors: mottle on flat lit surfaces. There the strength
        // falls to kShFaintH, which draws the grain as strong as it is. Not on a pixel the history had
        // to slide into place this frame: that fetch blurs it, and the full strength puts that back.
        const half faint = 1.0h - smoothstep(0.03h, 0.10h, r9 / (hi9 + 0.02h));
        const half slid  = saturate(2.0h * half(max(abs(ownOff.x), abs(ownOff.y))));
        gain *= 1.0h - (1.0h - kShFaintH) * faint * (1.0h - slid);
    }
    if (gain <= 0.0h) {
        if (smoothedPixel) sh_writeTm(outputColor, gid, cRaw, expScaleRaw);
        else               sh_writeTm(outputColor, gid, rawOwn, expScaleRaw);
        return;
    }

    const half mX      = max(mOwn, max(max(ymN.y, ymS.y), max(ymW.y, ymE.y)));
    const half brightK = smoothstep(0.45h, 0.75h, max(hi9, mX));

    const half dW     = kShDiagH * (1.0h - acrossK);
    const half rS     = 1.0h / (1.0h + dW);
    const half hitMin = lo9 / (4.0h * mx9 + 1.0e-4h);
    const half hitMax = (kShCeilH - min(hi9, kShCeilH)) / min(4.0h * mn9 - 4.0h * kShCeilH - 1.0e-4h, -1.0e-4h);
    const half lobe   = max(-0.1875h, min(max(-hitMin, hitMax), 0.0h)) * gain;
    const half ring   = (yn + ys + yw + ye + dW * (yNW + yNE + ySW + ySE)) * rS;
    const half invDen = 1.0h / (4.0h * lobe + 1.0h);
    half ySh = (lobe * ring + yc) * invDen;
    if (lineK > 0.0h)
    {
        const half yLine = (yc + yAl + yBl) * (1.0h / 3.0h);
        ySh = mix(ySh, yc + (lobe * ring + yLine) * invDen - yLine, lineK);
    }
    if (kLineStepMax > 0.0h && ridge && lineK > 0.0h) {
        // Claude (69): sharpening adds at most half of a one-pixel line's own contrast against the two
        // pixels across it, and nothing on a settled line at Native, which is already exact (still
        // lines there came out 1.08 of their true strength; 3x lines with a short jitter cycle 1.34).
        const half dA   = yc - yAcross;
        const half capG = mix(kLineStepMax, 1.0h, settle * half(1.0f - saturate(4.0f * (P.upscale - 1.0f))));
        if ((ySh - yAcross) * dA > capG * dA * dA) ySh = yAcross + capG * dA;
    }
    {
        // Claude (57): the result stays inside the neighbours' range. Only a pixel the history had to slide
        // into place this frame (one bilinear fetch, which blurs it by its offset) may still go past it, by
        // that share, as before: there the push past the range puts back what the slide took.
        const half slideK = kNoHalo ? saturate(2.0h * half(max(abs(ownOff.x), abs(ownOff.y)))) : 1.0h;
        // Claude (58): a texture speck (brighter or darker than all four neighbours) may go past them by
        // kTexOvershoot of how far it already stands out, so texture keeps its punch. A pixel beside an edge or
        // on a line always has a neighbour level with it (room 0), so no line is drawn beside edges.
        // Claude (62): lines only, until the pixel has settled (see kLinePushOnly)
        const half pushK  = !kLinePushOnly ? 1.0h : (ridge ? half(1.0f - saturate((nAcc - 16.0f) * 0.125f)) : 0.0h);
        const half upRoom = kNoHalo ? kTexOvershoot * pushK * max(yc - mx9, 0.0h) : 0.0h;
        const half dnRoom = kNoHalo ? kTexOvershoot * pushK * max(mn9 - yc, 0.0h) : 0.0h;
        // Claude (83): both sides keep the same share past the range. The bright side kept 0.75 (ringLimit 0.25
        // from 2x, all of it below 1.75x) and the dark side 0.5, so every slid textured pixel came out a little
        // brighter on average: Alan Wake 2 at 3x ran 2-5 % brighter than MetalFX, most in the shadows.
        ySh -= mix(1.0h, max(max(half(P.ringLimit), kShDarkRimH), brightK), slideK) * max(ySh - (hi9 + upRoom), 0.0h);
        ySh += mix(1.0h, max(kShDarkRimH, brightK),       slideK) * max((lo9 - dnRoom) - ySh, 0.0h);
    }
    // Claude (69): a one-pixel line holds a part of the line's colour and a part of what is behind it.
    // Sharpening scaled its three channels by one factor, so the line got its full contrast but kept
    // the hue of the blend: a dark wire on a blue sky stayed bluish (0.6 to 0.8 of its own colour).
    // Here the pixel is moved along the line from the colour behind it (the two pixels beside the
    // stroke) through its own colour, by the same step in brightness: all three channels get the
    // contrast the luma got.
    if (kLineColour && ridge && lineK > 0.0h && ySh != yc && brightK < 0.5h) {
        const int2  mc = int2(P.displaySize) - 1;
        const int2  dS = ridgeX ? int2(1, 0) : int2(0, 1);
        const half3 bgA = sh_toMtsr(sh_hist_px(inTm, int2(gid) + dS, mc, invDisp).rgb, shKeyH, shKeyM1H);
        const half3 bgB = sh_toMtsr(sh_hist_px(inTm, int2(gid) - dS, mc, invDisp).rgb, shKeyH, shKeyM1H);
        const half3 bg  = 0.5h * (bgA + bgB);
        const half  yBg = dot(bg, kYh);
        const half  dY  = yc - yBg;
        if (abs(dY) > 0.02h * (yc + yBg) + 0.004h && min((yAl - yBg) * dY, (yBl - yBg) * dY) > 0.5h * dY * dY
            && abs(dot(bgA - bgB, kYh)) < 0.5h * abs(dY)) {   // a line on one background, not the rim between two
            const half3 cOwn = smoothedPixel ? c : sh_toMtsr(rawOwn, shKeyH, shKeyM1H);
            const half  g    = clamp((ySh - yBg) / dY, 1.0h, mix(kLineColourMax, 1.0h, settle * half(1.0f - saturate(4.0f * (P.upscale - 1.0f)))));
            half3 o = max(bg + g * (cOwn - bg), half3(0.0h));
            const half oPk = max(o.r, max(o.g, o.b));
            if (oPk > kShCeilH) o *= kShCeilH / oPk;
            sh_writeTm(outputColor, gid, o, expScale);
            return;
        }
    }
    const half capM  = min(mix(kShCeilH, mX, brightK), kShCeilH);
    const half ratio = yc > 1.0e-4h ? min(max(ySh, 0.0h) / yc, max(capM / max(mOwn, 1.0e-4h), 1.0h)) : 1.0h;
    if (ratio == 1.0h) {
        if (smoothedPixel) sh_writeTm(outputColor, gid, cRaw, expScaleRaw);
        else               sh_writeTm(outputColor, gid, rawOwn, expScaleRaw);
        return;
    }
    if (!kHdrInput) {
        sh_writeTm(outputColor, gid, (smoothedPixel ? c : rawOwn) * ratio, smoothedPixel ? expScale : expScaleRaw);
        return;
    }
    // Claude (40): one scale for the three channels, so the hue is kept. The curve divides by the
    // brightest channel, so its inverse must too; the inverse here used each channel's own value, and a
    // brighter or darker result changed the balance of the channels (orange went redder on the bright
    // side of an edge, greyer on the dark side). The brightest channel gets the same value as before.
    // Claude (83): sharpening moves the tonemapped value by the same step up as down, but the inverse curve
    // is steeper above, so a step up added more light than the same step down took away: sharpened texture
    // came out brighter on average (Alan Wake 2: 2-5 % brighter than MetalFX). A brightened pixel now gains
    // exactly the light a darkened one would lose for the same step (the mirror of the step down), so the
    // light is kept. Darkened pixels are unchanged.
    // Claude (84): a smoothed pixel too, from its colour in the history's own key (cRaw): the remapped c
    // loses the brightest values to 16-bit rounding (see the walk).
    {
        // Exact algebraic cancellation of kShKey: skips sh_toMtsr(rawOwn) and preserves FP16 highlight precision.
        const float3 rf  = float3(smoothedPixel ? cRaw : rawOwn);
        const float  mR  = max(rf.r, max(rf.g, rf.b));
        const float  r   = float(ratio);
        const float  r2  = 2.0f - r;   // Claude (83): see above
        const float  k   = (r > 1.0f) ? (2.0f / max(1.0f - mR, 1.5e-5f) - r2 / max(1.0f - mR + P.shKey * mR * (1.0f - r2), 1.5e-5f))
                                      : (r / max(1.0f - mR + P.shKey * mR * (1.0f - r), 1.5e-5f));
        const float3 lin = rf * k;
        outputColor.write(half4(half3(min(lin / max(expScaleRaw, 1e-6f), 65504.0f)), 1.0h), gid);
    }
}

kernel void neon_sharpen(
    texture2d<half, access::sample> inTm        [[texture(0)]], // historyTex[cur] (tonemapped + accum)
    texture2d<half, access::write>  outputColor [[texture(1)]],
    texture2d<half, access::sample> edgeDir     [[texture(2)]], // render res: .z = object outline (pass 1)
    constant SharpenParams&         P           [[buffer(0)]],
    const device float4*            exposure    [[buffer(1)]],
    const device uint*              edgeTiles   [[buffer(2), function_constant(kHasEdgeTiles)]],
    uint2 gidIn  [[thread_position_in_grid]],
    uint2 tid    [[thread_position_in_threadgroup]],
    uint2 tgidIn [[threadgroup_position_in_grid]])
{
    const half3  kYh         = half3(0.25h, 0.5h, 0.25h);
    const int2   maxCoord    = int2(P.displaySize) - 1;
    const float  expScaleRaw = kHdrInput ? exposure[2u * P.statSlot].x : 1.0f;
    const half   shKeyH      = kHdrInput ? half(P.shKey) : 1.0h;
    const half   shKeyM1H    = shKeyH - 1.0h;
    const float  expScale    = kHdrInput ? (expScaleRaw * P.shKey) : 1.0f;
    const float2 invDisp     = 1.0f / float2(P.displaySize);

    if (kIndirectTiles) {
        // Indirect edgeSmooth-only mode (16x8 TG, 1:1 with neon_reconstruct active outline tiles)
        threadgroup half2 ymTile8[10][18];
        uint packed = edgeTiles[tgidIn.x];
        uint2 tgid  = uint2(packed & 0xFFFFu, packed >> 16);
        uint2 gid   = tgid * uint2(16u, 8u) + tid;
        int2  base  = int2(tgid * uint2(16u, 8u)) - 1;

        half4 own = sh_hist_px(inTm, int2(gid), maxCoord, invDisp);   // Claude: lined-up history
        const half2 ymOwn = sh_ymToMtsr(own.rgb, kYh, shKeyH, shKeyM1H);
        ymTile8[tid.y + 1u][tid.x + 1u] = ymOwn;

        const uint flatTid = tid.y * 16u + tid.x;
        if (flatTid < 52u) {
            uint tx, ty;
            if (flatTid < 36u) {
                ty = (flatTid < 18u) ? 0u : 9u;
                tx = (flatTid < 18u) ? flatTid : (flatTid - 18u);
            } else {
                tx = (flatTid < 44u) ? 0u : 17u;
                ty = (flatTid < 44u) ? (flatTid - 35u) : (flatTid - 43u);
            }
            const half3 bRaw = sh_hist_px(inTm, base + int2(int(tx), int(ty)), maxCoord, invDisp).rgb;
            ymTile8[ty][tx] = sh_ymToMtsr(bRaw, kYh, shKeyH, shKeyM1H);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (gid.x >= P.displaySize.x || gid.y >= P.displaySize.y) return;

        const uint lx = tid.x + 1u, ly = tid.y + 1u;
        sh_process_pixel(gid, own, ymOwn,
                         ymTile8[ly - 1u][lx], ymTile8[ly + 1u][lx], ymTile8[ly][lx - 1u], ymTile8[ly][lx + 1u],
                         ymTile8[ly - 1u][lx - 1u].x, ymTile8[ly - 1u][lx + 1u].x,
                         ymTile8[ly + 1u][lx - 1u].x, ymTile8[ly + 1u][lx + 1u].x,
                         true, expScale, expScaleRaw, shKeyH, shKeyM1H, invDisp, inTm, outputColor, edgeDir, P);
        return;
    }

    // Full-screen sharpen mode: 16x16 TG processing 32x16 pixels (2 horizontal pixels per thread!):
    //   - Border overhead drops to 19.5% (100 border / 512 interior vs 40.6% in 16x8!)
    //   - Neighboring pixel pairs share 6 of 9 ymTile values in registers!
    threadgroup half2 ymTile32[18][34];
    bool tgHasOutline = false;
    if (kDoEdgeSmooth) {
        uint tileCols16 = (P.displaySize.x + 15u) >> 4;
        uint tileRows8  = (P.displaySize.y + 7u)  >> 3;
        uint cx0 = tgidIn.x * 2u, cx1 = min(cx0 + 1u, tileCols16 - 1u);
        uint ry0 = tgidIn.y * 2u, ry1 = min(ry0 + 1u, tileRows8  - 1u);
        tgHasOutline = ((edgeTiles[ry0 * tileCols16 + cx0] | edgeTiles[ry0 * tileCols16 + cx1] |
                         edgeTiles[ry1 * tileCols16 + cx0] | edgeTiles[ry1 * tileCols16 + cx1]) != 0u);
    }

    const int2 base = int2(tgidIn * uint2(32u, 16u)) - 1;
    const uint x0   = tgidIn.x * 32u + tid.x * 2u;
    const uint y0   = tgidIn.y * 16u + tid.y;
    const uint lx0  = tid.x * 2u + 1u;
    const uint ly   = tid.y + 1u;

    half4 own0 = sh_hist_px(inTm, int2(int(x0),      int(y0)), maxCoord, invDisp);   // Claude: lined-up history
    half4 own1 = sh_hist_px(inTm, int2(int(x0 + 1u), int(y0)), maxCoord, invDisp);
    const half2 ym0 = sh_ymToMtsr(own0.rgb, kYh, shKeyH, shKeyM1H);
    const half2 ym1 = sh_ymToMtsr(own1.rgb, kYh, shKeyH, shKeyM1H);
    ymTile32[ly][lx0]      = ym0;
    ymTile32[ly][lx0 + 1u] = ym1;

    const uint flatTid = tid.y * 16u + tid.x;
    if (flatTid < 100u) {
        uint tx, ty;
        if (flatTid < 68u) {
            ty = (flatTid < 34u) ? 0u : 17u;
            tx = (flatTid < 34u) ? flatTid : (flatTid - 34u);
        } else {
            tx = (flatTid < 84u) ? 0u : 33u;
            ty = (flatTid < 84u) ? (flatTid - 67u) : (flatTid - 83u);
        }
        const half3 bRaw = sh_hist_px(inTm, base + int2(int(tx), int(ty)), maxCoord, invDisp).rgb;
        ymTile32[ty][tx] = sh_ymToMtsr(bRaw, kYh, shKeyH, shKeyM1H);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (y0 >= P.displaySize.y) return;

    // Load shared 4x3 strip once into registers for both pixels (saves 6 TG SRAM loads per pair!)
    const half2 ymN0 = ymTile32[ly - 1u][lx0],      ymN1 = ymTile32[ly - 1u][lx0 + 1u];
    const half2 ymS0 = ymTile32[ly + 1u][lx0],      ymS1 = ymTile32[ly + 1u][lx0 + 1u];
    const half2 ymW0 = ymTile32[ly     ][lx0 - 1u], ymE1 = ymTile32[ly     ][lx0 + 2u];
    const half  yNW0 = ymTile32[ly - 1u][lx0 - 1u].x, yNE1 = ymTile32[ly - 1u][lx0 + 2u].x;
    const half  ySW0 = ymTile32[ly + 1u][lx0 - 1u].x, ySE1 = ymTile32[ly + 1u][lx0 + 2u].x;

    if (x0 < P.displaySize.x) {
        sh_process_pixel(uint2(x0, y0), own0, ym0,
                         ymN0, ymS0, ymW0, ym1,
                         yNW0, ymN1.x, ySW0, ymS1.x,
                         tgHasOutline, expScale, expScaleRaw, shKeyH, shKeyM1H, invDisp, inTm, outputColor, edgeDir, P);
    }
    if (x0 + 1u < P.displaySize.x) {
        sh_process_pixel(uint2(x0 + 1u, y0), own1, ym1,
                         ymN1, ymS1, ym0, ymE1,
                         ymN0.x, yNE1, ymS0.x, ySE1,
                         tgHasOutline, expScale, expScaleRaw, shKeyH, shKeyM1H, invDisp, inTm, outputColor, edgeDir, P);
    }
}

// ---------------------------------------------------------------------------
// Exposure, global lighting tracking, and private stats/indirect clear (64 threads)
//   Runs concurrently with neon_scatter (no barrier between them — disjoint memory!).
// ---------------------------------------------------------------------------

kernel void neon_exposure(
    constant ExposureParams& P            [[buffer(0)]],
    device uint*             frameStats   [[buffer(1)]],
    device float4*           exposure     [[buffer(2)]],
    device uint*             indirectArgs [[buffer(3)]],
    texture2d<float, access::read> gameExposure [[texture(0)]],   // Claude: 1x1, the game's exposure (hasExposureTex)
    uint tid     [[thread_index_in_threadgroup]],
    uint sgIdx   [[simdgroup_index_in_threadgroup]],
    uint laneIdx [[thread_index_in_simdgroup]])
{
    // 1) Parallel clear of this frame's private frameStats slot (136 uints) + indirect dispatch args.
    const uint curBase = kStatStride * P.statSlot;
    for (uint i = tid; i < kStatStride; i += 64u) {
        frameStats[curBase + i] = 0u;
    }
    if (tid == 0u) {
        uint indBase = 4u * P.ringSlot;
        indirectArgs[indBase + 0u] = 0u;
        indirectArgs[indBase + 1u] = 1u;
        indirectArgs[indBase + 2u] = 1u;
        indirectArgs[indBase + 3u] = 0u;
    }

    if (!kHdrInput) {
        if (tid == 0u) {
            exposure[2u * P.statSlot]      = float4(1.0f, 1.0f, 0.0f, 0.0f);
            exposure[2u * P.statSlot + 1u] = float4(0.0f);
        }
        return;
    }

    // 2) Parallel 64-bin lighting histogram mode search across 2 SIMD groups (eliminates 64-iter serial stall).
    const uint prevBase = kStatStride * P.prevStatSlot;
    uint binCount = (P.hasStats != 0u && P.reset == 0u) ? frameStats[prevBase + 8u + 2u * tid] : 0u;
    // Pack (count << 6) | (63 - bin) so simd_max picks highest count and lowest bin index on ties.
    uint packed = (binCount << 6) | (63u - tid);
    uint sgBest = simd_max(packed);
    threadgroup uint tgBest[2];
    if (laneIdx == 0u) tgBest[sgIdx] = sgBest;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid != 0u) return;

    const float4 prevA = (P.isFirstFrame != 0u) ? float4(P.initExposure, 1.0f, 0.0f, 0.0f) : exposure[2u * P.prevStatSlot];
    const float4 prevB = (P.isFirstFrame != 0u) ? float4(0.0f) : exposure[2u * P.prevStatSlot + 1u];
    const float  prevE = clamp(prevA.x, 1e-6f, 1e6f);   // 82: was 1e-4 .. 1e4
    float e        = prevE;
    float tracking = (P.reset != 0u) ? 0.0f : prevA.z;
    float lumaAvg  = prevB.x;

    if (P.hasStats != 0u) {
        float m = float(frameStats[prevBase + 1u]) * P.invBlockCount * (1.0f / 64.0f) - 20.0f;
        // Claude (68): a frame whose mean level is a stop or more away from the running mean is a cut (a
        // loading screen that ends, a cut between a dark and a bright place): the mean is taken at once.
        // It was eased in over 16 frames, so after a black screen the exposure stayed several times too
        // high for a second, and the picture built up in a range squeezed against white: 5 % too dark.
        lumaAvg = (P.snap != 0u || abs(m - lumaAvg) > 1.0f) ? m : mix(lumaAvg, m, 1.0f / 16.0f);
    }

    // ---- global lighting change over the last jitter cycle ----
    float lightMeasured = 0.0f;
    float lightValid    = 0.0f;
    float lightPhase    = 0.0f;
    float lightRate     = 0.0f;
    if (P.hasStats != 0u && P.reset == 0u) {
        uint bestPacked = max(tgBest[0], tgBest[1]);
        uint best       = (bestPacked >> 6) > 0u ? (63u - (bestPacked & 63u)) : 0u;
        uint lo  = max(best, 2u) - 2u;
        uint hi  = min(best + 2u, kLightBins - 1u);
        float cnt = 0.0f, sum = 0.0f;
        for (uint b = lo; b <= hi; ++b) {
            cnt += float(frameStats[prevBase + 8u + 2u * b]);
            sum += float(frameStats[prevBase + 9u + 2u * b]);
        }
        if (cnt * P.invBlockCount > 0.5f) {
            lightMeasured = sum / cnt * (1.0f / 4096.0f) - 1.0f;
            lightValid    = 1.0f;
            float trend = (prevB.w > 0.5f) ? clamp(lightMeasured - prevB.z, -0.02f, 0.02f) : 0.0f;
            lightPhase  = lightMeasured + trend;
            lightRate   = clamp((lightMeasured + trend * (P.phases + 1.0f) * 0.5f) / P.phases, -0.03f, 0.03f);
            if (abs(lightRate) < 2.0e-4f) lightRate = 0.0f;
        }
    }

    if (P.hasExposureTex != 0u) {
        // Claude: the game's own exposure (as MTSR: the texture's value times 1 / preExposure). A value
        // that drifts by a hair every frame (eye adaptation) is held until it moves 1/8 stop, as MTSR:
        // each change rescales history and the same-jitter store. Output brightness is unaffected.
        const float v = gameExposure.read(uint2(0)).r * P.exposureTexScale;
        e = (is_finite_bits(v) && v > 1e-6f && v < 1e6f) ? v : prevE;   // 82
        if (P.reset == 0u && P.isFirstFrame == 0u && abs(log2(e / prevE)) < 0.125f) e = prevE;
        tracking = 0.0f;
    } else if (P.manualExposure > 0.0f) {
        e        = P.manualExposure;
        tracking = 0.0f;
    } else if (P.hasStats != 0u) {
        const float lumaUse = kExpBlackSafe ? max(lumaAvg, -5.0f) : lumaAvg;   // 27
        float d = clamp(P.keyLog2 - lumaUse, -24.0f, 24.0f) - log2(prevE);   // 82: was +-13 stops
        if (P.snap != 0u || (kExpBlackSafe && d < -1.0f)) {   // 27: too bright: no slow walk down
            e        = prevE * exp2(d);
            tracking = 0.0f;
        } else {
            if (abs(d) > 0.043f)      tracking = 1.0f;
            else if (abs(d) < 0.004f) tracking = 0.0f;
            if (tracking > 0.5f) {
                float maxStep = max(0.06f, abs(d) * 0.12f);
                e = prevE * exp2(clamp(d, -maxStep, maxStep));
            }
        }
        e = clamp(e, 1e-6f, 1e6f);   // 82
    }

    float ratio = e / prevE;
    if (lightRate != 0.0f) ratio *= exp2(lightRate);
    if (P.reset != 0u)     ratio  = 1.0f;
    exposure[2u * P.statSlot]      = float4(e, ratio, tracking, 0.0f);
    exposure[2u * P.statSlot + 1u] = float4(lumaAvg, lightPhase, lightMeasured, lightValid);
}
