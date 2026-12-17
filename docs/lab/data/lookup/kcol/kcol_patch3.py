# lab lookup round 1: decode-once K-column kernels for IQ3_XXS and IQ3_S (AVX2), appended to arch/x86/quants.c,
# dispatched from the GGML_KCOL hook in ggml-cpu.c. Same arithmetic and float order per column as the stock vec_dot.
q = "ggml/src/ggml-cpu/arch/x86/quants.c"
s = open(q).read()
code = r'''

#if defined(__AVX2__)
// ---- lab lookup round 1: decode once, dot K columns (K <= 8). y0: first Q8_K row, ys: bytes between columns.
#define KC_IQ3XXS(K) \
static void kc_iq3xxs_##K(int nb, const block_iq3_xxs * GGML_RESTRICT x, const char * y0, size_t ys, float * out, size_t os) { \
    const uint64_t * signs64 = (const uint64_t *)keven_signs_q2xs; \
    uint32_t aux32[2]; \
    __m256 accumf[K]; for (int c = 0; c < K; c++) accumf[c] = _mm256_setzero_ps(); \
    for (int i = 0; i < nb; ++i) { \
        const float dx = GGML_CPU_FP16_TO_FP32(x[i].d); \
        const uint8_t * GGML_RESTRICT q3 = x[i].qs; \
        const uint8_t * GGML_RESTRICT gas = x[i].qs + QK_K/4; \
        __m256i sumi1[K], sumi2[K]; for (int c = 0; c < K; c++) { sumi1[c] = _mm256_setzero_si256(); sumi2[c] = _mm256_setzero_si256(); } \
        for (int ib32 = 0; ib32 < QK_K/32; ib32 += 2) { \
            const __m256i q2_1 = _mm256_set_epi32(iq3xxs_grid[q3[7]], iq3xxs_grid[q3[6]], iq3xxs_grid[q3[5]], iq3xxs_grid[q3[4]], \
                                                  iq3xxs_grid[q3[3]], iq3xxs_grid[q3[2]], iq3xxs_grid[q3[1]], iq3xxs_grid[q3[0]]); \
            q3 += 8; \
            const __m256i q2_2 = _mm256_set_epi32(iq3xxs_grid[q3[7]], iq3xxs_grid[q3[6]], iq3xxs_grid[q3[5]], iq3xxs_grid[q3[4]], \
                                                  iq3xxs_grid[q3[3]], iq3xxs_grid[q3[2]], iq3xxs_grid[q3[1]], iq3xxs_grid[q3[0]]); \
            q3 += 8; \
            memcpy(aux32, gas, 8); gas += 8; \
            const __m256i s2_1 = _mm256_set_epi64x(signs64[(aux32[0] >> 21) & 127], signs64[(aux32[0] >> 14) & 127], \
                                                   signs64[(aux32[0] >>  7) & 127], signs64[(aux32[0] >>  0) & 127]); \
            const __m256i s2_2 = _mm256_set_epi64x(signs64[(aux32[1] >> 21) & 127], signs64[(aux32[1] >> 14) & 127], \
                                                   signs64[(aux32[1] >>  7) & 127], signs64[(aux32[1] >>  0) & 127]); \
            const __m256i sc1 = _mm256_set1_epi16(2*(aux32[0] >> 28)+1), sc2 = _mm256_set1_epi16(2*(aux32[1] >> 28)+1); \
            for (int c = 0; c < K; c++) { \
                const int8_t * q8 = ((const block_q8_K *) (y0 + c*ys))[i].qs + ib32*32; \
                const __m256i q8s_1 = _mm256_sign_epi8(_mm256_loadu_si256((const __m256i *) q8), s2_1); \
                const __m256i q8s_2 = _mm256_sign_epi8(_mm256_loadu_si256((const __m256i *) (q8 + 32)), s2_2); \
                sumi1[c] = _mm256_add_epi32(sumi1[c], _mm256_madd_epi16(_mm256_maddubs_epi16(q2_1, q8s_1), sc1)); \
                sumi2[c] = _mm256_add_epi32(sumi2[c], _mm256_madd_epi16(_mm256_maddubs_epi16(q2_2, q8s_2), sc2)); \
            } \
        } \
        for (int c = 0; c < K; c++) { \
            const float d = dx * ((const block_q8_K *) (y0 + c*ys))[i].d; \
            accumf[c] = _mm256_fmadd_ps(_mm256_set1_ps(d), _mm256_cvtepi32_ps(_mm256_add_epi32(sumi1[c], sumi2[c])), accumf[c]); \
        } \
    } \
    for (int c = 0; c < K; c++) out[c*os] = 0.25f * hsum_float_8(accumf[c]); \
}

#define KC_IQ3S(K) \
static void kc_iq3s_##K(int nb, const block_iq3_s * GGML_RESTRICT x, const char * y0, size_t ys, float * out, size_t os) { \
    static const uint8_t k_mask1[32] = {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, \
                                        0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03}; \
    static const uint8_t k_mask2[32] = {0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, \
                                        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80}; \
    const __m256i mask1 = _mm256_loadu_si256((const __m256i*)k_mask1); \
    const __m256i mask2 = _mm256_loadu_si256((const __m256i*)k_mask2); \
    const __m256i idx_shift = _mm256_set_epi32(1, 2, 3, 4, 5, 6, 7, 8); \
    const __m256i idx_mask  = _mm256_set1_epi32(256); \
    union { __m256i vec[2]; uint32_t index[16]; } idx; \
    __m256 accumf[K]; for (int c = 0; c < K; c++) accumf[c] = _mm256_setzero_ps(); \
    for (int i = 0; i < nb; ++i) { \
        const float dx = GGML_CPU_FP16_TO_FP32(x[i].d); \
        const uint8_t * GGML_RESTRICT qs = x[i].qs; \
        const uint8_t * GGML_RESTRICT qh = x[i].qh; \
        const uint16_t * GGML_RESTRICT signs = (const uint16_t *)x[i].signs; \
        __m256i sumi1[K], sumi2[K]; for (int c = 0; c < K; c++) { sumi1[c] = _mm256_setzero_si256(); sumi2[c] = _mm256_setzero_si256(); } \
        for (int ib32 = 0; ib32 < QK_K/32; ib32 += 2) { \
            const __m256i idx_l = _mm256_cvtepu8_epi16(_mm_loadu_si128((const __m128i *)qs)); qs += 16; \
            idx.vec[0] = _mm256_set1_epi32(qh[ib32+0]); \
            idx.vec[1] = _mm256_set1_epi32(qh[ib32+1]); \
            idx.vec[0] = _mm256_and_si256(_mm256_sllv_epi32(idx.vec[0], idx_shift), idx_mask); \
            idx.vec[1] = _mm256_and_si256(_mm256_sllv_epi32(idx.vec[1], idx_shift), idx_mask); \
            idx.vec[0] = _mm256_or_si256(idx.vec[0], _mm256_cvtepi16_epi32(_mm256_castsi256_si128(idx_l))); \
            idx.vec[1] = _mm256_or_si256(idx.vec[1], _mm256_cvtepi16_epi32(_mm256_extractf128_si256(idx_l, 1))); \
            const __m256i q2_1 = _mm256_set_epi32(iq3s_grid[idx.index[7]], iq3s_grid[idx.index[6]], iq3s_grid[idx.index[5]], iq3s_grid[idx.index[4]], \
                                                  iq3s_grid[idx.index[3]], iq3s_grid[idx.index[2]], iq3s_grid[idx.index[1]], iq3s_grid[idx.index[0]]); \
            const __m256i q2_2 = _mm256_set_epi32(iq3s_grid[idx.index[15]], iq3s_grid[idx.index[14]], iq3s_grid[idx.index[13]], iq3s_grid[idx.index[12]], \
                                                  iq3s_grid[idx.index[11]], iq3s_grid[idx.index[10]], iq3s_grid[idx.index[ 9]], iq3s_grid[idx.index[ 8]]); \
            __m256i aux256 = _mm256_set1_epi32(signs[0] | (signs[1] << 16)); \
            aux256 = _mm256_and_si256(_mm256_shuffle_epi8(aux256,mask1), mask2); \
            const __m256i s2_1 = _mm256_cmpeq_epi8(aux256, mask2); \
            aux256 = _mm256_set1_epi32(signs[2] | (signs[3] << 16)); \
            aux256 = _mm256_and_si256(_mm256_shuffle_epi8(aux256,mask1), mask2); \
            const __m256i s2_2 = _mm256_cmpeq_epi8(aux256, mask2); \
            signs += 4; \
            const uint16_t ls1 = x[i].scales[ib32/2] & 0xf; \
            const uint16_t ls2 = x[i].scales[ib32/2] >>  4; \
            const __m256i sc1 = _mm256_set1_epi16(2*ls1+1), sc2 = _mm256_set1_epi16(2*ls2+1); \
            for (int c = 0; c < K; c++) { \
                const int8_t * q8 = ((const block_q8_K *) (y0 + c*ys))[i].qs + ib32*32; \
                const __m256i q8_1 = _mm256_loadu_si256((const __m256i *) q8); \
                const __m256i q8_2 = _mm256_loadu_si256((const __m256i *) (q8 + 32)); \
                const __m256i q8s_1 = _mm256_sub_epi8(_mm256_xor_si256(s2_1, q8_1), s2_1); \
                const __m256i q8s_2 = _mm256_sub_epi8(_mm256_xor_si256(s2_2, q8_2), s2_2); \
                sumi1[c] = _mm256_add_epi32(sumi1[c], _mm256_madd_epi16(_mm256_maddubs_epi16(q2_1, q8s_1), sc1)); \
                sumi2[c] = _mm256_add_epi32(sumi2[c], _mm256_madd_epi16(_mm256_maddubs_epi16(q2_2, q8s_2), sc2)); \
            } \
        } \
        for (int c = 0; c < K; c++) { \
            const float d = dx * ((const block_q8_K *) (y0 + c*ys))[i].d; \
            accumf[c] = _mm256_fmadd_ps(_mm256_set1_ps(d), _mm256_cvtepi32_ps(_mm256_add_epi32(sumi1[c], sumi2[c])), accumf[c]); \
        } \
    } \
    for (int c = 0; c < K; c++) out[c*os] = hsum_float_8(accumf[c]); \
}
KC_IQ3XXS(2) KC_IQ3XXS(3) KC_IQ3XXS(4) KC_IQ3XXS(5) KC_IQ3XXS(6) KC_IQ3XXS(7) KC_IQ3XXS(8)
KC_IQ3S(2) KC_IQ3S(3) KC_IQ3S(4) KC_IQ3S(5) KC_IQ3S(6) KC_IQ3S(7) KC_IQ3S(8)

// returns 1 if handled. K in 2..8.
int ggml_kcol_lowbit(enum ggml_type type, int K, int n, const void * vx, const char * y0, size_t ys, float * out, size_t os) {
    const int nb = n / QK_K;
    if (type == GGML_TYPE_IQ3_XXS) {
        const block_iq3_xxs * x = (const block_iq3_xxs *) vx;
        switch (K) { case 2: kc_iq3xxs_2(nb, x, y0, ys, out, os); return 1; case 3: kc_iq3xxs_3(nb, x, y0, ys, out, os); return 1;
                     case 4: kc_iq3xxs_4(nb, x, y0, ys, out, os); return 1; case 5: kc_iq3xxs_5(nb, x, y0, ys, out, os); return 1;
                     case 6: kc_iq3xxs_6(nb, x, y0, ys, out, os); return 1; case 7: kc_iq3xxs_7(nb, x, y0, ys, out, os); return 1;
                     case 8: kc_iq3xxs_8(nb, x, y0, ys, out, os); return 1; }
    }
    if (type == GGML_TYPE_IQ3_S) {
        const block_iq3_s * x = (const block_iq3_s *) vx;
        switch (K) { case 2: kc_iq3s_2(nb, x, y0, ys, out, os); return 1; case 3: kc_iq3s_3(nb, x, y0, ys, out, os); return 1;
                     case 4: kc_iq3s_4(nb, x, y0, ys, out, os); return 1; case 5: kc_iq3s_5(nb, x, y0, ys, out, os); return 1;
                     case 6: kc_iq3s_6(nb, x, y0, ys, out, os); return 1; case 7: kc_iq3s_7(nb, x, y0, ys, out, os); return 1;
                     case 8: kc_iq3s_8(nb, x, y0, ys, out, os); return 1; }
    }
    return 0;
}
#else
int ggml_kcol_lowbit(enum ggml_type type, int K, int n, const void * vx, const char * y0, size_t ys, float * out, size_t os) {
    (void) type; (void) K; (void) n; (void) vx; (void) y0; (void) ys; (void) out; (void) os; return 0;
}
#endif
'''
s += code
open(q, "w").write(s)

p = "ggml/src/ggml-cpu/ggml-cpu.c"
s = open(p).read()
old = """    if (type == GGML_TYPE_IQ4_XS && ggml_kcol_enabled() && ne12 == 1 && ne13 == 1 && ne02 == 1 && ne03 == 1 &&"""
new = """    if ((type == GGML_TYPE_IQ4_XS || (ggml_kcol_lowbit_on() && (type == GGML_TYPE_IQ3_XXS || type == GGML_TYPE_IQ3_S))) &&
        ggml_kcol_enabled() && ne12 == 1 && ne13 == 1 && ne02 == 1 && ne03 == 1 &&"""
assert old in s; s = s.replace(old, new)
old2 = """                    float * o = (float *) ((char *) dst->data + j0*nb1) + ir0;
                    const block_iq4_xs * xr = (const block_iq4_xs *) ((const char *) src0->data + ir0*nb01);
                    if (K == 1) { ggml_vec_dot_iq4_xs_q8_K((int) ne00, o, 0, xr, 0, wd + j0*rs, 0, 1); }
                    else { kcol_fns[K]((int) (ne00 / QK_K), xr, wd + j0*rs, rs, o, nb1/sizeof(float)); }"""
new2 = """                    float * o = (float *) ((char *) dst->data + j0*nb1) + ir0;
                    const void * xv = (const char *) src0->data + ir0*nb01;
                    if (K == 1) { vec_dot((int) ne00, o, 0, xv, 0, wd + j0*rs, 0, 1); }
                    else if (type == GGML_TYPE_IQ4_XS) { kcol_fns[K]((int) (ne00 / QK_K), (const block_iq4_xs *) xv, wd + j0*rs, rs, o, nb1/sizeof(float)); }
                    else { ggml_kcol_lowbit(type, (int) K, (int) ne00, xv, wd + j0*rs, rs, o, nb1/sizeof(float)); }"""
assert old2 in s; s = s.replace(old2, new2)
old3 = "static int ggml_kcol_enabled(void) {"
new3 = """int ggml_kcol_lowbit(enum ggml_type type, int K, int n, const void * vx, const char * y0, size_t ys, float * out, size_t os);
static int ggml_kcol_lowbit_on(void) {
    static int on = -1;
    if (on < 0) { const char * e = getenv("GGML_KCOL_LOWBIT"); on = e != NULL && atoi(e) > 0; }
    return on;
}
static int ggml_kcol_enabled(void) {"""
assert old3 in s; s = s.replace(old3, new3, 1)
open(p, "w").write(s)
print("ok")
