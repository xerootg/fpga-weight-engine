/* SPDX-License-Identifier: GPL-3.0-only */
#include "cptc_enc.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define CPTC_PI 3.14159265358979323846

struct cptc_enc {
    unsigned L, K, T;
    float *V;       /* decoded value of each L-bit state */
    uint8_t *idx;   /* table index of each state */
    float *D, *M;   /* cost-to-go over states, and its minimum over the K new bits */
    uint8_t *bt;    /* T x 2^(L-K) decisions */
    float *xr;      /* rotated block */
    uint32_t *st;   /* scratch states */
};

cptc_enc *cptc_enc_new(unsigned L, unsigned K, unsigned T)
{
    if (L < 1 || L > CPTC_LMAX || K < 1 || K > 6 || K > L || T < 2 || (size_t)T * K < CPTC_LMAX)
        return NULL;
    /* Buffer sizes below are products of T and the state counts; refuse a T that would wrap them (a 32-bit size_t
     * wraps T * nu at T = 2^17 for L = 16, K = 1) or whose block bit count T * K does not fit the bit-offset type. */
    {
        size_t ns_chk = (size_t)1 << L, nu_chk = ns_chk >> K;
        if (T > SIZE_MAX / nu_chk || T > SIZE_MAX / sizeof(uint32_t) || (uint64_t)T * K > UINT32_MAX)
            return NULL;
    }
    cptc_enc *e = calloc(1, sizeof *e);
    if (!e)
        return NULL;
    size_t ns = (size_t)1 << L, nu = ns >> K;
    e->L = L;
    e->K = K;
    e->T = T;
    e->V = malloc(ns * sizeof *e->V);
    e->idx = malloc(ns);
    e->D = malloc(ns * sizeof *e->D);
    e->M = malloc(nu * sizeof *e->M);
    e->bt = malloc((size_t)T * nu);
    e->xr = malloc(T * sizeof *e->xr);
    e->st = malloc(T * sizeof *e->st);
    if (!e->V || !e->idx || !e->D || !e->M || !e->bt || !e->xr || !e->st) {
        cptc_enc_free(e);
        return NULL;
    }
    return e;
}

void cptc_enc_free(cptc_enc *e)
{
    if (!e)
        return;
    free(e->V);
    free(e->idx);
    free(e->D);
    free(e->M);
    free(e->bt);
    free(e->xr);
    free(e->st);
    free(e);
}

void cptc_enc_set_params(cptc_enc *e, const cptc_params *p)
{
    size_t ns = (size_t)1 << e->L;
    for (size_t s = 0; s < ns; s++) {
        e->idx[s] = (uint8_t)cptc_index(p, (uint32_t)s);
        e->V[s] = cptc_lookup(p->t, e->idx[s]);
    }
}

/* ASSUMPTION: float32 path metrics, ties to the lowest index.
 * The recursion runs backward in time so that both inner loops are contiguous: with s_{t+1} =
 * (s_t >> K) | (n << (L-K)), the best continuation of s_t depends only on v = s_t >> K. */
static inline void reduce(const float *D, float *M, uint8_t *bt, size_t nu, unsigned nn)
{
    memcpy(M, D, nu * sizeof *M);
    memset(bt, 0, nu);
    for (unsigned n = 1; n < nn; n++) {
        const float *Dn = D + n * nu;
        for (size_t v = 0; v < nu; v++) {
            float d = Dn[v];
            int lt = d < M[v];
            M[v] = lt ? d : M[v];
            bt[v] = lt ? (uint8_t)n : bt[v];
        }
    }
}

static inline void add_err(float *D, const float *M, const float *V, float x, size_t nu, unsigned K)
{
    const unsigned nc = 1u << K;
    for (size_t v = 0; v < nu; v++) {
        float m = M[v];
        for (unsigned c = 0; c < nc; c++) {
            float d = x - V[(v << K) | c];
            D[(v << K) | c] = m + d * d;
        }
    }
}

static void add_err_k(float *D, const float *M, const float *V, float x, size_t nu, unsigned K)
{
    switch (K) { /* constant K lets the compiler vectorize the inner loop */
    case 1: add_err(D, M, V, x, nu, 1); break;
    case 2: add_err(D, M, V, x, nu, 2); break;
    case 3: add_err(D, M, V, x, nu, 3); break;
    case 4: add_err(D, M, V, x, nu, 4); break;
    case 5: add_err(D, M, V, x, nu, 5); break;
    default: add_err(D, M, V, x, nu, 6); break;
    }
}

float cptc_viterbi(cptc_enc *e, const float *x, long pin, uint32_t *states)
{
    const unsigned K = e->K, T = e->T, Lk = e->L - K;
    const size_t ns = (size_t)1 << e->L, nu = ns >> K;
    const uint32_t lowmask = (uint32_t)nu - 1;
    float *D = e->D;

    for (size_t s = 0; s < ns; s++) {
        float d = x[T - 1] - e->V[s];
        D[s] = (pin < 0 || (s >> K) == (size_t)pin) ? d * d : INFINITY;
    }
    for (unsigned t = T - 1; t-- > 0;) {
        reduce(D, e->M, e->bt + (size_t)t * nu, nu, 1u << K);
        add_err_k(D, e->M, e->V, x[t], nu, K);
    }
    uint32_t s0 = 0;
    float best = INFINITY;
    if (pin < 0) {
        for (size_t s = 0; s < ns; s++)
            if (D[s] < best) {
                best = D[s];
                s0 = (uint32_t)s;
            }
    } else {
        for (uint32_t n = 0; n < (1u << K); n++) {
            uint32_t s = (uint32_t)pin | (n << Lk);
            if (D[s] < best) {
                best = D[s];
                s0 = s;
            }
        }
    }
    states[0] = s0;
    for (unsigned t = 0; t + 1 < T; t++) {
        uint32_t v = states[t] >> K;
        states[t + 1] = v | ((uint32_t)e->bt[(size_t)t * nu + v] << Lk);
    }
    assert(pin < 0 || (states[0] & lowmask) == (uint32_t)pin);
    assert(pin < 0 || (states[T - 1] >> K) == (uint32_t)pin);
    (void)lowmask;
    return best;
}

float cptc_viterbi_exact_tb(cptc_enc *e, const float *x, uint32_t *states)
{
    float best = INFINITY;
    for (long pin = 0; pin < (1L << (e->L - e->K)); pin++) {
        float c = cptc_viterbi(e, x, pin, e->st);
        if (c < best) {
            best = c;
            memcpy(states, e->st, e->T * sizeof *states);
        }
    }
    return best;
}

double cptc_encode_block(cptc_enc *e, const float *x, uint8_t *buf, size_t bitoff, float *xhat,
                         uint32_t *states)
{
    const unsigned T = e->T, K = e->K, h = T / 2;
    const uint32_t lowmask = ((uint32_t)1 << (e->L - K)) - 1;
    uint32_t *st = states ? states : e->st;
    for (unsigned t = 0; t < T; t++)
        e->xr[t] = x[(t + h) % T];
    cptc_viterbi(e, e->xr, -1, st);
    /* ASSUMPTION: the seam is the block's first L-K bits, taken from the rotated path at value 0's position. */
    long pin = (long)(st[(T - h) % T] & lowmask);
    cptc_viterbi(e, x, pin, st);
    double sse = 0;
    for (unsigned t = 0; t < T; t++) {
        float v = e->V[st[t]];
        double d = (double)x[t] - v;
        sse += d * d;
        if (xhat)
            xhat[t] = v;
        if (buf)
            cptc_put_bits(buf, bitoff + (size_t)t * K, K, st[t] & ((1u << K) - 1));
    }
    return sse;
}

double cptc_encode_set(cptc_enc *e, const float *x, size_t nblk, double sum[CPTC_NIDX], double cnt[CPTC_NIDX])
{
    double sse = 0;
    uint32_t *st = malloc(e->T * sizeof *st);
    assert(st);
    for (size_t b = 0; b < nblk; b++) {
        const float *xb = x + b * e->T;
        sse += cptc_encode_block(e, xb, NULL, 0, NULL, st);
        for (unsigned t = 0; t < e->T; t++) {
            unsigned i = e->idx[st[t]];
            if (sum)
                sum[i] += xb[t];
            if (cnt)
                cnt[i] += 1;
        }
    }
    free(st);
    return sse;
}

void cptc_index_hist(const cptc_params *p, double h[CPTC_NIDX])
{
    unsigned L = cptc_depth(p->a0, p->a1);
    memset(h, 0, CPTC_NIDX * sizeof *h);
    for (uint32_t s = 0; s < (1u << L); s++)
        h[cptc_index(p, s)] += 1;
}

static double phi(double x) { return isinf(x) ? 0 : exp(-0.5 * x * x) / sqrt(2 * CPTC_PI); }
static double Phi(double x) { return 0.5 * erfc(-x / sqrt(2.0)); }

static double Phi_inv(double u)
{
    if (u <= 0)
        return -INFINITY;
    if (u >= 1)
        return INFINITY;
    double lo = -40, hi = 40;
    for (int i = 0; i < 200; i++) {
        double mid = 0.5 * (lo + hi);
        if (Phi(mid) < u)
            lo = mid;
        else
            hi = mid;
    }
    return 0.5 * (lo + hi);
}

void cptc_start_table(cptc_params *p, unsigned K)
{
    unsigned L = cptc_depth(p->a0, p->a1);
    double h[CPTC_NIDX], full[CPTC_NIDX], G0 = 0, tot = (double)(1u << L);
    cptc_index_hist(p, h);
    for (unsigned i = 0; i < CPTC_NIDX; i++) {
        double G1 = G0 + h[i] / tot;
        double a = Phi_inv(G0), b = Phi_inv(G1);
        full[i] = h[i] > 0 ? (phi(a) - phi(b)) / (G1 - G0) : (isinf(a) ? b : a);
        G0 = G1;
    }
    /* ASSUMPTION: App. A.2's garbled "p (1 + 2/n)(1 - 4^-K)" is read as a square root. */
    double n = (double)L - K + 1, scale = sqrt((1 + 2 / n) * (1 - pow(4, -(double)K)));
    for (unsigned j = 0; j < CPTC_HALF; j++)
        p->t[j] = (float)(scale * 0.5 * (full[j] - full[CPTC_NIDX - 1 - j]));
}

float cptc_snap_e2m5(float v, float scale)
{
    return cptc_e2m5_to_float(cptc_float_to_e2m5(v * scale)) / scale;
}

/* Mirrored cells j and 126-j hold +t and -t, so the pooled least-squares entry is (S_j - S_m) / (N_j + N_m).
 * ASSUMPTION: the centre cell is its own mirror (T[63] = -T[63]) and is trained to 0. */
static void lloyd_update(float *t, const double *sum, const double *cnt)
{
    for (unsigned j = 0; j < CPTC_HALF - 1; j++) {
        unsigned m = CPTC_NIDX - 1 - j;
        double n = cnt[j] + cnt[m];
        if (n > 0)
            t[j] = (float)((sum[j] - sum[m]) / n);
    }
    t[CPTC_HALF - 1] = 0;
}

double cptc_lloyd(cptc_enc *e, cptc_params *p, const float *x, size_t nblk, const cptc_lloyd_opts *o)
{
    cptc_params best = *p;
    double best_mse = INFINITY, nval = (double)nblk * e->T;
    unsigned total = o->rounds + o->damped;
    if (o->snap)
        for (unsigned j = 0; j < CPTC_HALF; j++)
            p->t[j] = cptc_snap_e2m5(p->t[j], o->scale);
    for (unsigned r = 0;; r++) {
        double sum[CPTC_NIDX] = {0}, cnt[CPTC_NIDX] = {0};
        cptc_enc_set_params(e, p);
        double mse = cptc_encode_set(e, x, nblk, sum, cnt) / nval;
        if (o->verbose)
            fprintf(stderr, "  lloyd round %3u: mse %.6f keff %.4f\n", r, mse, -0.5 * log2(mse));
        if (mse < best_mse) {
            best_mse = mse;
            best = *p;
        }
        if (r == total)
            break;
        float nt[CPTC_HALF];
        memcpy(nt, p->t, sizeof nt);
        lloyd_update(nt, sum, cnt);
        for (unsigned j = 0; j < CPTC_HALF; j++) {
            float v = r >= o->rounds ? 0.5f * (p->t[j] + nt[j]) : nt[j]; /* ASSUMPTION: damping 1/2 */
            p->t[j] = o->snap ? cptc_snap_e2m5(v, o->scale) : v;
        }
    }
    *p = best;
    cptc_enc_set_params(e, p);
    return best_mse;
}

static uint64_t splitmix64(uint64_t *x)
{
    uint64_t z = (*x += 0x9e3779b97f4a7c15ull);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    return z ^ (z >> 31);
}

void cptc_rng_seed(cptc_rng *r, uint64_t seed)
{
    for (int i = 0; i < 4; i++)
        r->s[i] = splitmix64(&seed);
    r->have = 0;
}

static uint64_t rotl(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }

uint64_t cptc_rng_u64(cptc_rng *r)
{
    uint64_t *s = r->s, res = rotl(s[1] * 5, 7) * 9, t = s[1] << 17;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = rotl(s[3], 45);
    return res;
}

double cptc_rng_normal(cptc_rng *r)
{
    if (r->have) {
        r->have = 0;
        return r->spare;
    }
    double u1 = ((cptc_rng_u64(r) >> 11) + 1) * 0x1.0p-53; /* (0, 1] */
    double u2 = (cptc_rng_u64(r) >> 11) * 0x1.0p-53;
    double rad = sqrt(-2 * log(u1));
    r->spare = rad * sin(2 * CPTC_PI * u2);
    r->have = 1;
    return rad * cos(2 * CPTC_PI * u2);
}
