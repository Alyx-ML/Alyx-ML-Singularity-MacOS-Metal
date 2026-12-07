/* The settings of the settings file Enhancements.cfg: runtime/sing_enh.c (the game's Video options menu) and the
 * launcher window (runtime/launcher.m) use this list.
 *
 * X(key, minimum, maximum, step, default) for each setting, in the order of the fields of Settings in sing_enh.c.
 * A value must be minimum + n x step and not above maximum. */
#pragma once
#include "rt_enh.h"

#define SING_SETTINGS(X)                                                                                            \
    X(ao, 0, 4, 1, 2)                       /* ambient occlusion: off, low, medium, high, ray traced */            \
    X(contact, 0, 2, 1, 1)                  /* contact shadows: off, on, on with ray-traced shadows of the game's  \
                                               point and spot lights (only with hardware ray tracing) */           \
    X(bloom, 0, 3, 1, 2)                    /* bloom: off, low, medium, high */                                    \
    X(tonemap, 0, 1, 1, 1)                  /* tone mapping: the game's curve, GT7 */                              \
    X(hdr, 0, 1, 1, 0)                      /* output: SDR, HDR */                                                 \
    X(peak, 0, RT_ENH_HDR_PEAKS - 1, 1, 0)  /* HDR peak brightness: an index into RT_ENH_HDR_PEAK_NITS */          \
    X(paper, 0, RT_ENH_HDR_PAPERS - 1, 1, 3) /* HDR paper white: an index into RT_ENH_HDR_PAPER_NITS */            \
    X(fov, 70, 120, 5, 90)                  /* field of view in degrees (90: the game's own) */                    \
    X(intro, 0, 1, 1, 0)                    /* intro videos: play, skip */                                         \
    X(aa, 0, 8, 1, 1)                       /* anti-aliasing: off, MetalFX at the native size, MetalFX upscaling    \
                                               quality, balanced, performance (RT_ENH_AA_SCALE), then the same      \
                                               four with MTSR (RT_ENH_AA_MTSR) */                                  \
    X(sharpen, 0, 3, 1, 2)                  /* sharpening of the temporal upscaler output: off, low, medium, high */ \
    X(fg, 0, 1, 1, 0)                       /* MetalFX frame generation: off, on */                                \
    X(gi, 0, 4, 1, 0)                       /* global illumination: off, screen space low, medium, high, ray traced \
                                               (only with hardware ray tracing: d3d9_enh_hw_raytracing) */         \
    X(ssr, 0, 4, 1, 0)                      /* reflections: off, screen space low, medium, high, ray traced */     \
    X(fps, 0, RT_ENH_FPS_LIMITS - 1, 1, 0)  /* frame rate limit: an index into RT_ENH_FPS_LIMIT (0: no limit) */
