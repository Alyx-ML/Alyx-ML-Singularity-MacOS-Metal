// MTSR temporal anti-aliasing and upscaling of the scene (third_party/mtsr, rt_enh.h aa 5..8; d3d9_mtsr.mm).
//
// MTSR is Metal 4 code. It encodes its compute passes into the Metal 4 command buffer of the frame (mtl4.h) and
// orders them against the other work of the queue with its own queue barriers. The command buffer keeps the upscaler,
// its output and the input textures until the GPU has run it.
#pragma once
#import <Metal/Metal.h>
#import "mtl4.h"

#ifdef __cplusplus
extern "C" {
#endif

// The output of MTSR for this frame (RGBA16Float, ow x oh, in the units of color), or nil after a log when MTSR
// cannot run with these inputs or skips the frame. The call waits (at most half a second) until the frame four
// frames earlier (MTSR_FRAMES, d3d9_mtsr.mm) has finished on the GPU, then encodes the frame.
// color: the scene (input size, jittered by jx, jy input pixels, as MetalFX gets them); depth: Depth32Float (Direct3D
// depth: 0 at the near plane zn, 1 at the far plane zf); motion: RG16Float, previous - current position in input pixels
// (y down, the MetalFX motion of motion vector scale 1); mask: the reactive mask (R8Unorm, input size) of this frame,
// all 0 when no pixel is reactive, or nil when frames have no reactive mask; sharpness: the
// strength of the sharpening of MTSR (0 .. 1; 0: no sharpening pass); reset: no history.
// A change of a size, of mask between nil and a texture, or of sharpness between 0 and above 0, makes a new upscaler: its shaders compile, and the call
// blocks until they are ready. A change of the planes keeps the upscaler and its history.
id<MTLTexture> d3d9_mtsr_run(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> depth,
                               id<MTLTexture> motion, id<MTLTexture> mask, NSUInteger ow, NSUInteger oh,
                               float zn, float zf, float jx, float jy, float sharpness, int reset);
// The jitter of frame `frame` for MTSR (mtsr::Upscaler::jitter of the render width and the display width), in the
// convention of d3d9_enh_taa_jitter and MetalFX: the negation of the MTSR jitter. d3d9_mtsr_run negates it again, so
// that MTSR gets its own value.
void d3d9_mtsr_jitter(uint32_t frame, uint32_t render_w, uint32_t display_w, float *jx, float *jy);
// Releases the upscaler (another aa mode runs); the command buffers that use it keep it until the GPU has run them.
void d3d9_mtsr_drop(void);

#ifdef __cplusplus
}
#endif
