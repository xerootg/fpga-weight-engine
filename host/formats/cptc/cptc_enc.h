/* SPDX-License-Identifier: GPL-3.0-only */
/* Minimal CPTC encoder: tail-biting Viterbi over the bitshift trellis and Lloyd table generation
 * (arXiv:2611.22019 §3.2, §3.3, App. A.1, A.2). Exists to validate the decoder. */
#ifndef CPTC_ENC_H
#define CPTC_ENC_H

#include "cptc.h"

typedef struct cptc_enc cptc_enc;

/* Trellis of depth L (7 <= L <= 16 for table training; any 1 <= L <= 16 for encoding), K bits per value,
 * blocks of T values. Returns NULL on bad arguments or allocation failure. */
cptc_enc *cptc_enc_new(unsigned L, unsigned K, unsigned T);
void cptc_enc_free(cptc_enc *e);
/* Precomputes the decoded value and table index of every L-bit state. Call after any table change. */
void cptc_enc_set_params(cptc_enc *e, const cptc_params *p);

/* One Viterbi pass. pin < 0: free start and end. pin >= 0: the block is closed into a cycle through the seam
 * bits (the block's first L - K bits) = pin. Writes the state s_t (stream bits [tK, tK+L)) of each value and
 * returns the path's squared error. */
float cptc_viterbi(cptc_enc *e, const float *x, long pin, uint32_t *states);
/* Exhaustive tail-biting optimum: one pinned pass per seam value (2^(L-K) passes). For tests. */
float cptc_viterbi_exact_tb(cptc_enc *e, const float *x, uint32_t *states);

/* Two-pass tail-biting encode (App. A.1): a free pass on the block rotated by T/2 fixes the seam, then a pass
 * pinned to it. Writes T*K bits at bit offset bitoff; xhat and states may be NULL. Returns the squared error. */
double cptc_encode_block(cptc_enc *e, const float *x, uint8_t *buf, size_t bitoff, float *xhat,
                         uint32_t *states);

/* Encodes nblk consecutive blocks of x, discarding the bits; accumulates per-index sums and counts (either may
 * be NULL). Returns the squared error. */
double cptc_encode_set(cptc_enc *e, const float *x, size_t nblk, double sum[CPTC_NIDX], double cnt[CPTC_NIDX]);

/* Equation (2) table for N(0,1) from the index histogram of (a0, a1), rescaled by sqrt((1 + 2/n)(1 - 4^-K)),
 * n = L - K + 1 (App. A.2). Uses p->a0, p->a1, p->s; writes p->t. */
void cptc_start_table(cptc_params *p, unsigned K);
void cptc_index_hist(const cptc_params *p, double h[CPTC_NIDX]);

/* E2M5 storage at a fixed scale (App. C.3: scale 2 for the Gaussian). */
float cptc_snap_e2m5(float v, float scale);

typedef struct {
    unsigned rounds;        /* plain Lloyd rounds */
    unsigned damped;        /* then damped rounds (step 1/2) */
    int snap;               /* snap every entry to E2M5 at scale (start table included); 0 keeps floats */
    float scale;
    int verbose;
} cptc_lloyd_opts;

/* Lloyd's iteration on the trellis with mirrored cells pooled. Returns the table with the lowest training MSE
 * (measured in the encode pass that used it) in p, and that MSE. */
double cptc_lloyd(cptc_enc *e, cptc_params *p, const float *x, size_t nblk, const cptc_lloyd_opts *o);

/* Deterministic N(0,1) source. ASSUMPTION: xoshiro256** seeded by splitmix64 with Box-Muller, not the paper's
 * Philox, so the samples differ from the paper's. */
typedef struct { uint64_t s[4]; int have; double spare; } cptc_rng;
void cptc_rng_seed(cptc_rng *r, uint64_t seed);
uint64_t cptc_rng_u64(cptc_rng *r);
double cptc_rng_normal(cptc_rng *r);

#endif
