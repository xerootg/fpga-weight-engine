// kcol: IQ4_XS x Q8_K matmul microbenchmark, one ffn_up-sized matrix, K activation columns.
// Compares "decode once, dot K columns" (weights decoded into registers once per 64 values, reused for every
// column) against "decode per column" (what ggml's vec_dot path does for K < 8). Same AVX2 arithmetic as
// ggml's ggml_vec_dot_iq4_xs_q8_K. Build: gcc -O3 -march=native -fopenmp kcol.c -o kcol -lm
// SPDX-License-Identifier: GPL-3.0-only
#include <immintrin.h>
#include <omp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <math.h>

#define QK_K 256
typedef struct { uint16_t d; uint16_t scales_h; uint8_t scales_l[QK_K/64]; uint8_t qs[QK_K/2]; } block_iq4_xs; // 136 B
typedef struct { float d; int8_t qs[QK_K]; int16_t bsums[QK_K/16]; } block_q8_K;
static const int8_t kvalues[16] = {-127,-104,-83,-65,-49,-35,-22,-10,1,13,25,38,53,69,89,113};

static float h2f(uint16_t h) { return _cvtsh_ss(h); }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec*1e-9; }

static float ref_dot(int nb, const block_iq4_xs *x, const block_q8_K *y) {
    float s = 0;
    for (int i = 0; i < nb; i++) {
        float d = h2f(x[i].d) * y[i].d; const uint8_t *qs = x[i].qs; const int8_t *q8 = y[i].qs;
        for (int ib = 0; ib < 8; ib++) {
            int ls = ((x[i].scales_l[ib/2] >> 4*(ib%2)) & 0xf) | (((x[i].scales_h >> 2*ib) & 3) << 4);
            int sum = 0;
            for (int j = 0; j < 16; j++) { sum += kvalues[qs[j] & 0xf]*q8[j] + kvalues[qs[j] >> 4]*q8[j+16]; }
            s += d * (ls - 32) * sum; qs += 16; q8 += 32;
        }
    }
    return s;
}

static inline __m256i mul_add_epi8(__m256i x, __m256i y) {
    return _mm256_maddubs_epi16(_mm256_sign_epi8(x, x), _mm256_sign_epi8(y, x));
}

// K columns, decode once. out[c] = row . col c
#define DEF_KCOL(K) \
static void dot_k##K(int nb, const block_iq4_xs *x, const block_q8_K *const *y, float *out) { \
    const __m128i values128 = _mm_loadu_si128((const __m128i *) kvalues); \
    const __m128i m4b = _mm_set1_epi8(0x0f); \
    __m256 acc[K]; for (int c = 0; c < K; c++) acc[c] = _mm256_setzero_ps(); \
    for (int ibl = 0; ibl < nb; ibl++) { \
        const uint8_t *qs = x[ibl].qs; uint16_t sh = x[ibl].scales_h; \
        const float dx = h2f(x[ibl].d); \
        __m256i sumi[K]; for (int c = 0; c < K; c++) sumi[c] = _mm256_setzero_si256(); \
        for (int ib = 0; ib < 8; ib += 2) { \
            const __m128i q4bits_1 = _mm_loadu_si128((const __m128i *) qs); qs += 16; \
            const __m128i q4bits_2 = _mm_loadu_si128((const __m128i *) qs); qs += 16; \
            const __m256i q4b_1 = _mm256_set_m128i(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(q4bits_1, 4), m4b)), \
                                                   _mm_shuffle_epi8(values128, _mm_and_si128(q4bits_1, m4b))); \
            const __m256i q4b_2 = _mm256_set_m128i(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(q4bits_2, 4), m4b)), \
                                                   _mm_shuffle_epi8(values128, _mm_and_si128(q4bits_2, m4b))); \
            const int16_t ls1 = ((x[ibl].scales_l[ib/2] & 0xf) | ((sh << 4) & 0x30)) - 32; \
            const int16_t ls2 = ((x[ibl].scales_l[ib/2] >> 4) | ((sh << 2) & 0x30)) - 32; \
            sh >>= 4; \
            const __m256i s1 = _mm256_set1_epi16(ls1), s2 = _mm256_set1_epi16(ls2); \
            const __m256i a1 = _mm256_sign_epi8(q4b_1, q4b_1), a2 = _mm256_sign_epi8(q4b_2, q4b_2); \
            for (int c = 0; c < K; c++) { \
                const int8_t *q8 = y[c][ibl].qs + ib*32; \
                const __m256i q8b_1 = _mm256_loadu_si256((const __m256i *) q8); \
                const __m256i q8b_2 = _mm256_loadu_si256((const __m256i *) (q8 + 32)); \
                const __m256i p16_1 = _mm256_maddubs_epi16(a1, _mm256_sign_epi8(q8b_1, q4b_1)); \
                const __m256i p16_2 = _mm256_maddubs_epi16(a2, _mm256_sign_epi8(q8b_2, q4b_2)); \
                sumi[c] = _mm256_add_epi32(sumi[c], _mm256_add_epi32(_mm256_madd_epi16(p16_1, s1), _mm256_madd_epi16(p16_2, s2))); \
            } \
        } \
        for (int c = 0; c < K; c++) \
            acc[c] = _mm256_fmadd_ps(_mm256_set1_ps(dx * y[c][ibl].d), _mm256_cvtepi32_ps(sumi[c]), acc[c]); \
    } \
    for (int c = 0; c < K; c++) { \
        __m128 r = _mm_add_ps(_mm256_castps256_ps128(acc[c]), _mm256_extractf128_ps(acc[c], 1)); \
        r = _mm_hadd_ps(r, r); r = _mm_hadd_ps(r, r); out[c] = _mm_cvtss_f32(r); \
    } \
}
DEF_KCOL(1) DEF_KCOL(2) DEF_KCOL(4) DEF_KCOL(8) DEF_KCOL(16)


// AVX-VNNI variant: weights decoded once per 64 values to int16 with the 6-bit sub-block scale folded in,
// activations pre-widened to int16 once per call; per column 4 x VPDPWSSD per 64 values (no sign/maddubs/madd).
#define DEF_KCOLW(K) \
static void dotw_k##K(int nb, const block_iq4_xs *x, const int16_t *const *y16, const float *const *yd, float *out) { \
    const __m128i values128 = _mm_loadu_si128((const __m128i *) kvalues); \
    const __m128i m4b = _mm_set1_epi8(0x0f); \
    __m256 acc[K]; for (int c = 0; c < K; c++) acc[c] = _mm256_setzero_ps(); \
    for (int ibl = 0; ibl < nb; ibl++) { \
        const uint8_t *qs = x[ibl].qs; uint16_t sh = x[ibl].scales_h; \
        const float dx = h2f(x[ibl].d); \
        __m256i sumi[K]; for (int c = 0; c < K; c++) sumi[c] = _mm256_setzero_si256(); \
        for (int ib = 0; ib < 8; ib += 2) { \
            const __m128i b1 = _mm_loadu_si128((const __m128i *) qs); qs += 16; \
            const __m128i b2 = _mm_loadu_si128((const __m128i *) qs); qs += 16; \
            const int16_t ls1 = ((x[ibl].scales_l[ib/2] & 0xf) | ((sh << 4) & 0x30)) - 32; \
            const int16_t ls2 = ((x[ibl].scales_l[ib/2] >> 4) | ((sh << 2) & 0x30)) - 32; \
            sh >>= 4; \
            const __m256i s1 = _mm256_set1_epi16(ls1), s2 = _mm256_set1_epi16(ls2); \
            /* sub-block ib: values 0..15 = low nibbles, 16..31 = high nibbles */ \
            const __m256i w0 = _mm256_mullo_epi16(s1, _mm256_cvtepi8_epi16(_mm_shuffle_epi8(values128, _mm_and_si128(b1, m4b)))); \
            const __m256i w1 = _mm256_mullo_epi16(s1, _mm256_cvtepi8_epi16(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(b1, 4), m4b)))); \
            const __m256i w2 = _mm256_mullo_epi16(s2, _mm256_cvtepi8_epi16(_mm_shuffle_epi8(values128, _mm_and_si128(b2, m4b)))); \
            const __m256i w3 = _mm256_mullo_epi16(s2, _mm256_cvtepi8_epi16(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(b2, 4), m4b)))); \
            for (int c = 0; c < K; c++) { \
                const int16_t *q = y16[c] + (size_t) ibl*QK_K + ib*32; \
                __m256i a = sumi[c]; \
                a = _mm256_dpwssd_avx_epi32(a, w0, _mm256_loadu_si256((const __m256i *) (q +  0))); \
                a = _mm256_dpwssd_avx_epi32(a, w1, _mm256_loadu_si256((const __m256i *) (q + 16))); \
                a = _mm256_dpwssd_avx_epi32(a, w2, _mm256_loadu_si256((const __m256i *) (q + 32))); \
                a = _mm256_dpwssd_avx_epi32(a, w3, _mm256_loadu_si256((const __m256i *) (q + 48))); \
                sumi[c] = a; \
            } \
        } \
        for (int c = 0; c < K; c++) \
            acc[c] = _mm256_fmadd_ps(_mm256_set1_ps(dx * yd[c][ibl]), _mm256_cvtepi32_ps(sumi[c]), acc[c]); \
    } \
    for (int c = 0; c < K; c++) { \
        __m128 r = _mm_add_ps(_mm256_castps256_ps128(acc[c]), _mm256_extractf128_ps(acc[c], 1)); \
        r = _mm_hadd_ps(r, r); r = _mm_hadd_ps(r, r); out[c] = _mm_cvtss_f32(r); \
    } \
}
DEF_KCOLW(1) DEF_KCOLW(2) DEF_KCOLW(4) DEF_KCOLW(8) DEF_KCOLW(16)
typedef void (*wfn)(int, const block_iq4_xs *, const int16_t *const *, const float *const *, float *);

typedef void (*kfn)(int, const block_iq4_xs *, const block_q8_K *const *, float *);

int main(int argc, char **argv) {
    const int M = argc > 1 ? atoi(argv[1]) : 17408, N = argc > 2 ? atoi(argv[2]) : 5120, iters = argc > 3 ? atoi(argv[3]) : 15;
    const int nb = N / QK_K;
    block_iq4_xs *W = aligned_alloc(64, (size_t) M * nb * sizeof(block_iq4_xs));
    srand(1);
    for (size_t i = 0; i < (size_t) M * nb; i++) {
        W[i].d = _cvtss_sh(0.001f * (1 + rand() % 7), 0); W[i].scales_h = rand();
        for (int j = 0; j < 4; j++) W[i].scales_l[j] = rand();
        for (int j = 0; j < 128; j++) W[i].qs[j] = rand();
    }
    block_q8_K *Y[16];
    for (int c = 0; c < 16; c++) {
        Y[c] = aligned_alloc(64, nb * sizeof(block_q8_K));
        for (int i = 0; i < nb; i++) { Y[c][i].d = 0.01f; for (int j = 0; j < 256; j++) Y[c][i].qs[j] = (rand() % 255) - 127; }
    }
    int16_t *Y16[16]; float *YD[16];
    for (int c = 0; c < 16; c++) {
        Y16[c] = aligned_alloc(64, (size_t) nb * QK_K * sizeof(int16_t)); YD[c] = malloc(nb * sizeof(float));
        for (int i = 0; i < nb; i++) { YD[c][i] = Y[c][i].d; for (int j = 0; j < QK_K; j++) Y16[c][(size_t) i*QK_K + j] = Y[c][i].qs[j]; }
    }
    float *out = aligned_alloc(64, (size_t) M * 16 * sizeof(float));
    // correctness: k16 vs scalar on a few rows
    double maxrel = 0;
    for (int r = 0; r < 64; r++) {
        float o[16]; dot_k16(nb, W + (size_t) r * nb, (const block_q8_K *const *) Y, o);
        float ow[16]; dotw_k16(nb, W + (size_t) r * nb, (const int16_t *const *) Y16, (const float *const *) YD, ow);
        for (int c = 0; c < 16; c++) { double rw = fabsf(ow[c]-o[c]) / (fabsf(o[c]) + 1e-3); if (rw > maxrel) maxrel = rw; }
        for (int c = 0; c < 16; c++) { float e = ref_dot(nb, W + (size_t) r * nb, Y[c]); double rel = fabsf(o[c]-e) / (fabsf(e) + 1e-3); if (rel > maxrel) maxrel = rel; }
    }
    printf("# M=%d N=%d bytes=%.1f MB threads=%d maxrel_err=%.2e\n", M, N, (double) M*nb*sizeof(block_iq4_xs)/1e6, omp_get_max_threads(), maxrel);
    printf("mode,K,ms_median,ms_min,ms_per_col,GBps\n");
    const int Ks[5] = {1, 2, 4, 8, 16}; kfn fns[5] = {dot_k1, dot_k2, dot_k4, dot_k8, dot_k16}; wfn wfns[5] = {dotw_k1, dotw_k2, dotw_k4, dotw_k8, dotw_k16};
    for (int mode = 0; mode < 3; mode++) {          // 0 = decode once (k-column kernel), 1 = per column (K x dot_k1), 2 = decode once, int16 VNNI
        for (int ki = 0; ki < 5; ki++) {
            const int K = Ks[ki];
            double ts[64];
            { _Pragma("omp parallel for schedule(dynamic, 64)") for (int r = 0; r < M; r++) dot_k1(nb, W + (size_t) r * nb, (const block_q8_K *const *) Y, out + (size_t) r * 16); }
            for (int it = 0; it < iters; it++) {
                double t0 = now();
                #pragma omp parallel for schedule(dynamic, 64)
                for (int r = 0; r < M; r++) {
                    const block_iq4_xs *row = W + (size_t) r * nb;
                    if (mode == 2) wfns[ki](nb, row, (const int16_t *const *) Y16, (const float *const *) YD, out + (size_t) r * 16);
                    else if (mode == 0) fns[ki](nb, row, (const block_q8_K *const *) Y, out + (size_t) r * 16);
                    else for (int c = 0; c < K; c++) dot_k1(nb, row, (const block_q8_K *const *) &Y[c], out + (size_t) r * 16 + c);
                }
                ts[it] = now() - t0;
            }
            for (int i = 0; i < iters; i++) for (int j = i + 1; j < iters; j++) if (ts[j] < ts[i]) { double t = ts[i]; ts[i] = ts[j]; ts[j] = t; }
            double med = ts[iters/2] * 1e3;
            static double base[3];
            if (K == 1) base[mode] = med;
            printf("%s,%d,%.3f,%.3f,%.3f,%.1f\n", mode == 0 ? "decode_once" : mode == 1 ? "per_column" : "once_vnni16", K, med, ts[0]*1e3,
                   K > 1 ? (med - base[mode]) / (K - 1) : 0.0, (double) M*nb*sizeof(block_iq4_xs)/1e6 / med);
        }
    }
    return 0;
}
