/* SPDX-License-Identifier: GPL-3.0-only */
#include "cptc.h"

#include <assert.h>
#include <math.h>

/* Table 6 of arXiv:2611.22019, (a0 << 16) | a1. Columns K = 1..6, then the unified pair. */
static const uint32_t tab6[17][7] = {
    [1] = {0x00008000, 0x00008000, 0x00008000, 0x00008000, 0x00008000, 0x00008000, 0x00008000},
    [2] = {0x0000C000, 0x0000C000, 0x0000C000, 0x0000C000, 0x0000C000, 0x0000C000, 0x0000C000},
    [3] = {0x0000A000, 0x0000A000, 0x0000A000, 0x0000A000, 0x0000A000, 0x0000A000, 0x0000A000},
    [4] = {0x00005000, 0x00005000, 0x00005000, 0x00005000, 0x00005000, 0x00005000, 0x00005000},
    [5] = {0x00002800, 0x00002800, 0x00002800, 0x00002800, 0x00002800, 0x00002800, 0x00002800},
    [6] = {0x0000A400, 0x0000A400, 0x0000A400, 0x0000A400, 0x0000A400, 0x0000A400, 0x0000A400},
    [7] = {0x7A007A00, 0x3A003A00, 0xA200A200, 0x6200C400, 0x2E005C00, 0x02000400, 0x6200C400},
    [8] = {0x87008700, 0x7A00BD00, 0x61006100, 0x1B003600, 0x7700DC00, 0x04008100, 0x9700AE00},
    [9] = {0x85808580, 0x42804280, 0xE180E180, 0x6100B080, 0x65009280, 0xCC80D900, 0x9900AC80},
    [10] = {0x89408940, 0x41C041C0, 0x8A809540, 0x39C04E00, 0x1A40A400, 0x138099C0, 0xA880C440},
    [11] = {0x79207920, 0x41E041E0, 0x7480AD20, 0x5D00B3A0, 0x6040A820, 0x1400C0A0, 0x9BE0A7C0},
    [12] = {0x5F606BB0, 0x77D0C7A0, 0x7DA0E2D0, 0x81D0EE80, 0x6810A020, 0x70209410, 0x455082A0},
    [13] = {0x61C86F20, 0x34908C48, 0x8320DCC8, 0x51C0DE38, 0xD820F008, 0x30087C10, 0x43F883F0},
    [14] = {0x6BBC7178, 0x7708C884, 0x74B0AB2C, 0x6D2082A4, 0x07F0CFFC, 0x5008E404, 0x7E48C824},
    [15] = {0x6B6E73DC, 0x792EC75C, 0x1D488252, 0x11CA5E50, 0x9808A002, 0x5A849DC2, 0x483E677C},
    [16] = {0x909797AE, 0x7AE6C8B3, 0x7474AB1D, 0x6A7885CF, 0x1C043C01, 0x0AEED337, 0x9282A981},
};

int cptc_coeffs(unsigned L, unsigned k, uint16_t *a0, uint16_t *a1)
{
    if (L < 1 || L > 16 || k > 6)
        return 0;
    uint32_t v = tab6[L][k == 0 ? 6 : k - 1];
    *a0 = (uint16_t)(v >> 16);
    *a1 = (uint16_t)v;
    return 1;
}

unsigned cptc_depth(uint16_t a0, uint16_t a1)
{
    unsigned v = a0 | a1, tz = 0;
    if (!v)
        return 0;
    while (!(v & 1)) {
        v >>= 1;
        tz++;
    }
    return 16 - tz;
}

uint32_t cptc_get_bits(const uint8_t *buf, size_t pos, unsigned n)
{
    assert(n <= 32);
    uint64_t acc = 0;
    unsigned sh = pos & 7, got = 0;
    const uint8_t *b = buf + (pos >> 3);
    while (got < sh + n) {
        acc |= (uint64_t)*b++ << got;
        got += 8;
    }
    return (uint32_t)((acc >> sh) & ((n == 32) ? 0xffffffffu : ((1u << n) - 1)));
}

void cptc_put_bits(uint8_t *buf, size_t pos, unsigned n, uint32_t v)
{
    for (unsigned k = 0; k < n; k++, pos++) {
        uint8_t m = (uint8_t)(1u << (pos & 7));
        if ((v >> k) & 1)
            buf[pos >> 3] |= m;
        else
            buf[pos >> 3] &= (uint8_t)~m;
    }
}

/* n bits at block position pos of the block's cyclic extension b' (Algorithm 2 line 1). */
static uint32_t get_cyclic(const uint8_t *buf, size_t bitoff, size_t nbits, size_t pos, unsigned n)
{
    if (pos >= nbits)
        pos -= nbits;
    if (pos + n <= nbits)
        return cptc_get_bits(buf, bitoff + pos, n);
    unsigned lo = (unsigned)(nbits - pos);
    return cptc_get_bits(buf, bitoff + pos, lo) | (cptc_get_bits(buf, bitoff, n - lo) << lo);
}

uint32_t cptc_block_window(unsigned K, unsigned T, const uint8_t *buf, size_t bitoff, unsigned t)
{
    size_t nbits = (size_t)T * K;
    assert(K >= 1 && K <= 6 && nbits >= CPTC_LMAX && t < T);
    return get_cyclic(buf, bitoff, nbits, (size_t)t * K, CPTC_LMAX);
}

void cptc_decode_block(const cptc_params *p, unsigned K, unsigned T, const uint8_t *buf, size_t bitoff,
                       float *out)
{
    for (unsigned t = 0; t < T; t++)
        out[t] = cptc_decode_value(p, cptc_block_window(K, T, buf, bitoff, t));
}

unsigned cptc_lane_carry_bits(unsigned K, size_t bitpos, size_t *t0)
{
    size_t t = bitpos >= CPTC_LMAX ? (bitpos - CPTC_LMAX) / K + 1 : 0;
    *t0 = t;
    return (unsigned)(bitpos - t * K);
}

void cptc_lane_init(cptc_lane *ln, const cptc_params *p, unsigned K, uint32_t carry, unsigned ncarry)
{
    assert(K >= 1 && K <= 6 && ncarry < CPTC_LMAX);
    ln->p = p;
    ln->K = K;
    ln->n = ncarry;
    ln->reg = ncarry ? (carry & ((1u << ncarry) - 1)) : 0;
}

size_t cptc_lane_push(cptc_lane *ln, uint32_t bits, unsigned n, float *out)
{
    size_t e = 0;
    assert(n <= 32);
    if (n)
        ln->reg |= (uint64_t)(bits & (n == 32 ? 0xffffffffu : ((1u << n) - 1))) << ln->n;
    ln->n += n;
    while (ln->n >= CPTC_LMAX) {
        out[e++] = cptc_decode_value(ln->p, (uint32_t)ln->reg);
        ln->reg >>= ln->K;
        ln->n -= ln->K;
    }
    return e;
}

size_t cptc_lane_push_beat(cptc_lane *ln, const uint8_t beat[32], float *out)
{
    size_t e = 0;
    for (unsigned w = 0; w < 8; w++)
        e += cptc_lane_push(ln, cptc_get_bits(beat, 32u * w, 32), 32, out + e);
    return e;
}

size_t cptc_lane_finish_block(cptc_lane *ln, uint32_t head, float *out)
{
    size_t e = cptc_lane_push(ln, head, CPTC_LMAX - ln->K, out);
    assert(ln->n == CPTC_LMAX - ln->K);
    ln->n = 0;
    ln->reg = 0;
    return e;
}

float cptc_e2m5_to_float(uint8_t b)
{
    unsigned e = (b >> 5) & 3, m = b & 31;
    if ((b & 0x7f) == 0x7f)
        return NAN;
    float v = e ? ldexpf(1.0f + (float)m / 32.0f, (int)e - 1) : (float)m / 32.0f;
    return (b & 0x80) ? -v : v;
}

/* ASSUMPTION: ties round to the smaller magnitude (only reachable through exact midpoints).
 * Magnitudes above 7.75 (including infinities) are clamped to 7.75 before the search, so they encode as the
 * signed endpoint 0x7E / 0xFE; without the clamp the candidate distances of a huge input all round to the same
 * binary32 value and the search degenerates to code 0. NaN encodes as the E2M5 NaN code 0x7F (sign bit clear):
 * the format has a NaN and it is the only lossless choice. */
uint8_t cptc_float_to_e2m5(float v)
{
    if (isnan(v))
        return 0x7f;
    float a = fabsf(v), best = INFINITY;
    if (a > 7.75f)
        a = 7.75f;
    uint8_t code = 0;
    for (uint8_t c = 0; c < 0x7f; c++) {
        float d = fabsf(cptc_e2m5_to_float(c) - a);
        if (d < best) {
            best = d;
            code = c;
        }
    }
    return (v < 0 && code) ? (uint8_t)(code | 0x80) : code;
}
