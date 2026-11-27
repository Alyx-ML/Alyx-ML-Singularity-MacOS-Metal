/* d3dx10_42.dll: the D3DX 10 functions that the game calls.
 *   D3DXMatrixInverse(out, determinant, m): the inverse of the 4x4 float matrix m (row-major
 *   D3DXMATRIX). It writes the determinant to *determinant if that pointer is not NULL. If the
 *   determinant is 0, the matrix has no inverse: the function returns NULL and changes nothing.
 *   Else it writes the inverse to *out and returns out. out and m can be the same matrix.
 * The calculation uses single-precision floats, as D3DX does. */
#include "rt.h"
#include <string.h>

/* D3DXMATRIX *D3DXMatrixInverse(D3DXMATRIX *pOut, FLOAT *pDeterminant, const D3DXMATRIX *pM) */
STDCALL(d3dx10_42, D3DXMatrixInverse, 3) {
    uint32_t out = ARG(0), pdet = ARG(1), pm = ARG(2);
    if (!out || !pm) return 0;
    float m[16], inv[16];
    memcpy(m, G(pm), sizeof m);
    /* 2x2 sub-determinants of rows 2-3 and rows 0-1 */
    float s0 = m[0] * m[5] - m[1] * m[4];
    float s1 = m[0] * m[6] - m[2] * m[4];
    float s2 = m[0] * m[7] - m[3] * m[4];
    float s3 = m[1] * m[6] - m[2] * m[5];
    float s4 = m[1] * m[7] - m[3] * m[5];
    float s5 = m[2] * m[7] - m[3] * m[6];
    float c5 = m[10] * m[15] - m[11] * m[14];
    float c4 = m[9] * m[15] - m[11] * m[13];
    float c3 = m[9] * m[14] - m[10] * m[13];
    float c2 = m[8] * m[15] - m[11] * m[12];
    float c1 = m[8] * m[14] - m[10] * m[12];
    float c0 = m[8] * m[13] - m[9] * m[12];
    float det = s0 * c5 - s1 * c4 + s2 * c3 + s3 * c2 - s4 * c1 + s5 * c0;
    if (pdet) memcpy(G(pdet), &det, 4);
    if (det == 0.0f) return 0;
    float r = 1.0f / det;
    inv[0]  = ( m[5] * c5 - m[6] * c4 + m[7] * c3) * r;
    inv[1]  = (-m[1] * c5 + m[2] * c4 - m[3] * c3) * r;
    inv[2]  = ( m[13] * s5 - m[14] * s4 + m[15] * s3) * r;
    inv[3]  = (-m[9] * s5 + m[10] * s4 - m[11] * s3) * r;
    inv[4]  = (-m[4] * c5 + m[6] * c2 - m[7] * c1) * r;
    inv[5]  = ( m[0] * c5 - m[2] * c2 + m[3] * c1) * r;
    inv[6]  = (-m[12] * s5 + m[14] * s2 - m[15] * s1) * r;
    inv[7]  = ( m[8] * s5 - m[10] * s2 + m[11] * s1) * r;
    inv[8]  = ( m[4] * c4 - m[5] * c2 + m[7] * c0) * r;
    inv[9]  = (-m[0] * c4 + m[1] * c2 - m[3] * c0) * r;
    inv[10] = ( m[12] * s4 - m[13] * s2 + m[15] * s0) * r;
    inv[11] = (-m[8] * s4 + m[9] * s2 - m[11] * s0) * r;
    inv[12] = (-m[4] * c3 + m[5] * c1 - m[6] * c0) * r;
    inv[13] = ( m[0] * c3 - m[1] * c1 + m[2] * c0) * r;
    inv[14] = (-m[12] * s3 + m[13] * s1 - m[14] * s0) * r;
    inv[15] = ( m[8] * s3 - m[9] * s1 + m[10] * s0) * r;
    memcpy(G(out), inv, sizeof inv);
    return out;
}
