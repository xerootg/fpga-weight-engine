// maskgemv: does skipping input-column blocks of a 4-bit GEMV turn byte savings into time on this CPU?
// Format: Q4_0-like blocks (32 weights, 4-bit, one fp32 scale here for simplicity: 20 B per block = 5 bpw)
// and Q8_0-like (32 int8 + fp32 scale = 36 B). Activations int8 per 32-block (like ggml's q8_0 path).
// Layouts:
//   row  : row-major like ggml (each output row = K/32 blocks). Masked = skip block j in every row (strided).
//   col  : input-block-major: chunk j holds block j of all M rows contiguously. Masked = skip whole chunks.
// usage: maskgemv <q4|q8> <k_in> <m> <threads> <keep_list e.g. 1,0.79,0.68,0.5> [reps]
// Build: gcc -O3 -march=native -fopenmp maskgemv.c -o maskgemv
#include <immintrin.h>
#include <omp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

typedef struct { float d; uint8_t q[16]; } bq4;   // 20 B
typedef struct { float d; int8_t q[32]; } bq8;    // 36 B

static inline int32_t hsum8(__m256i v) {
    __m128i s = _mm_add_epi32(_mm256_castsi256_si128(v), _mm256_extracti128_si256(v, 1));
    s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0x4e)); s = _mm_add_epi32(s, _mm_shuffle_epi32(s, 0xb1));
    return _mm_cvtsi128_si32(s);
}
// dot of one weight block with one activation block (int8 x, scale dx)
static inline float dot_q4(const bq4 * w, const int8_t * x) {
    __m128i raw = _mm_loadu_si128((const __m128i *) w->q);
    __m256i nib = _mm256_and_si256(_mm256_set_m128i(_mm_srli_epi16(raw, 4), raw), _mm256_set1_epi8(15));
    nib = _mm256_sub_epi8(nib, _mm256_set1_epi8(8));
    __m256i xv = _mm256_loadu_si256((const __m256i *) x);
    __m256i p = _mm256_maddubs_epi16(_mm256_sign_epi8(nib, nib), _mm256_sign_epi8(xv, nib));
    p = _mm256_madd_epi16(p, _mm256_set1_epi16(1));
    return w->d * (float) hsum8(p);
}
static inline float dot_q8(const bq8 * w, const int8_t * x) {
    __m256i wv = _mm256_loadu_si256((const __m256i *) w->q), xv = _mm256_loadu_si256((const __m256i *) x);
    __m256i p = _mm256_maddubs_epi16(_mm256_sign_epi8(wv, wv), _mm256_sign_epi8(xv, wv));
    p = _mm256_madd_epi16(p, _mm256_set1_epi16(1));
    return w->d * (float) hsum8(p);
}

int main(int argc, char ** argv) {
    if (argc < 6) { fprintf(stderr, "usage\n"); return 1; }
    const int q8 = strcmp(argv[1], "q8") == 0;
    const long K = atol(argv[2]), M = atol(argv[3]); const int nth = atoi(argv[4]);
    const int reps = argc > 6 ? atoi(argv[6]) : 9;
    const long NB = K / 32; const size_t bs = q8 ? sizeof(bq8) : sizeof(bq4);
    omp_set_num_threads(nth);
    // several copies so the working set is far beyond L3
    const size_t one = (size_t) NB * M * bs; const int C = (int) (400e6 / one) + 1;
    uint8_t ** Wr = malloc(sizeof(void *) * C), ** Wc = malloc(sizeof(void *) * C);
    for (int c = 0; c < C; c++) {
        Wr[c] = aligned_alloc(64, (one + 63) / 64 * 64); Wc[c] = aligned_alloc(64, (one + 63) / 64 * 64);
        #pragma omp parallel for
        for (long i = 0; i < (long) one; i++) { Wr[c][i] = (uint8_t) (i * 2654435761u >> 13); Wc[c][i] = Wr[c][i]; }
        // keep scales sane
        for (long b = 0; b < NB * M; b++) { ((float *) (Wr[c] + b * bs))[0] = 1e-3f; ((float *) (Wc[c] + b * bs))[0] = 1e-3f; }
    }
    int8_t * x = aligned_alloc(64, K); float * dx = malloc(sizeof(float) * NB);
    for (long i = 0; i < K; i++) x[i] = (int8_t) ((i * 7919) % 255 - 127);
    for (long j = 0; j < NB; j++) dx[j] = 1e-2f;
    float * y = aligned_alloc(64, sizeof(float) * M);
    int * act = malloc(sizeof(int) * NB);
    char * keeplist = argv[5];
    for (char * tok = strtok(keeplist, ","); tok; tok = strtok(NULL, ",")) {
        const double keep = atof(tok);
        // random block mask with the requested kept fraction (same mask for every row)
        long nk = 0; srand(7);
        int * perm = malloc(sizeof(int) * NB);
        for (long j = 0; j < NB; j++) perm[j] = j;
        for (long j = NB - 1; j > 0; j--) { long r = rand() % (j + 1); int t = perm[j]; perm[j] = perm[r]; perm[r] = t; }
        const long kk = (long) (keep * NB + 0.5);
        char * on = calloc(NB, 1); for (long j = 0; j < kk; j++) on[perm[j]] = 1;
        for (long j = 0; j < NB; j++) if (on[j]) act[nk++] = j;
        for (int lay = 0; lay < 2; lay++) {
            double best = 1e9, tt[64]; int nt = 0;
            for (int r = 0; r < reps + 1; r++) {
                double t0 = now();
                for (int c = 0; c < C; c++) {
                    if (lay == 0) {   // row-major, skip block j within each row
                        const uint8_t * W = Wr[c];
                        #pragma omp parallel for schedule(static)
                        for (long m = 0; m < M; m++) {
                            float s = 0; const uint8_t * row = W + (size_t) m * NB * bs;
                            for (long a = 0; a < nk; a++) { const long j = act[a];
                                s += dx[j] * (q8 ? dot_q8((const bq8 *) (row + j * bs), x + j * 32) : dot_q4((const bq4 *) (row + j * bs), x + j * 32)); }
                            y[m] = s;
                        }
                    } else {          // input-block-major: chunk j = block j of all rows
                        const uint8_t * W = Wc[c];
                        #pragma omp parallel
                        {
                            const int t = omp_get_thread_num(), T = omp_get_num_threads();
                            const long m0 = M * t / T, m1 = M * (t + 1) / T;
                            for (long m = m0; m < m1; m++) y[m] = 0;
                            for (long a = 0; a < nk; a++) { const long j = act[a]; const uint8_t * ch = W + (size_t) j * M * bs;
                                const float dj = dx[j]; const int8_t * xj = x + j * 32;
                                for (long m = m0; m < m1; m++)
                                    y[m] += dj * (q8 ? dot_q8((const bq8 *) (ch + m * bs), xj) : dot_q4((const bq4 *) (ch + m * bs), xj)); }
                        }
                    }
                }
                double dt = (now() - t0) / C * 1e3;
                if (r > 0) tt[nt++] = dt;
                if (r > 0 && dt < best) best = dt;
            }
            // median
            for (int i = 0; i < nt; i++) for (int k2 = i + 1; k2 < nt; k2++) if (tt[k2] < tt[i]) { double z = tt[i]; tt[i] = tt[k2]; tt[k2] = z; }
            const double med = tt[nt / 2];
            printf("%s,%ld,%ld,%d,%s,%.3f,%.4f,%.4f,%.2f\n", q8 ? "q8" : "q4", K, M, nth, lay ? "col" : "row", (double) nk / NB, med, best,
                   one * ((double) nk / NB) / (med * 1e-3) / 1e9);
            fflush(stdout);
        }
        free(perm); free(on);
    }
    return 0;
}
