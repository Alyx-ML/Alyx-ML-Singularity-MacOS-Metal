// Direct3D 9 on Metal: scene enhancements of rt_enh.h (ambient occlusion, contact shadows and bloom).
//
// d3d9_metal.m calls d3d9_enh_scene and then d3d9_enh_bloom once per frame, after the game's 3D scene and before its
// post-processing (see enh_apply there). The ambient occlusion and contact shadow passes read the scene depth buffer
// and multiply the scene color in place; the bloom pass adds to the scene color in place. The scene color is the
// back buffer, or the scene target of d3d9_enh_scene_target (rt_enh.h).
//
// Ambient occlusion, levels low, medium and high: a Metal port of CORTAO (Circular Occluder Ray-Traced Ambient
// Occlusion, a screen-space method; reference implementation v1.0.3, https://github.com/theagentd/CORTAO):
//
//   MIT License
//
//   Copyright (c) 2026 Daniel Isheden
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
//   documentation files (the "Software"), to deal in the Software without restriction, including without
//   limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the
//   Software, and to permit persons to whom the Software is furnished to do so, subject to the following
//   conditions:
//
//   The above copyright notice and this permission notice shall be included in all copies or substantial
//   portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
//   TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
//   THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
//   CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
//   DEALINGS IN THE SOFTWARE.
//
// The depth mips, the normal from the depth, the edges and the denoise of the composite (ray-traced ambient
// occlusion, global illumination, reflections) come from a Metal port of XeGTAO (ground-truth ambient occlusion,
// Jimenez et al. 2016, in the XeGTAO form of Intel):
//
//   MIT License
//
//   Copyright (C) 2016-2021, Intel Corporation
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
//   documentation files (the "Software"), to deal in the Software without restriction, including without
//   limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the
//   Software, and to permit persons to whom the Software is furnished to do so, subject to the following
//   conditions:
//
//   The above copyright notice and this permission notice shall be included in all copies or substantial
//   portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
//   TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
//   THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
//   CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
//   DEALINGS IN THE SOFTWARE.
//
// Contact shadows: the screen-space shadows of Bend Studio ("Inside Bend: Screen Space Shadows", Days Gone),
// derived from bend_sss_gpu.h and bend_sss_cpu.h:
//
//   Copyright 2023 Sony Interactive Entertainment.
//
//   Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in
//   compliance with the License. You may obtain a copy of the License at
//
//       http://www.apache.org/licenses/LICENSE-2.0
//
//   Unless required by applicable law or agreed to in writing, software distributed under the License is
//   distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See
//   the License for the specific language governing permissions and limitations under the License.
//
//   Changes from the original: the shader is written in the Metal shading language and the dispatch list in C;
//   depth reads outside the texture give the far depth; pixels at the far depth get no shadow; the shadow fades
//   out between 40 and 80 m of view distance; the debug outputs are not included.
//
// The two ports come from the project's "Graphic Enhancements" folder (rt_d3d9_ao.m, rt_d3d9_sss.m) and are
// adapted to this renderer: the camera is the game's view and projection transforms (SetTransform), and the light
// is the projector of the game's own character shadows (d3d9_enh_light_pass) or a fixed direction (d3d9_enh_light_dir).
//
// Camera. For a perspective projection P (row-vector form, w = z_view * P23, P33 = 0) the positive view distance
// of a depth value z is t = P32 / (z - P22 / P23). The passes use the left-handed view space (x right, y up,
// z = t forward): x = ndc_x * t / P00, y = ndc_y * t / P11. A projection with P20 or P21 not zero (off center) or
// P33 not zero (orthographic) gives no pass for the frame.
//
// Units. The XeGTAO effect radius and the fade distance of the contact shadows are in meters. The world units per
// meter are 100 (one unit = 1 cm) unless the game project sets them with d3d9_enh_world_units (rt_enh.h).
//
// Bloom: the dual filter of Marius Bjorge ("Bandwidth-Efficient Rendering", SIGGRAPH 2015), from the project's
// "Graphic Enhancements" folder (rt_d3d9_bloom.m), adapted to this renderer. The game's own glow (a quarter-size
// bright pass alpha * color - 1, blurred and added to the scene) gives no light from 8-bit scene colors, so the
// bloom here starts from the scene: the first pass is the 13-tap filter of Jorge Jimenez ("Next Generation Post
// Processing in Call of Duty: Advanced Warfare", SIGGRAPH 2014) with the Karis average, in linear light, followed by
// a soft threshold (threshold 0.75, knee 0.35 of linear white). Six levels down (1/2 to 1/64 of the scene size), six
// passes up, each adding the up-sampled levels below it; the composite adds the mean of the levels times the
// intensity (low 0.35, medium 0.7, high 1.2) to the scene in linear light. The levels are RGBA16Float. The threshold
// and the intensities are UNCONFIRMED tuning.
//
// Temporal anti-aliasing: MetalFX temporal scaling (MTLFXTemporalScaler) at the native size of the scene (input size
// = output size). The scene is drawn with a sub-pixel jitter (8 phases of the Halton (2, 3) sequence). The motion
// vectors are those of the camera: each pixel of the scene depth is moved from the clip space of this frame to that of
// the previous frame (taa_motion). Objects that move in the world get no motion of their own. The foreground of the
// scene (drawn after a clear of the scene depth buffer) gets the motion 0. MetalFX uses auto exposure. The result
// replaces the scene color before the bloom and before the post-processing of the game, so the HUD is not changed.
//
// Settings: XeGTAO falloff range 0.615, depth mip offset 3.30, denoise beta 1.2, effect radius 0.8, 1.2 and 1.6 m for
// levels 1 to 3 (the depth mip filter; ray-traced ambient occlusion uses level 3 and its final value power 3.6).
// CORTAO: see ct_samples.
// Bend: 60 samples, 4 hard samples, 8 fade samples, surface thickness 0.005, bilinear threshold 0.02, contrast 4. The game has no separate light term, so
// the contact shadow removes CONTACT_STRENGTH of the color (UNCONFIRMED tuning).
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include "rt32.h"
#include "rt_enh.h"
#include "graphics_error.h"
#import "d3d9_mtsr.h"
#include <math.h>
#include <string.h>

#define AO_MIPS 5u
// CORTAO: the rays per pixel (CT_RAYS in the shader)
#define CT_RAYS_N 16u
#define CT_STR_(x) #x
#define CT_STR(x) CT_STR_(x)
#define SSS_WAVE 64
#define SSS_MAX_DISPATCH 8
// world units per meter: 100 (one unit = 1 cm) unless the game project sets it (d3d9_enh_world_units)
static float UNIT_SCALE = 100.0f;
void d3d9_enh_world_units(float per_meter) {
    if (!(per_meter > 0.0f) || !isfinite(per_meter)) rt_fatal("[d3d9] d3d9_enh_world_units: bad scale %g", per_meter);
    UNIT_SCALE = per_meter;
}
float d3d9_enh_world_scale(void) { return UNIT_SCALE; }
// Apple GPU family 9 (M3 and later) has hardware ray tracing; Metal ray tracing on earlier Apple GPUs runs in shader code
int d3d9_enh_hw_raytracing(void) {
    static int hw;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            hw = dev && dev.supportsRaytracing && [dev supportsFamily:MTLGPUFamilyApple9];
            rt_log("[d3d9] hardware ray tracing: %s", hw ? "yes" : "no (ray-traced global illumination is not available)");
        }
    });
    return hw;
}
#define CONTACT_STRENGTH 0.6f

static const char enh_src[] =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct AOC {\n"
    "  float sx, sy, px, py;\n"
    "  float mulx, muly, addx, addy;\n"
    "  float mpx, mpy, da, db;\n"
    "  float radius, falloff, power, mipoff;\n"
    "  float beta, pad;\n"
    "};\n"
    "constant uint CT_SAMPLES [[function_constant(0)]];\n"
    "constant uint GI_SLICES [[function_constant(2)]];\n"
    "constant uint GI_STEPS [[function_constant(3)]];\n"
    "constant uint SR_STEPS [[function_constant(4)]];\n"
    "constant uint SR_REFINE [[function_constant(5)]];\n"
    "#define SKY 1.0e6\n"
    "static float view_z(float z, constant AOC &c) {\n"
    "  if (z >= 1.0) return SKY;\n"
    "  float den = z - c.da;\n"
    "  float w = abs(den) < 1e-12 ? SKY : c.db / den;\n"
    "  return clamp(w, 1e-4, SKY);\n"
    "}\n"
    // XeGTAO depth mip filter: the mean of four depths, less weight for depths much nearer than the farthest one
    "static float depth_filter(float d0, float d1, float d2, float d3, constant AOC &c) {\n"
    "  float mx = max(max(d0, d1), max(d2, d3));\n"
    "  float er = 0.75 * c.radius, fr = c.falloff * er, ff = er * (1.0 - c.falloff);\n"
    "  float fm = -1.0 / fr, fa = ff / fr + 1.0;\n"
    "  float w0 = saturate((mx - d0) * fm + fa), w1 = saturate((mx - d1) * fm + fa);\n"
    "  float w2 = saturate((mx - d2) * fm + fa), w3 = saturate((mx - d3) * fm + fa);\n"
    "  return (w0 * d0 + w1 * d1 + w2 * d2 + w3 * d3) / (w0 + w1 + w2 + w3);\n"
    "}\n"
    // all five depth mips in one dispatch: a group of 8x8 threads covers 16x16 pixels of mip 0; every thread
    // reaches every barrier, only the writes check the bounds
    "kernel void ao_prefilter(depth2d<float, access::read> dt [[texture(0)]],\n"
    "  texture2d<float, access::write> m0 [[texture(1)]], texture2d<float, access::write> m1 [[texture(2)]],\n"
    "  texture2d<float, access::write> m2 [[texture(3)]], texture2d<float, access::write> m3 [[texture(4)]],\n"
    "  texture2d<float, access::write> m4 [[texture(5)]], constant AOC &c [[buffer(0)]],\n"
    "  uint2 gid [[thread_position_in_grid]], uint2 lid [[thread_position_in_threadgroup]]) {\n"
    "  threadgroup float sm[8][8];\n"
    "  uint2 mx = uint2(dt.get_width() - 1, dt.get_height() - 1), b = gid * 2;\n"
    "  float d0 = view_z(dt.read(min(b, mx)), c), d1 = view_z(dt.read(min(b + uint2(1, 0), mx)), c);\n"
    "  float d2 = view_z(dt.read(min(b + uint2(0, 1), mx)), c), d3 = view_z(dt.read(min(b + uint2(1, 1), mx)), c);\n"
    "  uint2 s0 = uint2(m0.get_width(), m0.get_height());\n"
    "  if (b.x < s0.x && b.y < s0.y) m0.write(float4(d0), b);\n"
    "  if (b.x + 1 < s0.x && b.y < s0.y) m0.write(float4(d1), b + uint2(1, 0));\n"
    "  if (b.x < s0.x && b.y + 1 < s0.y) m0.write(float4(d2), b + uint2(0, 1));\n"
    "  if (b.x + 1 < s0.x && b.y + 1 < s0.y) m0.write(float4(d3), b + uint2(1, 1));\n"
    "  float v = depth_filter(d0, d1, d2, d3, c);\n"
    "  if (gid.x < m1.get_width() && gid.y < m1.get_height()) m1.write(float4(v), gid);\n"
    "  sm[lid.y][lid.x] = v;\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if ((lid.x & 1) == 0 && (lid.y & 1) == 0) {\n"
    "    v = depth_filter(sm[lid.y][lid.x], sm[lid.y][lid.x + 1], sm[lid.y + 1][lid.x], sm[lid.y + 1][lid.x + 1], c);\n"
    "    uint2 q = gid / 2;\n"
    "    if (q.x < m2.get_width() && q.y < m2.get_height()) m2.write(float4(v), q);\n"
    "  }\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if ((lid.x & 1) == 0 && (lid.y & 1) == 0) sm[lid.y][lid.x] = v;\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if ((lid.x & 3) == 0 && (lid.y & 3) == 0) {\n"
    "    v = depth_filter(sm[lid.y][lid.x], sm[lid.y][lid.x + 2], sm[lid.y + 2][lid.x], sm[lid.y + 2][lid.x + 2], c);\n"
    "    uint2 q = gid / 4;\n"
    "    if (q.x < m3.get_width() && q.y < m3.get_height()) m3.write(float4(v), q);\n"
    "  }\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if ((lid.x & 3) == 0 && (lid.y & 3) == 0) sm[lid.y][lid.x] = v;\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if (lid.x == 0 && lid.y == 0) {\n"
    "    v = depth_filter(sm[0][0], sm[0][4], sm[4][0], sm[4][4], c);\n"
    "    uint2 q = gid / 8;\n"
    "    if (q.x < m4.get_width() && q.y < m4.get_height()) m4.write(float4(v), q);\n"
    "  }\n"
    "}\n"
    "static float3 vpos(float2 sp, float z, constant AOC &c) {\n"
    "  return float3((float2(c.mulx, c.muly) * sp + float2(c.addx, c.addy)) * z, z);\n"
    "}\n"
    // edges (1 = no edge) on the left, right, top and bottom sides
    "static float4 edges_of(float z, float l, float r, float t, float b) {\n"
    "  float4 e = float4(l, r, t, b) - z;\n"
    "  float slr = (e.y - e.x) * 0.5, stb = (e.w - e.z) * 0.5;\n"
    "  float4 es = e + float4(slr, -slr, stb, -stb);\n"
    "  e = min(abs(e), abs(es));\n"
    "  return saturate(1.25 - e / (z * 0.011));\n"
    "}\n"
    // CORTAO (ambient occlusion levels low, medium, high), from the reference implementation v1.0.3 (CORTAOBase.h,
    // CORTAOPrepass.h, CORTAOMainPass.h, CORTAOFilterPass.h) with its settings: perspective projection, 32-bit
    // calculations, 10 bits of packed normal, CT_RAYS rays without the lookup tables (each occluder is tested against
    // each ray), the large symmetric filter. The view space is that of CORTAO: x right, y up, z toward the camera.
    // The texture reads replace the samplers of the reference: the nearest mip level (round) and texel, 0 outside the
    // texture (border); the gather is the four texels left and above the pixel corner, in the gather order.
    // Additions of this port: the input normal comes from the depth of the neighbours (as XeGTAO), and the pixels
    // without depth (the sky) get the occlusion 1 (the reference writes nothing there), the contact occlusion (see
    // ct_samples).
    "struct CTC {\n"
    "  float4 unproj, proj;\n"
    "  float radius, nbias, maxc, mipb;\n"
    "  float islope, bft, bfb, dsens;\n"
    "  float nsens, cpow; uint seed, mips;\n"
    "};\n"
    "#define CT_RAYS " CT_STR(CT_RAYS_N) "\n"
    "#define CT_GOLDEN 2.3999632297286533\n"
    // contact: the occluders nearer than CT_NEAR x the sampling radius (their occlusion gets the power cpow in addition)
    "#define CT_NEAR 0.25\n"
    "static uint ct_seed(uint2 p) { uint2 q = p * uint2(1719413u * 929u, 140473u * 2467u * 11u); return q.x ^ q.y; }\n"
    "static uint ct_hash(uint n) { return n * (n ^ (n >> 15u)); }\n"
    "static uint2 ct_hash2(uint2 n) { return n * (n ^ (n >> 15u)); }\n"
    // the sphere-map normal in 2 x 5 bits (cortao_encodeNormal, cortao_decodeNormal)
    "static uint ct_enc(float3 n, float2 d) {\n"
    "  float2 e = n.xy * rsqrt(fma(n.z, 2.0, 2.0));\n"
    "  uint2 u = as_type<uint2>(int2(floor(fma(e, float2(15.0), d)))) & 31u;\n"
    "  return u.x | (u.y << 5u);\n"
    "}\n"
    "static float3 ct_dec(uint pd) {\n"
    "  int2 v = as_type<int2>(uint2(pd) << uint2(27u, 22u)) >> 27;\n"
    "  float2 e = float2(v) * (1.0 / 15.0);\n"
    "  float z = fma(-e.x, e.x, fma(-e.y, e.y, 1.0));\n"
    "  return float3(e * (2.0 * sqrt(max(z, 0.0))), fma(z, 2.0, -1.0));\n"
    "}\n"
    // the prepass: the view normal (nt) and the packed data with its mips (pm): the linear depth with the packed normal
    // in its low bits, 0 at the sky
    "kernel void ct_pre(depth2d<float, access::read> dt [[texture(0)]], texture2d<float, access::write> nt [[texture(1)]],\n"
    "  array<texture2d<uint, access::write>, 8> pm [[texture(2)]], constant AOC &c [[buffer(0)]],\n"
    "  constant CTC &k [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  uint2 res = uint2(dt.get_width(), dt.get_height());\n"
    "  if (p.x >= res.x || p.y >= res.y) return;\n"
    "  int2 ip = int2(p), mx = int2(res) - 1;\n"
    "  float z0 = dt.read(p);\n"
    "  float lin = z0 < 1.0 ? c.db / (z0 - c.da) : 0.0;\n"
    "  float3 n = float3(0.0, 0.0, 1.0);\n"
    "  uint pd = 0u;\n"
    "  if (lin > 0.0 && isfinite(lin)) {\n"
    "    float zc = view_z(z0, c);\n"
    "    float zl = view_z(dt.read(uint2(clamp(ip + int2(-1, 0), int2(0), mx))), c);\n"
    "    float zr = view_z(dt.read(uint2(clamp(ip + int2(1, 0), int2(0), mx))), c);\n"
    "    float zt = view_z(dt.read(uint2(clamp(ip + int2(0, -1), int2(0), mx))), c);\n"
    "    float zb = view_z(dt.read(uint2(clamp(ip + int2(0, 1), int2(0), mx))), c);\n"
    "    float4 e = edges_of(zc, zl, zr, zt, zb);\n"
    "    float2 px = float2(c.px, c.py), sp = (float2(p) + 0.5) * px;\n"
    "    float3 C = vpos(sp, zc, c);\n"
    "    float3 nl = normalize(vpos(sp + float2(-px.x, 0.0), zl, c) - C);\n"
    "    float3 nr = normalize(vpos(sp + float2(px.x, 0.0), zr, c) - C);\n"
    "    float3 nu = normalize(vpos(sp + float2(0.0, -px.y), zt, c) - C);\n"
    "    float3 nd = normalize(vpos(sp + float2(0.0, px.y), zb, c) - C);\n"
    "    float4 acc = saturate(float4(e.x * e.z, e.z * e.y, e.y * e.w, e.w * e.x) + 0.01);\n"
    "    float3 N = normalize(acc.x * cross(nl, nu) + acc.y * cross(nu, nr) + acc.z * cross(nr, nd) + acc.w * cross(nd, nl));\n"
    "    n = float3(N.xy, -N.z);\n"
    "    uint s = ct_hash(ct_seed(p) + k.seed);\n"
    "    float2 d = float2(float(s & 0xFFFFu), float(s >> 16u)) * (1.0 / 65535.0);\n"
    "    pd = (as_type<uint>(lin) & ~1023u) | (ct_enc(n, d) & 1023u);\n"
    "  }\n"
    "  nt.write(float4(n, 0.0), p);\n"
    "  pm[0].write(uint4(pd), p);\n"
    // the mips: each level keeps one of the four pixels below it, chosen by the seed
    "  uint2 q = p;\n"
    "  for (uint l = 1u; l < 8u; l++) {\n"
    "    uint2 nq = q >> 1u;\n"
    "    uint2 dd = uint2(k.seed) >> uint2(l * 2u, l * 2u + 1u);\n"
    "    bool wrong = (((q.x ^ nq.y ^ dd.x) | (q.y ^ nq.x ^ dd.y)) & 1u) != 0u;\n"
    "    q = nq; res = max(res >> 1u, uint2(1u));\n"
    "    if (l >= k.mips || wrong || q.x >= res.x || q.y >= res.y) return;\n"
    "    pm[l].write(uint4(pd), q);\n"
    "  }\n"
    "}\n"
    "static uint ct_load(texture2d<uint, access::read> pk, float2 uv, float mip, uint mips) {\n"
    "  uint l = uint(clamp(floor(mip + 0.5), 0.0, float(mips - 1u)));\n"
    "  float2 s = float2(float(pk.get_width(l)), float(pk.get_height(l)));\n"
    "  float2 t = floor(uv * s);\n"
    "  if (!(all(t >= 0.0) && all(t < s))) return 0u;\n"
    "  return pk.read(uint2(t), l).r;\n"
    "}\n"
    "static float3 ct_unproj(float4 up, float2 uv, float d, float3 o) {\n"
    "  return fma(float3(fma(uv, up.xy, up.zw), -1.0), float3(d), o);\n"
    "}\n"
    "static float3 ct_ray(uint i) {\n"
    "  float a = float(i) * CT_GOLDEN, r = sqrt((float(i) + 0.5) / float(CT_RAYS));\n"
    "  return float3(cos(a) * r, sin(a) * r, sqrt(1.0 - r * r));\n"
    "}\n"
    // the order of the pixels in a group of 16 x 16 threads (a Morton curve, for the cache)
    "static uint2 ct_deint(uint i) {\n"
    "  uint2 p = uint2(i, i) >> uint2(0u, 1u);\n"
    "  p &= 0x5555u; p = (p ^ (p >> 1u)) & 0x3333u; p = (p ^ (p >> 2u)) & 0x0f0fu; p = (p ^ (p >> 4u)) & 0x00ffu;\n"
    "  return p;\n"
    "}\n"
    // the main pass: CT_SAMPLES circular occluders from the packed data, the CT_RAYS rays of the hemisphere against them
    "kernel void ct_main(texture2d<uint, access::read> pk [[texture(0)]], texture2d<float, access::read> nt [[texture(1)]],\n"
    "  texture2d<float, access::write> ao [[texture(2)]], constant CTC &k [[buffer(0)]],\n"
    "  uint li [[thread_index_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]]) {\n"
    "  uint2 p = tg * 16u + ct_deint(li);\n"
    "  uint2 res = uint2(ao.get_width(), ao.get_height());\n"
    "  if (p.x >= res.x || p.y >= res.y) return;\n"
    "  float2 uv = (float2(p) + 0.5) / float2(res);\n"
    "  float ld = as_type<float>(pk.read(p).r);\n"
    "  if (ld == 0.0) { ao.write(float4(1.0), p); return; }\n"
    "  float3 n = nt.read(p).xyz;\n"
    "  float3 vp = ct_unproj(k.unproj, uv, ld, float3(0.0));\n"
    "  uint2 rnd = ct_hash2(uint2(ct_seed(p)) + uint2(k.seed & 0xFFFFu, k.seed >> 16u));\n"
    "  float rsr = float(rnd.x) * (2.0 * M_PI_F / 4294967295.0);\n"
    "  float dith = float(rnd.y) * (1.0 / 4294967295.0);\n"
    "  float rtr = float(rnd.x ^ rnd.y ^ k.seed) * (2.0 * M_PI_F / 4294967295.0);\n"
    "  float2 srot = float2(sin(rsr), cos(rsr));\n"
    // the sampling circle: the radius at most maxc x the depth; enlarged to see the whole sphere near the camera
    "  float crad = min(k.radius, ld * k.maxc);\n"
    "  float acr = crad * rsqrt(ld * ld - crad * crad), cr = acr * ld;\n"
    "  float3 vd = -normalize(vp);\n"
    "  float bmb = log2(acr * rsqrt(vd.z)) + k.mipb;\n"
    "  vp = fma(n, float3(k.nbias * ld), vp);\n"
    "  float2 sr = srot * cr;\n"
    "  float3x3 rs = float3x3(float3(sr.x, -sr.y, 0.0), float3(sr.y, sr.x, 0.0), float3(0.0, 0.0, 1.0));\n"
    "  float3 right, up;\n"
    "  { float a = 1.0 / (1.0 + vd.z), b = vd.x * vd.y * a;\n"
    "    right = float3(fma(vd.x * vd.x, a, -1.0), b, vd.x); up = float3(b, fma(vd.y * vd.y, a, -1.0), vd.y); }\n"
    "  if ((rnd.x & 1u) == 0u) right = -right;\n"
    "  float3x3 pj = float3x3(float3(k.proj.x, 0.0, 0.0), float3(0.0, k.proj.y, 0.0), float3(k.proj.zw, -1.0));\n"
    "  float3x3 ot = pj * (float3x3(right, up, vp) * rs);\n"
    // the tangent space of the rays, turned by a random angle around the normal
    "  float3 t0, b0;\n"
    "  { float a = 1.0 / (1.0 + n.z), b = n.x * n.y * a;\n"
    "    t0 = float3(fma(n.x * n.x, a, -1.0), b, n.x); b0 = float3(b, fma(n.y * n.y, a, -1.0), n.y); }\n"
    "  float rs0 = sin(rtr), rc0 = cos(rtr);\n"
    "  float3x3 ts = float3x3(rc0 * t0 + rs0 * b0, rc0 * b0 - rs0 * t0, n);\n"
    "  uint bits = 0u, nbits = 0u;\n"
    "  float cn2 = crad * crad * (CT_NEAR * CT_NEAR);\n"
    "  for (uint i = 0u; i < CT_SAMPLES; i++) {\n"
    "    float a = float(i) * CT_GOLDEN;\n"
    "    float2 spi = float2(cos(a), sin(a));\n"
    "    float ir = pow(float(i) / float(CT_SAMPLES), 1.75), orr = pow(float(i + 1u) / float(CT_SAMPLES), 1.75);\n"
    "    float2 isp = spi * ir, osp = spi * orr;\n"
    "    float sw = sqrt(orr * orr - ir * ir);\n"
    "    float3 pc = ot * float3(fma(osp - isp, float2(dith), isp), 1.0);\n"
    "    float2 sc = pc.xy / pc.z;\n"
    "    uint sd = ct_load(pk, sc, bmb + log2(orr), k.mips);\n"
    "    float3 dp = ct_unproj(k.unproj, sc, as_type<float>(sd), -vp);\n"
    "    float l2 = dot(dp, dp);\n"
    "    if (l2 < crad * crad && dot(dp, n) > 0.0) {\n"
    "      float il = rsqrt(l2);\n"
    "      float3 dir = dp * il;\n"
    "      float3 sn = ct_dec(sd);\n"
    "      float slc = rsqrt(max(dot(sn, vd), k.islope));\n"
    "      float orad = (crad * sw) * (slc * il);\n"
    "      if (dot(sn, dir) < k.bft) {\n"
    // a front face: the circle moves one radius into the occluder (no self-occlusion)
    "        float off = -orad / max(1.0 - orad * orad * 0.5, 0.000001);\n"
    "        dir = normalize(fma(sn, float3(off), dir));\n"
    "      } else orad *= mix(1.0, slc, k.bfb);\n"
    "      float3 hd = dir * ts;\n"
    "      float oc = max(0.0, 1.0 - orad * orad * 0.5);\n"
    "      uint m = 0u;\n"
    "      for (uint j = 0u; j < CT_RAYS; j++) if (dot(ct_ray(j), hd) > oc) m |= 1u << j;\n"
    "      bits |= m;\n"
    "      if (l2 < cn2) nbits |= m;\n"
    "    }\n"
    "  }\n"
    "  float v = fma(float(popcount(bits)), -1.0 / float(CT_RAYS), 1.0);\n"
    "  float vn = fma(float(popcount(nbits)), -1.0 / float(CT_RAYS), 1.0);\n"
    "  ao.write(float4(v * (vn > 0.0 ? pow(vn, k.cpow) : 0.0)), p);\n"
    "}\n"
    // the filter pass: each thread filters the 2 x 2 pixels around the corner p (the gather)
    "static uint4 ct_g4(texture2d<uint, access::read> t, int2 p, int2 o) {\n"
    "  int2 s = int2(t.get_width(), t.get_height()), b = p + o;\n"
    "  int2 q[4] = {b + int2(-1, 0), b, b + int2(0, -1), b + int2(-1, -1)};\n"
    "  uint4 r;\n"
    "  for (int i = 0; i < 4; i++) r[i] = all(q[i] >= int2(0)) && all(q[i] < s) ? t.read(uint2(q[i])).r : 0u;\n"
    "  return r;\n"
    "}\n"
    "static float4 ct_g4f(texture2d<float, access::read> t, int2 p, int2 o) {\n"
    "  int2 s = int2(t.get_width(), t.get_height()), b = p + o;\n"
    "  int2 q[4] = {b + int2(-1, 0), b, b + int2(0, -1), b + int2(-1, -1)};\n"
    "  float4 r;\n"
    "  for (int i = 0; i < 4; i++) r[i] = all(q[i] >= int2(0)) && all(q[i] < s) ? t.read(uint2(q[i])).r : 0.0;\n"
    "  return r;\n"
    "}\n"
    "static int4 ct_nx(uint4 pd) { return as_type<int4>(pd << 27u) >> 27; }\n"
    "static int4 ct_ny(uint4 pd) { return as_type<int4>(pd << 22u) >> 27; }\n"
    "static float4 ct_w(uint4 pd, int2 o, float4 dm, float doff, float4 dx, float4 dy, int4 cx, int4 cy, float nem) {\n"
    "  float4 sd = fma(as_type<float4>(pd), dm, float4(doff));\n"
    "  float4 er = abs(fma(dx, float4(float(o.x)), fma(dy, float4(float(o.y)), sd)));\n"
    "  int4 nx = ct_nx(pd) - cx, ny = ct_ny(pd) - cy;\n"
    "  er = fma(float4(nx * nx + ny * ny), float4(nem), er);\n"
    "  return exp2(-er);\n"
    "}\n"
    "kernel void ct_filter(texture2d<uint, access::read> pk [[texture(0)]], texture2d<float, access::read> ai [[texture(1)]],\n"
    "  texture2d<float, access::write> ao [[texture(2)]], constant CTC &k [[buffer(0)]], uint2 t [[thread_position_in_grid]]) {\n"
    "  int2 res = int2(ao.get_width(), ao.get_height());\n"
    "  int2 p = int2(t) * 2 + 1;\n"
    "  if (p.x > res.x || p.y > res.y) return;\n"
    "  int2 oc[4] = {int2(p.x - 1, p.y), p, int2(p.x, p.y - 1), p - 1};\n"
    "  uint4 cp = ct_g4(pk, p, int2(0));\n"
    "  float4 sum = float4(1.0);\n"
    "  if (any(cp != 0u)) {\n"
    "    float4 cd = as_type<float4>(cp), icd = 1.0 / cd;\n"
    "    float4 dx = (cd.xxww - cd.yyzz) * icd * k.dsens, dy = (cd.wzzw - cd.xyyx) * icd * k.dsens;\n"
    "    float4 dm = k.dsens * icd;\n"
    "    int4 cx = ct_nx(cp), cy = ct_ny(cp);\n"
    "    float nem = k.nsens * (1.0 / 32.0);\n"
    "    float4 ws = float4(1.0);\n"
    "    sum = ct_g4f(ai, p, int2(0));\n"
    "    const int2 off[6] = {int2(3, 0), int2(6, 0), int2(3, 3), int2(0, 3), int2(0, 6), int2(3, -3)};\n"
    "    for (int i = 0; i < 6; i++) {\n"
    "      int2 o = off[i];\n"
    "      float4 mw = min(ct_w(ct_g4(pk, p, -o), -o, dm, -k.dsens, dx, dy, cx, cy, nem),\n"
    "                      ct_w(ct_g4(pk, p, o), o, dm, -k.dsens, dx, dy, cx, cy, nem));\n"
    "      ws = fma(mw, float4(2.0), ws);\n"
    "      sum = fma(ct_g4f(ai, p, -o), mw, sum);\n"
    "      sum = fma(ct_g4f(ai, p, o), mw, sum);\n"
    "    }\n"
    "    sum /= ws;\n"
    "  }\n"
    "  for (int i = 0; i < 4; i++)\n"
    "    if (oc[i].x < res.x && oc[i].y < res.y) ao.write(float4(cp[i] != 0u ? sum[i] : 1.0), uint2(oc[i]));\n"
    "}\n"
    // XeGTAO denoise (the composite of ray-traced ambient occlusion): an edge-aware 3x3 filter; beta is the weight of the center pixel
    "static float4 rd(texture2d<float, access::read> t, int2 q, int2 mx) { return t.read(uint2(clamp(q, int2(0), mx))); }\n"
    "static float denoise(texture2d<float, access::read> a, texture2d<float, access::read> e, int2 ip, float beta) {\n"
    "  int2 mx = int2(a.get_width() - 1, a.get_height() - 1);\n"
    "  float4 ec = rd(e, ip, mx);\n"
    "  float4 el = rd(e, ip + int2(-1, 0), mx), er = rd(e, ip + int2(1, 0), mx);\n"
    "  float4 et = rd(e, ip + int2(0, -1), mx), eb = rd(e, ip + int2(0, 1), mx);\n"
    "  float edginess = saturate(4.0 - 2.5 - (ec.x + ec.y + ec.z + ec.w)) / (4.0 - 2.5) * 0.5;\n"
    "  ec = saturate(ec + edginess);\n"
    "  ec *= float4(el.y, er.x, et.w, eb.z);\n"
    "  const float dw = 0.425;\n"
    "  float wtl = dw * (ec.x * el.z + ec.z * et.x), wtr = dw * (ec.z * et.y + ec.y * er.z);\n"
    "  float wbl = dw * (ec.w * eb.x + ec.x * el.w), wbr = dw * (ec.y * er.w + ec.w * eb.y);\n"
    "  float sum = beta * rd(a, ip, mx).r;\n"
    "  sum += ec.x * rd(a, ip + int2(-1, 0), mx).r + ec.y * rd(a, ip + int2(1, 0), mx).r;\n"
    "  sum += ec.z * rd(a, ip + int2(0, -1), mx).r + ec.w * rd(a, ip + int2(0, 1), mx).r;\n"
    "  sum += wtl * rd(a, ip + int2(-1, -1), mx).r + wtr * rd(a, ip + int2(1, -1), mx).r;\n"
    "  sum += wbl * rd(a, ip + int2(-1, 1), mx).r + wbr * rd(a, ip + int2(1, 1), mx).r;\n"
    "  float ws = beta + ec.x + ec.y + ec.z + ec.w + wtl + wtr + wbl + wbr;\n"
    "  return sum / ws;\n"
    "}\n"
    // screen-space global illumination at half size: per pixel, `slices` directions in the screen, each to both
    // sides, `steps` samples along each side within `radius` (view units) from the pixel. Each side has a visibility
    // bitmask (32 sectors of the angle from the view direction, 0 to pi). A sample in front of the surface is a surface
    // of thickness `thick` (view units) behind its depth: it covers the sectors from the angle of its front to the angle
    // of its back. It gives its light (the downsampled scene, col) for the sectors that no nearer sample covers,
    // weighted by the solid angle of those sectors (the sector count x pi / 32 x the sine of the middle angle), the
    // cosine to the normal and a distance falloff. A thin object thus hides only the light directly behind it, not all
    // the light below its angle. The normal comes from the depth of the neighbours.
    // nidx: the frame index of the noise (0 .. 63): the directions and the sample positions change from frame to frame
    // (the spatio-temporal noise of XeGTAO, Hilbert index + 288 x nidx), so that the history (gi_accum) gets
    // different samples in each frame
    "struct GIC { float mulx, muly, addx, addy; float radius, intensity, maxpx, thick; uint slices, steps, nidx, pad2; };\n"
    "static float3 gpos(float2 sp, float z, constant GIC &g) { return float3((float2(g.mulx, g.muly) * sp + float2(g.addx, g.addy)) * z, z); }\n"
    // the scene at half size (a 2x2 mean; values above 64 and values that are not finite or not positive are
    // limited, so that single bright pixels do not make bright spots)
    "static float3 down4(texture2d<float, access::read> c, uint2 p) {\n"
    "  uint2 mx = uint2(c.get_width() - 1, c.get_height() - 1), b = p * 2;\n"
    "  float3 s = float3(0.0);\n"
    "  for (uint i = 0; i < 4; i++) {\n"
    "    float3 v = c.read(min(b + uint2(i & 1u, i >> 1), mx)).rgb;\n"
    "    s += select(float3(0.0), min(v, float3(64.0)), isfinite(v) && v > 0.0);\n"
    "  }\n"
    "  return s * 0.25;\n"
    "}\n"
    "kernel void gi_down(texture2d<float, access::read> c [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],\n"
    "  uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  o.write(float4(down4(c, p), 1.0), p);\n"
    "}\n"
    // the history of global illumination and of the reflections. col: the columns of R = inverse(M) * M_prev
    // (clip_prev = clip * R, row vectors, M = view * projection). The clip position of a half-size pixel comes from its
    // view distance t (depth mip 1): z = da + db / t. Then q = clip * R has q.w = w_prev / w, so the view distance in
    // the previous camera is q.w x t. The result is the bilinear mean of the four history pixels at the previous
    // position whose view distance (hz) is within 3 % of it. ok = false (and the result 0) when there is no such pixel.
    // Moving objects (omon != 0): om is the motion of the moving objects alone in the previous frame (obj_motion; in
    // history pixels, previous - current; 0 where no moving object was). When the position of the camera alone (hp) is
    // on a moving object, the object is taken to move as in the previous frame: first the history at
    // hp + om(hp + om(hp)), from the history pixels that were on a moving object (an estimate, one frame late), then,
    // when that has no such pixel, the history at hp. mv: the distance from the pixel to hp (the motion of the camera
    // at the pixel, in history pixels).
    "struct GIT { float4 col[4]; float da, db, bounce, pad; uint valid, om, pad2, pad3; };\n"
    "static float4 hist_taps(texture2d<float, access::read> hist, texture2d<float, access::read> hz,\n"
    "  texture2d<float, access::read> om, float2 hp, float tp, bool moving, thread float &ws) {\n"
    "  int2 mx = int2(hist.get_width() - 1, hist.get_height() - 1);\n"
    "  int2 b = int2(floor(hp)); float2 fr = hp - float2(b);\n"
    "  float4 s = float4(0.0); ws = 0.0;\n"
    "  for (int i = 0; i < 4; i++) {\n"
    "    int2 o = int2(i & 1, i >> 1), qq = b + o;\n"
    "    if (any(qq < 0) || any(qq > mx)) continue;\n"
    "    if (abs(hz.read(uint2(qq)).r - tp) > 0.03 * tp) continue;\n"
    "    if (moving && all(om.read(uint2(qq)).xy == 0.0)) continue;\n"
    "    float w = (o.x != 0 ? fr.x : 1.0 - fr.x) * (o.y != 0 ? fr.y : 1.0 - fr.y);\n"
    "    s += hist.read(uint2(qq)) * w; ws += w;\n"
    "  }\n"
    "  return s;\n"
    "}\n"
    "static float4 gi_hist(texture2d<float, access::read> hist, texture2d<float, access::read> hz, float2 sp, float t,\n"
    "  constant float4 *col, float da, float db, texture2d<float, access::read> om, uint omon, thread bool &ok, thread float &mv) {\n"
    "  ok = false; mv = 0.0;\n"
    "  float4 c = float4(2.0 * sp.x - 1.0, 1.0 - 2.0 * sp.y, da + db / t, 1.0);\n"
    "  float4 q = float4(dot(c, col[0]), dot(c, col[1]), dot(c, col[2]), dot(c, col[3]));\n"
    "  if (!(q.w > 1e-6)) return float4(0.0);\n"
    "  float2 n = q.xy / q.w;\n"
    "  float tp = q.w * t;\n"
    "  float2 hp = float2(n.x * 0.5 + 0.5, 0.5 - n.y * 0.5) * float2(hist.get_width(), hist.get_height()) - 0.5;\n"
    "  if (!all(isfinite(hp))) return float4(0.0);\n"
    "  mv = length(hp - (sp * float2(hist.get_width(), hist.get_height()) - 0.5));\n"
    "  float ws = 0.0;\n"
    "  float4 s = float4(0.0);\n"
    "  if (omon != 0u) {\n"
    "    int2 mo = int2(om.get_width() - 1, om.get_height() - 1);\n"
    "    float2 m = om.read(uint2(clamp(int2(floor(hp + 0.5)), int2(0), mo))).xy;\n"
    "    if (any(m != 0.0)) m = om.read(uint2(clamp(int2(floor(hp + m + 0.5)), int2(0), mo))).xy;\n"
    "    if (any(m != 0.0) && all(isfinite(m))) s = hist_taps(hist, hz, om, hp + m, tp, true, ws);\n"
    "  }\n"
    "  if (!(ws > 1e-3)) s = hist_taps(hist, hz, om, hp, tp, false, ws);\n"
    "  ok = ws > 1e-3;\n"
    "  return ok ? s / ws : float4(0.0);\n"
    "}\n"
    // variance clipping: h limited to the mean +- clip standard deviations of the 3x3 pixels of t around p
    "static float4 vclip(texture2d<float, access::read> t, uint2 p, float4 h, float clip) {\n"
    "  int2 mx = int2(t.get_width() - 1, t.get_height() - 1);\n"
    "  float4 m1 = float4(0.0), m2 = float4(0.0);\n"
    "  for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {\n"
    "    float4 v = t.read(uint2(clamp(int2(p) + int2(x, y), int2(0), mx)));\n"
    "    m1 += v; m2 += v * v;\n"
    "  }\n"
    "  m1 /= 9.0;\n"
    "  float4 sd = sqrt(max(m2 / 9.0 - m1 * m1, 0.0));\n"
    "  return clamp(h, m1 - clip * sd, m1 + clip * sd);\n"
    "}\n"
    // the half-size scene of global illumination with a second bounce: the scene, plus the global illumination of the
    // previous frame at this surface (gi_hist) times the estimate of the albedo of the composite (the hue of the pixel
    // at a reflectance of 0.5) times `bounce`. rep: the history at this pixel for gi_accum.
    "kernel void gi_down_bounce(texture2d<float, access::read> c [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],\n"
    "  texture2d<float> dz [[texture(2)]], texture2d<float, access::read> hist [[texture(3)]],\n"
    "  texture2d<float, access::read> hz [[texture(4)]], texture2d<float, access::write> rep [[texture(5)]], texture2d<float, access::read> om [[texture(6)]],\n"
    "  constant GIT &k [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  float3 s = down4(c, p);\n"
    "  float t = dz.read(p, 1).r;\n"
    "  float4 h = float4(0.0);\n"
    "  bool ok = false; float mv = 0.0;\n"
    "  if (k.valid != 0u && t < SKY * 0.5) h = gi_hist(hist, hz, (float2(p) + 0.5) / float2(o.get_width(), o.get_height()), t, k.col, k.da, k.db, om, k.om, ok, mv);\n"
    "  rep.write(h, p);\n"
    "  if (h.a > 0.0) {\n"
    "    float mc = max(s.r, max(s.g, s.b));\n"
    "    s = min(s + max(h.rgb, 0.0) * (s / max(mc, 1e-3)) * (0.5 * k.bounce), float3(64.0));\n"
    "  }\n"
    "  o.write(float4(s, 1.0), p);\n"
    "}\n"
    // the temporal accumulation of global illumination: the history at this pixel (rep, from gi_down_bounce) is
    // limited to the mean +- clip standard deviations of the 3x3 pixels of the new result (g0: the result of this frame
    // after the depth-aware blur gi_blur, so that the noise of the few samples does not widen the range) (variance clipping: a
    // change of the light replaces old values), then the new result is added with the weight 1 / n. n (in alpha) is
    // the number of frames in the history, at most hmax. The view distance of the pixel goes to hz for the next frame.
    "struct GIA { float hmax, clip, pad0, pad1; };\n"
    "kernel void gi_accum(texture2d<float, access::read> g0 [[texture(0)]], texture2d<float, access::read> rep [[texture(1)]],\n"
    "  texture2d<float> dz [[texture(2)]], texture2d<float, access::write> hist [[texture(3)]],\n"
    "  texture2d<float, access::write> hz [[texture(4)]], constant GIA &k [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= hist.get_width() || p.y >= hist.get_height()) return;\n"
    "  float3 cur = g0.read(p).rgb;\n"
    "  float4 h = rep.read(p);\n"
    "  float4 r = float4(cur, 1.0);\n"
    "  if (h.a > 0.0) {\n"
    "    float3 hc = vclip(g0, p, h, k.clip).rgb;\n"
    "    float n = min(h.a + 1.0, k.hmax);\n"
    "    r = float4(mix(hc, cur, 1.0 / n), n);\n"
    "  }\n"
    "  hist.write(r, p);\n"
    "  hz.write(float4(dz.read(p, 1).r), p);\n"
    "}\n"
    // the motion of the moving objects alone, for the histories of the next frame (gi_hist): for each history pixel, the
    // first of its 2 x 2 scene pixels on a moving object (the velocity buffer of the game, v: e.x > 0; as taa_vel) gives
    // the motion of the game minus the motion of the camera (cam: taa_mv before taa_vel), in history pixels (kx, ky),
    // previous - current, y down. 0: no moving object at the pixel.
    "struct OMP { float sx, sy, kx, ky; };\n"
    "kernel void obj_motion(texture2d<float, access::read> v [[texture(0)]], texture2d<float, access::read> cam [[texture(1)]],\n"
    "  texture2d<float, access::write> o [[texture(2)]], constant OMP &k [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  uint2 mx = uint2(v.get_width() - 1, v.get_height() - 1);\n"
    "  float2 r = float2(0.0);\n"
    "  for (uint i = 0; i < 4u; i++) {\n"
    "    uint2 q = min(p * 2u + uint2(i & 1u, i >> 1u), mx);\n"
    "    float2 e = v.read(q).xy;\n"
    "    if (!(e.x > 0.0)) continue;\n"
    "    r = ((e * 2.0 - 1.0) * float2(k.sx, k.sy) - cam.read(q).xy) * float2(k.kx, k.ky);\n"
    "    break;\n"
    "  }\n"
    "  o.write(float4(all(isfinite(r)) ? r : float2(0.0), 0.0, 0.0), p);\n"
    "}\n"
    "kernel void gi_main(texture2d<float> dz [[texture(0)]], texture2d<float> col [[texture(1)]],\n"
    "  texture2d<float, access::write> o [[texture(2)]], texture2d<ushort, access::read> hl [[texture(3)]],\n"
    "  constant GIC &g [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  constexpr sampler pc(filter::nearest, mip_filter::nearest, address::clamp_to_edge);\n"
    "  constexpr sampler lc(filter::linear, mip_filter::linear, address::clamp_to_edge);\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  float2 opx = 1.0 / float2(o.get_width(), o.get_height());\n"
    "  float2 sp = (float2(p) + 0.5) * opx;\n"
    "  float zc = dz.sample(pc, sp, level(1.0)).r;\n"
    "  if (zc >= SKY * 0.5) { o.write(float4(0.0), p); return; }\n"
    "  float2 ox = float2(opx.x, 0.0), oy = float2(0.0, opx.y);\n"
    "  float zl = dz.sample(pc, sp - ox, level(1.0)).r, zr = dz.sample(pc, sp + ox, level(1.0)).r;\n"
    "  float zt = dz.sample(pc, sp - oy, level(1.0)).r, zb = dz.sample(pc, sp + oy, level(1.0)).r;\n"
    "  float3 C = gpos(sp, zc, g);\n"
    // the neighbour on the same surface (the smaller depth difference) on each axis
    "  float3 dx = abs(zr - zc) < abs(zc - zl) ? gpos(sp + ox, zr, g) - C : C - gpos(sp - ox, zl, g);\n"
    "  float3 dy = abs(zb - zc) < abs(zc - zt) ? gpos(sp + oy, zb, g) - C : C - gpos(sp - oy, zt, g);\n"
    "  float3 N = normalize(cross(dx, dy));\n"
    "  float3 V = normalize(-C);\n"
    "  if (dot(N, V) < 0.0) N = -N;\n"
    "  float srp = min(g.radius / (abs(g.mulx) * zc) * float(o.get_width()), g.maxpx);\n"
    "  if (!(srp >= 2.0)) { o.write(float4(0.0), p); return; }\n"
    "  uint hi = uint(hl.read(p % 64).r) + 288u * g.nidx;\n"
    "  float ns = fract(0.5 + float(hi) * 0.75487766624669276), nj = fract(0.5 + float(hi) * 0.56984029099805326);\n"
    "  float3 acc = float3(0.0);\n"
    "  for (uint s = 0; s < GI_SLICES; s++) {\n"
    "    float phi = (float(s) + ns) / float(GI_SLICES) * M_PI_F;\n"
    "    float2 dir = float2(cos(phi), sin(phi));\n"
    "    for (int side = 0; side < 2; side++) {\n"
    "      float2 dv = side == 0 ? dir : -dir;\n"
    "      uint bits = 0u;\n"
    "      for (uint j = 0; j < GI_STEPS; j++) {\n"
    "        float t = (float(j) + fract(nj + float(j + s * GI_STEPS) * 0.6180339887498948)) / float(GI_STEPS);\n"
    "        float r = t * t * srp + 1.0;\n"   // the distance in pixels (dv has a length of 1)
    "        float2 off = dv * r;\n"
    "        float2 us = sp + off * opx;\n"
    "        if (any(us < 0.0) || any(us > 1.0)) break;\n"
    "        float lv = clamp(log2(r) - 1.0, 0.0, 3.0);\n"
    "        float zs = dz.sample(pc, us, level(lv + 1.0)).r;\n"
    "        if (zs >= SKY * 0.5) continue;\n"
    "        float3 P = gpos(us, zs, g), d = P - C;\n"
    "        float l = length(d);\n"
    "        if (l < 1e-4) continue;\n"
    "        float3 dn = d / l;\n"
    "        float nd = dot(N, dn);\n"
    "        if (nd <= 0.0) continue;\n"   // behind the surface: no light, and it covers no sector
    "        float3 bk = normalize(P + normalize(P) * g.thick - C);\n"   // the back of the sample (away from the camera)
    "        float a0 = acos(clamp(dot(dn, V), -1.0, 1.0)), a1 = acos(clamp(dot(bk, V), -1.0, 1.0));\n"
    "        uint i0 = min(uint(min(a0, a1) * (32.0 / M_PI_F)), 31u), i1 = min(uint(max(a0, a1) * (32.0 / M_PI_F)), 31u);\n"
    "        uint cov = (i1 - i0 >= 31u ? 0xffffffffu : (1u << (i1 - i0 + 1u)) - 1u) << i0;\n"
    "        uint nw = cov & ~bits;\n"
    "        bits |= cov;\n"
    "        if (nw == 0u) continue;\n"
    "        float fo = saturate(1.0 - (l * l) / (g.radius * g.radius));\n"
    "        acc += col.sample(lc, us, level(lv)).rgb * (float(popcount(nw)) * (M_PI_F / 32.0) * sin(0.5 * (a0 + a1)) * nd * fo);\n"
    "      }\n"
    "    }\n"
    "  }\n"
    "  o.write(float4(acc * (g.intensity / float(2u * GI_SLICES)), 1.0), p);\n"
    "}\n"
    // a depth-aware 5x5 blur of the half-size result
    // (also the blur of the reflections; g.fk: the falloff of the weight with the squared distance in pixels).
    // g.hch < 4: the input is a history, and its channel g.hch is the number of frames n of the center pixel (at most
    // g.hmax); the falloff is then g.fk x n / g.hmax (at least g.fk / g.hmax). A pixel with a short history (a surface
    // that the camera motion just uncovered: few samples) gets an almost even 5x5 blur, a full history the blur of g.fk.
    // A group of 8x8 threads reads its 12x12 pixels (edge pixels repeat at the borders) once into threadgroup
    // memory; every thread reaches the barriers, only the write checks the bounds.
    // g.desp 1 (ray-traced global illumination before the accumulation): first, a pixel brighter than all of its 8
    // neighbours gets the luminance of the brightest neighbour (a ray that hit a small bright spot is a single-pixel
    // outlier; else the blur spreads it and the variance clipping of gi_accum keeps it as a speckle).
    "struct GBK { float fk, hmax; uint hch, desp; };\n"
    "kernel void gi_blur(texture2d<float, access::read> a [[texture(0)]], texture2d<float> dz [[texture(1)]],\n"
    "  texture2d<float, access::write> o [[texture(2)]], constant GBK &g [[buffer(0)]], uint2 p [[thread_position_in_grid]],\n"
    "  uint2 lid [[thread_position_in_threadgroup]], uint li [[thread_index_in_threadgroup]]) {\n"
    "  threadgroup float4 tc[12][12];\n"
    "  threadgroup float tz[12][12];\n"
    "  threadgroup float4 tq[12][12];\n"
    "  int2 mx = int2(o.get_width() - 1, o.get_height() - 1), org = int2(p) - int2(lid) - 2;\n"
    "  for (uint i = li; i < 144u; i += 64u) {\n"
    "    uint2 t = uint2(i % 12u, i / 12u);\n"
    "    uint2 q = uint2(clamp(org + int2(t), int2(0), mx));\n"
    "    tc[t.y][t.x] = a.read(q); tz[t.y][t.x] = dz.read(q, 1).r;\n"
    "  }\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  if (g.desp != 0u) {\n"
    "    const float3 lw = float3(0.2126, 0.7152, 0.0722);\n"
    "    for (uint i = li; i < 144u; i += 64u) {\n"
    "      int2 t = int2(i % 12u, i / 12u);\n"
    "      float4 c = tc[t.y][t.x];\n"
    "      float lc = dot(c.rgb, lw), lm = 0.0;\n"
    "      for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {\n"
    "        int2 u = t + int2(x, y);\n"
    "        if ((x == 0 && y == 0) || any(u < int2(0)) || any(u > int2(11))) continue;\n"
    "        lm = max(lm, dot(tc[u.y][u.x].rgb, lw));\n"
    "      }\n"
    "      tq[t.y][t.x] = lc > lm ? float4(c.rgb * (lm / lc), c.a) : c;\n"
    "    }\n"
    "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "    for (uint i = li; i < 144u; i += 64u) tc[i / 12u][i % 12u] = tq[i / 12u][i % 12u];\n"
    "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  }\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  float zc = tz[lid.y + 2][lid.x + 2], fk = g.fk;\n"
    "  if (g.hch < 4u) fk *= clamp(tc[lid.y + 2][lid.x + 2][g.hch] / g.hmax, 1.0 / g.hmax, 1.0);\n"
    "  float4 s = float4(0.0); float ws = 0.0;\n"
    "  for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {\n"
    "    uint2 t = uint2(int2(lid) + 2 + int2(x, y));\n"
    "    float w = exp(-float(x * x + y * y) * fk) * saturate(1.0 - abs(tz[t.y][t.x] - zc) / (0.03 * zc));\n"
    "    s += tc[t.y][t.x] * w; ws += w;\n"
    "  }\n"
    "  o.write(ws > 0.0 ? s / ws : float4(0.0), p);\n"
    "}\n"
    // screen-space reflections at half size. The normal of the pixel comes from the depth of its neighbours (full
    // size); the ray is the view direction reflected at the normal. The ray goes along a line in the screen from the
    // pixel to the projection of its end (distance maxd, kept in front of the camera, cut at the edge of the screen),
    // with 1/z linear along the line (perspective-correct). A step behind the depth of the scene, by less than the
    // thickness, is a hit; `refine` bisection steps then find the surface. A hit on a surface that faces away from the
    // ray is not used. The game has no material data: all surfaces are a rough dielectric (F0 0.04, roughness
    // `rough`). The weight is the environment reflectance of such a surface (env_brdf), with fades at the edge of the
    // screen, at the end of the ray and for rays toward the camera. The color comes from the half-size scene with mips
    // (col): the mip level is the width of the reflection cone at the hit (it grows with the distance of the hit), so
    // that the reflection is blurred as on a rough surface.
    // Output: the reflected color multiplied by the weight, and the weight.
    "struct SRC { float mulx, muly, addx, addy; float maxd, thick, edge, rough; uint steps, refine, nidx, mat; };\n"
    // the split-sum environment reflectance of GGX for reflectance f0, roughness r and N.V nv (the analytic fit of
    // B. Karis, "Physically Based Shading on Mobile", 2014)
    "static float env_brdf(float f0, float r, float nv) {\n"
    "  float4 q = r * float4(-1.0, -0.0275, -0.572, 0.022) + float4(1.0, 0.0425, 1.04, -0.04);\n"
    "  float a = min(q.x * q.x, exp2(-9.28 * nv)) * q.x + q.y;\n"
    "  float2 ab = float2(-1.04, 1.04) * a + q.zw;\n"
    "  return f0 * ab.x + ab.y;\n"
    "}\n"
    "static float3 rpos(float2 sp, float z, constant SRC &g) { return float3((float2(g.mulx, g.muly) * sp + float2(g.addx, g.addy)) * z, z); }\n"
    "static float2 rproj(float3 v, constant SRC &g) { return (v.xy / v.z - float2(g.addx, g.addy)) / float2(g.mulx, g.muly); }\n"
    "static float3 rnormal(texture2d<float> dz, float2 sp, float2 px, float zc, constant SRC &g) {\n"
    "  constexpr sampler pc(filter::nearest, mip_filter::nearest, address::clamp_to_edge);\n"
    "  float2 ox = float2(px.x, 0.0), oy = float2(0.0, px.y);\n"
    "  float zl = dz.sample(pc, sp - ox, level(0.0)).r, zr = dz.sample(pc, sp + ox, level(0.0)).r;\n"
    "  float zt = dz.sample(pc, sp - oy, level(0.0)).r, zb = dz.sample(pc, sp + oy, level(0.0)).r;\n"
    "  float3 C = rpos(sp, zc, g);\n"
    "  float3 dx = abs(zr - zc) < abs(zc - zl) ? rpos(sp + ox, zr, g) - C : C - rpos(sp - ox, zl, g);\n"
    "  float3 dy = abs(zb - zc) < abs(zc - zt) ? rpos(sp + oy, zb, g) - C : C - rpos(sp - oy, zt, g);\n"
    "  float3 N = normalize(cross(dx, dy));\n"
    "  return dot(N, -C) < 0.0 ? -N : N;\n"
    "}\n"
    // With the material reflection (g.mat != 0; mk: rfl_mask): only the pixels of materials with a cube map have a
    // reflection, with the full weight (the composite multiplies it by their reflectance), and `rough` is 0 (sharp).
    "kernel void ssr_main(texture2d<float> dz [[texture(0)]], texture2d<float> col [[texture(1)]],\n"
    "  texture2d<float, access::write> o [[texture(2)]], texture2d<ushort, access::read> hl [[texture(3)]],\n"
    "  texture2d<float, access::read> mk [[texture(4)]],\n"
    "  constant SRC &g [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  constexpr sampler pc(filter::nearest, mip_filter::nearest, address::clamp_to_edge);\n"
    "  constexpr sampler lc(filter::linear, mip_filter::linear, address::clamp_to_edge);\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  if (g.mat != 0u && mk.read(p).r == 0.0) { o.write(float4(0.0), p); return; }\n"
    "  float2 fs = float2(dz.get_width(), dz.get_height()), px = 1.0 / fs;\n"
    "  float2 sp = (min(float2(p * 2u), fs - 1.0) + 0.5) * px;\n"   // a pixel of the full-size depth
    "  float zc = dz.sample(pc, sp, level(0.0)).r;\n"
    "  if (zc >= SKY * 0.5) { o.write(float4(0.0), p); return; }\n"
    "  float3 N = rnormal(dz, sp, px, zc, g);\n"
    "  float3 C = rpos(sp, zc, g), V = normalize(-C);\n"
    "  float3 R = reflect(-V, N);\n"
    "  float F = g.mat != 0u ? 1.0 : env_brdf(0.04, g.rough, saturate(dot(N, V)));\n"
    "  float fz = saturate(1.0 + 2.0 * R.z);\n"
    "  float len = g.maxd;\n"
    "  if (R.z < 0.0) len = min(len, 0.9 * C.z / -R.z);\n"
    "  float3 E1 = C + R * len;\n"
    "  float2 dv = rproj(E1, g) - sp;\n"
    "  float tmax = 1.0;\n"
    "  if (dv.x > 0.0) tmax = min(tmax, (1.0 - sp.x) / dv.x); else if (dv.x < 0.0) tmax = min(tmax, -sp.x / dv.x);\n"
    "  if (dv.y > 0.0) tmax = min(tmax, (1.0 - sp.y) / dv.y); else if (dv.y < 0.0) tmax = min(tmax, -sp.y / dv.y);\n"
    "  float pl = length(dv * fs);\n"   // pixels of the full ray in the screen
    "  if (!(fz > 0.0) || !(pl * tmax >= 4.0)) { o.write(float4(0.0), p); return; }\n"
    "  float t0 = 2.0 / pl, iz0 = 1.0 / C.z, iz1 = 1.0 / E1.z;\n"
    "  float jit = fract(0.5 + float(uint(hl.read(p % 64).r) + 288u * g.nidx) * 0.6180339887498948);\n"
    "  float lo = t0, th = -1.0, zp = C.z;\n"
    "  for (uint j = 0; j < SR_STEPS; j++) {\n"
    "    float t = mix(t0, tmax, (float(j) + jit) / float(SR_STEPS));\n"
    "    float zr = 1.0 / mix(iz0, iz1, t);\n"
    "    float zs = dz.sample(pc, sp + dv * t, level(0.0)).r;\n"
    "    float d = zr - zs;\n"
    "    if (d > 0.0 && d < max(g.thick * zs, 1.5 * abs(zr - zp))) { th = t; break; }\n"
    "    lo = t; zp = zr;\n"
    "  }\n"
    "  if (th < 0.0) { o.write(float4(0.0), p); return; }\n"
    "  float hi = th;\n"
    "  for (uint r = 0; r < SR_REFINE; r++) {\n"
    "    float t = 0.5 * (lo + hi);\n"
    "    if (1.0 / mix(iz0, iz1, t) > dz.sample(pc, sp + dv * t, level(0.0)).r) hi = t; else lo = t;\n"
    "  }\n"
    "  float2 us = sp + dv * hi;\n"
    "  float zh = dz.sample(pc, us, level(0.0)).r;\n"
    "  if (zh >= SKY * 0.5 || dot(rnormal(dz, us, px, zh, g), R) >= 0.0) { o.write(float4(0.0), p); return; }\n"
    "  float2 eu = min(us, 1.0 - us);\n"
    "  float fe = saturate(min(eu.x, eu.y) / g.edge);\n"
    "  float fd = 1.0 - smoothstep(0.6, 1.0, hi);\n"
    "  float cw = length((us - sp) * float2(col.get_width(), col.get_height())) * 2.0 * g.rough * g.rough;\n"   // the cone width (pixels of col)
    "  float3 rc = col.sample(lc, us, level(log2(max(cw, 1.0)))).rgb;\n"
    "  float wgt = F * fz * fe * fd;\n"
    "  o.write(float4(rc * wgt, wgt), p);\n"
    "}\n"
    // the material reflection (EnhScene rfl_z): the pixel of scene depth z has it when the depth of its nearest fragment
    // with a material cube map is z (the same fragment; a margin for the rounding of the depth)
    // with a reflectance (the largest channel of rfl_w) of at least RFL_MINW: a lower reflectance adds less than
    // RFL_MINW of the reflected light, and the pixel keeps the game's reflection
    // (UNCONFIRMED tuning: a dielectric of F0 0.04 reflects 0.02 .. 0.04 of the light away from grazing angles)
    "#define RFL_MINW 0.02\n"
    "static bool rfl_hit(float z, float zr, float3 w) {\n"
    "  return z < 1.0 && abs(zr - z) <= 1e-6 + 1e-5 * z && max(w.r, max(w.g, w.b)) >= RFL_MINW;\n"
    "}\n"
    // the material reflection at half size (the pixels of ssr_main and rtr_trace): 1 where the full-size pixel 2p has it
    "kernel void rfl_mask(depth2d<float, access::read> dt [[texture(0)]], texture2d<float, access::read> rz [[texture(1)]],\n"
    "  texture2d<float, access::read> rw [[texture(3)]], texture2d<float, access::write> m [[texture(2)]],\n"
    "  uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= m.get_width() || p.y >= m.get_height()) return;\n"
    "  uint2 q = min(p * 2u, uint2(dt.get_width(), dt.get_height()) - 1u);\n"
    "  m.write(float4(rfl_hit(dt.read(q), rz.read(q).r, rw.read(q).rgb) ? 1.0 : 0.0), p);\n"
    "}\n"
    // the temporal accumulation of the reflections: the history of the previous frame at the position of this surface
    // (gi_hist), limited by variance clipping (vclip) to the new result, then mixed with the new result at the weight
    // 1 / hmax (an exponential mean). No history at the pixel (a new surface on the screen, or valid = 0): the new
    // result. The view distance of the pixel goes to hz for the next frame. The step jitter of ssr_main changes in each
    // frame (nidx), so the history has different steps along the ray. A reflection moves on its surface when the camera
    // moves (the history follows the surface, not the reflected object), so the history is shorter when the camera
    // moves: hmax / (1 + motion x mv), mv the motion of the camera at the pixel in history pixels (gi_hist), at least 1.
    "struct SRT { float4 col[4]; float da, db, hmax, clip; uint valid, om; float motion; uint pad3; };\n"
    "kernel void ssr_accum(texture2d<float, access::read> s0 [[texture(0)]], texture2d<float, access::read> hist [[texture(1)]],\n"
    "  texture2d<float, access::read> hzp [[texture(2)]], texture2d<float> dz [[texture(3)]],\n"
    "  texture2d<float, access::write> ho [[texture(4)]], texture2d<float, access::write> hz [[texture(5)]], texture2d<float, access::read> om [[texture(6)]],\n"
    "  constant SRT &k [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= ho.get_width() || p.y >= ho.get_height()) return;\n"
    "  float4 r = s0.read(p);\n"
    "  float t = dz.read(p, 1).r;\n"
    "  if (k.valid != 0u && t < SKY * 0.5) {\n"
    "    bool ok = false; float mv = 0.0;\n"
    "    float4 h = gi_hist(hist, hzp, (float2(p) + 0.5) / float2(ho.get_width(), ho.get_height()), t, k.col, k.da, k.db, om, k.om, ok, mv);\n"
    "    if (ok) r = mix(vclip(s0, p, h, k.clip), r, 1.0 / max(k.hmax / (1.0 + k.motion * mv), 1.0));\n"
    "  }\n"
    "  ho.write(r, p);\n"
    "  hz.write(float4(t), p);\n"
    "}\n"
    // ray-traced ambient occlusion, the temporal accumulation at half size: r0 is the visibility of this frame
    // (rtao_trace, then the depth-aware blur gi_blur: each pixel has only 2 rays); hist and hzp are the history of the
    // previous frame (r: the visibility, g: the number of frames) and its view distance; ho and hz are the history of
    // this frame. The history follows the surface (gi_hist). It stays in the range of the 3x3 pixels of r0 around the
    // pixel: their mean +- clip standard deviations +- RTAO_MARGIN.
    "#define RTAO_MARGIN 0.05\n"
    "kernel void rtao_accum(texture2d<float, access::read> r0 [[texture(0)]], texture2d<float, access::read> hist [[texture(1)]],\n"
    "  texture2d<float, access::read> hzp [[texture(2)]], texture2d<float> dz [[texture(3)]],\n"
    "  texture2d<float, access::write> ho [[texture(4)]], texture2d<float, access::write> hz [[texture(5)]], texture2d<float, access::read> om [[texture(6)]],\n"
    "  constant SRT &k [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= ho.get_width() || p.y >= ho.get_height()) return;\n"
    "  float v = r0.read(p).r, n = 1.0;\n"
    "  float t = dz.read(p, 1).r;\n"
    "  if (k.valid != 0u && t < SKY * 0.5) {\n"
    "    bool ok = false; float mv = 0.0;\n"
    "    float4 h = gi_hist(hist, hzp, (float2(p) + 0.5) / float2(ho.get_width(), ho.get_height()), t, k.col, k.da, k.db, om, k.om, ok, mv);\n"
    "    if (ok) {\n"
    "      int2 mx = int2(r0.get_width() - 1, r0.get_height() - 1);\n"
    "      float m1 = 0.0, m2 = 0.0;\n"
    "      for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {\n"
    "        float a = r0.read(uint2(clamp(int2(p) + int2(x, y), int2(0), mx))).r;\n"
    "        m1 += a; m2 += a * a;\n"
    "      }\n"
    "      m1 /= 9.0;\n"
    "      float sd = sqrt(max(m2 / 9.0 - m1 * m1, 0.0)) * k.clip + RTAO_MARGIN;\n"
    "      n = min(h.g + 1.0, k.hmax);\n"
    "      v = mix(clamp(h.r, m1 - sd, m1 + sd), v, 1.0 / n);\n"
    "    }\n"
    "  }\n"
    "  ho.write(float4(v, n, 0.0, 0.0), p);\n"
    "  hz.write(float4(t), p);\n"
    "}\n"
    // ray-traced ambient occlusion at full size: the blur of the history of this frame (rtao_post, half size) at the pixel, from the four
    // nearest half-size pixels with their bilinear weights times the match of their view distance to the view distance
    // of the pixel (the nearest view distance when no pixel matches); then the power c.power. eo: the edges of the
    // denoise of the composite (the edges of XeGTAO, edges_of).
    "kernel void rtao_up(texture2d<float, access::read> hist [[texture(0)]], texture2d<float> dz [[texture(1)]],\n"
    "  texture2d<float, access::write> ao [[texture(2)]], texture2d<float, access::write> eo [[texture(3)]],\n"
    "  constant AOC &c [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= ao.get_width() || p.y >= ao.get_height()) return;\n"
    "  int2 ip = int2(p), mx = int2(dz.get_width() - 1, dz.get_height() - 1);\n"
    "  float zc = dz.read(p).r;\n"
    "  float zl = dz.read(uint2(clamp(ip + int2(-1, 0), int2(0), mx))).r;\n"
    "  float zr = dz.read(uint2(clamp(ip + int2(1, 0), int2(0), mx))).r;\n"
    "  float zt = dz.read(uint2(clamp(ip + int2(0, -1), int2(0), mx))).r;\n"
    "  float zb = dz.read(uint2(clamp(ip + int2(0, 1), int2(0), mx))).r;\n"
    "  eo.write(edges_of(zc, zl, zr, zt, zb), p);\n"
    "  if (zc >= SKY * 0.5) { ao.write(float4(1.0), p); return; }\n"
    "  int2 hm = int2(hist.get_width() - 1, hist.get_height() - 1);\n"
    "  float2 hp = (float2(p) + 0.5) * 0.5 - 0.5;\n"
    "  int2 b = int2(floor(hp)); float2 fr = hp - float2(b);\n"
    "  float s = 0.0, ws = 0.0, best = 1.0, bd = SKY;\n"
    "  for (int i = 0; i < 4; i++) {\n"
    "    int2 o = int2(i & 1, i >> 1), qq = clamp(b + o, int2(0), hm);\n"
    "    float zh = dz.read(uint2(qq), 1).r, v = hist.read(uint2(qq)).r, dd = abs(zh - zc);\n"
    "    if (dd < bd) { bd = dd; best = v; }\n"
    "    float w = (o.x != 0 ? fr.x : 1.0 - fr.x) * (o.y != 0 ? fr.y : 1.0 - fr.y) * saturate(1.0 - dd / (0.05 * zc));\n"
    "    s += v * w; ws += w;\n"
    "  }\n"
    "  float v = ws > 1e-3 ? s / ws : best;\n"
    "  ao.write(float4(max(0.03, pow(saturate(v), c.power))), p);\n"
    "}\n"
    // Bend screen-space shadows
    "#define WAVE 64\n"
    "#define SAMPLES 60\n"
    "#define HARD 4\n"
    "#define FADE 8\n"
    "#define READS (SAMPLES / WAVE + 2)\n"
    "struct SSSP {\n"
    "  float4 light;\n"                  // screen x, y (pixels), depth, sign of w
    "  int2 offset;\n"                   // wave offset of this dispatch (pixels)
    "  float far_z, near_z;\n"
    "  float thickness, bilinear, contrast, pad;\n"
    "  float da, db, fade_start, fade_end;\n"
    "};\n"
    "static float dget(depth2d<float, access::read> t, int2 q, float far_z) {\n"
    "  if (q.x < 0 || q.y < 0 || q.x >= int(t.get_width()) || q.y >= int(t.get_height())) return far_z;\n"
    "  return t.read(uint2(q));\n"
    "}\n"
    "static int2 isign(int2 v) { return int2(v > 0) - int2(v < 0); }\n"
    "kernel void sss_main(depth2d<float, access::read> dt [[texture(0)]],\n"
    "  texture2d<float, access::write> out [[texture(1)]], constant SSSP &p [[buffer(0)]],\n"
    "  uint3 gu [[threadgroup_position_in_grid]], uint tidu [[thread_index_in_threadgroup]]) {\n"
    "  threadgroup float lds[READS * WAVE];\n"
    "  int3 g = int3(gu); int tid = int(tidu);\n"
    "  int2 xy = g.yz * WAVE + p.offset;\n"
    "  float2 lc = floor(p.light.xy) + 0.5;\n"
    "  float2 lf = p.light.xy - lc;\n"
    "  bool rev = p.light.w > 0.0;\n"
    "  int2 sg = isign(xy);\n"
    "  bool horiz = abs(xy.x + sg.y) < abs(xy.y - sg.x);\n"
    "  int2 ax = horiz ? int2(sg.y, 0) : int2(0, -sg.x);\n"
    "  xy = ax * g.x + xy;\n"
    "  float2 xf = float2(xy);\n"
    "  bool xmaj = abs(xf.x) > abs(xf.y);\n"
    "  float maj = xmaj ? xf.x : xf.y;\n"
    "  float ms = abs(maj), me = abs(maj) - float(WAVE);\n"
    "  float mf = xmaj ? lf.x : lf.y;\n"
    "  mf = maj > 0.0 ? -mf : mf;\n"
    "  float2 sxy = xf + lc;\n"
    "  float2 exy = mix(p.light.xy, sxy, (me + mf) / (ms + mf));\n"
    "  float2 dxy = sxy - exy;\n"
    "  float st = float(uint(tid) ^ (rev ? 0u : uint(WAVE - 1)));\n"
    "  float2 pix = mix(sxy, exy, st / float(WAVE));\n"
    "  float pdist = ms - st + mf;\n"
    "  float dir = -p.light.w;\n"
    "  float zs = p.near_z > p.far_z ? -1.0 : 1.0;\n"
    "  float samp0 = 0.0, raw0 = 0.0, thick0 = 1.0, dist0 = 1.0;\n"
    "  float2 wxy = floor(pix);\n"
    "  for (int i = 0; i < READS; i++) {\n"
    "    int2 rq = int2(floor(pix));\n"
    "    float minor = xmaj ? pix.y : pix.x;\n"
    "    float bl = fract(minor) - 0.5;\n"
    "    int b = bl > 0.0 ? 1 : -1;\n"
    "    int2 oq = int2(xmaj ? 0 : b, xmaj ? b : 0);\n"
    "    float d0 = dget(dt, rq, p.far_z), d1 = dget(dt, rq + oq, p.far_z);\n"
    "    float thick = abs(p.far_z - d0);\n"
    "    bool point_f = abs(d0 - d1) > thick * p.bilinear;\n"
    "    float shadow_d = mix(d0, d1, point_f ? 0.0 : abs(bl));\n"
    "    float sdist = pdist + float(WAVE * i) * dir;\n"
    "    if (i == 0) { samp0 = shadow_d; raw0 = d0; thick0 = thick; dist0 = sdist; }\n"
    "    float sd = (shadow_d - p.light.z) / sdist;\n"
    "    if (i != 0) sd = sdist > 0.0 ? sd : 1e10;\n"
    "    lds[i * WAVE + tid] = sd;\n"
    "    pix += dxy * dir;\n"
    "  }\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  int2 w = int2(wxy);\n"
    "  bool inside = w.x >= 0 && w.y >= 0 && w.x < int(out.get_width()) && w.y < int(out.get_height());\n"
    "  if (raw0 >= p.far_z) { if (inside) out.write(float4(1.0), uint2(w)); return; }\n"
    "  float start = (samp0 - p.light.z) / dist0;\n"
    "  float scale = min(dist0 + dir, 1.0 / p.thickness) * dist0 / thick0;\n"
    "  start = start * scale - zs;\n"
    "  int si = tid + 1;\n"
    "  float4 sv = float4(1.0);\n"
    "  float hard = 1.0;\n"
    "  for (int i = 0; i < HARD; i++) hard = min(hard, abs(start - lds[si + i] * scale));\n"
    "  for (int i = HARD; i < SAMPLES - FADE; i++) sv[i & 3] = min(sv[i & 3], abs(start - lds[si + i] * scale));\n"
    "  for (int i = SAMPLES - FADE; i < SAMPLES; i++) {\n"
    "    float fo = float(i + 1 - (SAMPLES - FADE)) / float(FADE + 1) * 0.75;\n"
    "    sv[i & 3] = min(sv[i & 3], abs(start - lds[si + i] * scale) + fo);\n"
    "  }\n"
    "  sv = saturate(sv * p.contrast + (1.0 - p.contrast));\n"
    "  hard = saturate(hard * p.contrast + (1.0 - p.contrast));\n"
    "  float r = min(hard, dot(sv, float4(0.25)));\n"
    "  float vz = p.db / (raw0 - p.da);\n"
    "  r = mix(r, 1.0, saturate((vz - p.fade_start) / (p.fade_end - p.fade_start)));\n"
    "  if (inside) out.write(float4(r), uint2(w));\n"
    "}\n"
    // the composite: the ambient occlusion (k.ao 1: ray traced, with the last denoise pass of XeGTAO; 2: CORTAO, the
    // filtered result as it is) with the GTAO multi-bounce approximation (the scene color is the albedo), and the
    // contact shadow; the scene pixel is read in place (framebuffer fetch)
    "struct PV { float4 pos [[position]]; };\n"
    "vertex PV enh_vs(uint vid [[vertex_id]]) {\n"
    "  float2 q = float2(float((vid << 1) & 2u), float(vid & 2u));\n"
    "  PV o; o.pos = float4(q * 2.0 - 1.0, 0.0, 1.0); return o;\n"
    "}\n"
    "struct CC { float beta; uint ao; uint contact; float strength; uint gi, ssr, mat, pad2; };\n"
    // a half-size result at the full-size pixel ip: bilinear weights that prefer the samples of the same depth.
    // up2w makes the four pixels and weights once; up2 applies them to a half-size result (global illumination and
    // reflections have the same size, the size of depth mip 1)
    "struct U2 { uint2 q[4]; float w[4]; float ws; };\n"
    "static U2 up2w(texture2d<float> dz, int2 ip, float zc) {\n"
    "  int2 gm = int2(dz.get_width(1) - 1, dz.get_height(1) - 1);\n"
    "  float2 hp = (float2(ip) + 0.5) * 0.5 - 0.5;\n"
    "  int2 b = int2(floor(hp)); float2 fr = hp - float2(b);\n"
    "  U2 u; u.ws = 0.0;\n"
    "  for (int i = 0; i < 4; i++) {\n"
    "    int2 o = int2(i & 1, i >> 1);\n"
    "    u.q[i] = uint2(clamp(b + o, int2(0), gm));\n"
    "    float bw = (o.x != 0 ? fr.x : 1.0 - fr.x) * (o.y != 0 ? fr.y : 1.0 - fr.y) + 1e-3;\n"
    "    u.w[i] = bw / (1e-3 + abs(dz.read(u.q[i], 1).r - zc) / zc); u.ws += u.w[i];\n"
    "  }\n"
    "  return u;\n"
    "}\n"
    "static float4 up2(texture2d<float, access::read> gt, thread const U2 &u) {\n"
    "  float4 s = float4(0.0);\n"
    "  for (int i = 0; i < 4; i++) s += gt.read(u.q[i]) * u.w[i];\n"
    "  return s / u.ws;\n"
    "}\n"
    "fragment float4 enh_fs(PV in [[stage_in]], texture2d<float, access::read> a [[texture(0)]],\n"
    "  texture2d<float, access::read> e [[texture(1)]], texture2d<float, access::read> sh [[texture(2)]],\n"
    "  texture2d<float, access::read> gt [[texture(3)]], texture2d<float> dz [[texture(4)]],\n"
    "  texture2d<float, access::read> rt [[texture(5)]],\n"
    "  texture2d<float, access::read> rz [[texture(6)]], texture2d<float, access::read> rw [[texture(7)]],\n"
    "  texture2d<float, access::read> rg [[texture(8)]], depth2d<float, access::read> dt [[texture(9)]],\n"
    "  constant CC &k [[buffer(0)]], float4 dst [[color(0)]]) {\n"
    "  int2 ip = int2(in.pos.xy);\n"
    "  float3 m = float3(1.0);\n"
    "  if (k.ao != 0u) {\n"
    "    float v = k.ao == 2u ? a.read(uint2(ip)).r : denoise(a, e, ip, k.beta);\n"
    "    float3 al = saturate(dst.rgb);\n"
    "    float3 ka = 2.0404 * al - 0.3324, kb = -4.7951 * al + 0.6417, kc = 2.7552 * al + 0.6903;\n"
    "    m = max(float3(v), ((v * ka + kb) * v + kc) * v);\n"
    "  }\n"
    // global illumination: the half-size result (up2); the light it adds is scaled by an estimate of the albedo
    // (the hue of the pixel at a reflectance of 0.5, the game has no albedo buffer) and by the ambient occlusion.
    // Reflections: the half-size result (up2) replaces the part `weight` of the pixel.
    "  float3 add = float3(0.0); float4 rf = float4(0.0);\n"
    "  if (k.gi != 0u || k.ssr != 0u) {\n"
    "    float zc = dz.read(uint2(ip), 0).r;\n"
    "    if (zc < SKY * 0.5) {\n"
    "      U2 u = up2w(dz, ip, zc);\n"
    "      if (k.gi != 0u) {\n"
    "        float3 c = max(dst.rgb, 0.0);\n"
    "        float mc = max(c.r, max(c.g, c.b));\n"
    "        add = up2(gt, u).rgb * (c / max(mc, 1e-3)) * 0.5 * m;\n"
    "      }\n"
    "      if (k.ssr != 0u) rf = up2(rt, u);\n"
    "    }\n"
    "  }\n"
    "  if (k.contact != 0u) m *= mix(1.0, sh.read(uint2(ip)).r, k.strength);\n"
    "  float3 base = dst.rgb * m + add;\n"
    // the material reflection (k.mat): the reflection (rf.rgb: its color x its weight rf.a) times the reflectance of the
    // material replaces the part rf.a of the game's reflection (the cube map); a pixel without it has no reflection
    "  if (k.ssr != 0u && k.mat != 0u) {\n"
    "    uint2 u = uint2(ip);\n"
    "    float3 wv = rw.read(u).rgb;\n"
    "    if (!rfl_hit(dt.read(u), rz.read(u).r, wv)) return float4(base, dst.a);\n"
    "    return float4(max(base + rf.rgb * wv - saturate(rf.a) * rg.read(u).rgb * m, 0.0), dst.a);\n"
    "  }\n"
    "  return float4(base * (1.0 - saturate(rf.a)) + rf.rgb, dst.a);\n"
    "}\n"
    // dual Kawase bloom. BP.px: one texel of the source (bloom_pre), half a texel of the output (bloom_down,
    // bloom_up, bloom_comp). BP.lin: 0 the scene is sRGB-encoded SDR (an 8-bit back buffer); 1 the scene is linear
    // HDR (a floating-point scene target; values above 64 are clamped, so that a few extreme pixels do not fill the
    // bloom)
    "struct BV { float4 pos [[position]]; float2 uv; };\n"
    "vertex BV bloom_vs(uint vid [[vertex_id]]) {\n"
    "  float2 q = float2(float((vid << 1) & 2u), float(vid & 2u));\n"
    "  BV o; o.pos = float4(q * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(q.x, 1.0 - q.y); return o;\n"
    "}\n"
    "constexpr sampler bls(filter::linear, address::clamp_to_edge);\n"
    "struct BP { float2 px; float threshold, knee; float scale; uint lin; float pad1, pad2; };\n"
    "static float3 to_lin(float3 c) { c = saturate(c); return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }\n"
    "static float3 to_srgb(float3 l) { l = saturate(l); return select(1.055 * pow(l, 1.0 / 2.4) - 0.055, l * 12.92, l <= 0.0031308); }\n"
    "static float karis(float3 c) { return 1.0 / (1.0 + max(max(c.r, c.g), c.b)); }\n"
    "static float3 lt(texture2d<float> t, float2 uv, uint lin) {\n"
    "  float3 c = t.sample(bls, uv).rgb; return lin != 0u ? clamp(c, 0.0, 64.0) : to_lin(c); }\n"
    "fragment float4 bloom_pre(BV in [[stage_in]], texture2d<float> t [[texture(0)]], constant BP &p [[buffer(0)]]) {\n"
    "  float2 uv = in.uv, o = p.px;\n"
    "  float3 a = lt(t, uv + o * float2(-2.0, -2.0), p.lin), b = lt(t, uv + o * float2(0.0, -2.0), p.lin), c = lt(t, uv + o * float2(2.0, -2.0), p.lin);\n"
    "  float3 d = lt(t, uv + o * float2(-1.0, -1.0), p.lin), e = lt(t, uv + o * float2(1.0, -1.0), p.lin);\n"
    "  float3 f = lt(t, uv + o * float2(-2.0, 0.0), p.lin), g = lt(t, uv, p.lin), h = lt(t, uv + o * float2(2.0, 0.0), p.lin);\n"
    "  float3 i = lt(t, uv + o * float2(-1.0, 1.0), p.lin), j = lt(t, uv + o * float2(1.0, 1.0), p.lin);\n"
    "  float3 k = lt(t, uv + o * float2(-2.0, 2.0), p.lin), l = lt(t, uv + o * float2(0.0, 2.0), p.lin), m = lt(t, uv + o * float2(2.0, 2.0), p.lin);\n"
    "  float3 b0 = (d + e + i + j) * 0.25, b1 = (a + b + f + g) * 0.25, b2 = (b + c + g + h) * 0.25;\n"
    "  float3 b3 = (f + g + k + l) * 0.25, b4 = (g + h + l + m) * 0.25;\n"
    "  float w0 = 0.5 * karis(b0), w1 = 0.125 * karis(b1), w2 = 0.125 * karis(b2), w3 = 0.125 * karis(b3), w4 = 0.125 * karis(b4);\n"
    "  float3 col = (b0 * w0 + b1 * w1 + b2 * w2 + b3 * w3 + b4 * w4) / (w0 + w1 + w2 + w3 + w4);\n"
    "  float br = max(max(col.r, col.g), col.b);\n"
    "  float soft = clamp(br - p.threshold + p.knee, 0.0, 2.0 * p.knee);\n"
    "  soft = soft * soft / (4.0 * p.knee + 1e-5);\n"
    "  return float4(col * (max(soft, br - p.threshold) / max(br, 1e-5)), 1.0);\n"
    "}\n"
    "fragment float4 bloom_down(BV in [[stage_in]], texture2d<float> t [[texture(0)]], constant BP &p [[buffer(0)]]) {\n"
    "  float2 uv = in.uv, hp = p.px;\n"
    "  float4 s = t.sample(bls, uv) * 4.0 + t.sample(bls, uv - hp) + t.sample(bls, uv + hp);\n"
    "  s += t.sample(bls, uv + float2(hp.x, -hp.y)) + t.sample(bls, uv - float2(hp.x, -hp.y));\n"
    "  return s / 8.0;\n"
    "}\n"
    "static float3 up8(texture2d<float> t, float2 uv, float2 hp) {\n"
    "  float3 s = t.sample(bls, uv + float2(-hp.x * 2.0, 0.0)).rgb + t.sample(bls, uv + float2(hp.x * 2.0, 0.0)).rgb;\n"
    "  s += t.sample(bls, uv + float2(0.0, hp.y * 2.0)).rgb + t.sample(bls, uv + float2(0.0, -hp.y * 2.0)).rgb;\n"
    "  s += (t.sample(bls, uv + float2(-hp.x, hp.y)).rgb + t.sample(bls, uv + float2(hp.x, hp.y)).rgb) * 2.0;\n"
    "  s += (t.sample(bls, uv + float2(hp.x, -hp.y)).rgb + t.sample(bls, uv + float2(-hp.x, -hp.y)).rgb) * 2.0;\n"
    "  return s / 12.0;\n"
    "}\n"
    "fragment float4 bloom_up(BV in [[stage_in]], texture2d<float> t [[texture(0)]], constant BP &p [[buffer(0)]]) {\n"
    "  return float4(up8(t, in.uv, p.px), 0.0);\n"
    "}\n"
    // the composite: the scene pixel is read in place (framebuffer fetch); scale = intensity / number of levels
    "fragment float4 bloom_comp(BV in [[stage_in]], texture2d<float> t [[texture(0)]], constant BP &p [[buffer(0)]],\n"
    "  float4 dst [[color(0)]]) {\n"
    "  float3 b = up8(t, in.uv, p.px) * p.scale;\n"
    "  return float4(p.lin != 0u ? dst.rgb + b : to_srgb(to_lin(dst.rgb) + b), dst.a);\n"
    "}\n"
    // temporal anti-aliasing: the motion vectors (in pixels, previous position - current position) and the depth of
    // the scene for MetalFX. TP.col: the columns of R = inverse(M) * M_prev (clip_prev = clip * R, row vectors). The
    // depth buffer has w x h pixels; the Direct3D 9 size of the view can be larger (MetalFX upscaling). vs_out_from
    // shifts the scene by half a Direct3D pixel: the center of pixel p has the clip position
    // (2 (p.x + 0.5) / w - 1 - hx, 1 - 2 (p.y + 0.5) / h + hy), hx and hy = 1 / the Direct3D size. motion = 0: no
    // previous camera (the motion is 0).
    "struct TP { float4 col[4]; float w, h; uint motion, pad; float hx, hy, pad2, pad3; };\n"
    "struct TO { float2 mv [[color(0)]]; float depth [[depth(any)]]; };\n"
    "fragment TO taa_motion(PV in [[stage_in]], depth2d<float, access::read> dt [[texture(0)]], constant TP &k [[buffer(0)]]) {\n"
    "  uint2 ip = uint2(in.pos.xy);\n"
    "  float z = dt.read(ip);\n"
    "  TO o; o.mv = float2(0.0); o.depth = z;\n"
    "  if (k.motion != 0u) {\n"
    "    float2 p = float2(ip);\n"
    "    float4 c = float4(2.0 * (p.x + 0.5) / k.w - 1.0 - k.hx, 1.0 - 2.0 * (p.y + 0.5) / k.h + k.hy, z, 1.0);\n"
    "    float4 q = float4(dot(c, k.col[0]), dot(c, k.col[1]), dot(c, k.col[2]), dot(c, k.col[3]));\n"
    "    if (q.w > 1e-6) {\n"
    "      float2 n = q.xy / q.w;\n"
    "      o.mv = float2((n.x + 1.0 + k.hx) * 0.5 * k.w - 0.5, (1.0 - n.y + k.hy) * 0.5 * k.h - 0.5) - p;\n"
    "    }\n"
    "  }\n"
    "  return o;\n"
    "}\n"
    // the motion of moving objects from the velocity buffer of Unreal Engine 3 (its motion blur). The velocity pixel
    // shader of the game stores e = 0.5 + 0.5 n, n = (current - previous clip position) x IndividualVelocityScale.xy
    // (length 1 at most); the buffer holds 0 where no moving object is. VP: s = (-w / (2 scale.x), h / (2 scale.y)),
    // so n x s is the motion in pixels (previous - current, y down).
    "struct VP { float sx, sy, pad0, pad1; };\n"
    "fragment float2 taa_vel(PV in [[stage_in]], texture2d<float, access::read> v [[texture(0)]], constant VP &k [[buffer(0)]]) {\n"
    "  float2 e = v.read(uint2(in.pos.xy)).xy;\n"
    "  if (e.x <= 0.0) discard_fragment();\n"
    "  return (e * 2.0 - 1.0) * float2(k.sx, k.sy);\n"
    "}\n"
    // the reactive mask of MetalFX: the change of the scene by the translucent draws (particles, effects), the
    // largest channel difference after the curve x / (1 + x), times 1.5, at most 0.9
    "fragment float taa_reactive(PV in [[stage_in]], texture2d<float, access::read> cur [[texture(0)]],\n"
    "  texture2d<float, access::read> pre [[texture(1)]]) {\n"
    "  uint2 ip = uint2(in.pos.xy);\n"
    "  float3 a = max(cur.read(ip).rgb, 0.0), b = max(pre.read(ip).rgb, 0.0);\n"
    "  float3 d = abs(a / (1.0 + a) - b / (1.0 + b));\n"
    "  return min(max(d.r, max(d.g, d.b)) * 1.5, 0.9);\n"
    "}\n"
    // the foreground of the scene (drawn after a clear of the scene depth buffer, such as the weapon of the player):
    // it moves with the camera, so its motion is 0; the pixels outside it keep the values of taa_motion. The game draws
    // it with its own near plane (Singularity: 1, the scene camera 10); its depth goes into the depth space of the
    // scene camera (a linear map of the Direct3D depth for two perspective projections, rt_enh.h), so that the
    // upscaler sees it in front of the scene behind it. A distance nearer than the near plane of the scene gets 0.
    "fragment TO taa_fore(PV in [[stage_in]], depth2d<float, access::read> dt [[texture(0)]],\n"
    "                     constant float2 &k [[buffer(0)]]) {\n"
    "  float z = dt.read(uint2(in.pos.xy));\n"
    "  if (z >= 1.0) discard_fragment();\n"
    "  TO o; o.mv = float2(0.0); o.depth = clamp(k.x * z + k.y, 0.0, 1.0); return o;\n"
    "}\n"
    // the MetalFX or MTSR output into the scene: at the native size into the scene target (the write mask keeps its alpha:
    // Unreal Engine 3 keeps the scene depth in it, and the post-processing draw reads it for the depth of field);
    // with upscaling into a texture of the output size, whose alpha is the nearest alpha of the scene (OP.up = 1).
    // OP.sharp > 0: AMD FidelityFX contrast adaptive sharpening (CAS, the version without scaling) of the output, on
    // the reversible curve y = x / (1 + max(x)) of the HDR color.
    "struct OP { float sharp; uint up; float ix, iy; };\n"
    "static float3 cas_t(float3 x) { x = max(x, 0.0); return x / (1.0 + max(x.r, max(x.g, x.b))); }\n"
    "fragment float4 taa_out(PV in [[stage_in]], texture2d<float, access::read> t [[texture(0)]], texture2d<float> sc [[texture(1)]],\n"
    "  constant OP &p [[buffer(0)]]) {\n"
    "  int2 ip = int2(in.pos.xy), mx = int2(int(t.get_width()) - 1, int(t.get_height()) - 1);\n"
    "  float3 c = t.read(uint2(ip)).rgb;\n"
    "  if (p.sharp > 0.0) {\n"
    "    #define CT(dx, dy) cas_t(t.read(uint2(clamp(ip + int2(dx, dy), int2(0), mx))).rgb)\n"
    "    float3 a = CT(-1, -1), b = CT(0, -1), cc = CT(1, -1), d = CT(-1, 0), e = cas_t(c), f = CT(1, 0);\n"
    "    float3 g = CT(-1, 1), h = CT(0, 1), i = CT(1, 1);\n"
    "    #undef CT\n"
    "    float3 mn = min(min(min(d, e), min(f, b)), h), mn2 = min(mn, min(min(a, cc), min(g, i)));\n"
    "    float3 mxc = max(max(max(d, e), max(f, b)), h), mx2 = max(mxc, max(max(a, cc), max(g, i)));\n"
    "    mn += mn2; mxc += mx2;\n"
    "    float3 amp = sqrt(saturate(min(mn, 2.0 - mxc) / max(mxc, float3(1e-5))));\n"
    "    float3 w = amp * (-1.0 / mix(8.0, 5.0, p.sharp));\n"
    "    float3 y = min(saturate((((b + d) + (f + h)) * w + e) / (1.0 + 4.0 * w)), float3(0.999));\n"
    "    c = y / (1.0 - max(y.r, max(y.g, y.b)));\n"
    "  }\n"
    "  float a = 0.0;\n"
    "  if (p.up != 0u) {\n"
    "    constexpr sampler pt(filter::nearest, address::clamp_to_edge);\n"
    "    a = sc.sample(pt, (float2(ip) + 0.5) * float2(p.ix, p.iy)).a;\n"
    "  }\n"
    "  return float4(c, a);\n"
    "}\n";

typedef struct { float sx, sy, px, py, mulx, muly, addx, addy, mpx, mpy, da, db, radius, falloff, power, mipoff, beta, pad; } AOC;
typedef struct { float light[4]; int32_t offset[2]; float far_z, near_z, thickness, bilinear, contrast, pad, da, db, fade_start, fade_end; } SSSP;
typedef struct { float beta; uint32_t ao, contact; float strength; uint32_t gi, ssr, mat, pad2; } CC;
typedef struct { float mulx, muly, addx, addy, maxd, thick, edge, rough; uint32_t steps, refine, nidx, mat; } SRC;
typedef struct { float mulx, muly, addx, addy, radius, intensity, maxpx, thick; uint32_t slices, steps, nidx, pad2; } GIC;
typedef struct { float col[16]; float da, db, bounce, pad; uint32_t valid, om, pad2, pad3; } GIT;   // om: obj_motion of the previous frame in texture 6
typedef struct { float hmax, clip, pad0, pad1; } GIA;
typedef struct { float fk, hmax; uint32_t hch, desp; } GBK;   // gi_blur: hch 4 for a result without the number of frames; desp 1: remove single-pixel outliers first
typedef struct { float col[16]; float da, db, hmax, clip; uint32_t valid, om; float motion; uint32_t pad3; } SRT;   // om: as in GIT
typedef struct { int32_t count[3]; int32_t offset[2]; } SssDispatch;

typedef struct { float px[2]; float threshold, knee, scale; uint32_t lin; float pad1, pad2; } BP;

// the XeGTAO effect radius in meters and final value power of each level: the radius of the depth mip filter (global
// illumination, reflections); ray-traced ambient occlusion uses the values of level 3
static const float ao_radius[4] = {0.0f, 0.8f, 1.2f, 1.6f}, ao_power[4] = {0.0f, 2.4f, 3.0f, 3.6f};
// CORTAO, ambient occlusion levels low, medium, high: the samples per pixel (the CORTAO quality names Low, Medium,
// High). The radius is that of ray-traced ambient occlusion (ao_radius[3] x 1.457 m). The other settings are the
// defaults of CORTAOParameters.h: the screen radius at most 0.2 of the height, mip bias -4, slope compensation at most
// 4, back-face threshold 0.5, back-face boost 0, filter depth sensitivity 512, normal sensitivity 128. Addition of this
// port: the occlusion of the occluders nearer than CT_NEAR x the radius gets the power ao_power - 1 in addition (the
// contact shadows then get the XeGTAO power ao_power; the other occlusion stays as CORTAO calculates it).
static const uint32_t ct_samples[4] = {0, 8, 12, 16};
#define CT_MIPS 8u
typedef struct {
    float unproj[4], proj[4];
    float radius, nbias, maxc, mipb;
    float islope, bft, bfb, dsens;
    float nsens, cpow;
    uint32_t seed, mips;
} CTC;
// global illumination, levels low, medium, high: directions, samples per side, radius in meters, intensity
// (UNCONFIRMED tuning: no screen capture was compared)
static const uint32_t gi_slices[4] = {0, 2, 3, 4}, gi_steps[4] = {0, 8, 10, 14};
static const float gi_radius[4] = {0.0f, 2.5f, 3.5f, 5.0f}, gi_intensity[4] = {0.0f, 0.8f, 1.2f, 1.6f};
#define GI_MAX_PX 128.0f   // the largest sample distance in pixels of the half-size result
// the history of global illumination: at most GI_HIST frames; variance clipping at GI_CLIP standard deviations; the part
// GI_BOUNCE of the previous frame's global illumination lights the scene for the next bounce (UNCONFIRMED tuning: no
// screen capture was compared)
#define GI_HIST 16.0f
#define GI_CLIP 1.5f
#define GI_BOUNCE 0.5f
// global illumination: the thickness of a sample of the visibility bitmask of gi_main (m; UNCONFIRMED tuning: no screen
// capture was compared)
#define GI_THICK 0.75f
// screen-space reflections, levels low, medium, high: steps along the ray, bisection steps, ray length in meters
// (UNCONFIRMED tuning: no screen capture was compared)
static const uint32_t ssr_steps[4] = {0, 16, 32, 64}, ssr_refine[4] = {0, 4, 5, 6};
static const float ssr_dist[4] = {0.0f, 15.0f, 25.0f, 40.0f};
#define SSR_THICK 0.02f    // the thickness of a surface for a hit: a fraction of its view distance
#define SSR_EDGE 0.08f     // reflections fade out within this part of the screen at its edges
#define SSR_ROUGH 0.5f     // the roughness of all surfaces for the reflections without the material reflection
// the history of the reflections: an exponential mean over about SSR_HIST frames, variance clipping at SSR_CLIP standard
// deviations (UNCONFIRMED tuning: no screen capture was compared)
#define SSR_HIST 8.0f
#define SSR_CLIP 1.0f
// the reflections: the history is SSR_HIST / (1 + SSR_MOTION x the camera motion at the pixel in half-size pixels)
// frames (ssr_accum; UNCONFIRMED tuning: no screen capture was compared)
#define SSR_MOTION 0.5f
#define GI_BLUR_FK 0.18f   // gi_blur falloff: global illumination (the blur before the accumulation and the blur after it)
#define RTAO_BLUR_FK 0.5f  // gi_blur falloff: ray-traced ambient occlusion (the blur before the accumulation and the blur after it; UNCONFIRMED tuning)
#define SSR_BLUR_FK 1.0f   // gi_blur falloff: reflections (a smaller blur)
#define BLOOM_LEVELS 6
static const float bloom_intensity[4] = {0.0f, 0.35f, 0.7f, 1.2f};
#define RTAO_RAYS 2        // ray-traced ambient occlusion: rays per half-size pixel in a frame
#define RTAO_HIST 16.0f    // ray-traced ambient occlusion: frames in the history
#define RTAO_CLIP 1.5f     // ray-traced ambient occlusion: the range of the history (standard deviations, rtao_accum)
#define RTAO_STR_(x) #x
#define RTAO_STR(x) RTAO_STR_(x)

// Ray-traced ambient occlusion at half size (a library of its own: Metal ray tracing). Each pixel takes the depth of
// one pixel of its 2x2 block of the full-size depth buffer (the pixel changes in each frame). From the world
// position and the normal (from the depth of the neighbours), RTAO_RAYS cosine-weighted rays (the spatio-temporal
// noise of XeGTAO: Hilbert index + 288 x nidx, R2 sequence) look for any scene geometry within `radius`. A hit at
// distance t occludes with the falloff of XeGTAO (c.falloff). o: the visibility (1 - the mean occlusion), before the power.
static const char rtao_src[] =
    "#include <metal_stdlib>\n#include <metal_raytracing>\nusing namespace metal;\nusing namespace raytracing;\n"
    "#define RAYS " RTAO_STR(RTAO_RAYS) "\n"
    "struct RTA { float4x4 ivp; float4 cam; float radius, falloff, pad0, pad1; uint nidx, pad2, pad3, pad4; };\n"
    "static float3 wpos(constant RTA &k, uint2 q, float z, float2 fs) {\n"
    "  float2 n = (float2(q) + 0.5) / fs * float2(2.0, -2.0) + float2(-1.0, 1.0);\n"
    "  float4 h = k.ivp * float4(n, z, 1.0);\n"
    "  return h.xyz / h.w;\n"
    "}\n"
    // the normal of the side with the smaller depth step, toward the camera
    "static float3 wnormal(depth2d<float, access::read> dt, constant RTA &k, uint2 q, float zc, float3 C, float2 fs) {\n"
    "  uint2 mx = uint2(fs) - 1u;\n"
    "  uint2 ql = uint2(q.x > 0u ? q.x - 1u : 0u, q.y), qr = uint2(min(q.x + 1u, mx.x), q.y);\n"
    "  uint2 qt = uint2(q.x, q.y > 0u ? q.y - 1u : 0u), qb = uint2(q.x, min(q.y + 1u, mx.y));\n"
    "  float zl = dt.read(ql), zr = dt.read(qr), zt = dt.read(qt), zb = dt.read(qb);\n"
    "  float3 dx = abs(zr - zc) < abs(zc - zl) ? wpos(k, qr, zr, fs) - C : C - wpos(k, ql, zl, fs);\n"
    "  float3 dy = abs(zb - zc) < abs(zc - zt) ? wpos(k, qb, zb, fs) - C : C - wpos(k, qt, zt, fs);\n"
    "  float3 N = normalize(cross(dx, dy));\n"
    "  if (!all(isfinite(N))) N = normalize(k.cam.xyz - C);\n"
    "  return dot(N, k.cam.xyz - C) < 0.0 ? -N : N;\n"
    "}\n"
    "kernel void rtao_trace(depth2d<float, access::read> dt [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],\n"
    "  texture2d<ushort, access::read> hl [[texture(2)]], constant RTA &k [[buffer(0)]],\n"
    "  instance_acceleration_structure as [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  float2 fs = float2(dt.get_width(), dt.get_height());\n"
    "  uint2 q = min(p * 2u + uint2(k.nidx & 1u, (k.nidx >> 1) & 1u), uint2(fs) - 1u);\n"
    "  float zc = dt.read(q);\n"
    "  if (zc >= 1.0) { o.write(float4(1.0), p); return; }\n"
    "  float3 C = wpos(k, q, zc, fs), N = wnormal(dt, k, q, zc, C, fs);\n"
    "  float dc = length(k.cam.xyz - C);\n"
    "  float3 T = normalize(abs(N.z) < 0.9 ? cross(N, float3(0.0, 0.0, 1.0)) : cross(N, float3(1.0, 0.0, 0.0))), B = cross(N, T);\n"
    "  float3 org = C + N * (0.001 * dc + 0.25);\n"
    "  intersector<instancing> it;\n"
    "  it.assume_geometry_type(geometry_type::triangle);\n"
    "  it.force_opacity(forced_opacity::opaque);\n"
    "  it.accept_any_intersection(true);\n"
    "  float fr = k.falloff * k.radius, ff = k.radius * (1.0 - k.falloff), fm = -1.0 / fr, fa = ff / fr + 1.0;\n"
    "  float idx = float(hl.read(p % 64u).r) + 288.0 * float(k.nidx);\n"
    "  float2 u0 = fract(0.5 + idx * float2(0.7548776662, 0.5698402910));\n"
    "  float occ = 0.0;\n"
    "  for (uint i = 0; i < RAYS; i++) {\n"
    "    float2 u = fract(u0 + float(i) / float(RAYS));\n"
    "    float r = sqrt(u.x), ph = 6.2831853 * u.y;\n"
    "    float3 d = normalize(T * (r * cos(ph)) + B * (r * sin(ph)) + N * sqrt(max(0.0, 1.0 - u.x)));\n"
    "    intersection_result<instancing> h = it.intersect(ray(org, d, 0.0, k.radius), as);\n"
    "    if (h.type != intersection_type::none) occ += saturate(h.distance * fm + fa);\n"
    "  }\n"
    "  o.write(float4(1.0 - occ / float(RAYS)), p);\n"
    "}\n";
typedef struct { float ivp[16], cam[4]; float radius, falloff, pad0, pad1; uint32_t nidx, pad2, pad3, pad4; } RTA;

// Ray-traced reflections (ssr 4), in the library of rtao_src. The screen-space reflections of quality High (ssr_main)
// run first. A pixel whose screen-space reflection has less than its full weight (no hit, or a hit at the edge of the
// screen) traces one ray along the mirror direction against the scene geometry of the frame (the static meshes of
// the TLAS), up to maxd. The color at the hit:
// - The hit is on the screen and the depth buffer shows it (no surface in front of it): the scene color there.
// - Else: the radiance cache. The cache is a hash table in world space (RTR_N entries, linear probing over 8
//   entries) of the colors of the visible surfaces of earlier frames. Each frame adds the color of each half-size
//   pixel (rtr_insert) to the entry of its cell; rtr_resolve mixes the mean of the frame into the stored color
//   (weight 1 / (n + 1), at least RTR_MIN_W) for the entries of this frame only. rtr_evict removes an entry that no
//   frame added to for RTR_AGE frames (each frame, 1 / RTR_SLICES of the cache). The
//   cell size is `cell` within `dnear` of the camera and doubles with each doubling of the distance (up to 12 times).
//   A hit in a cell that no frame saw has no color.
// The trace adds the color with the weight that the screen-space reflection did not use (weight of a full
// reflection: env_brdf x the fade of the rays toward the camera x the fade with the hit distance). The result goes to
// the accumulation of the reflections (ssr_accum) in place of the result of ssr_main.
#define RTR_N (1u << 20)
#define RTR_MIN_W 0.1f
#define RTR_MAXN 32.0f
#define RTR_AGE 1800u
#define RTR_MAXD 60.0f     // the ray length (m)
#define RTR_CELL 0.1f      // the cell size of the cache within RTR_DNEAR of the camera (m)
#define RTR_DNEAR 4.0f     // (m)
#define RTR_SLICES 64u     // rtr_evict checks 1 / RTR_SLICES of the cache each frame
// ray-traced global illumination (gi 4): rays per half-size pixel in a frame, the ray length (m) (UNCONFIRMED tuning:
// no screen capture was compared)
#define RTGI_RAYS 2
#define RTGI_MAXD 10.0f
#define RTR_STR(x) RTAO_STR(x)
static const char rtr_src[] =
    "#define RTR_MIN_W " RTR_STR(RTR_MIN_W) "\n#define RTR_MAXN " RTR_STR(RTR_MAXN) "\n#define RTR_AGE " RTR_STR(RTR_AGE) "\n"
    "#define RTR_SLICES " RTR_STR(RTR_SLICES) "\n#define RTR_LIST_MAX " RTR_STR(RTR_N) "\n"
    "struct RTR { float4x4 ivp, vp; float4 cam, fwd; float maxd, rough, cell, dnear; uint nidx, frame, mask, mat; };\n"
    "static float3 rtr_wpos(constant RTR &k, uint2 q, float z, float2 fs) {\n"
    "  float2 n = (float2(q) + 0.5) / fs * float2(2.0, -2.0) + float2(-1.0, 1.0);\n"
    "  float4 h = k.ivp * float4(n, z, 1.0);\n"
    "  return h.xyz / h.w;\n"
    "}\n"
    "static float3 rtr_normal(depth2d<float, access::read> dt, constant RTR &k, uint2 q, float zc, float3 C, float2 fs) {\n"
    "  uint2 mx = uint2(fs) - 1u;\n"
    "  uint2 ql = uint2(q.x > 0u ? q.x - 1u : 0u, q.y), qr = uint2(min(q.x + 1u, mx.x), q.y);\n"
    "  uint2 qt = uint2(q.x, q.y > 0u ? q.y - 1u : 0u), qb = uint2(q.x, min(q.y + 1u, mx.y));\n"
    "  float zl = dt.read(ql), zr = dt.read(qr), zt = dt.read(qt), zb = dt.read(qb);\n"
    "  float3 dx = abs(zr - zc) < abs(zc - zl) ? rtr_wpos(k, qr, zr, fs) - C : C - rtr_wpos(k, ql, zl, fs);\n"
    "  float3 dy = abs(zb - zc) < abs(zc - zt) ? rtr_wpos(k, qb, zb, fs) - C : C - rtr_wpos(k, qt, zt, fs);\n"
    "  float3 N = normalize(cross(dx, dy));\n"
    "  if (!all(isfinite(N))) N = normalize(k.cam.xyz - C);\n"
    "  return dot(N, k.cam.xyz - C) < 0.0 ? -N : N;\n"
    "}\n"
    "static float rtr_brdf(float f0, float r, float nv) {\n"
    "  float4 q = r * float4(-1.0, -0.0275, -0.572, 0.022) + float4(1.0, 0.0425, 1.04, -0.04);\n"
    "  float a = min(q.x * q.x, exp2(-9.28 * nv)) * q.x + q.y;\n"
    "  float2 ab = float2(-1.04, 1.04) * a + q.zw;\n"
    "  return f0 * ab.x + ab.y;\n"
    "}\n"
    // the slot hash (x) and the stored key (y, never 0) of the cell of P
    "static uint2 rtr_key(float3 P, constant RTR &k) {\n"
    "  float L = clamp(floor(log2(max(length(P - k.cam.xyz), k.dnear) / k.dnear)), 0.0, 12.0);\n"
    "  int3 c = int3(floor(P / (k.cell * exp2(L))));\n"
    "  uint l = uint(L);\n"
    "  uint h = (uint(c.x) * 73856093u) ^ (uint(c.y) * 19349663u) ^ (uint(c.z) * 83492791u) ^ (l * 2654435761u);\n"
    "  h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;\n"
    "  uint g = ((uint(c.x) * 2246822519u + uint(c.y)) * 3266489917u + uint(c.z)) * 668265263u + l * 374761393u;\n"
    "  g ^= g >> 15; g *= 2246822519u; g ^= g >> 13; g *= 3266489917u; g ^= g >> 16;\n"
    "  return uint2(h, g | 1u);\n"
    "}\n"
    "static bool rtr_find(float3 P, constant RTR &k, device const uint *keys, device const float4 *val, thread float3 &c) {\n"
    "  uint2 h = rtr_key(P, k);\n"
    "  for (uint j = 0u; j < 8u; j++) {\n"
    "    uint s = (h.x + j) & k.mask;\n"
    "    if (keys[s] == h.y) { float4 v = val[s]; if (v.w > 0.0) { c = v.xyz; return true; } return false; }\n"
    "  }\n"
    "  return false;\n"
    "}\n"
    "kernel void rtr_trace(depth2d<float, access::read> dt [[texture(0)]], texture2d<float> col [[texture(1)]],\n"
    "  texture2d<float, access::read> s0 [[texture(2)]], texture2d<float, access::write> o [[texture(3)]],\n"
    "  constant RTR &k [[buffer(0)]], instance_acceleration_structure as [[buffer(1)]],\n"
    "  device const uint *keys [[buffer(2)]], device const float4 *val [[buffer(3)]],\n"
    "  texture2d<float, access::read> mk [[texture(4)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  constexpr sampler lc(filter::linear, mip_filter::nearest, address::clamp_to_edge);\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  float4 s = s0.read(p);\n"
    // the material reflection (k.mat, mk: rfl_mask): rays only for the pixels of materials with a cube map, full weight
    "  if (k.mat != 0u && mk.read(p).r == 0.0) { o.write(s, p); return; }\n"
    "  float2 fs = float2(dt.get_width(), dt.get_height());\n"
    "  uint2 q = min(p * 2u, uint2(fs) - 1u);\n"
    "  float zc = dt.read(q);\n"
    "  if (zc >= 1.0) { o.write(s, p); return; }\n"
    "  float3 C = rtr_wpos(k, q, zc, fs), N = rtr_normal(dt, k, q, zc, C, fs);\n"
    "  float3 V = normalize(k.cam.xyz - C), R = reflect(-V, N);\n"
    "  float wmax = (k.mat != 0u ? 1.0 : rtr_brdf(0.04, k.rough, saturate(dot(N, V)))) * saturate(1.0 + 2.0 * dot(R, k.fwd.xyz));\n"
    "  if (!(wmax > 0.0) || s.a >= 0.99 * wmax) { o.write(s, p); return; }\n"
    "  float dc = length(k.cam.xyz - C);\n"
    "  float3 org = C + N * (0.001 * dc + 0.25);\n"
    // the ray length: a hit at distance d adds max(wmax x (1 - smoothstep(0.6, 1, d / maxd)) - s.a, 0), so a hit
    // beyond the distance where that is 0 adds nothing (the same result as no hit). u is the inverse of smoothstep at
    // 1 - s.a / wmax, plus a margin of 0.01 (larger than the rounding of the inverse); the ray ends at that distance.
    "  float u = min(0.5 - sin(asin(1.0 - 2.0 * (1.0 - saturate(s.a / wmax))) / 3.0) + 0.01, 1.0);\n"
    "  intersector<instancing> it;\n"
    "  it.assume_geometry_type(geometry_type::triangle);\n"
    "  it.force_opacity(forced_opacity::opaque);\n"
    "  intersection_result<instancing> h = it.intersect(ray(org, R, 0.0, k.maxd * (0.6 + 0.4 * u)), as);\n"
    "  if (h.type == intersection_type::none) { o.write(s, p); return; }\n"
    "  float3 H = org + R * h.distance, rc = float3(0.0);\n"
    "  bool ok = false;\n"
    "  float4 hc = k.vp * float4(H, 1.0);\n"
    "  if (hc.w > 0.0) {\n"
    "    float2 uv = hc.xy / hc.w * float2(0.5, -0.5) + 0.5;\n"
    "    if (all(uv >= 0.0) && all(uv < 1.0)) {\n"
    "      uint2 qh = min(uint2(uv * fs), uint2(fs) - 1u);\n"
    "      float zh = dt.read(qh);\n"
    "      if (zh < 1.0 && length(rtr_wpos(k, qh, zh, fs) - H) < 0.02 * length(H - k.cam.xyz) + k.cell) {\n"
    "        rc = col.sample(lc, uv, level(0.0)).rgb; ok = true;\n"
    "      }\n"
    "    }\n"
    "  }\n"
    "  if (!ok) ok = rtr_find(H, k, keys, val, rc);\n"
    "  if (!ok) { o.write(s, p); return; }\n"
    "  float add = max(wmax * (1.0 - smoothstep(0.6, 1.0, h.distance / k.maxd)) - s.a, 0.0);\n"
    "  o.write(float4(s.rgb + rc * add, s.a + add), p);\n"
    "}\n"
    // the colors of the half-size pixels into the sums of their cache entries. The lanes of a SIMD group with the same
    // key add their colors first (simd_sum), and one lane of them (the first) adds the sums to the entry: most of the
    // pixels of a group are in one cell, so the device atomics are much fewer than the pixels. The first add of a frame
    // to an entry (count 0 before) puts the entry in the list of this frame (list[0]: the number; list[1 ..]: the
    // entries) for rtr_resolve.
    "kernel void rtr_insert(depth2d<float, access::read> dt [[texture(0)]], texture2d<float, access::read> col [[texture(1)]],\n"
    "  constant RTR &k [[buffer(0)]], device atomic_uint *keys [[buffer(1)]], device atomic_float *acc [[buffer(2)]],\n"
    "  device atomic_uint *list [[buffer(3)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  bool act = p.x < col.get_width() && p.y < col.get_height();\n"
    "  float2 fs = float2(dt.get_width(), dt.get_height());\n"
    "  uint2 q = min(min(p, uint2(col.get_width(), col.get_height()) - 1u) * 2u + uint2(k.nidx & 1u, (k.nidx >> 1) & 1u), uint2(fs) - 1u);\n"
    "  float z = dt.read(q);\n"
    "  float3 c = col.read(min(p, uint2(col.get_width(), col.get_height()) - 1u), 0).rgb;\n"
    "  act = act && z < 1.0 && all(isfinite(c));\n"
    "  uint2 h = act ? rtr_key(rtr_wpos(k, q, z, fs), k) : uint2(0u);\n"
    // key 0: no pixel or already added. The lanes of one round have the same key and the same slot (h.x).
    "  uint key = h.y;\n"
    "  while (simd_any(key != 0u)) {\n"
    "    uint k0 = simd_max(key);\n"
    "    uint x0 = simd_min(key == k0 ? h.x : 0xffffffffu);\n"
    "    bool m = key == k0 && h.x == x0;\n"
    "    float4 sum = simd_sum(m ? float4(c, 1.0) : float4(0.0));\n"
    "    if (m && simd_prefix_exclusive_sum(m ? 1u : 0u) == 0u) {\n"
    "      for (uint j = 0u; j < 8u; j++) {\n"
    "        uint s = (h.x + j) & k.mask;\n"
    "        uint cur = atomic_load_explicit(&keys[s], memory_order_relaxed);\n"
    // a weak compare-exchange can fail with the slot still empty: try again
    "        while (cur == 0u) {\n"
    "          uint e = 0u;\n"
    "          cur = atomic_compare_exchange_weak_explicit(&keys[s], &e, k0, memory_order_relaxed, memory_order_relaxed) ? k0 : e;\n"
    "        }\n"
    "        if (cur == k0) {\n"
    "          atomic_fetch_add_explicit(&acc[s * 4u], sum.r, memory_order_relaxed);\n"
    "          atomic_fetch_add_explicit(&acc[s * 4u + 1u], sum.g, memory_order_relaxed);\n"
    "          atomic_fetch_add_explicit(&acc[s * 4u + 2u], sum.b, memory_order_relaxed);\n"
    "          if (atomic_fetch_add_explicit(&acc[s * 4u + 3u], sum.a, memory_order_relaxed) == 0.0) {\n"
    "            uint li = atomic_fetch_add_explicit(&list[0], 1u, memory_order_relaxed);\n"
    "            if (li <= k.mask) atomic_store_explicit(&list[1u + li], s, memory_order_relaxed);\n"
    "          }\n"
    "          break;\n"
    "        }\n"
    "      }\n"
    "    }\n"
    "    if (m) key = 0u;\n"
    "  }\n"
    "}\n"
    // the arguments of the indirect dispatch of rtr_resolve (threadgroups of 64; args.w: the number of entries), and
    // the list number to 0 for the next frame
    "kernel void rtr_args(device atomic_uint *list [[buffer(0)]], device uint4 *args [[buffer(1)]]) {\n"
    "  uint n = min(atomic_load_explicit(&list[0], memory_order_relaxed), RTR_LIST_MAX);\n"
    "  args[0] = uint4((n + 63u) / 64u, 1u, 1u, n);\n"
    "  atomic_store_explicit(&list[0], 0u, memory_order_relaxed);\n"
    "}\n"
    // removes an entry that no frame added to for RTR_AGE frames; each frame checks 1 / RTR_SLICES of the table (after
    // rtr_insert, before rtr_resolve: an entry of this frame has a count above 0)
    "kernel void rtr_evict(constant RTR &k [[buffer(0)]], device atomic_uint *keys [[buffer(1)]], device float4 *acc [[buffer(2)]],\n"
    "  device float4 *val [[buffer(3)]], device uint *age [[buffer(4)]], uint t [[thread_position_in_grid]]) {\n"
    "  uint i = (k.frame % RTR_SLICES) * ((k.mask + 1u) / RTR_SLICES) + t;\n"
    "  if (t >= (k.mask + 1u) / RTR_SLICES || i > k.mask) return;\n"
    "  if (atomic_load_explicit(&keys[i], memory_order_relaxed) != 0u && acc[i].w == 0.0 && k.frame - age[i] > RTR_AGE) {\n"
    "    atomic_store_explicit(&keys[i], 0u, memory_order_relaxed);\n"
    "    val[i] = float4(0.0);\n"
    "  }\n"
    "}\n"
    // the entries of this frame (the list of rtr_insert): the mean color of the frame mixed into the stored color
    // (weight 1 / (n + 1), at least RTR_MIN_W), the frame of the last insert, and the sums to 0
    "kernel void rtr_resolve(constant RTR &k [[buffer(0)]], device const uint *list [[buffer(1)]], device float4 *acc [[buffer(2)]],\n"
    "  device float4 *val [[buffer(3)]], device uint *age [[buffer(4)]], device const uint4 *args [[buffer(5)]],\n"
    "  uint t [[thread_position_in_grid]]) {\n"
    "  if (t >= args[0].w) return;\n"
    "  uint i = list[1u + t];\n"
    "  if (i > k.mask) return;\n"
    "  float4 a = acc[i];\n"
    "  if (!(a.w > 0.0)) return;\n"
    "  float3 c = a.xyz / a.w;\n"
    "  float4 v = val[i];\n"
    "  float w = v.w > 0.0 ? max(1.0 / (v.w + 1.0), RTR_MIN_W) : 1.0;\n"
    "  val[i] = float4(mix(v.xyz, c, w), min(v.w + 1.0, RTR_MAXN));\n"
    "  age[i] = k.frame;\n"
    "  acc[i] = float4(0.0);\n"
    "}\n"
    // ray-traced global illumination (gi 4) at half size. From the world position and the normal of one pixel of the
    // 2x2 block of the full-size depth buffer (as rtao_trace), RTGI_RAYS cosine-weighted rays go against the scene
    // geometry of the frame, up to maxd. The light at a hit: the half-size scene with the second bounce (col, as for
    // gi_main) where the screen shows the hit (as rtr_trace), else the radiance cache of the ray-traced reflections
    // (rtr_find). A hit without a color and a ray without a hit give no light. The result is the mean of the rays x
    // the falloff with the hit distance x intensity: the scale of gi_main (a uniform light L gives about intensity x L).
    // With ray-traced ambient occlusion (aor above 0) the same rays give its visibility into ao (the closest hit within
    // aor, with the falloff aof of rtao_trace), so that rtao_trace does not run.
    "#define RTGI_RAYS " RTR_STR(RTGI_RAYS) "\n"
    "struct RTG { float maxd, intensity, aor, aof; };\n"
    "kernel void rtgi_trace(depth2d<float, access::read> dt [[texture(0)]], texture2d<float> col [[texture(1)]],\n"
    "  texture2d<float, access::write> o [[texture(2)]], texture2d<ushort, access::read> hl [[texture(3)]],\n"
    "  constant RTR &k [[buffer(0)]], instance_acceleration_structure as [[buffer(1)]],\n"
    "  device const uint *keys [[buffer(2)]], device const float4 *val [[buffer(3)]], constant RTG &g [[buffer(4)]],\n"
    "  texture2d<float, access::write> ao [[texture(4)]],\n"
    "  uint2 p [[thread_position_in_grid]]) {\n"
    "  constexpr sampler lc(filter::linear, mip_filter::nearest, address::clamp_to_edge);\n"
    "  if (p.x >= o.get_width() || p.y >= o.get_height()) return;\n"
    "  float2 fs = float2(dt.get_width(), dt.get_height());\n"
    "  uint2 q = min(p * 2u + uint2(k.nidx & 1u, (k.nidx >> 1) & 1u), uint2(fs) - 1u);\n"
    "  float zc = dt.read(q);\n"
    "  if (zc >= 1.0) { o.write(float4(0.0), p); if (g.aor > 0.0) ao.write(float4(1.0), p); return; }\n"
    "  float3 C = rtr_wpos(k, q, zc, fs), N = rtr_normal(dt, k, q, zc, C, fs);\n"
    "  float dc = length(k.cam.xyz - C);\n"
    "  float3 T = normalize(abs(N.z) < 0.9 ? cross(N, float3(0.0, 0.0, 1.0)) : cross(N, float3(1.0, 0.0, 0.0))), B = cross(N, T);\n"
    "  float3 org = C + N * (0.001 * dc + 0.25);\n"
    "  intersector<instancing> it;\n"
    "  it.assume_geometry_type(geometry_type::triangle);\n"
    "  it.force_opacity(forced_opacity::opaque);\n"
    "  float idx = float(hl.read(p % 64u).r) + 288.0 * float(k.nidx);\n"
    "  float2 u0 = fract(0.5 + idx * float2(0.7548776662, 0.5698402910));\n"
    "  float3 acc = float3(0.0);\n"
    "  float fr = g.aof * g.aor, fm = -1.0 / fr, fa = g.aor * (1.0 - g.aof) / fr + 1.0, occ = 0.0;\n"
    "  for (uint i = 0; i < RTGI_RAYS; i++) {\n"
    "    float2 u = fract(u0 + float(i) / float(RTGI_RAYS));\n"
    "    float r = sqrt(u.x), ph = 6.2831853 * u.y;\n"
    "    float3 d = normalize(T * (r * cos(ph)) + B * (r * sin(ph)) + N * sqrt(max(0.0, 1.0 - u.x)));\n"
    "    intersection_result<instancing> h = it.intersect(ray(org, d, 0.0, g.maxd), as);\n"
    "    if (h.type == intersection_type::none) continue;\n"
    "    if (h.distance < g.aor) occ += saturate(h.distance * fm + fa);\n"
    "    float3 H = org + d * h.distance, rc = float3(0.0);\n"
    "    bool ok = false;\n"
    "    float4 hc = k.vp * float4(H, 1.0);\n"
    "    if (hc.w > 0.0) {\n"
    "      float2 uv = hc.xy / hc.w * float2(0.5, -0.5) + 0.5;\n"
    "      if (all(uv >= 0.0) && all(uv < 1.0)) {\n"
    "        uint2 qh = min(uint2(uv * fs), uint2(fs) - 1u);\n"
    "        float zh = dt.read(qh);\n"
    "        if (zh < 1.0 && length(rtr_wpos(k, qh, zh, fs) - H) < 0.02 * length(H - k.cam.xyz) + k.cell) {\n"
    "          rc = col.sample(lc, uv, level(0.0)).rgb; ok = true;\n"
    "        }\n"
    "      }\n"
    "    }\n"
    "    if (!ok) ok = rtr_find(H, k, keys, val, rc);\n"
    "    if (!ok) continue;\n"
    "    float fd = h.distance / g.maxd;\n"
    "    acc += rc * saturate(1.0 - fd * fd);\n"
    "  }\n"
    "  o.write(float4(acc * (g.intensity / float(RTGI_RAYS)), 1.0), p);\n"
    "  if (g.aor > 0.0) ao.write(float4(1.0 - occ / float(RTGI_RAYS)), p);\n"
    "}\n";
typedef struct { float ivp[16], vp[16], cam[4], fwd[4]; float maxd, rough, cell, dnear; uint32_t nidx, frame, mask, mat; } RTR;
typedef struct { float maxd, intensity, aor, aof; } RTG;   // aor 0: no ambient occlusion output

static struct {
    id<MTLDevice> dev;
    id<MTLLibrary> lib;
    id<MTLComputePipelineState> prefilter, sss, gi_down, gi_down_bounce, gi_main[4], gi_accum, gi_blur, ssr_main[4], ssr_accum;
    // global illumination: the scene at half size (with mips), the result, the blur of the history, the blur of the
    // result (before the accumulation)
    id<MTLTexture> gi_col, gi0, gi1, gi_pre;
    // the history of global illumination (two of each: this frame writes [gi_cur], the previous frame wrote the other):
    // the accumulated result (alpha: the number of frames) and the view distance; gi_rep: the history at the pixels of
    // this frame; gi_hist_frame: the frame (EnhScene.frame) of the last history, 0 for none
    id<MTLTexture> gi_hist[2], gi_hz[2], gi_rep;
    int gi_cur; uint32_t gi_hist_frame;
    id<MTLTexture> ssr0, ssr1;         // reflections at half size: the result, the blur
    // the history of the reflections (two of each, as gi_hist and gi_hz): ssr_cur, ssr_hist_frame as gi_cur, gi_hist_frame
    id<MTLTexture> ssr_hist[2], ssr_hz[2];
    int ssr_cur; uint32_t ssr_hist_frame;
    // ray-traced ambient occlusion: the trace (its own library, set up at its first use), the accumulation, the full-size
    // result; the visibility of this frame (half size) and the history (two of each, as gi_hist and gi_hz; r: the
    // visibility, g: the number of frames); rtao_cur, rtao_hist_frame as gi_cur, gi_hist_frame; rtao_pre: the blur of
    // the visibility of this frame (before the accumulation); rtao_post: the blur of the history of this frame (the
    // input of rtao_up)
    id<MTLComputePipelineState> rtao_trace, rtao_accum, rtao_up;
    id<MTLTexture> rtao_raw, rtao_pre, rtao_post, rtao_hist[2], rtao_hz[2];
    int rtao_cur; uint32_t rtao_hist_frame;
    // the motion of the moving objects alone (obj_motion, at the history size) of frame om_frame, for the histories of
    // the next frame
    id<MTLComputePipelineState> obj_motion;
    id<MTLTexture> om;
    uint32_t om_frame;
    int logged_rtao, logged_rtao_none;
    // ray-traced reflections (rtr_src): the trace, the cache insert and the cache update; ssr_rt: the reflections of
    // this frame (half size, as ssr0); the radiance cache (RTR_N entries): the keys, the sums of this frame
    // (r, g, b, count), the colors (rgb, the number of frames) and the frame of the last insert
    id<MTLComputePipelineState> rtr_trace, rtr_insert, rtr_args, rtr_evict, rtr_resolve;
    // ray-traced global illumination: the trace (rtr_src); it writes gi0 in place of gi_main
    id<MTLComputePipelineState> rtgi_trace;
    int logged_rtgi, logged_rtgi_none;
    id<MTLTexture> ssr_rt;
    // the material reflection (EnhScene rfl_z): rfl_mask and its result at half size
    id<MTLComputePipelineState> rfl_mask;
    id<MTLTexture> rfl_m;
    int logged_rfl, logged_rfl_none;
    id<MTLBuffer> rtr_keys, rtr_acc, rtr_val, rtr_age;
    // the entries that got color this frame (rtr_insert), and the arguments of the indirect dispatch of rtr_resolve
    id<MTLBuffer> rtr_list, rtr_args_buf;
    int logged_rtr, logged_rtr_none;
    int logged_gi, logged_ssr;
    id<MTLRenderPipelineState> apply; MTLPixelFormat apply_fmt;
    id<MTLTexture> hilbert, depths, mip[AO_MIPS], ao1, edges, shadow;
    // CORTAO (ambient occlusion levels 1 .. 3): the prepass, the main pass of each level and the filter; ct_pk the
    // packed data (R32Uint, CT_MIPS levels at most) and ct_pkv a view of each level (the last level for the levels it
    // does not have); ct_n the view normal; ct_raw the occlusion of the main pass (the filter writes ao1)
    id<MTLComputePipelineState> ct_pre, ct_main[4], ct_filter;
    id<MTLTexture> ct_pk, ct_pkv[CT_MIPS], ct_n, ct_raw;
    id<MTLRenderPipelineState> bloom_pre, bloom_down, bloom_up, bloom_comp; MTLPixelFormat bloom_comp_fmt;
    id<MTLTexture> bloom_lv[BLOOM_LEVELS];
    int logged_ao, logged_sss, logged_cam, logged_ms, logged_bloom, logged_bloom_ms, logged_nolight;
    // temporal anti-aliasing (MetalFX)
    id<MTLRenderPipelineState> taa_motion, taa_fore, taa_vel, taa_reactive;
    id<MTLRenderPipelineState> taa_out_rgb, taa_out_rgba; MTLPixelFormat taa_out_fmt;
    id<MTLDepthStencilState> taa_ds;
    id<MTLTexture> taa_mv, taa_depth, taa_out, taa_up, taa_pre, taa_mask;
    id<MTL4FXTemporalScaler> taa;
    MTLPixelFormat taa_fmt;
    NSUInteger taa_ow, taa_oh;   // the output size of the scaler
    int taa_support;   // 0: not checked; 1: MetalFX temporal scaling is available; -1: not available
    int taa_mask_ok;   // 1: the scaler takes a reactive mask (macOS 14.4 or later)
    int mtsr_support;  // 0: not checked; 1: MTSR can run (a Metal 4 compiler); -1: not available
    int logged_taa, logged_taa_size, logged_taa_ms, logged_taa_vel, logged_taa_pre;
    id<MTL4FXFrameInterpolator> fg;   // MetalFX frame generation
    id<MTLTexture> fg_out;
    int fg_support;              // 0: not checked; 1: available; -1: not available
    int logged_fg, logged_fg_os;
} E;

static id<MTLComputePipelineState> kernel_of(NSString *name, MTLFunctionConstantValues *cv) {
    NSError *err = nil;
    id<MTLFunction> f = cv ? [E.lib newFunctionWithName:name constantValues:cv error:&err] : [E.lib newFunctionWithName:name];
    if (!f) rt_fatal("[d3d9] enhancement function %s is missing: %s", name.UTF8String, err ? err.localizedDescription.UTF8String : "");
    id<MTLComputePipelineState> p = [E.dev newComputePipelineStateWithFunction:f error:&err];
    if (!p) rt_fatal("[d3d9] enhancement pipeline %s not created: %s", name.UTF8String, err.localizedDescription.UTF8String);
    return p;
}
// the Hilbert curve index of each pixel of a 64 x 64 tile (the XeGTAO noise)
static id<MTLTexture> hilbert_texture(void) {
    static uint16_t data[64 * 64];
    for (uint32_t py = 0; py < 64; py++)
        for (uint32_t px = 0; px < 64; px++) {
            uint32_t x = px, y = py, index = 0;
            for (uint32_t lvl = 32; lvl > 0; lvl /= 2) {
                uint32_t rx = (x & lvl) ? 1u : 0u, ry = (y & lvl) ? 1u : 0u;
                index += lvl * lvl * ((3u * rx) ^ ry);
                if (ry == 0) {
                    if (rx == 1) { x = 63 - x; y = 63 - y; }
                    uint32_t t = x; x = y; y = t;
                }
            }
            data[py * 64 + px] = (uint16_t)index;
        }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Uint width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [E.dev newTextureWithDescriptor:td];
    if (!t) rt_fatal("[d3d9] out of GPU memory for the ambient occlusion noise texture");
    [t replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:data bytesPerRow:64 * sizeof(uint16_t)];
    return t;
}
static void setup(id<MTLDevice> dev) {
    if (E.lib) return;
    E.dev = dev;
    NSError *err = nil;
    E.lib = [dev newLibraryWithSource:@(enh_src) options:[MTLCompileOptions new] error:&err];
    if (!E.lib) rt_fatal("[d3d9] the enhancement shaders did not compile: %s", err.localizedDescription.UTF8String);
    E.prefilter = kernel_of(@"ao_prefilter", nil);
    E.ct_pre = kernel_of(@"ct_pre", nil);
    for (int q = 1; q < 4; q++) {
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        [cv setConstantValue:&ct_samples[q] type:MTLDataTypeUInt atIndex:0];
        E.ct_main[q] = kernel_of(@"ct_main", cv);
        // the pixel order of ct_main needs groups of 16 x 16 threads
        if (E.ct_main[q].maxTotalThreadsPerThreadgroup < 256)
            rt_fatal("[d3d9] the CORTAO main pass (%u samples) cannot run 256 threads in a group (at most %lu)", ct_samples[q],
                     (unsigned long)E.ct_main[q].maxTotalThreadsPerThreadgroup);
    }
    E.ct_filter = kernel_of(@"ct_filter", nil);
    E.sss = kernel_of(@"sss_main", nil);
    E.gi_down = kernel_of(@"gi_down", nil);
    E.gi_down_bounce = kernel_of(@"gi_down_bounce", nil);
    E.gi_accum = kernel_of(@"gi_accum", nil);
    for (int q = 1; q < 4; q++) {
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        [cv setConstantValue:&gi_slices[q] type:MTLDataTypeUInt atIndex:2];
        [cv setConstantValue:&gi_steps[q] type:MTLDataTypeUInt atIndex:3];
        E.gi_main[q] = kernel_of(@"gi_main", cv);
        cv = [MTLFunctionConstantValues new];
        [cv setConstantValue:&ssr_steps[q] type:MTLDataTypeUInt atIndex:4];
        [cv setConstantValue:&ssr_refine[q] type:MTLDataTypeUInt atIndex:5];
        E.ssr_main[q] = kernel_of(@"ssr_main", cv);
    }
    E.gi_blur = kernel_of(@"gi_blur", nil);
    E.ssr_accum = kernel_of(@"ssr_accum", nil);
    E.rfl_mask = kernel_of(@"rfl_mask", nil);
    E.rtao_accum = kernel_of(@"rtao_accum", nil);
    E.rtao_up = kernel_of(@"rtao_up", nil);
    E.obj_motion = kernel_of(@"obj_motion", nil);
    if (E.sss.maxTotalThreadsPerThreadgroup < SSS_WAVE) rt_fatal("[d3d9] the contact shadow kernel cannot run %d threads in a group", SSS_WAVE);
    if (E.gi_blur.maxTotalThreadsPerThreadgroup < 64) rt_fatal("[d3d9] the blur kernel cannot run 64 threads in a group");
    E.hilbert = hilbert_texture();
}
static id<MTLComputePipelineState> rt_kernel_of(id<MTLLibrary> lib, NSString *name) {
    NSError *err = nil;
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) rt_fatal("[d3d9] enhancement function %s is missing", name.UTF8String);
    id<MTLComputePipelineState> p = [E.dev newComputePipelineStateWithFunction:fn error:&err];
    if (!p) rt_fatal("[d3d9] enhancement pipeline %s not created: %s", name.UTF8String, err.localizedDescription.UTF8String);
    return p;
}
static id<MTLBuffer> rt_buffer_of(NSUInteger len, const char *what) {
    id<MTLBuffer> b = [E.dev newBufferWithLength:len options:MTLResourceStorageModePrivate];
    if (!b) rt_fatal("[d3d9] out of GPU memory for the %s of the reflection cache (%lu bytes)", what, (unsigned long)len);
    return b;
}
// the ray tracing kernels of ray-traced ambient occlusion and reflections (at their first use: only GPUs with ray
// tracing compile them)
static void rtao_setup(void) {
    if (E.rtao_trace) return;
    NSError *err = nil;
    id<MTLLibrary> lib = [E.dev newLibraryWithSource:[@(rtao_src) stringByAppendingString:@(rtr_src)] options:[MTLCompileOptions new] error:&err];
    if (!lib) rt_fatal("[d3d9] the ray tracing shaders did not compile: %s", err.localizedDescription.UTF8String);
    E.rtao_trace = rt_kernel_of(lib, @"rtao_trace");
    E.rtr_trace = rt_kernel_of(lib, @"rtr_trace");
    E.rtr_insert = rt_kernel_of(lib, @"rtr_insert");
    E.rtr_args = rt_kernel_of(lib, @"rtr_args");
    E.rtr_evict = rt_kernel_of(lib, @"rtr_evict");
    E.rtr_resolve = rt_kernel_of(lib, @"rtr_resolve");
    E.rtgi_trace = rt_kernel_of(lib, @"rtgi_trace");
}
// the radiance cache of ray-traced reflections (at its first use), empty
static void rtr_cache_setup(M4Cmd *cb) {
    if (E.rtr_keys) return;
    E.rtr_keys = rt_buffer_of(RTR_N * sizeof(uint32_t), "keys");
    E.rtr_acc = rt_buffer_of(RTR_N * 4 * sizeof(float), "sums");
    E.rtr_val = rt_buffer_of(RTR_N * 4 * sizeof(float), "colors");
    E.rtr_age = rt_buffer_of(RTR_N * sizeof(uint32_t), "ages");
    E.rtr_list = rt_buffer_of((RTR_N + 1u) * sizeof(uint32_t), "list");
    E.rtr_args_buf = rt_buffer_of(4 * sizeof(uint32_t), "dispatch arguments");
    M4Compute *be = [cb blitCommandEncoder];
    if (!be) rt_fatal("[d3d9] Metal did not create the reflection cache encoder");
    id<MTLBuffer> all[6] = {E.rtr_keys, E.rtr_acc, E.rtr_val, E.rtr_age, E.rtr_list, E.rtr_args_buf};
    for (int i = 0; i < 6; i++) [be fillBuffer:all[i] range:NSMakeRange(0, all[i].length) value:0];
    [be endEncoding];
}
static id<MTLTexture> tex_of(id<MTLTexture> __strong *slot, NSUInteger w, NSUInteger h, MTLPixelFormat fmt, NSUInteger mips) {
    id<MTLTexture> t = *slot;
    if (t && t.width == w && t.height == h && t.pixelFormat == fmt && t.mipmapLevelCount == mips) return t;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.mipmapLevelCount = mips; td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    t = [E.dev newTextureWithDescriptor:td];
    if (!t) rt_fatal("[d3d9] out of GPU memory for an enhancement texture (%lux%lu)", (unsigned long)w, (unsigned long)h);
    *slot = t;
    return t;
}
static id<MTLRenderPipelineState> apply_pso(MTLPixelFormat fmt) {
    if (E.apply && E.apply_fmt == fmt) return E.apply;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [E.lib newFunctionWithName:@"enh_vs"];
    pd.fragmentFunction = [E.lib newFunctionWithName:@"enh_fs"];
    pd.colorAttachments[0].pixelFormat = fmt;
    pd.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    NSError *err = nil;
    E.apply = [E.dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!E.apply) rt_fatal("[d3d9] the enhancement composite pipeline was not created: %s", err.localizedDescription.UTF8String);
    E.apply_fmt = fmt;
    return E.apply;
}

// ---- Bend dispatch list: the screen in four quadrants around the light, each split in two on its long axis ----
static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }
static int dispatch_list(const float lp[4], int w, int h, float light_out[4], SssDispatch *list) {
    float lw = lp[3], lim = 0.000002f * (float)SSS_WAVE;
    if (lw >= 0.0f && lw < lim) lw = lim;
    else if (lw < 0.0f && lw > -lim) lw = -lim;
    light_out[0] = ((lp[0] / lw) * 0.5f + 0.5f) * (float)w;
    light_out[1] = ((lp[1] / lw) * -0.5f + 0.5f) * (float)h;
    light_out[2] = lp[3] == 0.0f ? 0.0f : lp[2] / lp[3];
    light_out[3] = lp[3] > 0.0f ? 1.0f : -1.0f;
    int lx = (int)(light_out[0] + 0.5f), ly = (int)(light_out[1] + 0.5f);
    int bb[4] = {0 - lx, -(h - ly), w - lx, -(0 - ly)};   // inclusive bounds relative to the light (y up)
    int n = 0;
    for (int q = 0; q < 4; q++) {
        int vert = q == 0 || q == 3;
        int r0 = imax(0, (q & 1) ? bb[0] : -bb[2]) / SSS_WAVE;
        int r1 = imax(0, (q & 2) ? bb[1] : -bb[3]) / SSS_WAVE;
        int r2 = imax(0, ((q & 1) ? bb[2] : -bb[0]) + SSS_WAVE * (vert ? 1 : 2) - 1) / SSS_WAVE;
        int r3 = imax(0, ((q & 2) ? bb[3] : -bb[1]) + SSS_WAVE * (vert ? 2 : 1) - 1) / SSS_WAVE;
        if (r2 - r0 <= 0 || r3 - r1 <= 0) continue;
        SssDispatch *a = &list[n++];
        a->count[0] = SSS_WAVE; a->count[1] = r2 - r0; a->count[2] = r3 - r1;
        a->offset[0] = ((q & 1) ? r0 : -r2) + ((q == 2 || q == 3) ? 1 : 0);
        a->offset[1] = ((q & 2) ? -r3 : r1) + ((q == 1 || q == 3) ? 1 : 0);
        int diag = bb[0] - bb[1];
        if (q == 1) diag = bb[2] + bb[1];
        if (q == 2) diag = -bb[0] - bb[3];
        if (q == 3) diag = -bb[2] + bb[3];
        diag = (diag + SSS_WAVE - 1) / SSS_WAVE;
        if (diag <= 0) continue;
        SssDispatch *b = &list[n++];
        *b = *a;
        if (q == 0) { b->count[2] = imin(a->count[2], diag); a->count[2] -= b->count[2]; b->offset[1] = a->offset[1] + a->count[2]; b->offset[0]--; b->count[1]++; }
        else if (q == 1) { b->count[1] = imin(a->count[1], diag); a->count[1] -= b->count[1]; b->offset[0] = a->offset[0] + a->count[1]; b->count[2]++; }
        else if (q == 2) { b->count[1] = imin(a->count[1], diag); a->count[1] -= b->count[1]; a->offset[0] += b->count[1]; b->count[2]++; b->offset[1]--; }
        else { b->count[2] = imin(a->count[2], diag); a->count[2] -= b->count[2]; a->offset[1] += b->count[2]; b->count[1]++; }
        if (b->count[1] <= 0 || b->count[2] <= 0) *b = list[--n];
        if (a->count[1] <= 0 || a->count[2] <= 0) *a = list[--n];
    }
    for (int i = 0; i < n; i++) { list[i].offset[0] *= SSS_WAVE; list[i].offset[1] *= SSS_WAVE; }
    return n;
}

// SING_VERBOSE=1: every 600th frame with the passes, the mean of the ambient occlusion visibility and of the contact
// shadow (1 = no change) and the part of the pixels that the pass darkens by more than 10 % and 30 %; the
// reflections; the global illumination history (the mean number of frames in it and the mean added light)
static void stats(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> ao, id<MTLTexture> sh, id<MTLTexture> rf,
                  id<MTLTexture> gt, id<MTLTexture> dt, float da, float db) {
    static unsigned calls;
    if (calls++ % 600u != 0u) return;
    id<MTLTexture> t[2] = {ao, sh};
    id<MTLBuffer> b[2] = {nil, nil};
    NSUInteger bpp[2] = {2, 1};
    M4Compute *be = [cb blitCommandEncoder];
    if (!be) { rt_log("[d3d9] enhancement statistics: Metal did not create a blit encoder"); return; }
    for (int i = 0; i < 2; i++) {
        if (!t[i]) continue;
        NSUInteger row = t[i].width * bpp[i];
        b[i] = [dev newBufferWithLength:row * t[i].height options:MTLResourceStorageModeShared];
        if (!b[i]) { rt_log("[d3d9] enhancement statistics: no memory for the read-back buffer"); continue; }
        [be copyFromTexture:t[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(t[i].width, t[i].height, 1) toBuffer:b[i] destinationOffset:0
          destinationBytesPerRow:row destinationBytesPerImage:row * t[i].height];
    }
    id<MTLBuffer> bd = nil;
    if (dt.pixelFormat == MTLPixelFormatDepth32Float || dt.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
        NSUInteger row = dt.width * 4;
        bd = [dev newBufferWithLength:row * dt.height options:MTLResourceStorageModeShared];
        if (bd) [be copyFromTexture:dt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(dt.width, dt.height, 1) toBuffer:bd destinationOffset:0
                  destinationBytesPerRow:row destinationBytesPerImage:row * dt.height
                            options:dt.pixelFormat == MTLPixelFormatDepth32Float ? MTLBlitOptionNone : MTLBlitOptionDepthFromDepthStencil];
    } else rt_log("[d3d9] enhancement statistics: depth format %lu is not read back", (unsigned long)dt.pixelFormat);
    // reflections (RGBA16Float, the weight in alpha)
    id<MTLBuffer> br = nil;
    if (rf) {
        NSUInteger row = rf.width * 8;
        br = [dev newBufferWithLength:row * rf.height options:MTLResourceStorageModeShared];
        if (!br) rt_log("[d3d9] enhancement statistics: no memory for the read-back buffer");
        else [be copyFromTexture:rf sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(rf.width, rf.height, 1) toBuffer:br destinationOffset:0
           destinationBytesPerRow:row destinationBytesPerImage:row * rf.height];
    }
    // the global illumination history (RGBA16Float, the number of frames in alpha)
    id<MTLBuffer> bg = nil;
    if (gt) {
        NSUInteger row = gt.width * 8;
        bg = [dev newBufferWithLength:row * gt.height options:MTLResourceStorageModeShared];
        if (!bg) rt_log("[d3d9] enhancement statistics: no memory for the read-back buffer");
        else [be copyFromTexture:gt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(gt.width, gt.height, 1) toBuffer:bg destinationOffset:0
           destinationBytesPerRow:row destinationBytesPerImage:row * gt.height];
    }
    [be endEncoding];
    unsigned n = calls;
    id<MTLBuffer> b0 = b[0], b1 = b[1];
    [cb addCompletedHandler:^(M4Cmd *c) {
        (void)c;
        if (bd) {
            const float *z = bd.contents; NSUInteger cnt = bd.length / 4, far = 0; float mn = 1.0f; double vz = 0.0; NSUInteger nv = 0;
            for (NSUInteger j = 0; j < cnt; j++) {
                if (z[j] >= 1.0f) { far++; continue; }
                if (z[j] < mn) mn = z[j];
                vz += db / (z[j] - da); nv++;
            }
            rt_log("[d3d9] frame %u with the passes: depth %lux%lu, %.1f %% at the far plane, nearest %.6f, mean view distance %.1f (da %g db %g)",
                   n, (unsigned long)dt.width, (unsigned long)dt.height, cnt ? 100.0 * (double)far / (double)cnt : 0.0, mn,
                   nv ? vz / (double)nv : 0.0, da, db);
        }
        if (br) {
            const __fp16 *v = br.contents;
            NSUInteger cnt = br.length / 8, hit = 0; double ws = 0.0;
            for (NSUInteger j = 0; j < cnt; j++) { float a = (float)v[4 * j + 3]; if (a > 0.01f) { hit++; ws += a; } }
            rt_log("[d3d9] frame %u with the passes: reflections on %.1f %% of the pixels, mean weight %.3f there",
                   n, cnt ? 100.0 * (double)hit / (double)cnt : 0.0, hit ? ws / (double)hit : 0.0);
        }
        if (bg) {
            const __fp16 *v = bg.contents;
            NSUInteger cnt = bg.length / 8, full = 0; double ns = 0.0, ls = 0.0;
            for (NSUInteger j = 0; j < cnt; j++) {
                float a = (float)v[4 * j + 3];
                ns += a; full += a >= GI_HIST;
                ls += 0.2126 * (float)v[4 * j] + 0.7152 * (float)v[4 * j + 1] + 0.0722 * (float)v[4 * j + 2];
            }
            rt_log("[d3d9] frame %u with the passes: global illumination history of %.1f frames on average (%.1f %% of the pixels "
                   "at %.0f), mean light %.4f", n, cnt ? ns / (double)cnt : 0.0, cnt ? 100.0 * (double)full / (double)cnt : 0.0, GI_HIST,
                   cnt ? ls / (double)cnt : 0.0);
        }
        id<MTLBuffer> bb[2] = {b0, b1};
        static const char *name[2] = {"ambient occlusion visibility", "contact shadow"};
        for (int i = 0; i < 2; i++) {
            if (!bb[i]) continue;
            NSUInteger cnt = bb[i].length / (i == 0 ? 2u : 1u);
            double sum = 0.0; NSUInteger d10 = 0, d30 = 0;
            const uint8_t *p = bb[i].contents;
            for (NSUInteger j = 0; j < cnt; j++) {
                float v = i == 0 ? (float)((const __fp16 *)(const void *)p)[j] : (float)p[j] / 255.0f;
                sum += v; d10 += v < 0.9f; d30 += v < 0.7f;
            }
            rt_log("[d3d9] frame %u with the passes: %s mean %.3f, %.1f %% of the pixels below 0.9, %.1f %% below 0.7",
                   n, name[i], cnt ? sum / (double)cnt : 1.0, cnt ? 100.0 * (double)d10 / (double)cnt : 0.0,
                   cnt ? 100.0 * (double)d30 / (double)cnt : 0.0);
        }
    }];
}

static M4Compute *compute_encoder(M4Cmd *cb, MTLDispatchType type) {
    M4Compute *ce = [cb computeCommandEncoderWithDispatchType:type];
    if (!ce) rt_fatal("[d3d9] Metal did not create an enhancement compute encoder");
    return ce;
}

int d3d9_enh_scene(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> depth,
                   const EnhScene *s, int ao, int contact, int gi, int ssr) {
    if (ao < 0) ao = 0;
    // ao 4: ray traced, with the radius and the power of quality 3
    int rtao = ao == 4;
    if (ao > 3) ao = 3;
    if (rtao && !s->tlas) {
        if (!E.logged_rtao_none) rt_log("[d3d9] ray-traced ambient occlusion: a frame has no scene geometry for ray tracing (no static mesh "
                                        "in the scene depth buffer, or the GPU has no ray tracing); such frames have no ambient occlusion");
        E.logged_rtao_none = 1;
        ao = rtao = 0;
    }
    if (gi < 0) gi = 0;
    // gi 4: ray traced, with the history, the second bounce and the intensity of quality 3
    int rtgi = gi == 4;
    if (gi > 3) gi = 3;
    if (rtgi && !s->tlas) {
        if (!E.logged_rtgi_none) rt_log("[d3d9] ray-traced global illumination: a frame has no scene geometry for ray tracing (no static "
                                        "mesh in the scene depth buffer); such frames have no global illumination");
        E.logged_rtgi_none = 1;
        gi = rtgi = 0;
    }
    if (ssr < 0) ssr = 0;
    // ssr 4: the screen-space reflections of quality 3, then ray-traced reflections where they have no full reflection
    int rtr = ssr == 4;
    if (ssr > 3) ssr = 3;
    if (rtr && !s->tlas) {
        if (!E.logged_rtr_none) rt_log("[d3d9] ray-traced reflections: a frame has no scene geometry for ray tracing (no static mesh "
                                       "in the scene depth buffer, or the GPU has no ray tracing); such frames have only screen-space reflections");
        E.logged_rtr_none = 1;
        rtr = 0;
    }
    // the material reflection of this frame (EnhScene rfl_z), at the size of depth. With s->rfl, a frame without it has
    // no reflections (no surface of the frame has a material cube map).
    int mat = ssr && s->rfl_z && s->rfl_w && s->rfl_g && s->rfl_z.width == depth.width && s->rfl_z.height == depth.height;
    if (ssr && s->rfl && !mat) {
        if (!E.logged_rfl_none) rt_log("[d3d9] material reflections: a frame has no draw with a material cube map in the scene "
                                       "target; such frames have no reflections");
        E.logged_rfl_none = 1;
        ssr = rtr = 0;
    }
    int rtc = rtr || rtgi;   // the radiance cache: ray-traced reflections and ray-traced global illumination read it
    if (contact && !s->have_light) {
        if (!E.logged_nolight) rt_log("[d3d9] contact shadows: the frame has no directional light pass of the game (this frame or the previous one); "
                                      "such frames have no contact shadows");
        E.logged_nolight = 1;
        contact = 0;
    }
    if (!ao && !contact && !gi && !ssr) return 0;
    NSUInteger w = depth.width, h = depth.height;
    if (color.sampleCount > 1 || depth.sampleCount > 1 || color.width != w || color.height != h || w < 16 || h < 16) {
        if (!E.logged_ms) rt_log("[d3d9] ambient occlusion / contact shadows: the scene is multisampled or its depth buffer (%lux%lu) "
                                 "differs from the back buffer (%lux%lu); the frame has no ambient occlusion or contact shadows",
                                 (unsigned long)w, (unsigned long)h, (unsigned long)color.width, (unsigned long)color.height);
        E.logged_ms = 1;
        return 0;
    }
    const float *P = s->proj;
    // perspective, centered: w = z * P23 with P33 = 0, P20 = P21 = 0
    if (fabsf(P[15]) > 1e-6f || fabsf(P[11]) < 1e-6f || fabsf(P[8]) > 1e-4f || fabsf(P[9]) > 1e-4f || fabsf(P[0]) < 1e-6f || fabsf(P[5]) < 1e-6f) {
        if (!E.logged_cam) rt_log("[d3d9] ambient occlusion / contact shadows: the projection is not a centered perspective "
                                  "projection (P20 %g, P21 %g, P23 %g, P33 %g); such frames have no ambient occlusion or contact shadows",
                                  P[8], P[9], P[11], P[15]);
        E.logged_cam = 1;
        return 0;
    }
    float da = P[10] / P[11], db = P[14];
    @autoreleasepool {
        setup(dev);
        // k.ao 1: ray-traced ambient occlusion (with the denoise of the composite); 2: CORTAO
        CC k = {1.2f, (uint32_t)(rtao ? 1 : ao ? 2 : 0), (uint32_t)(contact != 0), CONTACT_STRENGTH, (uint32_t)(gi != 0), (uint32_t)(ssr != 0), (uint32_t)mat, 0};
        AOC c; memset(&c, 0, sizeof c);
        M4Compute *ce;
        if (contact) {
            // a serial encoder: the dispatches write parts of one texture, in order
            tex_of(&E.shadow, w, h, MTLPixelFormatR8Unorm, 1);
            // the light through the camera: clip = light * view * proj (row vectors)
            float vp[16], lp[4];
            for (int r = 0; r < 4; r++) for (int cc = 0; cc < 4; cc++) {
                float a = 0; for (int j = 0; j < 4; j++) a += s->view[r * 4 + j] * P[j * 4 + cc];
                vp[r * 4 + cc] = a;
            }
            for (int cc = 0; cc < 4; cc++) { float a = 0; for (int j = 0; j < 4; j++) a += s->light[j] * vp[j * 4 + cc]; lp[cc] = a; }
            SSSP p; memset(&p, 0, sizeof p);
            SssDispatch list[SSS_MAX_DISPATCH];
            int n = dispatch_list(lp, (int)w, (int)h, p.light, list);
            p.far_z = 1.0f; p.near_z = 0.0f; p.thickness = 0.005f; p.bilinear = 0.02f; p.contrast = 4.0f;
            p.da = da; p.db = db; p.fade_start = 40.0f * UNIT_SCALE; p.fade_end = 80.0f * UNIT_SCALE;
            if (!E.logged_sss) { rt_log("[d3d9] Bend contact shadows %lux%lu: light (%.1f %.1f %.1f %.1f), %d dispatches in the first frame",
                                        (unsigned long)w, (unsigned long)h, s->light[0], s->light[1], s->light[2], s->light[3], n); E.logged_sss = 1; }
            ce = compute_encoder(cb, MTLDispatchTypeSerial);
            [ce setComputePipelineState:E.sss];
            [ce setTexture:depth atIndex:0];
            [ce setTexture:E.shadow atIndex:1];
            for (int j = 0; j < n; j++) {
                p.offset[0] = list[j].offset[0]; p.offset[1] = list[j].offset[1];
                [ce setBytes:&p length:sizeof p atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake((NSUInteger)list[j].count[0], (NSUInteger)list[j].count[1], (NSUInteger)list[j].count[2])
                   threadsPerThreadgroup:MTLSizeMake(SSS_WAVE, 1, 1)];
            }
            [ce endEncoding];
        }
        if (ao || gi || ssr) {
            // the depth mips in view distance (ambient occlusion, global illumination, reflections)
            if (!E.depths || E.depths.width != w || E.depths.height != h) {
                tex_of(&E.depths, w, h, MTLPixelFormatR32Float, AO_MIPS);
                for (NSUInteger i = 0; i < AO_MIPS; i++) {
                    E.mip[i] = [E.depths newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D
                                                                levels:NSMakeRange(i, 1) slices:NSMakeRange(0, 1)];
                    if (!E.mip[i]) rt_fatal("[d3d9] Metal did not create an ambient occlusion depth mip view");
                }
            }
            NSUInteger hw = E.mip[1].width, hh = E.mip[1].height;   // the half size (depth mip 1)
            if (gi || ssr) {
                // the half-size scene with mips (global illumination, reflections)
                if (!E.gi_col || E.gi_col.width != hw || E.gi_col.height != hh) {
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                                  width:hw height:hh mipmapped:YES];
                    td.storageMode = MTLStorageModePrivate;
                    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
                    E.gi_col = [E.dev newTextureWithDescriptor:td];
                    if (!E.gi_col) rt_fatal("[d3d9] out of GPU memory for the global illumination scene copy (%lux%lu)",
                                            (unsigned long)hw, (unsigned long)hh);
                }
            }
            if (gi) {
                tex_of(&E.gi0, hw, hh, MTLPixelFormatRGBA16Float, 1);
                tex_of(&E.gi1, hw, hh, MTLPixelFormatRGBA16Float, 1);
                tex_of(&E.gi_pre, hw, hh, MTLPixelFormatRGBA16Float, 1);
                tex_of(&E.gi_rep, hw, hh, MTLPixelFormatRGBA16Float, 1);
                // new history textures have no history
                id<MTLTexture> old[4] = {E.gi_hist[0], E.gi_hist[1], E.gi_hz[0], E.gi_hz[1]};
                for (int i = 0; i < 2; i++) {
                    tex_of(&E.gi_hist[i], hw, hh, MTLPixelFormatRGBA16Float, 1);
                    tex_of(&E.gi_hz[i], hw, hh, MTLPixelFormatR32Float, 1);
                }
                if (old[0] != E.gi_hist[0] || old[1] != E.gi_hist[1] || old[2] != E.gi_hz[0] || old[3] != E.gi_hz[1]) E.gi_hist_frame = 0;
                if (rtgi) {
                    rtao_setup();
                    rtr_cache_setup(cb);
                    // the ambient occlusion output of rtgi_trace (bound also without ray-traced ambient occlusion)
                    tex_of(&E.rtao_raw, hw, hh, MTLPixelFormatR16Float, 1);
                    if (!E.logged_rtgi) {
                        rt_log("[d3d9] ray-traced global illumination %lux%lu: %d rays per pixel up to %.0f m, the radiance cache of the "
                               "reflections for hits that the screen does not show, history of up to %.0f frames, a second bounce "
                               "from the previous frame (x %.2f)", (unsigned long)hw, (unsigned long)hh, RTGI_RAYS, RTGI_MAXD, GI_HIST, GI_BOUNCE);
                        E.logged_rtgi = 1;
                    }
                } else if (!E.logged_gi) {
                    rt_log("[d3d9] screen-space global illumination %lux%lu: %u directions x 2 sides x %u samples, radius %.1f m, "
                           "visibility bitmask with a thickness of %.2f m, history of up to %.0f frames, a second bounce from the previous frame (x %.2f)",
                           (unsigned long)hw, (unsigned long)hh, gi_slices[gi], gi_steps[gi], gi_radius[gi], GI_THICK, GI_HIST, GI_BOUNCE);
                    E.logged_gi = 1;
                }
            }
            if (ssr) {
                tex_of(&E.ssr0, hw, hh, MTLPixelFormatRGBA16Float, 1);
                tex_of(&E.ssr1, hw, hh, MTLPixelFormatRGBA16Float, 1);
                // new history textures have no history
                id<MTLTexture> old[4] = {E.ssr_hist[0], E.ssr_hist[1], E.ssr_hz[0], E.ssr_hz[1]};
                for (int i = 0; i < 2; i++) {
                    tex_of(&E.ssr_hist[i], hw, hh, MTLPixelFormatRGBA16Float, 1);
                    tex_of(&E.ssr_hz[i], hw, hh, MTLPixelFormatR32Float, 1);
                }
                if (old[0] != E.ssr_hist[0] || old[1] != E.ssr_hist[1] || old[2] != E.ssr_hz[0] || old[3] != E.ssr_hz[1]) E.ssr_hist_frame = 0;
                if (rtr) {
                    rtao_setup();
                    rtr_cache_setup(cb);
                    tex_of(&E.ssr_rt, hw, hh, MTLPixelFormatRGBA16Float, 1);
                    if (!E.logged_rtr) {
                        rt_log("[d3d9] ray-traced reflections %lux%lu: rays up to %.0f m where the screen-space reflections are not full, "
                               "a radiance cache of %u entries for hits that the screen does not show", (unsigned long)hw,
                               (unsigned long)hh, RTR_MAXD, RTR_N);
                        E.logged_rtr = 1;
                    }
                }
                if (!E.logged_ssr) {
                    rt_log("[d3d9] screen-space reflections %lux%lu: %u steps and %u bisection steps, ray length %.0f m, "
                           "history of about %.0f frames", (unsigned long)hw, (unsigned long)hh, ssr_steps[ssr], ssr_refine[ssr],
                           ssr_dist[ssr], SSR_HIST);
                    E.logged_ssr = 1;
                }
            }
            if (ao) {
                tex_of(&E.ao1, w, h, MTLPixelFormatR16Float, 1);
                if (rtao) {
                    tex_of(&E.edges, w, h, MTLPixelFormatRGBA8Unorm, 1);
                    rtao_setup();
                    tex_of(&E.rtao_raw, hw, hh, MTLPixelFormatR16Float, 1);
                    tex_of(&E.rtao_pre, hw, hh, MTLPixelFormatR16Float, 1);
                    tex_of(&E.rtao_post, hw, hh, MTLPixelFormatR16Float, 1);
                    // new history textures have no history
                    id<MTLTexture> old[4] = {E.rtao_hist[0], E.rtao_hist[1], E.rtao_hz[0], E.rtao_hz[1]};
                    for (int i = 0; i < 2; i++) {
                        tex_of(&E.rtao_hist[i], hw, hh, MTLPixelFormatRG16Float, 1);
                        tex_of(&E.rtao_hz[i], hw, hh, MTLPixelFormatR32Float, 1);
                    }
                    if (old[0] != E.rtao_hist[0] || old[1] != E.rtao_hist[1] || old[2] != E.rtao_hz[0] || old[3] != E.rtao_hz[1]) E.rtao_hist_frame = 0;
                    if (!E.logged_rtao) {
                        rt_log("[d3d9] ray-traced ambient occlusion %lux%lu: %d rays per pixel%s, radius %.2f m, history of up to %.0f frames",
                               (unsigned long)hw, (unsigned long)hh, rtgi ? RTGI_RAYS : RTAO_RAYS,
                               rtgi ? " (the rays of ray-traced global illumination)" : "", ao_radius[3] * 1.457f, RTAO_HIST);
                        E.logged_rtao = 1;
                    }
                } else {
                    // CORTAO: the packed data with its mips down to 1 x 1 or CT_MIPS levels
                    NSUInteger mips = 1;
                    while (mips < CT_MIPS && ((w > h ? w : h) >> mips) >= 1) mips++;
                    id<MTLTexture> old = E.ct_pk;
                    tex_of(&E.ct_pk, w, h, MTLPixelFormatR32Uint, mips);
                    if (old != E.ct_pk || !E.ct_pkv[0]) {
                        for (NSUInteger i = 0; i < CT_MIPS; i++) {
                            NSUInteger l = i < mips ? i : mips - 1;
                            E.ct_pkv[i] = [E.ct_pk newTextureViewWithPixelFormat:MTLPixelFormatR32Uint textureType:MTLTextureType2D
                                                                        levels:NSMakeRange(l, 1) slices:NSMakeRange(0, 1)];
                            if (!E.ct_pkv[i]) rt_fatal("[d3d9] Metal did not create a CORTAO packed data mip view");
                        }
                    }
                    tex_of(&E.ct_n, w, h, MTLPixelFormatRGBA16Float, 1);
                    tex_of(&E.ct_raw, w, h, MTLPixelFormatR16Float, 1);
                    if (!E.logged_ao) {
                        rt_log("[d3d9] CORTAO ambient occlusion %lux%lu: %u samples, %u rays, radius %.2f m, %lu packed data mips, "
                               "per-frame noise %s", (unsigned long)w, (unsigned long)h, ct_samples[ao], CT_RAYS_N,
                               ao_radius[3] * 1.457f, (unsigned long)mips, s->taa ? "on (temporal anti-aliasing)" : "off");
                        E.logged_ao = 1;
                    }
                }
            }
            c.sx = (float)w; c.sy = (float)h; c.px = 1.0f / (float)w; c.py = 1.0f / (float)h;
            c.mulx = 2.0f / P[0]; c.muly = -2.0f / P[5]; c.addx = -1.0f / P[0]; c.addy = 1.0f / P[5];
            c.mpx = c.mulx * c.px; c.mpy = c.muly * c.py;
            c.da = da; c.db = db;
            // the radius of the depth mip filter: the ambient occlusion radius, else the global illumination
            // radius, else the medium ambient occlusion radius (reflections read only the full-size level)
            c.radius = (ao ? ao_radius[ao] : gi ? gi_radius[gi] : ao_radius[2]) * UNIT_SCALE * 1.457f;
            c.falloff = 0.615f; c.power = ao_power[ao]; c.mipoff = 3.30f; c.beta = 1.2f;
            // concurrent encoders: the passes of one stage run at the same time; a barrier is between the stages
            // (1: the depth mips and the half-size scene; 2: the effects; 3: their blurs and the denoise)
            // CORTAO (CORTAOParameters.h for this camera: flip Y, perspective). The seed changes in each frame when
            // temporal anti-aliasing accumulates the frames; else it is constant (no flicker).
            int cortao = ao && !rtao;
            CTC ct; memset(&ct, 0, sizeof ct);
            if (cortao) {
                ct.unproj[0] = c.mulx; ct.unproj[1] = c.muly; ct.unproj[2] = c.addx; ct.unproj[3] = c.addy;
                ct.proj[0] = 0.5f * P[0]; ct.proj[1] = -0.5f * P[5]; ct.proj[2] = -0.5f; ct.proj[3] = -0.5f;
                ct.radius = ao_radius[3] * UNIT_SCALE * 1.457f;
                ct.nbias = (1.0f / fabsf(P[0])) / (float)w * sqrtf(2.0f);
                float mac = (1.0f / fabsf(P[5])) * 0.2f * 2.0f;
                ct.maxc = mac / sqrtf(mac * mac + 1.0f);
                ct.mipb = log2f(fabsf(P[5]) * (float)h * 0.5f) - 4.0f;
                ct.islope = 1.0f / 4.0f; ct.bft = 0.5f; ct.bfb = 0.0f; ct.dsens = 512.0f; ct.nsens = 128.0f;
                ct.cpow = ao_power[ao] - 1.0f;
                uint32_t x = s->taa ? s->frame * 0x9E3779B9u : 0x2545F491u;   // the lowbias32 hash of the frame
                x ^= x >> 16; x *= 0x7FEB352Du; x ^= x >> 15; x *= 0x846CA68Bu; x ^= x >> 16;
                ct.seed = x;
                ct.mips = (uint32_t)E.ct_pk.mipmapLevelCount;
            }
            ce = compute_encoder(cb, MTLDispatchTypeConcurrent);
            [ce setBytes:&c length:sizeof c atIndex:0];
            [ce setTexture:depth atIndex:0];
            if (gi || ssr || rtao) {   // the depth mips are not used by CORTAO
                for (NSUInteger i = 0; i < AO_MIPS; i++) [ce setTexture:E.mip[i] atIndex:1 + i];
                [ce setComputePipelineState:E.prefilter];
                [ce dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (cortao) {
                [ce setComputePipelineState:E.ct_pre];
                [ce setBytes:&ct length:sizeof ct atIndex:1];
                [ce setTexture:E.ct_n atIndex:1];
                __unsafe_unretained id<MTLTexture> pv[CT_MIPS];
                for (NSUInteger i = 0; i < CT_MIPS; i++) pv[i] = E.ct_pkv[i];
                [ce setTextures:pv withRange:NSMakeRange(2, CT_MIPS)];
                [ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            // the motion of the moving objects of the previous frame (d3d9_enh_obj_motion), at the history size: the
            // histories of global illumination, reflections and ray-traced ambient occlusion use it
            int om_ok = E.om && E.om_frame && E.om_frame + 1 == s->frame && E.om.width == hw && E.om.height == hh;
            // global illumination: the history of the previous frame is used when the previous frame wrote it and has
            // a camera (s->prev)
            int gi_valid = gi && s->have_prev && E.gi_hist_frame && E.gi_hist_frame + 1 == s->frame;
            int gp = E.gi_cur ^ 1;   // the history of the previous frame
            if (gi) {
                // the scene at half size with the second bounce, and the history at the pixels of this frame (after the
                // depth mips: it reads depth mip 1)
                GIT t; memset(&t, 0, sizeof t);
                if (gi_valid) for (int cc = 0; cc < 4; cc++) for (int r = 0; r < 4; r++) t.col[cc * 4 + r] = s->prev[r * 4 + cc];
                t.da = da; t.db = db; t.bounce = GI_BOUNCE; t.valid = (uint32_t)gi_valid; t.om = (uint32_t)(gi_valid && om_ok);
                [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
                [ce setComputePipelineState:E.gi_down_bounce];
                [ce setBytes:&t length:sizeof t atIndex:0];
                [ce setTexture:color atIndex:0];
                [ce setTexture:E.gi_col atIndex:1];
                [ce setTexture:E.depths atIndex:2];
                [ce setTexture:E.gi_hist[gp] atIndex:3];
                [ce setTexture:E.gi_hz[gp] atIndex:4];
                [ce setTexture:E.gi_rep atIndex:5];
                [ce setTexture:om_ok ? E.om : E.depths atIndex:6];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            } else if (ssr) {
                // the scene at half size (it does not need the depth mips)
                [ce setComputePipelineState:E.gi_down];
                [ce setTexture:color atIndex:0];
                [ce setTexture:E.gi_col atIndex:1];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (mat) {
                // the pixels of the material reflection at half size (before the end of this encoder: ssr_main and
                // rtr_trace read it)
                tex_of(&E.rfl_m, hw, hh, MTLPixelFormatR8Unorm, 1);
                [ce setComputePipelineState:E.rfl_mask];
                [ce setTexture:depth atIndex:0];
                [ce setTexture:s->rfl_z atIndex:1];
                [ce setTexture:E.rfl_m atIndex:2];
                [ce setTexture:s->rfl_w atIndex:3];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                if (!E.logged_rfl) {
                    rt_log("[d3d9] material reflections: the reflections are only on the pixels of materials with a cube map, "
                           "sharp, and replace the game's cube map reflection there (its reflectance from the material)");
                    E.logged_rfl = 1;
                }
            }
            if (gi || ssr) {
                // the mips of the half-size scene (a blit)
                [ce endEncoding];
                M4Compute *be = [cb blitCommandEncoder];
                if (!be) rt_fatal("[d3d9] Metal did not create the global illumination mip encoder");
                [be generateMipmapsForTexture:E.gi_col];
                [be endEncoding];
                ce = compute_encoder(cb, MTLDispatchTypeConcurrent);
            } else [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
            // the constants of the radiance cache and of the rays of ray-traced reflections and global illumination
            RTR rk; memset(&rk, 0, sizeof rk);
            if (rtc) {
                float vp[16];
                for (int r = 0; r < 4; r++) for (int cc = 0; cc < 4; cc++) {
                    float a = 0; for (int j = 0; j < 4; j++) a += s->view[r * 4 + j] * P[j * 4 + cc];
                    vp[r * 4 + cc] = a;
                }
                memcpy(rk.ivp, s->ivp, sizeof rk.ivp); memcpy(rk.vp, vp, sizeof rk.vp); memcpy(rk.cam, s->cam, sizeof rk.cam);
                float fl = sqrtf(s->view[2] * s->view[2] + s->view[6] * s->view[6] + s->view[10] * s->view[10]);
                if (!(fl > 0.0f)) fl = 1.0f;
                rk.fwd[0] = s->view[2] / fl; rk.fwd[1] = s->view[6] / fl; rk.fwd[2] = s->view[10] / fl;
                rk.maxd = RTR_MAXD * UNIT_SCALE; rk.rough = SSR_ROUGH; rk.cell = RTR_CELL * UNIT_SCALE; rk.dnear = RTR_DNEAR * UNIT_SCALE;
                rk.nidx = s->frame % 64u; rk.frame = s->frame; rk.mask = RTR_N - 1u; rk.mat = (uint32_t)mat;
            }
            if (rtgi) {
                // ray-traced global illumination: the rays (they read the cache before rtr_insert of this frame)
                RTG rg = {RTGI_MAXD * UNIT_SCALE, gi_intensity[gi], rtao ? c.radius : 0.0f, c.falloff};
                [ce setComputePipelineState:E.rtgi_trace];
                [ce setBytes:&rk length:sizeof rk atIndex:0];
                [ce setAccelerationStructure:s->tlas atBufferIndex:1];
                for (id<MTLAccelerationStructure> a in s->blas) [ce useResource:a usage:MTLResourceUsageRead];
                [ce setBuffer:E.rtr_keys offset:0 atIndex:2];
                [ce setBuffer:E.rtr_val offset:0 atIndex:3];
                [ce setBytes:&rg length:sizeof rg atIndex:4];
                [ce setTexture:depth atIndex:0];
                [ce setTexture:E.gi_col atIndex:1];
                [ce setTexture:E.gi0 atIndex:2];
                // ray-traced ambient occlusion from the same rays (else an unused texture of the format)
                [ce setTexture:E.rtao_raw atIndex:4];
                [ce setTexture:E.hilbert atIndex:3];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            } else if (gi) {
                GIC g = {c.mulx, c.muly, c.addx, c.addy, gi_radius[gi] * UNIT_SCALE, gi_intensity[gi], GI_MAX_PX, GI_THICK * UNIT_SCALE,
                         gi_slices[gi], gi_steps[gi], s->frame % 64u, 0};
                [ce setComputePipelineState:E.gi_main[gi]];
                [ce setBytes:&g length:sizeof g atIndex:0];
                [ce setTexture:E.depths atIndex:0];
                [ce setTexture:E.gi_col atIndex:1];
                [ce setTexture:E.gi0 atIndex:2];
                [ce setTexture:E.hilbert atIndex:3];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (ssr) {
                SRC g = {c.mulx, c.muly, c.addx, c.addy, ssr_dist[ssr] * UNIT_SCALE, SSR_THICK, SSR_EDGE, mat ? 0.0f : SSR_ROUGH,
                         ssr_steps[ssr], ssr_refine[ssr], s->frame % 64u, (uint32_t)mat};
                [ce setComputePipelineState:E.ssr_main[ssr]];
                [ce setBytes:&g length:sizeof g atIndex:0];
                [ce setTexture:E.depths atIndex:0];
                [ce setTexture:E.gi_col atIndex:1];
                [ce setTexture:E.ssr0 atIndex:2];
                [ce setTexture:E.hilbert atIndex:3];
                [ce setTexture:mat ? E.rfl_m : E.gi_col atIndex:4];   // read only with the material reflection
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (rtao && !rtgi) {
                // the rays against the scene geometry of the frame (half size); with ray-traced global illumination its
                // rays give the occlusion (rtgi_trace)
                RTA t; memset(&t, 0, sizeof t);
                memcpy(t.ivp, s->ivp, sizeof t.ivp); memcpy(t.cam, s->cam, sizeof t.cam);
                t.radius = c.radius; t.falloff = c.falloff; t.nidx = s->frame % 64u;
                [ce setComputePipelineState:E.rtao_trace];
                [ce setBytes:&t length:sizeof t atIndex:0];
                [ce setAccelerationStructure:s->tlas atBufferIndex:1];
                for (id<MTLAccelerationStructure> a in s->blas) [ce useResource:a usage:MTLResourceUsageRead];
                [ce setTexture:depth atIndex:0];
                [ce setTexture:E.rtao_raw atIndex:1];
                [ce setTexture:E.hilbert atIndex:2];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            } else if (cortao) {
                // CORTAO main pass: groups of 16 x 16 pixels in the order of ct_deint
                [ce setComputePipelineState:E.ct_main[ao]];
                [ce setBytes:&ct length:sizeof ct atIndex:0];
                [ce setTexture:E.ct_pk atIndex:0];
                [ce setTexture:E.ct_n atIndex:1];
                [ce setTexture:E.ct_raw atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            }
            // after rtgi_trace: rtr_insert below changes the cache that it reads
            [ce memoryBarrierWithScope:rtgi ? MTLBarrierScopeTextures | MTLBarrierScopeBuffers : MTLBarrierScopeTextures];
            // the depth-aware blur of the results of this frame before the accumulation: global illumination and
            // ray-traced ambient occlusion have few samples in a pixel, and the range of the history (variance clipping)
            // comes from these results, so that a change of the light or of the occlusion replaces the history (no trail)
            if (gi) {
                GBK fk = {GI_BLUR_FK, 1.0f, 4u, (uint32_t)rtgi};   // ray-traced: 2 rays per pixel, single-pixel outliers
                [ce setComputePipelineState:E.gi_blur];
                [ce setBytes:&fk length:sizeof fk atIndex:0];
                [ce setTexture:E.gi0 atIndex:0];
                [ce setTexture:E.depths atIndex:1];
                [ce setTexture:E.gi_pre atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (rtao) {
                GBK fk = {RTAO_BLUR_FK, 1.0f, 4u, 0u};
                [ce setComputePipelineState:E.gi_blur];
                [ce setBytes:&fk length:sizeof fk atIndex:0];
                [ce setTexture:E.rtao_raw atIndex:0];
                [ce setTexture:E.depths atIndex:1];
                [ce setTexture:E.rtao_pre atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (rtc) {
                // ray-traced reflections: the rays (after ssr_main); then the colors of this frame into the cache (after
                // the rays of the reflections and of global illumination: they read the cache)
                if (rtr) {
                    [ce setComputePipelineState:E.rtr_trace];
                    [ce setBytes:&rk length:sizeof rk atIndex:0];
                    [ce setAccelerationStructure:s->tlas atBufferIndex:1];
                    for (id<MTLAccelerationStructure> a in s->blas) [ce useResource:a usage:MTLResourceUsageRead];
                    [ce setBuffer:E.rtr_keys offset:0 atIndex:2];
                    [ce setBuffer:E.rtr_val offset:0 atIndex:3];
                    [ce setTexture:depth atIndex:0];
                    [ce setTexture:E.gi_col atIndex:1];
                    [ce setTexture:E.ssr0 atIndex:2];
                    [ce setTexture:E.ssr_rt atIndex:3];
                    [ce setTexture:mat ? E.rfl_m : E.gi_col atIndex:4];   // read only with the material reflection
                    [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    [ce memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
                }
                [ce setComputePipelineState:E.rtr_insert];
                [ce setBytes:&rk length:sizeof rk atIndex:0];
                [ce setBuffer:E.rtr_keys offset:0 atIndex:1];
                [ce setBuffer:E.rtr_acc offset:0 atIndex:2];
                [ce setBuffer:E.rtr_list offset:0 atIndex:3];
                [ce setTexture:depth atIndex:0];
                [ce setTexture:E.gi_col atIndex:1];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            // after the blurs before the accumulation
            if (gi || rtao) [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
            if (gi) {
                // the temporal accumulation into the history of this frame
                GIA a = {GI_HIST, GI_CLIP, 0.0f, 0.0f};
                [ce setComputePipelineState:E.gi_accum];
                [ce setBytes:&a length:sizeof a atIndex:0];
                [ce setTexture:E.gi_pre atIndex:0];
                [ce setTexture:E.gi_rep atIndex:1];
                [ce setTexture:E.depths atIndex:2];
                [ce setTexture:E.gi_hist[E.gi_cur] atIndex:3];
                [ce setTexture:E.gi_hz[E.gi_cur] atIndex:4];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (ssr) {
                // the temporal accumulation of the reflections into the history of this frame
                int ssr_valid = s->have_prev && E.ssr_hist_frame && E.ssr_hist_frame + 1 == s->frame;
                SRT t; memset(&t, 0, sizeof t);
                if (ssr_valid) for (int cc = 0; cc < 4; cc++) for (int r = 0; r < 4; r++) t.col[cc * 4 + r] = s->prev[r * 4 + cc];
                t.da = da; t.db = db; t.hmax = SSR_HIST; t.clip = SSR_CLIP; t.valid = (uint32_t)ssr_valid; t.om = (uint32_t)(ssr_valid && om_ok);
                t.motion = SSR_MOTION;
                [ce setComputePipelineState:E.ssr_accum];
                [ce setBytes:&t length:sizeof t atIndex:0];
                [ce setTexture:rtr ? E.ssr_rt : E.ssr0 atIndex:0];
                [ce setTexture:E.ssr_hist[E.ssr_cur ^ 1] atIndex:1];
                [ce setTexture:E.ssr_hz[E.ssr_cur ^ 1] atIndex:2];
                [ce setTexture:E.depths atIndex:3];
                [ce setTexture:E.ssr_hist[E.ssr_cur] atIndex:4];
                [ce setTexture:E.ssr_hz[E.ssr_cur] atIndex:5];
                [ce setTexture:om_ok ? E.om : E.depths atIndex:6];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (rtao) {
                // the temporal accumulation into the history of this frame
                int valid = s->have_prev && E.rtao_hist_frame && E.rtao_hist_frame + 1 == s->frame;
                SRT t; memset(&t, 0, sizeof t);
                if (valid) for (int cc = 0; cc < 4; cc++) for (int r = 0; r < 4; r++) t.col[cc * 4 + r] = s->prev[r * 4 + cc];
                t.da = da; t.db = db; t.hmax = RTAO_HIST; t.clip = RTAO_CLIP; t.valid = (uint32_t)valid; t.om = (uint32_t)(valid && om_ok);
                [ce setComputePipelineState:E.rtao_accum];
                [ce setBytes:&t length:sizeof t atIndex:0];
                [ce setTexture:E.rtao_pre atIndex:0];
                [ce setTexture:E.rtao_hist[E.rtao_cur ^ 1] atIndex:1];
                [ce setTexture:E.rtao_hz[E.rtao_cur ^ 1] atIndex:2];
                [ce setTexture:E.depths atIndex:3];
                [ce setTexture:E.rtao_hist[E.rtao_cur] atIndex:4];
                [ce setTexture:E.rtao_hz[E.rtao_cur] atIndex:5];
                [ce setTexture:om_ok ? E.om : E.depths atIndex:6];
                [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            } else if (cortao) {
                // CORTAO filter pass: one thread for each 2 x 2 pixels around the corners (2i + 1, 2j + 1)
                [ce setComputePipelineState:E.ct_filter];
                [ce setBytes:&ct length:sizeof ct atIndex:0];
                [ce setTexture:E.ct_pk atIndex:0];
                [ce setTexture:E.ct_raw atIndex:1];
                [ce setTexture:E.ao1 atIndex:2];
                [ce dispatchThreads:MTLSizeMake((w + 1) / 2, (h + 1) / 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            // the blurs of the histories of this frame (after the accumulation); the blur uses groups of exactly 8x8
            // threads (its threadgroup memory). Ray-traced ambient occlusion: its history to the full size.
            if (gi || ssr || rtao) [ce memoryBarrierWithScope:rtc ? MTLBarrierScopeTextures | MTLBarrierScopeBuffers : MTLBarrierScopeTextures];
            if (rtc) {
                // after rtr_insert: the dispatch arguments of rtr_resolve from the list of this frame, and the removal
                // of old entries in 1 / RTR_SLICES of the cache (only entries without color this frame, so it does not
                // touch the entries of rtr_resolve)
                [ce setComputePipelineState:E.rtr_args];
                [ce setBuffer:E.rtr_list offset:0 atIndex:0];
                [ce setBuffer:E.rtr_args_buf offset:0 atIndex:1];
                [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                [ce setComputePipelineState:E.rtr_evict];
                [ce setBytes:&rk length:sizeof rk atIndex:0];
                [ce setBuffer:E.rtr_keys offset:0 atIndex:1];
                [ce setBuffer:E.rtr_acc offset:0 atIndex:2];
                [ce setBuffer:E.rtr_val offset:0 atIndex:3];
                [ce setBuffer:E.rtr_age offset:0 atIndex:4];
                [ce dispatchThreads:MTLSizeMake(RTR_N / RTR_SLICES, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
                // the colors of this frame into the stored colors of the cache (only the entries of the list)
                [ce setComputePipelineState:E.rtr_resolve];
                [ce setBytes:&rk length:sizeof rk atIndex:0];
                [ce setBuffer:E.rtr_list offset:0 atIndex:1];
                [ce setBuffer:E.rtr_acc offset:0 atIndex:2];
                [ce setBuffer:E.rtr_val offset:0 atIndex:3];
                [ce setBuffer:E.rtr_age offset:0 atIndex:4];
                [ce setBuffer:E.rtr_args_buf offset:0 atIndex:5];
                [ce dispatchThreadgroupsWithIndirectBuffer:E.rtr_args_buf indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            }
            if (rtao) {
                // the blur of the history (stronger where the history is short: the number of frames in g), then the
                // full size from the blur; the history itself stays unblurred for the next frame
                GBK fk = {RTAO_BLUR_FK, RTAO_HIST, 1u, 0u};
                [ce setComputePipelineState:E.gi_blur];
                [ce setBytes:&fk length:sizeof fk atIndex:0];
                [ce setTexture:E.rtao_hist[E.rtao_cur] atIndex:0];
                [ce setTexture:E.depths atIndex:1];
                [ce setTexture:E.rtao_post atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [ce memoryBarrierWithScope:MTLBarrierScopeTextures];
                [ce setComputePipelineState:E.rtao_up];
                [ce setBytes:&c length:sizeof c atIndex:0];
                [ce setTexture:E.rtao_post atIndex:0];
                [ce setTexture:E.depths atIndex:1];
                [ce setTexture:E.ao1 atIndex:2];
                [ce setTexture:E.edges atIndex:3];
                [ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (ssr && !mat) {   // the material reflection is sharp: no blur
                GBK fk = {SSR_BLUR_FK, 1.0f, 4u, 0u};
                [ce setComputePipelineState:E.gi_blur];
                [ce setBytes:&fk length:sizeof fk atIndex:0];
                [ce setTexture:E.ssr_hist[E.ssr_cur] atIndex:0];
                [ce setTexture:E.depths atIndex:1];
                [ce setTexture:E.ssr1 atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            if (gi) {
                GBK fk = {GI_BLUR_FK, GI_HIST, 3u, 0u};   // the history: the number of frames in alpha
                [ce setComputePipelineState:E.gi_blur];
                [ce setBytes:&fk length:sizeof fk atIndex:0];
                [ce setTexture:E.gi_hist[E.gi_cur] atIndex:0];
                [ce setTexture:E.depths atIndex:1];
                [ce setTexture:E.gi1 atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((hw + 7) / 8, (hh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            [ce endEncoding];
            if (gi) { E.gi_hist_frame = s->frame; E.gi_cur ^= 1; }
            if (ssr) { E.ssr_hist_frame = s->frame; E.ssr_cur ^= 1; }
            if (rtao) { E.rtao_hist_frame = s->frame; E.rtao_cur ^= 1; }
        }
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        M4Render *re = [cb renderCommandEncoderWithDescriptor:rp];
        if (!re) rt_fatal("[d3d9] Metal did not create the enhancement composite encoder");
        [re setRenderPipelineState:apply_pso(color.pixelFormat)];
        // every texture argument is bound; the feature flags in k select the ones the shader reads
        // the reflections: the blurred history (E.ssr1); the material reflection: the history of this frame (no blur)
        id<MTLTexture> refl = !ssr ? nil : mat ? E.ssr_hist[E.ssr_cur ^ 1] : E.ssr1;
        id<MTLTexture> any = ao ? E.ao1 : contact ? E.shadow : gi ? E.gi1 : refl;
        id<MTLTexture> t0 = ao ? E.ao1 : any, t1 = rtao ? E.edges : any, t2 = contact ? E.shadow : any;
        id<MTLTexture> t3 = gi ? E.gi1 : any, t4 = (gi || ssr) ? E.depths : any, t5 = ssr ? refl : any;
        [re setFragmentTexture:t0 atIndex:0];
        [re setFragmentTexture:t1 atIndex:1];
        [re setFragmentTexture:t2 atIndex:2];
        [re setFragmentTexture:t3 atIndex:3];
        [re setFragmentTexture:t4 atIndex:4];
        [re setFragmentTexture:t5 atIndex:5];
        [re setFragmentTexture:mat ? s->rfl_z : any atIndex:6];
        [re setFragmentTexture:mat ? s->rfl_w : any atIndex:7];
        [re setFragmentTexture:mat ? s->rfl_g : any atIndex:8];
        [re setFragmentTexture:depth atIndex:9];
        [re setFragmentBytes:&k length:sizeof k atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        if (rt_verbose) stats(dev, cb, ao ? E.ao1 : nil, contact ? E.shadow : nil, refl, gi ? E.gi_hist[E.gi_cur ^ 1] : nil, depth, da, db);
    }
    return 1;
}

// ---- dual Kawase bloom ----
static id<MTLRenderPipelineState> bloom_pso(NSString *fs, MTLPixelFormat fmt, int add, int rgb_only) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [E.lib newFunctionWithName:@"bloom_vs"];
    pd.fragmentFunction = [E.lib newFunctionWithName:fs];
    if (!pd.vertexFunction || !pd.fragmentFunction) rt_fatal("[d3d9] bloom function %s is missing", fs.UTF8String);
    pd.colorAttachments[0].pixelFormat = fmt;
    if (rgb_only) pd.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    if (add) {
        pd.colorAttachments[0].blendingEnabled = YES;
        pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
        pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [E.dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!p) rt_fatal("[d3d9] bloom pipeline %s not created: %s", fs.UTF8String, err.localizedDescription.UTF8String);
    return p;
}
// one full-screen pass from src into dst; load: dst keeps its content (additive passes and the composite)
static void bloom_pass(M4Cmd *cb, id<MTLRenderPipelineState> pso, id<MTLTexture> src, id<MTLTexture> dst,
                       const BP *p, int load) {
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = load ? MTLLoadActionLoad : MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    M4Render *re = [cb renderCommandEncoderWithDescriptor:rp];
    if (!re) rt_fatal("[d3d9] Metal did not create a bloom encoder");
    re.label = @"Dual Kawase bloom";
    [re setRenderPipelineState:pso];
    [re setFragmentTexture:src atIndex:0];
    [re setFragmentBytes:p length:sizeof *p atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
}
int d3d9_enh_bloom(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, int level, int lin) {
    if (level <= 0) return 0;
    if (level > 3) level = 3;
    NSUInteger w = color.width, h = color.height;
    if (color.sampleCount > 1 || w < 128 || h < 128) {
        if (!E.logged_bloom_ms) rt_log("[d3d9] bloom: the scene (%lux%lu, %lu samples) is multisampled or smaller than 128x128; "
                                       "such frames have no bloom", (unsigned long)w, (unsigned long)h, (unsigned long)color.sampleCount);
        E.logged_bloom_ms = 1;
        return 0;
    }
    @autoreleasepool {
        setup(dev);
        if (!E.bloom_pre) {
            E.bloom_pre = bloom_pso(@"bloom_pre", MTLPixelFormatRGBA16Float, 0, 0);
            E.bloom_down = bloom_pso(@"bloom_down", MTLPixelFormatRGBA16Float, 0, 0);
            E.bloom_up = bloom_pso(@"bloom_up", MTLPixelFormatRGBA16Float, 1, 0);
        }
        if (!E.bloom_comp || E.bloom_comp_fmt != color.pixelFormat) {
            E.bloom_comp = bloom_pso(@"bloom_comp", color.pixelFormat, 0, 1);
            E.bloom_comp_fmt = color.pixelFormat;
        }
        for (int i = 0; i < BLOOM_LEVELS; i++) {
            NSUInteger lw = w >> (i + 1), lh = h >> (i + 1);
            if (lw < 1) lw = 1;
            if (lh < 1) lh = 1;
            id<MTLTexture> t = E.bloom_lv[i];
            if (t && t.width == lw && t.height == lh) continue;
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:lw height:lh mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            E.bloom_lv[i] = [E.dev newTextureWithDescriptor:td];
            if (!E.bloom_lv[i]) rt_fatal("[d3d9] out of GPU memory for a bloom texture (%lux%lu)", (unsigned long)lw, (unsigned long)lh);
        }
        if (!E.logged_bloom) {
            rt_log("[d3d9] dual Kawase bloom %lux%lu (%s scene): %d levels from %lux%lu, intensity %.2f", (unsigned long)w,
                   (unsigned long)h, lin ? "linear HDR" : "sRGB SDR", BLOOM_LEVELS, (unsigned long)E.bloom_lv[0].width,
                   (unsigned long)E.bloom_lv[0].height, bloom_intensity[level]);
            E.logged_bloom = 1;
        }
        BP p; memset(&p, 0, sizeof p);
        // the threshold is in linear units of the scene: SDR white (1.0) for an HDR scene; sRGB 0.88 for an SDR scene
        if (lin) { p.threshold = 1.0f; p.knee = 0.5f; p.lin = 1; }
        else { p.threshold = 0.75f; p.knee = 0.35f; }
        p.px[0] = 1.0f / (float)w; p.px[1] = 1.0f / (float)h;
        bloom_pass(cb, E.bloom_pre, color, E.bloom_lv[0], &p, 0);
        for (int i = 1; i < BLOOM_LEVELS; i++) {
            id<MTLTexture> out = E.bloom_lv[i];
            p.px[0] = 0.5f / (float)out.width; p.px[1] = 0.5f / (float)out.height;
            bloom_pass(cb, E.bloom_down, E.bloom_lv[i - 1], out, &p, 0);
        }
        // up: each level adds the up-sampled sum of the levels below it
        for (int i = BLOOM_LEVELS - 2; i >= 0; i--) {
            id<MTLTexture> out = E.bloom_lv[i];
            p.px[0] = 0.5f / (float)out.width; p.px[1] = 0.5f / (float)out.height;
            bloom_pass(cb, E.bloom_up, E.bloom_lv[i + 1], out, &p, 1);
        }
        p.px[0] = 0.5f / (float)w; p.px[1] = 0.5f / (float)h;
        p.scale = bloom_intensity[level] / (float)BLOOM_LEVELS;
        bloom_pass(cb, E.bloom_comp, E.bloom_lv[0], color, &p, 1);
    }
    return 1;
}

// ---- temporal anti-aliasing (MetalFX) ----
// The scene is drawn with a sub-pixel jitter (pos_fixup in d3d9_metal.m), in a sequence of offsets of the Halton (2, 3)
// sequence (8 phases at the native size, more with upscaling: taa_phases in d3d9_metal.m). taa_motion makes the motion vectors of the
// camera from the scene depth, taa_vel adds the motion of moving objects, and taa_reactive makes the reactive mask.
// MetalFX then accumulates the frames; the output replaces the scene color (native size) or goes into a texture of
// the output size (upscaling).
typedef struct { float col[16]; float w, h; uint32_t motion, pad; float hx, hy, pad2, pad3; } TP;
typedef struct { float sx, sy, pad0, pad1; } VP;
typedef struct { float sharp; uint32_t up; float ix, iy; } OP;
static float halton(uint32_t i, uint32_t b) {
    float r = 0.0f, f = 1.0f;
    while (i) { f /= (float)b; r += f * (float)(i % b); i /= b; }
    return r;
}
void d3d9_enh_taa_jitter(uint32_t frame, uint32_t phases, uint32_t render_w, uint32_t display_w, float *jx, float *jy) {
    // MTSR2.2: its own sequence (d3d9_mtsr_jitter)
    if (rt_enh && RT_ENH_TAA_OF(rt_enh->aa) == RT_ENH_TAA_MTSR) { d3d9_mtsr_jitter(frame, render_w, display_w, jx, jy); return; }
    if (!phases) rt_fatal("[d3d9] d3d9_enh_taa_jitter: 0 phases");
    uint32_t i = frame % phases + 1;
    *jx = halton(i, 2) - 0.5f;
    *jy = halton(i, 3) - 0.5f;
}
int d3d9_enh_taa_available(id<MTLDevice> dev) {
    if (rt_enh && rt_enh->aa >= RT_ENH_AA_MTSR) {   // MTSR (d3d9_mtsr.mm): Metal 4 compute passes, no MetalFX
        if (!E.mtsr_support) {
            E.mtsr_support = m4_compiler(dev) ? 1 : -1;
            if (E.mtsr_support < 0) rt_graphics_error(RT_NO_AA, "[d3d9] temporal anti-aliasing: no Metal 4 compiler for MTSR; the scene has no anti-aliasing");
        }
        E.taa_mask_ok = 1;   // the reactive mask of MTSR needs no MetalFX
        return E.mtsr_support > 0;
    }
    if (!E.taa_support) {
        E.taa_support = [MTLFXTemporalScalerDescriptor supportsMetal4FX:dev] && m4_compiler(dev) ? 1 : -1;
        if (E.taa_support < 0)
            rt_graphics_error(RT_NO_AA, "[d3d9] temporal anti-aliasing: the GPU does not support MetalFX temporal scaling; the scene has no anti-aliasing");
        if (@available(macOS 14.4, *)) E.taa_mask_ok = 1;
        else rt_log("[d3d9] temporal anti-aliasing: MetalFX takes a reactive mask only on macOS 14.4 or later; effects have no reactive mask");
    }
    return E.taa_support > 0;
}
static id<MTLRenderPipelineState> taa_pso2(NSString *fs, MTLPixelFormat color, MTLPixelFormat depth, MTLColorWriteMask mask) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [E.lib newFunctionWithName:@"enh_vs"];
    pd.fragmentFunction = [E.lib newFunctionWithName:fs];
    if (!pd.vertexFunction || !pd.fragmentFunction) rt_fatal("[d3d9] temporal anti-aliasing function %s is missing", fs.UTF8String);
    pd.colorAttachments[0].pixelFormat = color;
    pd.colorAttachments[0].writeMask = mask;
    pd.depthAttachmentPixelFormat = depth;
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [E.dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!p) rt_fatal("[d3d9] temporal anti-aliasing pipeline %s not created: %s", fs.UTF8String, err.localizedDescription.UTF8String);
    return p;
}
static id<MTLTexture> taa_tex(id<MTLTexture> __strong *slot, NSUInteger w, NSUInteger h, MTLPixelFormat fmt, MTLTextureUsage usage) {
    id<MTLTexture> t = *slot;
    if (t && t.width == w && t.height == h && t.pixelFormat == fmt && (t.usage & usage) == usage) return t;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    t = [E.dev newTextureWithDescriptor:td];
    if (!t) rt_fatal("[d3d9] out of GPU memory for a temporal anti-aliasing texture (%lux%lu)", (unsigned long)w, (unsigned long)h);
    *slot = t;
    return t;
}
static void taa_setup(id<MTLDevice> dev) {
    setup(dev);
    if (E.taa_motion) return;
    E.taa_motion = taa_pso2(@"taa_motion", MTLPixelFormatRG16Float, MTLPixelFormatDepth32Float, MTLColorWriteMaskAll);
    E.taa_fore = taa_pso2(@"taa_fore", MTLPixelFormatRG16Float, MTLPixelFormatDepth32Float, MTLColorWriteMaskAll);
    E.taa_vel = taa_pso2(@"taa_vel", MTLPixelFormatRG16Float, MTLPixelFormatInvalid, MTLColorWriteMaskAll);
    E.taa_reactive = taa_pso2(@"taa_reactive", MTLPixelFormatR8Unorm, MTLPixelFormatInvalid, MTLColorWriteMaskAll);
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = YES;
    E.taa_ds = [E.dev newDepthStencilStateWithDescriptor:dd];
    if (!E.taa_ds) rt_fatal("[d3d9] Metal did not create the depth state of temporal anti-aliasing");
}
// one full-screen draw of pso into target (store), with up to two fragment textures and fragment bytes. load 1: the
// pass keeps the old content of target (the shader discards pixels, or the write mask keeps channels). load 0: the
// shader writes all channels of all pixels, so the pass does not read the old content.
static void taa_draw(M4Cmd *cb, NSString *label, id<MTLRenderPipelineState> pso, id<MTLTexture> target,
                     id<MTLTexture> t0, id<MTLTexture> t1, const void *bytes, NSUInteger len, int load) {
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = load ? MTLLoadActionLoad : MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    M4Render *re = [cb renderCommandEncoderWithDescriptor:rp];
    if (!re) rt_fatal("[d3d9] Metal did not create the %s encoder", label.UTF8String);
    re.label = label;
    [re setRenderPipelineState:pso];
    if (t0) [re setFragmentTexture:t0 atIndex:0];
    if (t1) [re setFragmentTexture:t1 atIndex:1];
    if (bytes) [re setFragmentBytes:bytes length:len atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
}
int d3d9_enh_taa_motion(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> depth, const float *r, int fore,
                        float hx, float hy) {
    if (!d3d9_enh_taa_available(dev)) return 0;
    if (depth.sampleCount > 1) {
        if (!E.logged_taa_ms) rt_log("[d3d9] temporal anti-aliasing: the scene depth buffer is multisampled; such frames have no anti-aliasing");
        E.logged_taa_ms = 1;
        return 0;
    }
    NSUInteger w = depth.width, h = depth.height;
    @autoreleasepool {
        taa_setup(dev);
        if (fore) {
            if (!E.taa_mv || E.taa_mv.width != w || E.taa_mv.height != h) return 0;   // no motion pass of this size
        } else {
            taa_tex(&E.taa_mv, w, h, MTLPixelFormatRG16Float, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            taa_tex(&E.taa_depth, w, h, MTLPixelFormatDepth32Float, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        }
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        rp.colorAttachments[0].texture = E.taa_mv;
        rp.colorAttachments[0].loadAction = fore ? MTLLoadActionLoad : MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = E.taa_depth;
        rp.depthAttachment.loadAction = fore ? MTLLoadActionLoad : MTLLoadActionDontCare;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        M4Render *re = [cb renderCommandEncoderWithDescriptor:rp];
        if (!re) rt_fatal("[d3d9] Metal did not create a temporal anti-aliasing encoder");
        re.label = fore ? @"TAA foreground" : @"TAA motion vectors";
        [re setRenderPipelineState:fore ? E.taa_fore : E.taa_motion];
        [re setDepthStencilState:E.taa_ds];
        [re setFragmentTexture:depth atIndex:0];
        if (!fore) {
            TP p; memset(&p, 0, sizeof p);
            p.w = (float)w; p.h = (float)h; p.hx = hx; p.hy = hy;
            if (r) {
                // the columns of R (row-major r[row * 4 + column])
                for (int c = 0; c < 4; c++) for (int k = 0; k < 4; k++) p.col[c * 4 + k] = r[k * 4 + c];
                p.motion = 1;
            }
            [re setFragmentBytes:&p length:sizeof p atIndex:0];
        } else {
            float fp[2] = {hx, hy};   // taa_fore: the depth of the scene camera = hx x the foreground depth + hy
            [re setFragmentBytes:fp length:sizeof fp atIndex:0];
        }
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
    }
    return 1;
}
id<MTLTexture> d3d9_enh_taa_motion_target(void) { return E.taa_mv; }
int d3d9_enh_taa_velocity(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> vel, float scale_x, float scale_y) {
    if (!d3d9_enh_taa_available(dev) || !E.taa_mv) return 0;
    if (vel.width != E.taa_mv.width || vel.height != E.taa_mv.height || vel.sampleCount > 1 || !(scale_x != 0.0f) || !(scale_y != 0.0f) ||
        !isfinite(scale_x) || !isfinite(scale_y)) {
        if (!E.logged_taa_vel)
            rt_log("[d3d9] temporal anti-aliasing: the velocity buffer (%lux%lu, %lu samples, scale %g %g) does not fit the motion "
                   "vectors (%lux%lu); such frames have no motion of moving objects", (unsigned long)vel.width, (unsigned long)vel.height,
                   (unsigned long)vel.sampleCount, scale_x, scale_y, (unsigned long)E.taa_mv.width, (unsigned long)E.taa_mv.height);
        E.logged_taa_vel = 1;
        return 0;
    }
    @autoreleasepool {
        taa_setup(dev);
        VP p = {-(float)vel.width / (2.0f * scale_x), (float)vel.height / (2.0f * scale_y), 0.0f, 0.0f};
        taa_draw(cb, @"TAA object motion", E.taa_vel, E.taa_mv, vel, nil, &p, sizeof p, 1);
    }
    return 1;
}
int d3d9_enh_obj_motion(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> vel, float scale_x, float scale_y, uint32_t frame) {
    (void)dev;
    // only when a history of this frame exists (d3d9_enh_scene ran its passes) and the camera motion is in taa_mv
    if (!E.obj_motion || !E.mip[1] || !E.taa_mv || !frame) return 0;
    if (E.gi_hist_frame != frame && E.ssr_hist_frame != frame && E.rtao_hist_frame != frame) return 0;
    if (vel.width != E.taa_mv.width || vel.height != E.taa_mv.height || vel.sampleCount > 1 || !(scale_x != 0.0f) ||
        !(scale_y != 0.0f) || !isfinite(scale_x) || !isfinite(scale_y)) return 0;
    NSUInteger hw = E.mip[1].width, hh = E.mip[1].height;
    @autoreleasepool {
        tex_of(&E.om, hw, hh, MTLPixelFormatRG16Float, 1);
        // the velocity of the game in pixels of vel (as taa_vel), then in history pixels
        float k[4] = {-(float)vel.width / (2.0f * scale_x), (float)vel.height / (2.0f * scale_y),
                      (float)hw / (float)vel.width, (float)hh / (float)vel.height};
        M4Compute *ce = [cb computeCommandEncoder];
        if (!ce) rt_fatal("[d3d9] Metal did not create the object motion encoder");
        ce.label = @"object motion for the histories";
        [ce setComputePipelineState:E.obj_motion];
        [ce setBytes:k length:sizeof k atIndex:0];
        [ce setTexture:vel atIndex:0];
        [ce setTexture:E.taa_mv atIndex:1];
        [ce setTexture:E.om atIndex:2];
        [ce dispatchThreads:MTLSizeMake(hw, hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
    }
    E.om_frame = frame;
    return 1;
}
int d3d9_enh_taa_reactive_available(id<MTLDevice> dev) { return d3d9_enh_taa_available(dev) && E.taa_mask_ok; }
int d3d9_enh_taa_reactive_pre(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> scene) {
    if (!d3d9_enh_taa_available(dev) || !E.taa_mask_ok) return 0;
    if (scene.sampleCount > 1 || scene.textureType != MTLTextureType2D) {
        if (!E.logged_taa_pre) rt_log("[d3d9] temporal anti-aliasing: the scene target is multisampled or not 2D; effects have no reactive mask");
        E.logged_taa_pre = 1;
        return 0;
    }
    @autoreleasepool {
        taa_setup(dev);
        taa_tex(&E.taa_pre, scene.width, scene.height, scene.pixelFormat, MTLTextureUsageShaderRead);
        M4Compute *be = [cb blitCommandEncoder];
        if (!be) rt_fatal("[d3d9] Metal did not create the reactive mask copy encoder");
        be.label = @"TAA scene before effects";
        [be copyFromTexture:scene sourceSlice:0 sourceLevel:0 toTexture:E.taa_pre destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
        [be endEncoding];
    }
    return 1;
}
// a reactive mask of 0 (a frame without effects, or without the snapshot of the scene before the effects)
static void taa_mask_clear(M4Cmd *cb, NSUInteger w, NSUInteger h) {
    taa_tex(&E.taa_mask, w, h, MTLPixelFormatR8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = E.taa_mask;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    M4Render *re = [cb renderCommandEncoderWithDescriptor:rp];
    if (!re) rt_fatal("[d3d9] Metal did not create the reactive mask encoder");
    re.label = @"TAA reactive mask (no effects)";
    [re endEncoding];
}
int d3d9_enh_taa_reactive(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> scene) {
    if (!d3d9_enh_taa_available(dev) || !E.taa_mask_ok) return 0;
    if (!E.taa_pre || E.taa_pre.width != scene.width || E.taa_pre.height != scene.height) return 0;
    @autoreleasepool {
        taa_setup(dev);
        taa_tex(&E.taa_mask, scene.width, scene.height, MTLPixelFormatR8Unorm, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        taa_draw(cb, @"TAA reactive mask", E.taa_reactive, E.taa_mask, scene, E.taa_pre, NULL, 0, 0);
    }
    return 1;
}
int d3d9_enh_taa(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, NSUInteger ow, NSUInteger oh, float jx, float jy,
                 int reset, int phases, float sharp, int mask, int engine, float zn, float zf,
                 id<MTLTexture> __strong *out) {
    *out = nil;
    if (!d3d9_enh_taa_available(dev)) return 0;
    NSUInteger w = color.width, h = color.height;
    int up = ow != w || oh != h;
    if (color.sampleCount > 1 || !E.taa_mv || E.taa_mv.width != w || E.taa_mv.height != h || ow < w || oh < h) {
        if (!E.logged_taa_size) rt_log("[d3d9] temporal anti-aliasing: the scene (%lux%lu, %lu samples), its depth buffer (%lux%lu) and the "
                                       "output (%lux%lu) do not fit, or the scene is multisampled; such frames have no anti-aliasing",
                                       (unsigned long)w, (unsigned long)h, (unsigned long)color.sampleCount,
                                       (unsigned long)(E.taa_mv ? E.taa_mv.width : 0), (unsigned long)(E.taa_mv ? E.taa_mv.height : 0),
                                       (unsigned long)ow, (unsigned long)oh);
        E.logged_taa_size = 1;
        return 0;
    }
    int use_mask = mask && E.taa_mask_ok && E.taa_mask && E.taa_mask.width == w && E.taa_mask.height == h;
    @autoreleasepool {
        taa_setup(dev);
        id<MTLTexture> res;   // the accumulated color: the format of color, the output size
        if (engine == RT_ENH_TAA_MTSR) {
            E.taa = nil;          // the MetalFX scaler of an earlier aa mode (the command buffers keep it while the GPU uses it)
            // MTSR takes a reactive mask in every frame when it has one: no effects give 0 (as MetalFX)
            if (E.taa_mask_ok && !use_mask) taa_mask_clear(cb, w, h);
            res = d3d9_mtsr_run(dev, cb, color, E.taa_depth, E.taa_mv, E.taa_mask_ok ? E.taa_mask : nil, ow, oh,
                                zn, zf, jx, jy, sharp, reset);
            if (!res) return 0;
            sharp = 0.0f;   // MTSR sharpened its output: no contrast-adaptive sharpening
        } else {
            d3d9_mtsr_drop();     // the MTSR upscaler of an earlier aa mode
            if (!E.taa || E.taa.inputWidth != w || E.taa.inputHeight != h || E.taa_ow != ow || E.taa_oh != oh || E.taa_fmt != color.pixelFormat) {
                E.taa = nil;
                MTLFXTemporalScalerDescriptor *sd = [MTLFXTemporalScalerDescriptor new];
                sd.colorTextureFormat = color.pixelFormat;
                sd.outputTextureFormat = color.pixelFormat;
                sd.depthTextureFormat = MTLPixelFormatDepth32Float;
                sd.motionTextureFormat = MTLPixelFormatRG16Float;
                sd.inputWidth = w; sd.inputHeight = h;
                sd.outputWidth = ow; sd.outputHeight = oh;
                sd.autoExposureEnabled = YES;   // the scene is linear HDR (values far above 1.0 at lights)
                if (E.taa_mask_ok) {
                    if (@available(macOS 14.4, *)) {
                        sd.reactiveMaskTextureEnabled = YES;
                        sd.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
                    }
                }
                id<MTL4FXTemporalScaler> s = [sd newTemporalScalerWithDevice:dev compiler:m4_compiler(dev)];
                if (!s) {
                    rt_graphics_error(RT_NO_AA, "[d3d9] temporal anti-aliasing: MetalFX did not create a temporal scaler for %lux%lu -> %lux%lu (format %lu); "
                           "the scene has no anti-aliasing", (unsigned long)w, (unsigned long)h, (unsigned long)ow, (unsigned long)oh,
                           (unsigned long)color.pixelFormat);
                    E.taa_support = -1;
                    return 0;
                }
                if (!(color.usage & MTLTextureUsageRenderTarget) || (color.usage & s.colorTextureUsage) != s.colorTextureUsage ||
                    (E.taa_mv.usage & s.motionTextureUsage) != s.motionTextureUsage || (E.taa_depth.usage & s.depthTextureUsage) != s.depthTextureUsage) {
                    rt_graphics_error(RT_NO_AA, "[d3d9] temporal anti-aliasing: MetalFX needs texture usages (color 0x%lx, motion 0x%lx, depth 0x%lx) that the "
                           "scene textures do not have (0x%lx, 0x%lx, 0x%lx), or the scene is not a render target; the scene has no anti-aliasing",
                           (unsigned long)s.colorTextureUsage, (unsigned long)s.motionTextureUsage, (unsigned long)s.depthTextureUsage,
                           (unsigned long)color.usage, (unsigned long)E.taa_mv.usage, (unsigned long)E.taa_depth.usage);
                    E.taa_support = -1;
                    return 0;
                }
                taa_tex(&E.taa_out, ow, oh, color.pixelFormat, s.outputTextureUsage | MTLTextureUsageShaderRead);
                E.taa = s;
                E.taa_fmt = color.pixelFormat;
                E.taa_ow = ow; E.taa_oh = oh;
                reset = 1;
                rt_log("[d3d9] MetalFX temporal %s %lux%lu -> %lux%lu (auto exposure%s), %d jitter phases",
                       up ? "upscaling" : "anti-aliasing", (unsigned long)w, (unsigned long)h, (unsigned long)ow, (unsigned long)oh,
                       E.taa_mask_ok ? ", reactive mask" : "", phases);
                if (rt_verbose && !E.logged_taa)
                    for (int i = 0; i < phases; i++) {
                        float x, y; d3d9_enh_taa_jitter((uint32_t)i, (uint32_t)phases, (uint32_t)w, (uint32_t)ow, &x, &y);
                        rt_log("[d3d9]   jitter phase %d: %+.4f, %+.4f pixels", i, x, y);
                    }
                E.logged_taa = 1;
            }
            if (E.taa_mask_ok && !use_mask) taa_mask_clear(cb, w, h);   // the scaler has a reactive mask input: no effects give 0
            id<MTL4FXTemporalScaler> s = E.taa;
            s.colorTexture = color;
            s.depthTexture = E.taa_depth;
            s.motionTexture = E.taa_mv;
            s.outputTexture = E.taa_out;
            if (E.taa_mask_ok) {
                if (@available(macOS 14.4, *)) s.reactiveMaskTexture = E.taa_mask;
            }
            s.jitterOffsetX = jx;
            s.jitterOffsetY = jy;
            s.motionVectorScaleX = 1.0f;
            s.motionVectorScaleY = 1.0f;
            s.inputContentWidth = w;
            s.inputContentHeight = h;
            s.depthReversed = NO;
            s.reset = reset ? YES : NO;
            // Metal 4 (mtl4.h): the command buffer keeps the textures; MetalFX waits for the fence of the encoders before it
            // and the scaler (a new scaler can replace it while the GPU runs this frame)
            [cb keep:s]; [cb keep:color]; [cb keep:E.taa_depth]; [cb keep:E.taa_mv]; [cb keep:E.taa_out];
            if (E.taa_mask_ok && E.taa_mask) [cb keep:E.taa_mask];
            s.fence = cb.fence;
            [s encodeToCommandBuffer:[cb external]];
            res = E.taa_out;
        }
        // the output (sharpened) into the scene target, or into a texture of the output size (upscaling)
        if (!E.taa_out_rgb || E.taa_out_fmt != color.pixelFormat) {
            E.taa_out_rgb = taa_pso2(@"taa_out", color.pixelFormat, MTLPixelFormatInvalid,
                                     MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue);
            E.taa_out_rgba = taa_pso2(@"taa_out", color.pixelFormat, MTLPixelFormatInvalid, MTLColorWriteMaskAll);
            E.taa_out_fmt = color.pixelFormat;
        }
        OP p = {sharp, (uint32_t)up, 1.0f / (float)ow, 1.0f / (float)oh};
        if (up) {
            taa_tex(&E.taa_up, ow, oh, color.pixelFormat,
                    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            taa_draw(cb, @"TAA output (upscaled)", E.taa_out_rgba, E.taa_up, res, color, &p, sizeof p, 0);
            *out = E.taa_up;
        } else {
            taa_draw(cb, @"TAA output", E.taa_out_rgb, color, res, color, &p, sizeof p, 1);
            *out = color;
        }
    }
    return 1;
}
// ---- frame generation (MetalFX) ----
int d3d9_enh_fg(id<MTLDevice> dev, M4Cmd *cb, id<MTLTexture> color, id<MTLTexture> prev, id<MTLTexture> ui,
                const EnhFG *p, id<MTLTexture> __strong *out) {
    *out = nil;
    if (@available(macOS 26.0, *)) {
        if (!E.fg_support) {
            E.fg_support = [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:dev] && m4_compiler(dev) ? 1 : -1;
            if (E.fg_support < 0) rt_graphics_error(RT_NO_FG, "[d3d9] frame generation: the GPU does not support MetalFX frame interpolation; no frames are generated");
        }
        if (E.fg_support < 0 || !E.taa_mv || !E.taa_depth) return 0;
        NSUInteger iw = E.taa_mv.width, ih = E.taa_mv.height, ow = color.width, oh = color.height;
        if (prev.width != ow || prev.height != oh || ui.width != ow || ui.height != oh || prev.pixelFormat != color.pixelFormat ||
            ui.pixelFormat != color.pixelFormat || E.taa_depth.width != iw || E.taa_depth.height != ih) {
            if (!E.logged_fg) rt_log("[d3d9] frame generation: the frames (%lux%lu), the previous frame (%lux%lu), the UI image (%lux%lu) "
                                     "and the motion vectors (%lux%lu) do not fit; such frames have no generated frame",
                                     (unsigned long)ow, (unsigned long)oh, (unsigned long)prev.width, (unsigned long)prev.height,
                                     (unsigned long)ui.width, (unsigned long)ui.height, (unsigned long)iw, (unsigned long)ih);
            E.logged_fg = 1;
            return 0;
        }
        @autoreleasepool {
            id<MTL4FXFrameInterpolator> fi = E.fg;
            if (!fi || fi.inputWidth != iw || fi.inputHeight != ih || fi.outputWidth != ow || fi.outputHeight != oh ||
                fi.colorTextureFormat != color.pixelFormat) {
                E.fg = nil; fi = nil;
                MTLFXFrameInterpolatorDescriptor *fd = [MTLFXFrameInterpolatorDescriptor new];
                fd.colorTextureFormat = color.pixelFormat;
                fd.outputTextureFormat = color.pixelFormat;
                fd.uiTextureFormat = color.pixelFormat;
                fd.depthTextureFormat = MTLPixelFormatDepth32Float;
                fd.motionTextureFormat = MTLPixelFormatRG16Float;
                fd.inputWidth = iw; fd.inputHeight = ih;
                fd.outputWidth = ow; fd.outputHeight = oh;
                fi = [fd newFrameInterpolatorWithDevice:dev compiler:m4_compiler(dev)];
                if (!fi) {
                    rt_graphics_error(RT_NO_FG, "[d3d9] frame generation: MetalFX did not create a frame interpolator for %lux%lu -> %lux%lu (format %lu); "
                           "no frames are generated", (unsigned long)iw, (unsigned long)ih, (unsigned long)ow, (unsigned long)oh,
                           (unsigned long)color.pixelFormat);
                    E.fg_support = -1;
                    return 0;
                }
                if ((color.usage & fi.colorTextureUsage) != fi.colorTextureUsage || (prev.usage & fi.colorTextureUsage) != fi.colorTextureUsage ||
                    (ui.usage & fi.uiTextureUsage) != fi.uiTextureUsage || (E.taa_mv.usage & fi.motionTextureUsage) != fi.motionTextureUsage ||
                    (E.taa_depth.usage & fi.depthTextureUsage) != fi.depthTextureUsage) {
                    rt_graphics_error(RT_NO_FG, "[d3d9] frame generation: MetalFX needs texture usages (color 0x%lx, UI 0x%lx, motion 0x%lx, depth 0x%lx) that the "
                           "frame textures do not have (0x%lx, 0x%lx, 0x%lx, 0x%lx); no frames are generated",
                           (unsigned long)fi.colorTextureUsage, (unsigned long)fi.uiTextureUsage, (unsigned long)fi.motionTextureUsage,
                           (unsigned long)fi.depthTextureUsage, (unsigned long)color.usage, (unsigned long)ui.usage,
                           (unsigned long)E.taa_mv.usage, (unsigned long)E.taa_depth.usage);
                    E.fg_support = -1;
                    return 0;
                }
                taa_tex(&E.fg_out, ow, oh, color.pixelFormat, fi.outputTextureUsage | MTLTextureUsageShaderRead);
                E.fg = fi;
                rt_log("[d3d9] MetalFX frame generation %lux%lu (motion %lux%lu), the UI composited by MetalFX",
                       (unsigned long)ow, (unsigned long)oh, (unsigned long)iw, (unsigned long)ih);
            }
            fi.colorTexture = color;
            fi.prevColorTexture = prev;
            fi.uiTexture = ui;
            fi.uiTextureComposited = YES;   // ui is the frame with its UI; color is the frame before the UI draws
            fi.depthTexture = E.taa_depth;
            fi.motionTexture = E.taa_mv;   // in input pixels, the same motion vectors as the temporal scaler
            fi.motionVectorScaleX = 1.0f;
            fi.motionVectorScaleY = 1.0f;
            fi.depthReversed = NO;
            fi.jitterOffsetX = p->jx;
            fi.jitterOffsetY = p->jy;
            fi.deltaTime = p->dt;
            fi.fieldOfView = p->fov;
            fi.nearPlane = p->znear;
            fi.farPlane = p->zfar;
            fi.aspectRatio = p->aspect;
            if (@available(macOS 27.0, *)) {
                // the exact camera (MetalFX derives the camera motion from it): the row-major matrices of Direct3D
                // as column-major matrices for column vectors (each row of the Direct3D matrix is a column)
                simd_float4x4 v, q;
                for (int c = 0; c < 4; c++) {
                    v.columns[c] = simd_make_float4(p->view[c * 4], p->view[c * 4 + 1], p->view[c * 4 + 2], p->view[c * 4 + 3]);
                    q.columns[c] = simd_make_float4(p->proj[c * 4], p->proj[c * 4 + 1], p->proj[c * 4 + 2], p->proj[c * 4 + 3]);
                }
                fi.worldToViewMatrix = v;
                fi.viewToClipMatrix = q;
            }
            fi.shouldResetHistory = p->reset ? YES : NO;
            fi.outputTexture = E.fg_out;
            // Metal 4 (mtl4.h): the command buffer keeps the textures; MetalFX waits for the fence of the encoders before it
            [cb keep:fi]; [cb keep:color]; [cb keep:prev]; [cb keep:ui]; [cb keep:E.taa_depth]; [cb keep:E.taa_mv]; [cb keep:E.fg_out];
            fi.fence = cb.fence;
            [fi encodeToCommandBuffer:[cb external]];
            *out = E.fg_out;
        }
        return 1;
    }
    if (!E.logged_fg_os) rt_log("[d3d9] frame generation: MetalFX frame interpolation needs macOS 26 or later; no frames are generated");
    E.logged_fg_os = 1;
    return 0;
}
