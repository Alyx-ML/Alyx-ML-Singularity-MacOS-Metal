// Enhancement settings that the runtime applies on top of the game (anisotropic filtering, ambient occlusion,
// MetalFX temporal anti-aliasing, tone mapping, HDR output and its calibration, contact shadows, bloom, reduced
// banding, sharp shadows; and settings that the game project applies: intro videos).
//
// The game project owns the settings: it allocates RtEnh (in guest memory when controls of the game's own menus
// write the fields directly; else in host memory, with rt_enh_sync) and sets rt_enh before the first frame. While rt_enh is NULL the runtime
// applies no enhancement.
#pragma once
#include <stdint.h>

typedef struct RtEnh {
    int32_t aniso;     // 0: the game's own filtering; 1..4: anisotropic filtering 2x, 4x, 8x, 16x on all textures
    int32_t ao;        // 0: off; 1..3: CORTAO ambient occlusion, quality low, medium, high; 4: ray-traced ambient
                       //    occlusion (Metal ray tracing against the captured scene geometry). Only with d3d9_enh_camera_vs.
    int32_t tonemap;   // 0: off; 1: GT7 tone mapping of the presented image
    int32_t hdr;       // 0: SDR output; 1: extended dynamic range (EDR) output
    int32_t contact;   // 0: off; 1: Bend screen-space contact shadows; 2: also ray-traced shadows of the game's point and
                       // spot light passes (hardware ray tracing: d3d9_enh_hw_raytracing)
    int32_t pad;       // not used by this project (in other game projects: 1 is SDL3 gamepad input). The value is 0.
    int32_t skip_intro; // 0: the game's intro videos; 1: the game starts at the main menu (read by the game project)
    int32_t bloom;     // 0: off; 1..3: dual Kawase bloom of the scene, intensity low, medium, high
    int32_t banding;   // 0: off; 1: 32-bit color render targets created from now on keep 16 bits per channel, and the
                       //    presented image is dithered to 8 bits
    int32_t shadows;   // 0: off; 1: the shadow targets of d3d9_enh_shadow_target created from now on are larger and keep
                       //    8 bits per channel
    int32_t sub_scale; // not used by this project (in other game projects: the size of the subtitles). The value is 0.
    int32_t hdr_peak;  // HDR output: the peak brightness, an index into RT_ENH_HDR_PEAK_NITS
    int32_t hdr_paper; // HDR output: paper white (the white of the game's image and UI), an index into RT_ENH_HDR_PAPER_NITS
    int32_t hdr_test;  // game project: 1 while the HDR calibration menu is on the screen; the presented image then has
                       //    the calibration test image (only with HDR output)
    int32_t aa;        // 0: off; 1: MetalFX temporal anti-aliasing of the scene at the native size; 2..4: MetalFX
                       //    temporal upscaling, quality, balanced, performance (RT_ENH_AA_SCALE); 5..8: the same with
                       //    MTSR (third_party/mtsr, d3d9_mtsr.h) instead of MetalFX (RT_ENH_AA_MTSR). Only with
                       //    d3d9_enh_scene_target and d3d9_enh_camera_vs. The render size applies to render targets
                       //    created from now on.
    int32_t sharpen;   // 0: off; 1..3: sharpening of the output, low, medium, high: contrast-adaptive sharpening of
                       //    the MetalFX output; the sharpening of MTSR (third_party/mtsr) with MTSR
    int32_t fg;        // 0: off; 1: MetalFX frame generation (macOS 26 or later; with aa >= 1)
    int32_t gi;        // 0: off; 1..3: screen-space global illumination (one bounce of the light of the scene image),
                       //    quality low, medium, high; 4: ray-traced global illumination (hardware ray tracing against
                       //    the captured scene geometry; d3d9_enh_hw_raytracing). Only with d3d9_enh_camera_vs.
    int32_t ssr;       // 0: off; 1..3: screen-space reflections, quality low, medium, high; 4: ray-traced reflections
                       //    (the scene geometry, hardware ray tracing). Only with d3d9_enh_camera_vs.
    int32_t fps;       // the frame rate limit: an index into RT_ENH_FPS_LIMIT (0: no limit). With a limit, each frame
                       //    starts on the refresh grid of the display and stays on the screen for 1 / limit seconds.
} RtEnh;
// The render size of aa as a fraction of the output size (num / den on each axis), and the number of jitter phases
// (ceil(8 x scale x scale), the Apple recommendation)
#define RT_ENH_AA_SCALE_NUM {1, 1, 2, 10, 1, 1, 2, 10, 1}
#define RT_ENH_AA_SCALE_DEN {1, 1, 3, 17, 2, 1, 3, 17, 2}
#define RT_ENH_AA_MODES 9
// the first aa mode of MTSR (aa - RT_ENH_AA_MTSR + 1: the MetalFX mode of the same render size)
#define RT_ENH_AA_MTSR 5
// the temporal upscaler of aa >= 1 (d3d9_enh_taa)
enum { RT_ENH_TAA_METALFX, RT_ENH_TAA_MTSR };
#define RT_ENH_TAA_OF(aa) ((aa) >= RT_ENH_AA_MTSR ? RT_ENH_TAA_MTSR : RT_ENH_TAA_METALFX)

// The values of hdr_peak in nits (cd/m2); 0 is automatic: the peak is the current EDR headroom of the screen (all the
// range that macOS gives at the current display brightness). macOS gives the brightness of the screen only as EDR
// headroom, a factor of the current SDR white. The runtime takes the peak of the screen as 100 nits x the potential
// EDR headroom (16 on a Liquid Retina XDR display: 1600 nits, its HDR peak), so SDR white is approximately 100 nits x
// potential headroom / current headroom. A peak above the peak of the screen is clipped by macOS.
#define RT_ENH_HDR_PEAK_NITS {0, 400, 600, 800, 1000, 1200, 1400, 1600, 2000, 3000, 4000}
#define RT_ENH_HDR_PEAKS 11
// The values of hdr_paper: paper white (the white of the game's image and UI) in nits (cd/m2). 203 nits is the HDR
// Reference White of Report ITU-R BT.2408 (used by Report ITU-R BT.2446). The value is absolute: SDR white of macOS (the
// white of other apps) changes with the display brightness, paper white does not. Thus the range above paper white is
// the peak / paper white at each display brightness (up to the peak of the screen).
#define RT_ENH_HDR_PAPER_NITS {80, 100, 150, 203, 250, 300, 400, 500}
#define RT_ENH_HDR_PAPERS 8
// The values of fps in frames per second (0: no limit)
#define RT_ENH_FPS_LIMIT {0, 30, 40, 60, 120}
#define RT_ENH_FPS_LIMITS 5

extern RtEnh *rt_enh;
// The game project can change its settings while the game runs. The Direct3D 9 layer then calls rt_enh_sync at the
// end of each Present, on the thread that presents and with the lock of the Direct3D 9 layer: the function copies
// the current settings into rt_enh. All reads of rt_enh in the Direct3D 9 layer have the same lock, so each frame
// sees one set of settings. NULL: no call.
extern void (*rt_enh_sync)(RtEnh *e);

// The light of the contact shadows comes from the game's own projected-shadow pass: the first draw of a frame into
// a render target of w x h pixels and D3DFORMAT fmt, with no depth buffer, whose vertex shader constants
// creg .. creg + 3 hold the light's view-projection matrix (one row per register, clip = position * M).
// Without this call (or in a frame without such a draw) the frame has no contact shadows.
void d3d9_enh_light_pass(uint32_t w, uint32_t h, uint32_t fmt, uint32_t creg);
// A fixed light for the contact shadows instead: the direction toward the light (x, y, z) in world space, a light
// at infinity. With this call every frame with a scene camera has contact shadows. d3d9_enh_light_pass then does not
// give the light; its render targets still do not end the scene when the game draws into them during the scene.
void d3d9_enh_light_dir(float x, float y, float z);

// The camera of ambient occlusion and contact shadows: without this call, the fixed-function view and projection
// transforms of the scene draws. With it, the vertex shader constants creg .. creg + 3 of the opaque draws into the
// back buffer: a world-view-projection matrix (one row per register, clip = position * M) whose world transform is
// rigid. The matrix of the most draws in a frame is the camera (the level geometry, whose world transform is the
// identity). A frame with no such matrix gets no ambient occlusion and no contact shadows.
void d3d9_enh_camera_vs(uint32_t creg);

// The scene target of a game that draws its 3D scene into a render target and makes the presented image with its
// own post-processing pixel shader. The scene target is a render target of D3DFORMAT fmt (only 113,
// A16B16G16R16F) that is at least as large as the back buffer, and that the game draws with a depth buffer. With
// this call:
// - the opaque draws into the scene target (depth test and depth writes on, no alpha blending) are the scene
//   (instead of the opaque draws into the back buffer), and the camera votes of d3d9_enh_camera_vs come from them;
// - ambient occlusion and contact shadows multiply the scene target at the first clear of the scene depth buffer
//   after the scene draws of the frame (Unreal Engine 3 clears it before the foreground layer, the first-person
//   weapon), or at the first copy (StretchRect) from the scene target, or before the post-processing draw, which
//   comes first. A clear of the scene target's color after the passes starts a new scene in the same frame: the
//   passes run again at its end;
// - the light of the contact shadows is the directional light of this frame or of the previous frame (the light
//   pass can come after the depth clear): the draw into the scene target with
//   the brightest "LightColor" pixel shader constant (luminance) whose vertex shader has the constant
//   "LightDirection" and no "LightPositionAndInvRadius" (Unreal Engine 3 directional light passes). The constant is
//   the direction toward the light in world space;
// - bloom is added in linear light to the texture of sampler 0 of the post-processing draw (the copy of the scene
//   target), just before that draw; the game's own bloom is off: the "BloomScale" pixel shader constant reads 0;
// - the post-processing draw is the pixel shader with the constants of the Unreal Engine 3 UberPostProcess
//   (SceneColorTexture s0, BlurredImage s1, PackedParameters c0, MinZ_MaxZRatio c2, MinMaxBlurClamp c3,
//   SceneShadowsAndDesaturation c4, SceneInverseHighLights c5, SceneMidTones c6, SceneScaledLuminanceWeights c7,
//   GammaColorScaleAndInverse c8, GammaOverlayColor c9). The Direct3D 9 layer replaces its code with the same
//   computation plus GT7 tone mapping and HDR output of the unclamped scene (tonemap, hdr); with both off, the result
//   is that of the game's shader;
// - a post-processing draw is also a pixel shader of Singularity with SceneColorTexture s0, HUDTexture s1,
//   "GammaColorScaleAndInverse" and "GammaOverlayColor" (optionally BlurredImage and color look-up tables). The
//   layer changes its code: the color grade of the game keeps the HDR range of the scene, GT7 tone mapping replaces
//   the game's final clip to 0 .. 1 after the grade, and for HDR output the graded color gives a gain of the scene
//   color before the HUD; with tonemap and hdr off, the result is that of the game's shader;
// - a back buffer of D3DFORMAT 21 or 22 is stored as RGBA16Float, so that it keeps the HDR range of the scene. A lock
//   of a lockable back buffer reads and writes through a copy in the Direct3D format.
void d3d9_enh_scene_target(uint32_t fmt);

// The size of the game's world units: units per meter (ambient occlusion radius, contact shadow fade distance).
// Without this call: 100 (one unit = 1 cm).
void d3d9_enh_world_units(float per_meter);
// The units per meter of d3d9_enh_world_units (100 without the call).
float d3d9_enh_world_scale(void);

// The shadow targets of the game: render target textures of w x h pixels and D3DFORMAT fmt (only 23, R5G6B5). With
// the shadows setting, such a texture is stored scale times larger in x and y with 8 bits per channel; Direct3D still
// sees w x h. Such a target must not be drawn with a depth buffer (the program stops with an error).
void d3d9_enh_shadow_target(uint32_t w, uint32_t h, uint32_t fmt, uint32_t scale);

// 1 when the GPU of the system has hardware ray tracing (Apple GPU family 9 or later: M3 and later), else 0. The
// ray-traced global illumination (gi 4) needs it: the settings file, the game menu and the launcher window allow gi 4
// only then.
int d3d9_enh_hw_raytracing(void);

#ifdef __OBJC__
#import <Metal/Metal.h>
#import "mtl4.h"
// d3d9_enhance.m, called by d3d9_metal.m.
// The scene of one frame: the camera (Direct3D 9 row-vector matrices, clip = position * view * proj) and the light
// of the contact shadows (homogeneous world position, w = 1, or the world direction to the light, w = 0). frame: the
// frame number (1 or more, one higher in each frame). have_prev != 0: the previous frame had the scene passes with
// global illumination, reflections or ray-traced ambient occlusion, and prev is the row-major matrix inverse(M) * M_prev
// of the camera (M = view * proj, M_prev of the previous frame), so that clip_prev = clip * prev. The histories of
// global illumination, of the reflections and of ray-traced ambient occlusion use it.
// Ray-traced ambient occlusion (ao 4): tlas is the instance acceleration structure of the scene geometry of the frame
// (world space; nil: the frame has no scene geometry), blas the primitive acceleration structures that it uses (the
// command buffer keeps both), ivp the row-major matrix inverse(view * proj) and cam the world position of the camera.
typedef struct EnhScene {
    float view[16], proj[16];
    int have_light;
    float light[4];
    uint32_t frame;
    int have_prev;
    float prev[16];
    __unsafe_unretained id<MTLAccelerationStructure> tlas;
    __unsafe_unretained NSArray *blas;
    float ivp[16], cam[4];
    // The material reflection (reflections, ssr != 0; nil: the frame has no draw with a material cube map), at the
    // size of depth: rfl_z (R32Float) is the depth of the nearest fragment with a material cube map, 1 where there is
    // none; rfl_w (RGBA16Float) its reflectance (rgb, 0 .. 1); rfl_g (RGBA16Float) the game's reflection in its color
    // (rgb). A pixel has them where rfl_z equals depth. The reflections are then only on those pixels.
    __unsafe_unretained id<MTLTexture> rfl_z, rfl_w, rfl_g;
    int rfl;                       // 1: the frames record the material reflection (a frame without it has no reflections)
    int taa;                       // 1: temporal anti-aliasing accumulates this frame (CORTAO then changes its noise in each frame)
} EnhScene;
// Ambient occlusion (quality ao 1..3: CORTAO; 4: ray traced, with the radius of quality 3; 0 = off), contact shadows (contact != 0), screen-space global illumination
// (quality gi 1..3, 0 = off) and screen-space reflections (quality ssr 1..3, 0 = off) of the scene: compute passes on
// cb that read depth (and color for gi and ssr), then a render pass that changes color in place. Returns 1 when color
// was changed.
int d3d9_enh_scene(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> depth,
                   const EnhScene *s, int ao, int contact, int gi, int ssr);
// Dual Kawase bloom (level 1..3, 0 = off) of the scene in color: render passes on cb that add the bloom to the RGB
// channels of color in place (alpha does not change). lin: 0 color is sRGB-encoded SDR; 1 color is linear HDR.
// Returns 1 when color was changed.
int d3d9_enh_bloom(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, int level, int lin);
// Temporal anti-aliasing and upscaling (MetalFX or MTSR: RT_ENH_TAA_OF of the aa mode). The functions return 1
// when they did their work.
// d3d9_enh_taa_jitter: the sub-pixel jitter of a frame in input pixels (-0.5 .. 0.5; x right, y down), from a sequence
//   of `phases` offsets (MetalFX), or from the sequence of MTSR for the render width and the display width (MTSR aa
//   modes: d3d9_mtsr_jitter; -0.25 .. 0.25 at the native size).
// d3d9_enh_taa_available: 1 when the GPU has the temporal scaling of the aa mode: MetalFX, or a Metal 4 compiler for
//   MTSR (the log tells when not).
// d3d9_enh_taa_motion: the motion vectors and the depth of the scene from its depth buffer. r: the row-major matrix
//   inverse(M) * M_prev of the camera (clip = position * M), or NULL when there is no previous camera (motion 0).
//   hx, hy: the Direct3D half-pixel offset in clip space (1 / the Direct3D width and height of depth). fore != 0: the
//   pixels of depth below 1.0 get the motion 0 and the depth hx x depth + hy, clamped to 0 .. 1 (the foreground,
//   drawn after a clear of the scene depth buffer with its own projection: hx, hy map its Direct3D depth to the depth
//   of the scene camera. For the projections P (foreground) and S (scene), depth = P22 + P32 / distance, so
//   hx = S32 / P32 and hy = S22 - P22 x hx; 1 and 0 keep the depth).
// d3d9_enh_taa_motion_target: the motion vectors that d3d9_enh_taa_motion wrote (RG16Float, the size of its depth;
//   nil before the first call). The foreground draws its own motion into it after d3d9_enh_taa_motion with fore != 0.
// d3d9_enh_taa_velocity: the motion of moving objects from the velocity buffer of the game (Unreal Engine 3: 0 where
//   no moving object is; else 0.5 + 0.5 x (clip.xy - previous clip.xy) x scale) replaces the motion vectors.
// d3d9_enh_obj_motion: before d3d9_enh_taa_velocity of frame `frame` (the motion vectors then hold the motion of the
//   camera): the motion of the moving objects alone, from the same velocity buffer. The histories of global
//   illumination, reflections and ray-traced ambient occlusion of the next frame use it: the game draws its velocity
//   buffer after the scene passes, so the motion of the previous frame is an estimate of the motion of the frame.
// d3d9_enh_taa_reactive_available: 1 when MetalFX takes a reactive mask (macOS 14.4 or later).
// d3d9_enh_taa_reactive_pre: a copy of the scene before the effects; d3d9_enh_taa_reactive: the reactive mask from the
//   change of the scene since that copy (the effects: particles, smoke, glass).
// d3d9_enh_taa: the upscaler `engine` (RT_ENH_TAA_METALFX or _MTSR; zn, zf: the near and far plane of the
//   scene camera, for MTSR) accumulates
//   color (the jitter jx, jy of the frame; reset: no history; phases: the length of
//   the jitter sequence, for the log; mask: use the reactive mask of this frame). The output has the size ow x oh: at
//   the size of color, the output (sharpened with strength sharp, 0 .. 1: by MTSR, else by contrast-adaptive
//   sharpening) replaces the RGB channels of color and *out is color; at a larger size (upscaling), *out is a texture
//   of that size with the alpha channel of color (nearest sample). *out is valid until the next call.
void d3d9_enh_taa_jitter(uint32_t frame, uint32_t phases, uint32_t render_w, uint32_t display_w, float *jx, float *jy);
int d3d9_enh_taa_available(id<MTLDevice> dev);
int d3d9_enh_taa_motion(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> depth, const float *r, int fore,
                        float hx, float hy);
id<MTLTexture> d3d9_enh_taa_motion_target(void);
int d3d9_enh_taa_velocity(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> vel, float scale_x, float scale_y);
int d3d9_enh_obj_motion(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> vel, float scale_x, float scale_y, uint32_t frame);
int d3d9_enh_taa_reactive_available(id<MTLDevice> dev);
int d3d9_enh_taa_reactive_pre(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> scene);
int d3d9_enh_taa_reactive(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> scene);
int d3d9_enh_taa(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, NSUInteger ow, NSUInteger oh, float jx, float jy,
                 int reset, int phases, float sharp, int mask, int engine, float zn, float zf, id<MTLTexture> __strong *out);
// Frame generation (MetalFX frame interpolation, macOS 26 or later): a frame between the previous frame and this frame,
// from color (this frame before its UI draws), prev (the color of the previous call), ui (this frame with its UI) and
// the motion vectors and depth of the last d3d9_enh_taa. *out is valid until the next call. Returns 1 when *out is set.
typedef struct {
    float jx, jy;      // the jitter of this frame (d3d9_enh_taa_jitter)
    float dt;          // seconds from the previous frame to this frame
    float fov;         // the vertical field of view of the camera in degrees
    float znear, zfar; // the near and far planes of the camera
    float aspect;      // width / height of the camera
    float view[16], proj[16];   // the view and projection matrices of the camera (row-major, clip = position * view * proj)
    int reset;         // 1: the previous call was not for the previous frame
} EnhFG;
int d3d9_enh_fg(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> prev, id<MTLTexture> ui,
                const EnhFG *p, id<MTLTexture> __strong *out);
#endif
