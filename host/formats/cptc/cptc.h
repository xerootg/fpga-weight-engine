/* SPDX-License-Identifier: GPL-3.0-only */
/* CPTC reference decoder (arXiv:2611.22019, Algorithms 1 and 2, Table 6). Portable C11, libc and libm only. */
#ifndef CPTC_H
#define CPTC_H

#include <stddef.h>
#include <stdint.h>

#define CPTC_LMAX 16
#define CPTC_Q 6
#define CPTC_HALF 64   /* stored half table T_down, 2^Q entries */
#define CPTC_NIDX 127  /* full index range 0 .. 2^(Q+1) - 2 */

typedef struct {
    uint16_t a0, a1;
    unsigned s;           /* tap shift, 0 .. Q-1 */
    float t[CPTC_HALF];   /* lower half of the mirror-symmetric table */
} cptc_params;

/* Table 6. k = 1..6 for the per-K pair, k = 0 for the unified pair. Returns 0 if (L, k) is out of range. */
int cptc_coeffs(unsigned L, unsigned k, uint16_t *a0, uint16_t *a1);
/* Trellis depth L = 16 - ctz(a0 | a1) (paper §3.4); 0 if both are zero. */
unsigned cptc_depth(uint16_t a0, uint16_t a1);

static inline unsigned cptc_index(const cptc_params *p, uint32_t q)
{
    unsigned sh = CPTC_LMAX - CPTC_Q + p->s;
    unsigned x0 = (((uint32_t)p->a0 * q) & 0xffffu) >> sh;
    unsigned x1 = (((uint32_t)p->a1 * q) & 0xffffu) >> sh;
    return x0 + x1;
}

static inline float cptc_lookup(const float *t, unsigned i)
{
    return i < CPTC_HALF ? t[i] : -t[2 * CPTC_HALF - 2 - i];
}

/* Algorithm 1 with the symmetric-storage lookup (lines 6-10). Only the low 16 bits of q are used. */
static inline float cptc_decode_value(const cptc_params *p, uint32_t q)
{
    return cptc_lookup(p->t, cptc_index(p, q & 0xffffu));
}

/* ASSUMPTION: stream bit k is bit (k % 8) of byte k / 8, so a 32-byte beat read as a little-endian 256-bit
 * integer holds stream bit k at bit k % 256. Reads/writes n <= 32 bits starting at bit pos, LSB first. */
uint32_t cptc_get_bits(const uint8_t *buf, size_t pos, unsigned n);
void cptc_put_bits(uint8_t *buf, size_t pos, unsigned n, uint32_t v);

/* Window t of a tail-biting block: the 16 bits at block position tK of b' = b || b[0 .. 16-K-1] (Alg. 2). */
uint32_t cptc_block_window(unsigned K, unsigned T, const uint8_t *buf, size_t bitoff, unsigned t);
/* Algorithm 2: decode one tail-biting block of T values (T*K bits starting at bit offset bitoff). */
void cptc_decode_block(const cptc_params *p, unsigned K, unsigned T, const uint8_t *buf, size_t bitoff,
                       float *out);

/* Streaming lane: a shift register that takes stream bits at the top and emits one value whenever it holds a
 * full 16-bit window; the state-register form of Algorithm 2 (§3.2). */
typedef struct {
    const cptc_params *p;
    unsigned K;
    unsigned n;    /* valid bits in reg */
    uint64_t reg;  /* oldest pending bit at bit 0 */
} cptc_lane;

/* ASSUMPTION: blocks are contiguous and T*K is a multiple of 256, so blocks start on beat boundaries.
 * ASSUMPTION: a lane emits value t when block bit tK + 15 arrives. A lane started bitpos bits into a block
 * (bitpos = 0 at the block start) then needs as carry the c bits of the block just before bitpos,
 * c = cptc_lane_carry_bits(K, bitpos, &t0); t0 is the index within the block of the first value it emits.
 * At a beat boundary after the first, c = 16 - K if K divides 256, else 16 - K <= c <= 15. */
unsigned cptc_lane_carry_bits(unsigned K, size_t bitpos, size_t *t0);
void cptc_lane_init(cptc_lane *ln, const cptc_params *p, unsigned K, uint32_t carry, unsigned ncarry);
/* Push n <= 32 stream bits; returns the number of values written to out. */
size_t cptc_lane_push(cptc_lane *ln, uint32_t bits, unsigned n, float *out);
/* Push one 32-byte beat; emits at most 256 / K + 1 values. */
size_t cptc_lane_push_beat(cptc_lane *ln, const uint8_t beat[32], float *out);
/* End of block: push the block's first 16 - K bits (the tail-biting copy) and drain. Leaves the lane empty,
 * ready for the next block. */
size_t cptc_lane_finish_block(cptc_lane *ln, uint32_t head, float *out);

/* E2M5 (paper §5.1): sign, 2 exponent bits (bias 1), 5 mantissa bits, subnormals, no infinities, all-ones
 * magnitude is NaN. ASSUMPTION: field order [sign:1][exp:2][mantissa:5]. */
float cptc_e2m5_to_float(uint8_t b);
/* Round to nearest, saturating at +-7.75 (infinities and any larger magnitude give 0x7E / 0xFE); NaN gives
 * the E2M5 NaN code 0x7F. */
uint8_t cptc_float_to_e2m5(float v);

#endif
