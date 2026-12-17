import sys
p = sys.argv[1]
s = open(p).read()
kern = r'''
// ---- lab lookup round 1 (local experiment, GGML_KCOL=1): IQ4_XS x Q8_K for 2..7 columns, weights decoded once
// per 64 values and dotted into every column (the vec_dot path redoes the decode per column; the tiled path pads to
// 16 columns). Same AVX2 arithmetic as ggml_vec_dot_iq4_xs_q8_K, so a column's result differs from vec_dot only by
// float summation order across blocks (it is the same order here: per-block int sums, then one fma per block).
#if defined(__AVX2__)
#include "ggml-common.h"
static int ggml_kcol_enabled(void) {
    static int on = -1;
    if (on < 0) { const char * e = getenv("GGML_KCOL"); on = e != NULL && atoi(e) > 0 ? atoi(e) : 0; }
    return on;
}
#define KCOL_DEF(K) \
static void kcol_iq4xs_##K(int nb, const block_iq4_xs * x, const char * y0, size_t ys, float * out, size_t os) { \
    const __m128i values128 = _mm_loadu_si128((const __m128i *) kvalues_iq4nl); \
    const __m128i m4b = _mm_set1_epi8(0x0f); \
    __m256 acc[K]; for (int c = 0; c < K; c++) acc[c] = _mm256_setzero_ps(); \
    for (int ibl = 0; ibl < nb; ibl++) { \
        const uint8_t * qs = x[ibl].qs; uint16_t sh = x[ibl].scales_h; \
        const float dx = GGML_CPU_FP16_TO_FP32(x[ibl].d); \
        __m256i sumi[K]; for (int c = 0; c < K; c++) sumi[c] = _mm256_setzero_si256(); \
        for (int ib = 0; ib < QK_K/32; ib += 2) { \
            const __m128i q4bits_1 = _mm_loadu_si128((const __m128i *) qs); qs += 16; \
            const __m128i q4bits_2 = _mm_loadu_si128((const __m128i *) qs); qs += 16; \
            const __m256i q4b_1 = MM256_SET_M128I(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(q4bits_1, 4), m4b)), \
                                                  _mm_shuffle_epi8(values128, _mm_and_si128(q4bits_1, m4b))); \
            const __m256i q4b_2 = MM256_SET_M128I(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(q4bits_2, 4), m4b)), \
                                                  _mm_shuffle_epi8(values128, _mm_and_si128(q4bits_2, m4b))); \
            const int16_t ls1 = ((x[ibl].scales_l[ib/2] & 0xf) | ((sh << 4) & 0x30)) - 32; \
            const int16_t ls2 = ((x[ibl].scales_l[ib/2] >> 4) | ((sh << 2) & 0x30)) - 32; \
            sh >>= 4; \
            const __m256i s1 = _mm256_set1_epi16(ls1), s2 = _mm256_set1_epi16(ls2); \
            const __m256i a1 = _mm256_sign_epi8(q4b_1, q4b_1), a2 = _mm256_sign_epi8(q4b_2, q4b_2); \
            for (int c = 0; c < K; c++) { \
                const int8_t * q8 = ((const block_q8_K *) (y0 + c*ys))[ibl].qs + ib*32; \
                const __m256i q8b_1 = _mm256_loadu_si256((const __m256i *) q8); \
                const __m256i q8b_2 = _mm256_loadu_si256((const __m256i *) (q8 + 32)); \
                const __m256i p16_1 = _mm256_maddubs_epi16(a1, _mm256_sign_epi8(q8b_1, q4b_1)); \
                const __m256i p16_2 = _mm256_maddubs_epi16(a2, _mm256_sign_epi8(q8b_2, q4b_2)); \
                sumi[c] = _mm256_add_epi32(sumi[c], _mm256_add_epi32(_mm256_madd_epi16(p16_1, s1), _mm256_madd_epi16(p16_2, s2))); \
            } \
        } \
        for (int c = 0; c < K; c++) \
            acc[c] = _mm256_fmadd_ps(_mm256_set1_ps(dx * ((const block_q8_K *) (y0 + c*ys))[ibl].d), _mm256_cvtepi32_ps(sumi[c]), acc[c]); \
    } \
    for (int c = 0; c < K; c++) out[c*os] = hsum_float_8(acc[c]); \
}
KCOL_DEF(2) KCOL_DEF(3) KCOL_DEF(4) KCOL_DEF(5) KCOL_DEF(6) KCOL_DEF(7) KCOL_DEF(8)
typedef void (*kcol_fn)(int, const block_iq4_xs *, const char *, size_t, float *, size_t);
static const kcol_fn kcol_fns[9] = {NULL, NULL, kcol_iq4xs_2, kcol_iq4xs_3, kcol_iq4xs_4, kcol_iq4xs_5, kcol_iq4xs_6, kcol_iq4xs_7, kcol_iq4xs_8};
#endif
'''
anchor = "static void ggml_compute_forward_mul_mat_one_chunk("
assert anchor in s
s = s.replace(anchor, kern + "\n" + anchor, 1)
# hook: after the 'threads with no work' early return in one_chunk
hook_anchor = """    // threads with no work simply yield (not sure if it helps)
    if (ir0_start >= ir0_end || ir1_start >= ir1_end) {
        return;
    }
"""
assert s.count(hook_anchor) >= 1
hook = hook_anchor + """
#if defined(__AVX2__)
    if (type == GGML_TYPE_IQ4_XS && ggml_kcol_enabled() && ne12 == 1 && ne13 == 1 && ne02 == 1 && ne03 == 1 &&
        src1->type != vec_dot_type && ir1_end - ir1_start >= 2 && ir1_end - ir1_start <= ggml_kcol_enabled() &&
        ir1_end - ir1_start <= 8) {
        const char * wd = (const char *) params->wdata;
        const size_t rs = ggml_row_size(vec_dot_type, ne10);
        const int64_t K = ir1_end - ir1_start;
        for (int64_t ir0 = ir0_start; ir0 < ir0_end; ++ir0) {
            kcol_fns[K]((int) (ne00 / QK_K), (const block_iq4_xs *) ((const char *) src0->data + ir0*nb01),
                        wd + ir1_start*rs, rs, (float *) ((char *) dst->data + ir1_start*nb1) + ir0, nb1/sizeof(float));
        }
        return;
    }
#endif
"""
s = s.replace(hook_anchor, hook, 1)
open(p, 'w').write(s)
print("patched")
