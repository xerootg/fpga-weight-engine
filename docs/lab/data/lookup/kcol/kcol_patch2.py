p="ggml/src/ggml-cpu/ggml-cpu.c"; s=open(p).read()
old="""        src1->type != vec_dot_type && ir1_end - ir1_start >= 2 && ir1_end - ir1_start <= ggml_kcol_enabled() &&
        ir1_end - ir1_start <= 8) {
        const char * wd = (const char *) params->wdata;
        const size_t rs = ggml_row_size(vec_dot_type, ne10);
        const int64_t K = ir1_end - ir1_start;
        for (int64_t ir0 = ir0_start; ir0 < ir0_end; ++ir0) {
            kcol_fns[K]((int) (ne00 / QK_K), (const block_iq4_xs *) ((const char *) src0->data + ir0*nb01),
                        wd + ir1_start*rs, rs, (float *) ((char *) dst->data + ir1_start*nb1) + ir0, nb1/sizeof(float));
        }
        return;
    }"""
new="""        src1->type != vec_dot_type && ir1_end - ir1_start >= 2 && ir1_end - ir1_start <= ggml_kcol_enabled()) {
        const char * wd = (const char *) params->wdata;
        const size_t rs = ggml_row_size(vec_dot_type, ne10);
        // column groups of at most 8; rows outer within a 16-row band, so the band stays in L1/L2 across groups
        for (int64_t b0 = ir0_start; b0 < ir0_end; b0 += 16) {
            const int64_t b1 = MIN(b0 + 16, ir0_end);
            for (int64_t j0 = ir1_start; j0 < ir1_end; j0 += 8) {
                const int64_t K = MIN(8, ir1_end - j0);
                for (int64_t ir0 = b0; ir0 < b1; ++ir0) {
                    float * o = (float *) ((char *) dst->data + j0*nb1) + ir0;
                    const block_iq4_xs * xr = (const block_iq4_xs *) ((const char *) src0->data + ir0*nb01);
                    if (K == 1) { ggml_vec_dot_iq4_xs_q8_K((int) ne00, o, 0, xr, 0, wd + j0*rs, 0, 1); }
                    else { kcol_fns[K]((int) (ne00 / QK_K), xr, wd + j0*rs, rs, o, nb1/sizeof(float)); }
                }
            }
        }
        return;
    }"""
assert old in s; s=s.replace(old,new); open(p,"w").write(s)
p="ggml/src/ggml-cpu/tiled/tiled.cpp"; s=open(p).read()
old="""    return rows >= 8 || ggml_tiled_matmul_forced();"""
new="""    // lab lookup round 1: with GGML_KCOL=N (N >= 8) the decode-once kernel takes IQ4_XS batches up to N columns
    static const int kcol = [] { const char * e = getenv("GGML_KCOL"); return e ? atoi(e) : 0; }();
    return rows >= (kcol >= 8 ? kcol + 1 : 8) || ggml_tiled_matmul_forced();"""
assert old in s; s=s.replace(old,new); open(p,"w").write(s)
print("ok")
