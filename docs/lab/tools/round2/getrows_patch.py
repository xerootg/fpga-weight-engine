#!/usr/bin/env python3
"""Patch a copy of ggml-cpu ops.cpp: GGML_GETROWS_SPLIT=1 splits a GET_ROWS row's columns across threads when
there are fewer rows than threads (the single-sequence recurrent-state gather is one ~3 MB row per layer)."""
import sys
p = sys.argv[1]
s = open(p).read()
old = """    // rows per thread
    const int dr = (nr + nth - 1)/nth;

    // row range for this thread
    const int ir0 = dr*ith;
    const int ir1 = MIN(ir0 + dr, nr);

    for (int64_t i = ir0; i < ir1; ++i) {
        const int64_t i12 = i/(ne11*ne10);
        const int64_t i11 = (i - i12*ne11*ne10)/ne10;
        const int64_t i10 = (i - i12*ne11*ne10 - i11*ne10);
        const int64_t i01 = *(int32_t *) ((char *) src1->data + i10*nb10 + i11*nb11 + i12*nb12);

        GGML_ASSERT(i01 >= 0 && i01 < ne01);

        ggml_vec_cpy_f32(nc,"""
assert s.count(old) == 1, s.count(old)
new = """    // lab round 2 (GGML_GETROWS_SPLIT=1): with fewer rows than threads, split each row's columns across threads
    static const bool split_cols = [] { const char * e = getenv("GGML_GETROWS_SPLIT"); return e && atoi(e) > 0; }();
    if (split_cols && nr < nth) {
        const int64_t cc  = ((nc + nth - 1)/nth + 15) & ~(int64_t) 15;
        const int64_t c0  = MIN(cc*ith, nc);
        const int64_t c1  = MIN(c0 + cc, nc);
        for (int64_t i = 0; i < nr && c1 > c0; ++i) {
            const int64_t i12 = i/(ne11*ne10);
            const int64_t i11 = (i - i12*ne11*ne10)/ne10;
            const int64_t i10 = (i - i12*ne11*ne10 - i11*ne10);
            const int64_t i01 = *(int32_t *) ((char *) src1->data + i10*nb10 + i11*nb11 + i12*nb12);
            GGML_ASSERT(i01 >= 0 && i01 < ne01);
            ggml_vec_cpy_f32(c1 - c0,
                    (float *) ((char *)  dst->data + i10*nb1  + i11*nb2  + i12*nb3) + c0,
                    (float *) ((char *) src0->data + i01*nb01 + i11*nb02 + i12*nb03) + c0);
        }
        return;
    }

""" + old
open(p, 'w').write(s.replace(old, new))
print('patched')
