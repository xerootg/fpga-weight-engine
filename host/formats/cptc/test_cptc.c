/* SPDX-License-Identifier: GPL-3.0-only */
/* Unit tests for the CPTC reference decoder and encoder. */
#include "cptc.h"
#include "cptc_enc.h"

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fails, checks;

#define CHECK(cond, ...)                                     \
    do {                                                     \
        checks++;                                            \
        if (!(cond)) {                                       \
            fails++;                                         \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            fprintf(stderr, __VA_ARGS__);                    \
            fputc('\n', stderr);                             \
        }                                                    \
    } while (0)

static cptc_rng rng;

static void random_bytes(uint8_t *b, size_t n)
{
    for (size_t i = 0; i < n; i++)
        b[i] = (uint8_t)cptc_rng_u64(&rng);
}

static void gaussian(float *x, size_t n)
{
    for (size_t i = 0; i < n; i++)
        x[i] = (float)cptc_rng_normal(&rng);
}

static void params_for(cptc_params *p, unsigned L, unsigned K)
{
    memset(p, 0, sizeof *p);
    cptc_coeffs(L, K, &p->a0, &p->a1);
    cptc_start_table(p, K);
}

/* Table 6 transcription: each pair has the depth of its row, and every L >= 7 pair has the mirror-symmetric
 * index histogram that App. A.2 says the search required. */
static void test_table6(void)
{
    for (unsigned L = 1; L <= 16; L++)
        for (unsigned k = 0; k <= 6; k++) {
            cptc_params p = {0};
            CHECK(cptc_coeffs(L, k, &p.a0, &p.a1), "coeffs L=%u k=%u", L, k);
            CHECK(cptc_depth(p.a0, p.a1) == L, "depth of L=%u k=%u pair is %u", L, k, cptc_depth(p.a0, p.a1));
            if (L < 7)
                continue;
            double h[CPTC_NIDX], tot = 0;
            cptc_index_hist(&p, h);
            int sym = 1;
            for (unsigned i = 0; i < CPTC_NIDX; i++) {
                sym &= h[i] == h[CPTC_NIDX - 1 - i];
                tot += h[i];
            }
            CHECK(sym, "histogram of L=%u k=%u pair %04X,%04X not mirror-symmetric", L, k, p.a0, p.a1);
            CHECK(tot == (double)(1u << L), "histogram total");
        }
}

/* Algorithm 1 against an independent formulation: floor division instead of shifts, full 127-entry table. */
static void test_alg1(void)
{
    for (unsigned K = 1; K <= 6; K++) {
        cptc_params p;
        params_for(&p, 16, K);
        float full[CPTC_NIDX];
        for (unsigned i = 0; i < CPTC_NIDX; i++)
            full[i] = i < 64 ? p.t[i] : -p.t[126 - i];
        int ok = 1;
        for (uint32_t q = 0; q < 65536; q++) {
            uint64_t x0 = ((uint64_t)p.a0 * q % 65536) / 1024, x1 = ((uint64_t)p.a1 * q % 65536) / 1024;
            ok &= cptc_decode_value(&p, q) == full[x0 + x1];
            ok &= cptc_decode_value(&p, q | 0xABCD0000u) == full[x0 + x1];
        }
        CHECK(ok, "Algorithm 1 mismatch at K=%u", K);
    }
    /* Depth L < 16: stream bits above the low L bits must drop out (§3.2). */
    cptc_params p;
    params_for(&p, 10, 4);
    int ok = 1;
    for (uint32_t q = 0; q < 65536; q++)
        ok &= cptc_decode_value(&p, q) == cptc_decode_value(&p, q & 0x3ff);
    CHECK(ok, "L=10 decode depends on bits above L");
}

/* Proposition 1 and App. A.3: a0 = 0, a1 = 2^(16-K), s = 6-K turns the decoder into a K-bit scalar lookup. */
static void test_scalar_embedding(void)
{
    for (unsigned K = 1; K <= 6; K++) {
        cptc_params p = {.a0 = 0, .a1 = (uint16_t)(1u << (16 - K)), .s = 6 - K};
        for (unsigned q = 0; q < (1u << K); q++)
            p.t[q] = ((float)q - (float)(1u << (K - 1))) / 8; /* INT-K ramp at scale 1/8 */
        int ok = 1;
        for (uint32_t w = 0; w < 65536; w++)
            ok &= cptc_decode_value(&p, w) == ((float)(w & ((1u << K) - 1)) - (float)(1u << (K - 1))) / 8;
        CHECK(ok, "scalar embedding K=%u", K);
        CHECK(cptc_depth(p.a0, p.a1) == K, "scalar embedding depth");
    }
}

static void test_bits_and_e2m5(void)
{
    uint8_t a[64] = {0}, b[64];
    random_bytes(b, sizeof b);
    for (size_t pos = 0; pos + 32 <= 512; pos += 13)
        for (unsigned n = 0; n <= 32; n += 5)
            cptc_put_bits(a, pos, n, cptc_get_bits(b, pos, n));
    int same = 1;
    for (size_t pos = 0; pos < 480; pos++)
        same &= cptc_get_bits(a, pos, 1) == cptc_get_bits(b, pos, 1);
    CHECK(same, "bit copy through get/put");
    uint8_t c[4] = {0x21, 0x43, 0x65, 0x87};
    CHECK(cptc_get_bits(c, 4, 8) == 0x32, "LSB-first bit order");
    CHECK(cptc_get_bits(c, 0, 32) == 0x87654321u, "little-endian words");

    int distinct = 0;
    float maxv = 0;
    for (unsigned code = 0; code < 256; code++) {
        float v = cptc_e2m5_to_float((uint8_t)code);
        if ((code & 0x7f) == 0x7f) {
            CHECK(isnan(v), "E2M5 NaN code %02X", code);
            continue;
        }
        if (code != 0x80)
            distinct++;
        maxv = fmaxf(maxv, v);
        if (code != 0x80)
            CHECK(cptc_float_to_e2m5(v) == code, "E2M5 round trip %02X", code);
    }
    CHECK(distinct == 253 && maxv == 7.75f, "E2M5: %d values, max %g (paper §5.1: 253, 7.75)", distinct, maxv);
    CHECK(cptc_e2m5_to_float(0x20) == 1.0f && cptc_e2m5_to_float(0x41) == 2.0625f &&
              cptc_e2m5_to_float(0x61) == 4.125f && cptc_e2m5_to_float(0x01) == 1.0f / 32,
          "E2M5 steps 1/32, 1/16, 1/8");
    CHECK(cptc_float_to_e2m5(100.0f) == 0x7e && cptc_float_to_e2m5(-100.0f) == 0xfe, "E2M5 saturation");
    CHECK(cptc_float_to_e2m5(7.75f) == 0x7e && cptc_float_to_e2m5(-7.75f) == 0xfe, "E2M5 exact endpoints");
    CHECK(cptc_float_to_e2m5(7.76f) == 0x7e && cptc_float_to_e2m5(-7.76f) == 0xfe, "E2M5 just past the endpoints");
    CHECK(cptc_float_to_e2m5(ldexpf(1.0f, 28)) == 0x7e && cptc_float_to_e2m5(-ldexpf(1.0f, 28)) == 0xfe,
          "E2M5 saturation at +-2^28 (candidate distances all round equal)");
    CHECK(cptc_float_to_e2m5(FLT_MAX) == 0x7e && cptc_float_to_e2m5(-FLT_MAX) == 0xfe, "E2M5 saturation at FLT_MAX");
    CHECK(cptc_float_to_e2m5(INFINITY) == 0x7e && cptc_float_to_e2m5(-INFINITY) == 0xfe, "E2M5 saturation at +-inf");
    CHECK(cptc_float_to_e2m5(NAN) == 0x7f && cptc_float_to_e2m5(-NAN) == 0x7f && isnan(cptc_e2m5_to_float(0x7f)),
          "E2M5 NaN encodes as the NaN code 0x7F");
    CHECK(cptc_float_to_e2m5(0.0f) == 0x00 && cptc_float_to_e2m5(-0.0f) == 0x00, "E2M5 signed zero");
}

/* Tail-biting windows: window t is bits [tK, tK+16) of b || b[0 .. 15-K]. */
static void test_tailbiting_windows(void)
{
    for (unsigned K = 1; K <= 6; K++) {
        const unsigned T = 256;
        size_t nbits = (size_t)T * K;
        uint8_t buf[256 * 6 / 8 + 8];
        random_bytes(buf, sizeof buf);
        uint8_t ext[sizeof buf * 8 + 16];
        for (size_t k = 0; k < nbits + 16 - K; k++)
            ext[k] = (uint8_t)cptc_get_bits(buf, 8 + (k < nbits ? k : k - nbits), 1);
        int ok = 1, wraps = 0;
        for (unsigned t = 0; t < T; t++) {
            uint32_t w = 0;
            for (unsigned k = 0; k < 16; k++)
                w |= (uint32_t)ext[(size_t)t * K + k] << k;
            ok &= cptc_block_window(K, T, buf, 8, t) == w;
            wraps += (size_t)t * K + 16 > nbits;
        }
        CHECK(ok, "tail-biting windows K=%u", K);
        CHECK(wraps == (int)((16 - K + K - 1) / K), "K=%u: %d windows wrap, expected ceil((16-K)/K)", K, wraps);
        /* The last window is the block's last K bits under the block's first 16 - K bits. */
        uint32_t last = cptc_get_bits(buf, 8 + nbits - K, K) | (cptc_get_bits(buf, 8, 16 - K) << K);
        CHECK(cptc_block_window(K, T, buf, 8, T - 1) == last, "K=%u last window", K);
    }
}

/* Lanes fed 32-byte beats reproduce Algorithm 2, from the stream start and from every beat offset. */
static void test_lanes(void)
{
    enum { T = 256, NBLK = 3 };
    for (unsigned K = 1; K <= 6; K++) {
        cptc_params p;
        params_for(&p, 16, K);
        size_t blkbits = (size_t)T * K, nbeats = blkbits / 256;
        uint8_t *buf = malloc(NBLK * blkbits / 8);
        random_bytes(buf, NBLK * blkbits / 8);
        float ref[NBLK][T], out[T + 300];

        for (unsigned b = 0; b < NBLK; b++)
            cptc_decode_block(&p, K, T, buf, b * blkbits, ref[b]);

        /* One lane over the whole stream, block after block. */
        cptc_lane ln;
        cptc_lane_init(&ln, &p, K, 0, 0);
        int ok = 1;
        for (unsigned b = 0; b < NBLK; b++) {
            size_t e = 0;
            for (size_t j = 0; j < nbeats; j++)
                e += cptc_lane_push_beat(&ln, buf + (b * blkbits + 256 * j) / 8, out + e);
            e += cptc_lane_finish_block(&ln, cptc_get_bits(buf, b * blkbits, 16 - K), out + e);
            ok &= e == T && memcmp(out, ref[b], sizeof ref[b]) == 0;
        }
        CHECK(ok, "K=%u sequential lane != Algorithm 2", K);

        /* Pushing odd-sized chunks gives the same values. */
        cptc_lane_init(&ln, &p, K, 0, 0);
        size_t e = 0, pos = 0;
        while (pos < blkbits) {
            unsigned n = (unsigned)(pos + 7 <= blkbits ? 7 : blkbits - pos);
            e += cptc_lane_push(&ln, cptc_get_bits(buf, pos, n), n, out + e);
            pos += n;
        }
        e += cptc_lane_finish_block(&ln, cptc_get_bits(buf, 0, 16 - K), out + e);
        CHECK(e == T && memcmp(out, ref[0], sizeof ref[0]) == 0, "K=%u 7-bit pushes", K);

        /* A lane started at beat j with the carried-over bits matches the sequential decode, and its starting
         * register equals the sequential lane's register at that beat boundary. */
        for (unsigned b = 0; b < NBLK; b++) {
            cptc_lane seq;
            cptc_lane_init(&seq, &p, K, 0, 0);
            for (size_t j = 0; j < nbeats; j++) {
                size_t bitpos = 256 * j, t0;
                unsigned c = cptc_lane_carry_bits(K, bitpos, &t0);
                uint32_t carry = c ? cptc_get_bits(buf, b * blkbits + bitpos - c, c) : 0;
                CHECK(seq.n == c && (uint32_t)seq.reg == carry, "K=%u beat %zu: carry != sequential state", K, j);
                CHECK(j == 0 || (c >= 16 - K && c < 16), "K=%u carry %u bits", K, c);
                CHECK(256 % K || j == 0 || c == 16 - K, "K=%u divides 256: carry should be 16-K", K);

                cptc_lane mid;
                cptc_lane_init(&mid, &p, K, carry, c);
                size_t m = 0;
                for (size_t jj = j; jj < nbeats; jj++)
                    m += cptc_lane_push_beat(&mid, buf + (b * blkbits + 256 * jj) / 8, out + m);
                m += cptc_lane_finish_block(&mid, cptc_get_bits(buf, b * blkbits, 16 - K), out + m);
                CHECK(m == T - t0 && memcmp(out, ref[b] + t0, m * sizeof(float)) == 0,
                      "K=%u block %u beat %zu: mid-stream lane mismatch", K, b, j);

                float tmp[300];
                cptc_lane_push_beat(&seq, buf + (b * blkbits + 256 * j) / 8, tmp);
            }
        }
        free(buf);
    }
}

/* Brute force over every bit string: the free Viterbi pass and the exhaustive tail-biting search are optimal,
 * and the two-pass encoder is never better than the optimum. */
static void test_viterbi_bruteforce(void)
{
    const unsigned L = 8, K = 2, T = 8;
    cptc_params p;
    params_for(&p, L, 4);
    cptc_enc *e = cptc_enc_new(L, K, T);
    cptc_enc_set_params(e, &p);
    float x[T], v[1 << L];
    for (unsigned s = 0; s < (1u << L); s++)
        v[s] = cptc_decode_value(&p, s);
    for (int trial = 0; trial < 3; trial++) {
        gaussian(x, T);
        uint32_t st[T];
        double best_free = INFINITY, best_tb = INFINITY;
        unsigned nfree = (T - 1) * K + L, ntb = T * K;
        for (uint32_t w = 0; w < (1u << nfree); w++) {
            double c = 0;
            for (unsigned t = 0; t < T; t++) {
                double d = x[t] - v[(w >> (t * K)) & ((1u << L) - 1)];
                c += d * d;
            }
            best_free = fmin(best_free, c);
        }
        for (uint32_t w = 0; w < (1u << ntb); w++) {
            uint64_t ext = w | ((uint64_t)w << ntb);
            double c = 0;
            for (unsigned t = 0; t < T; t++) {
                double d = x[t] - v[(ext >> (t * K)) & ((1u << L) - 1)];
                c += d * d;
            }
            best_tb = fmin(best_tb, c);
        }
        float vf = cptc_viterbi(e, x, -1, st);
        CHECK(fabs(vf - best_free) < 1e-4, "free Viterbi %g vs brute force %g", vf, best_free);
        float vt = cptc_viterbi_exact_tb(e, x, st);
        CHECK(fabs(vt - best_tb) < 1e-4, "exact tail-biting %g vs brute force %g", vt, best_tb);
        uint8_t buf[8] = {0};
        float xhat[T], dec[T];
        double two = cptc_encode_block(e, x, buf, 0, xhat, st);
        CHECK(two >= best_tb - 1e-4, "two-pass %g below optimum %g", two, best_tb);
        cptc_decode_block(&p, K, T, buf, 0, dec);
        CHECK(memcmp(dec, xhat, sizeof dec) == 0, "small-block round trip");
    }
    cptc_enc_free(e);
}

/* The two-pass seam choice against the exact tail-biting optimum (all 2^(L-K) seams) at L = 12, T = 256, the
 * setting of QTIP's Table 2 (arXiv:2406.11235), which reports the two as nearly equal. */
static void test_twopass_vs_exact(void)
{
    enum { T = 256, NBLK = 4 };
    const unsigned L = 12, K = 4;
    cptc_params p;
    params_for(&p, L, K);
    cptc_enc *e = cptc_enc_new(L, K, T);
    cptc_enc_set_params(e, &p);
    float x[T];
    uint32_t st[T];
    double two = 0, exact = 0;
    for (int b = 0; b < NBLK; b++) {
        gaussian(x, T);
        double c2 = cptc_encode_block(e, x, NULL, 0, NULL, st);
        double ce = cptc_viterbi_exact_tb(e, x, st);
        CHECK(c2 >= ce - 1e-4, "two-pass %g below exact optimum %g", c2, ce);
        two += c2;
        exact += ce;
    }
    CHECK(two <= exact * 1.01, "two-pass MSE %g more than 1%% above exact %g", two / (NBLK * T), exact / (NBLK * T));
    printf("  tail-biting L=%u K=%u: two-pass MSE %.6f, exact %.6f (%d blocks)\n", L, K, two / (NBLK * T),
           exact / (NBLK * T), NBLK);
    cptc_enc_free(e);
}

/* Encode Gaussian blocks at L = 16, decode with Algorithm 2 and with beat lanes, compare. */
static void test_roundtrip(void)
{
    enum { T = 256, NBLK = 2 };
    for (unsigned K = 2; K <= 4; K++) {
        cptc_params p;
        params_for(&p, 16, K);
        cptc_enc *e = cptc_enc_new(16, K, T);
        cptc_enc_set_params(e, &p);
        size_t blkbits = (size_t)T * K;
        uint8_t *buf = calloc(NBLK * blkbits / 8, 1);
        float x[NBLK * T], xhat[NBLK * T], dec[T], lane_out[T + 300];
        uint32_t st[T];
        gaussian(x, NBLK * T);
        double sse = 0;
        for (unsigned b = 0; b < NBLK; b++) {
            double s = cptc_encode_block(e, x + b * T, buf, b * blkbits, xhat + b * T, st);
            sse += s;
            cptc_decode_block(&p, K, T, buf, b * blkbits, dec);
            CHECK(memcmp(dec, xhat + b * T, sizeof dec) == 0, "K=%u block %u: decode != encoder output", K, b);
            double s2 = 0;
            for (unsigned t = 0; t < T; t++)
                s2 += ((double)x[b * T + t] - dec[t]) * ((double)x[b * T + t] - dec[t]);
            CHECK(s2 == s, "K=%u: decoded SSE %g != encoder SSE %g", K, s2, s);

            /* The tail-biting seam: s_0's low L-K bits are the bits s_{T-1} carries past the block end. */
            CHECK((st[0] & ((1u << (16 - K)) - 1)) == st[T - 1] >> K, "K=%u seam not closed", K);

            cptc_lane ln;
            cptc_lane_init(&ln, &p, K, 0, 0);
            size_t n = 0;
            for (size_t j = 0; j < blkbits / 256; j++)
                n += cptc_lane_push_beat(&ln, buf + (b * blkbits + 256 * j) / 8, lane_out + n);
            n += cptc_lane_finish_block(&ln, cptc_get_bits(buf, b * blkbits, 16 - K), lane_out + n);
            CHECK(n == T && memcmp(lane_out, dec, sizeof dec) == 0, "K=%u lane != Algorithm 2 on encoded data", K);

            /* Re-encoding the reconstruction through its own seam costs nothing. */
            uint32_t st2[T];
            float c = cptc_viterbi(e, xhat + b * T, (long)(st[0] & ((1u << (16 - K)) - 1)), st2);
            CHECK(c == 0, "K=%u re-encode of decoded block costs %g", K, c);
        }
        double mse = sse / (NBLK * T);
        CHECK(mse < pow(4, -(double)K) * 1.25, "K=%u MSE %g implausibly high", K, mse);
        printf("  round trip K=%u: %d blocks, MSE %.5f (Keff %.3f, start table, %d samples)\n", K, NBLK, mse,
               -0.5 * log2(mse), NBLK * T);
        free(buf);
        cptc_enc_free(e);
    }
}


static void test_enc_new_limits(void)
{
    /* T * K must fit the 32-bit block bit count; T must not wrap the backtrace size (T * nu bytes). */
    CHECK(cptc_enc_new(16, 6, 0xFFFFFFFFu) == NULL, "T * K beyond 32 bits accepted\n");
    if (sizeof(size_t) <= 4) /* only there can T * nu wrap; on 64-bit hosts the call would ask for ~128 TiB */
        CHECK(cptc_enc_new(16, 1, 0xFFFFFFFFu) == NULL, "T * nu wrap accepted on a 32-bit host\n");
    cptc_enc *e = cptc_enc_new(16, 4, 256);
    CHECK(e != NULL, "the paper's L = 16, K = 4, T = 256 rejected\n");
    cptc_enc_free(e);
}

int main(void)
{
    cptc_rng_seed(&rng, 12345);
    test_table6();
    test_alg1();
    test_scalar_embedding();
    test_bits_and_e2m5();
    test_tailbiting_windows();
    test_lanes();
    test_viterbi_bruteforce();
    test_twopass_vs_exact();
    test_roundtrip();
    test_enc_new_limits();
    printf("%d checks, %d failures\n", checks, fails);
    return fails != 0;
}
