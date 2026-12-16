// MTSR2.2 temporal anti-aliasing and upscaling of the scene (third_party/mtsr2.2, rt_enh.h aa 5..8; d3d9_mtsr.mm).
//
// MTSR2.2 is Metal 4 code. It encodes its compute passes into the Metal 4 command buffer of the frame (mtl4.h) and
// orders them against the other work of the queue with its own queue barriers. The command buffer keeps the upscaler,
// its output and the input textures until the GPU has run it.
#pragma once
#import <Metal/Metal.h>
#import "mtl4.h"

#ifdef __cplusplus
extern "C" {
#endif

// The output of MTSR2.2 for this frame (RGBA16Float, ow x oh, in the units of color), or nil after a log when MTSR2.2
// cannot run with these inputs or skips the frame.
// color: the scene (input size, linear HDR, jittered by jx, jy input pixels, as MetalFX gets them); depth: Depth32Float
// (Direct3D depth: 0 at the near plane zn, 1 at the far plane zf); motion: RG16Float, previous - current position in
// input pixels (y down, the MetalFX motion of motion vector scale 1); mask: the reactive mask (R8Unorm, input size) of
// this frame, all 0 when no pixel is reactive, or nil when frames have no reactive mask; sharpness: the strength of the
// sharpening of MTSR2.2 (0 .. 1; 0: no sharpening); reset: no history.
// A change of a size makes a new upscaler: its pipeline states compile, and the call blocks until they are ready. A
// change of the planes, of the mask or of the sharpness keeps the upscaler and its history.
id<MTLTexture> d3d9_mtsr_run(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> depth,
                               id<MTLTexture> motion, id<MTLTexture> mask, NSUInteger ow, NSUInteger oh,
                               float zn, float zf, float jx, float jy, float sharpness, int reset);
// The jitter of frame `frame` for MTSR2.2 (neon::Upscaler::jitter with the cycle length of the render width and the
// display width), in the convention of d3d9_enh_taa_jitter and MetalFX: the negation of the MTSR2.2 jitter.
// d3d9_mtsr_run negates it again, so that MTSR2.2 gets its own value.
void d3d9_mtsr_jitter(uint32_t frame, uint32_t render_w, uint32_t display_w, float *jx, float *jy);
// Releases the upscaler (another aa mode runs); the command buffers that use it keep it until the GPU has run them.
void d3d9_mtsr_drop(void);

#ifdef __cplusplus
}
#endif
