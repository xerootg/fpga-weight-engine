// Input-sparsity callback for llama-perplexity (round 2 of the ffn-sparsity lab).
// Env: FS_A (keep fraction of a = ffn_down input), FS_X (FFN input x), FS_ATTN (attention-block input).
// Per token row, zeroes all but the top-keep fraction by |value|, before the consuming matmul reads them.
// Exactly what an engine that skips those weight columns computes (up to summation order).
// Needs host tensors: run with -ngl 0 and --no-op-offload ... or CUDA_VISIBLE_DEVICES= .
#pragma once
#include "ggml.h"
#include "ggml-backend.h"
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <vector>

static float fs_keep(const char * k) { const char * v = getenv(k); return v ? (float) atof(v) : 1.0f; }
static int fs_layer(const char * name, const char * prefix) {
    size_t n = strlen(prefix);
    if (strncmp(name, prefix, n) != 0 || name[n] != '-') return -1;
    return atoi(name + n + 1);
}
static void fs_mask(ggml_tensor * t, float keep) {
    if (keep >= 1.0f) return;
    GGML_ASSERT(t->type == GGML_TYPE_F32 && ggml_backend_buffer_is_host(t->buffer));
    const int d = (int) t->ne[0];
    const int K = std::max(1, (int) lroundf(keep * d));
    const int64_t nr = ggml_nrows(t);
    #pragma omp parallel for
    for (int64_t j = 0; j < nr; j++) {
        std::vector<int> idx(d);
        float * x = (float *) ((char *) t->data + j * t->nb[1]);
        for (int i = 0; i < d; i++) idx[i] = i;
        std::nth_element(idx.begin(), idx.begin() + K, idx.end(), [&](int p, int q) { return fabsf(x[p]) > fabsf(x[q]); });
        std::vector<char> km(d, 0);
        for (int k = 0; k < K; k++) km[idx[k]] = 1;
        for (int i = 0; i < d; i++) if (!km[i]) x[i] = 0.f;
    }
}
static bool fs_cb(ggml_tensor * t, bool ask, void *) {
    static const float ka = fs_keep("FS_A"), kx = fs_keep("FS_X"), kt = fs_keep("FS_ATTN");
    const bool isa = fs_layer(t->name, "ffn_swiglu") >= 0, isx = fs_layer(t->name, "attn_post_norm") >= 0,
               ist = fs_layer(t->name, "attn_norm") >= 0;
    if (ask) return (isa && ka < 1) || (isx && kx < 1) || (ist && kt < 1);
    if (ggml_nelements(t) == 0) return true;
    if (isa) fs_mask(t, ka); else if (isx) fs_mask(t, kx); else if (ist) fs_mask(t, kt);
    return true;
}
