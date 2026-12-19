// quantdump: per quantized tensor of a GGUF, FNV-1a 64 (standard basis) of
//  (a) every row dequantized by ggml's to_float, and
//  (b) every row's vec_dot against a fixed activation quantized by the vec_dot_type's from_float.
// Prints "name type rows cols deq_fnv dot_fnv" per tensor; the activation is x[i] = sin(0.37 i + 0.11).
#include "ggml.h"
#include "ggml-cpu.h"
#include "gguf.h"
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <vector>
static uint64_t fnv(uint64_t h, const void * p, size_t n) {
    const uint8_t * b = (const uint8_t *) p;
    for (size_t i = 0; i < n; ++i) { h = (h ^ b[i]) * 0x100000001b3ULL; }
    return h;
}
int main(int argc, char ** argv) {
    ggml_cpu_init();
    ggml_context * ctx = nullptr;
    gguf_init_params params = { false, &ctx };
    gguf_context * g = gguf_init_from_file(argv[1], params);
    if (!g) { fprintf(stderr, "open failed\n"); return 1; }
    for (int64_t i = 0; i < gguf_get_n_tensors(g); ++i) {
        const char * name = gguf_get_tensor_name(g, i);
        ggml_tensor * t = ggml_get_tensor(ctx, name);
        if (t->type == GGML_TYPE_F32 || t->type == GGML_TYPE_F16 || t->type == GGML_TYPE_I32) continue;
        const int64_t cols = t->ne[0], rows = ggml_nrows(t);
        const auto * tt = ggml_get_type_traits(t->type);
        const auto * ct = ggml_get_type_traits_cpu(t->type);
        std::vector<float> row(cols), x(cols);
        for (int64_t c = 0; c < cols; ++c) x[c] = sinf(0.37f * c + 0.11f);
        std::vector<uint8_t> xq(ggml_row_size(ct->vec_dot_type, cols));
        ggml_get_type_traits_cpu(ct->vec_dot_type)->from_float(x.data(), xq.data(), cols);
        uint64_t hd = 0xcbf29ce484222325ULL, hv = 0xcbf29ce484222325ULL;
        for (int64_t r = 0; r < rows; ++r) {
            const char * src = (const char *) t->data + r * t->nb[1];
            tt->to_float(src, row.data(), cols);
            hd = fnv(hd, row.data(), cols * sizeof(float));
            float d = 0.0f;
            ct->vec_dot(cols, &d, 0, src, 0, xq.data(), 0, 1);
            hv = fnv(hv, &d, sizeof d);
        }
        printf("%s %s %lld %lld %016llx %016llx %s %016llx\n", name, ggml_type_name(t->type), (long long) rows, (long long) cols,
            (unsigned long long) hd, (unsigned long long) hv, ggml_type_name(ct->vec_dot_type),
            (unsigned long long) fnv(0xcbf29ce484222325ULL, xq.data(), xq.size()));
    }
    return 0;
}
