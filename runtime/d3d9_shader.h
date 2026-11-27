/* Direct3D 9 shader bytecode (vs/ps 2.0, 2.x, 3.0) -> Metal Shading Language (d3d9_shader.c).
 *
 * Binding model of the generated code:
 *   vertex:   buffer(0) float4 constants c[256]; buffer(1) VSUniforms; stage_in attributes from the
 *             vertex declaration (attribute index = d3d_attr_slot(usage, index)); vertex textures 0-3
 *   fragment: buffer(0) float4 constants c[224]; buffer(1) PSUniforms; textures/samplers 0-15
 * Varyings are matched by D3D semantic: [[user(sem_<usage>_<index>)]]. */
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { D3DDECLUSAGE_POSITION, D3DDECLUSAGE_BLENDWEIGHT, D3DDECLUSAGE_BLENDINDICES, D3DDECLUSAGE_NORMAL, D3DDECLUSAGE_PSIZE,
       D3DDECLUSAGE_TEXCOORD, D3DDECLUSAGE_TANGENT, D3DDECLUSAGE_BINORMAL, D3DDECLUSAGE_TESSFACTOR, D3DDECLUSAGE_POSITIONT,
       D3DDECLUSAGE_COLOR, D3DDECLUSAGE_FOG, D3DDECLUSAGE_DEPTH, D3DDECLUSAGE_SAMPLE };

#define D3DSH_MAX_SEM 32
typedef struct { uint8_t usage, index, reg, mask, centroid; } D3DShSem;

typedef struct D3DShader D3DShader;

typedef struct {
    bool ps;
    int major, minor;
    D3DShSem in[D3DSH_MAX_SEM]; int nin;      /* declared inputs (vs: attributes, ps3: varyings, ps2: v#/t#) */
    D3DShSem out[D3DSH_MAX_SEM]; int nout;    /* vs outputs (POSITION0 included) */
    uint8_t sampler_type[16];                 /* 0 = unused, 2 = 2D, 3 = cube, 4 = volume */
    bool writes_depth;
    uint8_t color_outputs;                    /* ps: mask of oC# written */
    int const_count;                          /* float constants the shader reads (256/224 with relative addressing) */
} D3DShInfo;

/* attribute slot of a vertex input semantic, -1 if the semantic has no slot */
int d3d_attr_slot(int usage, int index);

/* parse and check; NULL with a message in err on failure */
D3DShader *d3d_shader_parse(const uint32_t *tokens, size_t max_tokens, size_t *used_tokens, char *err, size_t errlen);
void d3d_shader_free(D3DShader *s);
const D3DShInfo *d3d_shader_info(const D3DShader *s);

typedef struct {
    uint32_t present;     /* attribute slots present in the vertex declaration */
    uint32_t integer;     /* slots whose format is an unnormalized integer format (read as int4) */
    uint8_t clip_planes;  /* D3DRS_CLIPPLANEENABLE mask */
    bool points;          /* point list: write [[point_size]] */
} D3DVSKey;

typedef struct {
    uint16_t vs_out[D3DSH_MAX_SEM]; int nvs_out;   /* usage << 8 | index of every vertex shader output */
    uint8_t alpha_func;   /* D3DCMPFUNC of the alpha test (0 or 8 = always) */
    uint16_t depth_tex;   /* samplers bound to a depth texture (depth2d) */
    uint8_t rt_mask;      /* color attachments present */
    bool fog;             /* unused for ps_3_0 */
} D3DPSKey;

/* MSL source of the vertex function "vs_main" / fragment function "ps_main"; malloc'd, NULL on error */
char *d3d_shader_msl_vs(const D3DShader *s, const D3DVSKey *key, char *err, size_t errlen);
char *d3d_shader_msl_ps(const D3DShader *s, const D3DPSKey *key, char *err, size_t errlen);

/* uniform blocks (buffer 1); layouts match the generated MSL */
typedef struct {
    int32_t i[16][4];
    uint32_t b;
    float depth_bias;
    float halfpix[2];     /* (-1/viewport width, 1/viewport height): D3D9 pixel centres */
    float point_size;
    float pad[3];
    float clip[6][4];
} D3DVSUniforms;

typedef struct {
    int32_t i[16][4];
    uint32_t b;
    float alpha_ref;
    float pad[2];
} D3DPSUniforms;
