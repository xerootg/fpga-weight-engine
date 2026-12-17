// tk_bench: time one ggml CPU MUL_MAT (weight [k_in x m] times activations [k_in x n]) for several n,
// with the weight in the plain CPU buffer or in the CPU "repack" extra buffer type.
// Answers: what does each extra column (verified token) cost, per quant type and kernel path?
// Times C copies of the weight per pass (C*size > 400 MB) and reports the median time per matrix.
// usage: tk_bench <type> <k_in> <m> <threads> <repack 0|1> <n,n,...> [reps]
// types: iq4_xs q4_k q4_0 iq4_nl q8_0 q6_k q5_k q3_k iq3_s iq3_xxs iq2_s
#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>
#include <algorithm>

static ggml_type parse_type(const char * s) {
    std::string t(s);
    if (t == "iq4_xs") return GGML_TYPE_IQ4_XS;
    if (t == "q4_k")   return GGML_TYPE_Q4_K;
    if (t == "q4_0")   return GGML_TYPE_Q4_0;
    if (t == "iq4_nl") return GGML_TYPE_IQ4_NL;
    if (t == "q8_0")   return GGML_TYPE_Q8_0;
    if (t == "q6_k")   return GGML_TYPE_Q6_K;
    if (t == "q5_k")   return GGML_TYPE_Q5_K;
    if (t == "q3_k")   return GGML_TYPE_Q3_K;
    if (t == "iq3_s")  return GGML_TYPE_IQ3_S;
    if (t == "iq3_xxs") return GGML_TYPE_IQ3_XXS;
    if (t == "iq2_s")  return GGML_TYPE_IQ2_S;
    fprintf(stderr, "bad type %s\n", s); exit(1);
}

int main(int argc, char ** argv) {
    if (argc < 7) { fprintf(stderr, "usage: tk_bench type k_in m threads repack n,n,.. [reps]\n"); return 1; }
    ggml_type wt = parse_type(argv[1]);
    const int64_t K = atoll(argv[2]), M = atoll(argv[3]);
    const int nth = atoi(argv[4]);
    const int use_repack = atoi(argv[5]);
    std::vector<int> ns;
    for (char * p = strtok(argv[6], ","); p; p = strtok(nullptr, ",")) ns.push_back(atoi(p));
    const int reps = argc > 7 ? atoi(argv[7]) : 9;

    ggml_backend_t be = ggml_backend_cpu_init();
    ggml_backend_cpu_set_n_threads(be, nth);

    ggml_backend_buffer_type_t wbuft = ggml_backend_cpu_buffer_type();
    std::string wbuft_name = "CPU";
    if (use_repack) {
        ggml_backend_dev_t dev = ggml_backend_get_device(be);
        ggml_backend_reg_t reg = ggml_backend_dev_backend_reg(dev);
        auto get_extra = (ggml_backend_dev_get_extra_bufts_t) ggml_backend_reg_get_proc_address(reg, "ggml_backend_dev_get_extra_bufts");
        ggml_backend_buffer_type_t * ex = get_extra ? get_extra(dev) : nullptr;
        bool found = false;
        for (; ex && *ex; ex++) {
            std::string n = ggml_backend_buft_name(*ex);
            if (n.find("REPACK") != std::string::npos) { wbuft = *ex; wbuft_name = n; found = true; break; }
        }
        if (!found) { fprintf(stderr, "no repack buft\n"); return 1; }
    }

    // weight context
    // enough weight copies to exceed the last-level cache several times over, so every pass streams from DRAM
    const double one = (double) ggml_row_size(wt, K) * M;
    const int C = std::max(1, (int) (400e6 / one + 0.999));
    ggml_init_params wp = { ggml_tensor_overhead() * (C + 4), nullptr, true };
    ggml_context * wctx = ggml_init(wp);
    std::vector<ggml_tensor *> Ws;
    for (int c = 0; c < C; c++) Ws.push_back(ggml_new_tensor_2d(wctx, wt, K, M));
    ggml_backend_buffer_t wbuf = ggml_backend_alloc_ctx_tensors_from_buft(wctx, wbuft);
    if (!wbuf) { fprintf(stderr, "weight alloc failed\n"); return 1; }
    {
        std::mt19937 rng(1);
        std::normal_distribution<float> nd(0.f, 0.02f);
        // quantize 512 random rows once and tile them (timing does not depend on the values; IQ quantizers are slow)
        const int64_t R = std::min<int64_t>(M, 512);
        std::vector<float> f(K * R);
        for (auto & v : f) v = nd(rng);
        const size_t rs = ggml_row_size(wt, K);
        std::vector<uint8_t> q(rs * M);
        ggml_quantize_chunk(wt, f.data(), q.data(), 0, R, K, nullptr);
        for (int64_t r = R; r < M; r++) memcpy(q.data() + r * rs, q.data() + (r % R) * rs, rs);
        for (auto * W : Ws) ggml_backend_tensor_set(W, q.data(), 0, q.size());   // the repack buffer repacks here
    }
    const double wbytes = one;

    for (int n : ns) {
        ggml_init_params ap = { ggml_tensor_overhead() * (C + 8) + ggml_graph_overhead(), nullptr, true };
        ggml_context * ctx = ggml_init(ap);
        ggml_tensor * X = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, K, n);
        ggml_cgraph * gf = ggml_new_graph(ctx);
        for (auto * W : Ws) ggml_build_forward_expand(gf, ggml_mul_mat(ctx, W, X));
        ggml_backend_buffer_t abuf = ggml_backend_alloc_ctx_tensors(ctx, be);
        std::vector<float> x(K * n);
        std::mt19937 rng(2); std::normal_distribution<float> nd(0.f, 1.f);
        for (auto & v : x) v = nd(rng);
        ggml_backend_tensor_set(X, x.data(), 0, x.size() * sizeof(float));
        ggml_backend_graph_compute(be, gf); // warm
        ggml_backend_graph_compute(be, gf);
        std::vector<double> t;
        for (int r = 0; r < reps; r++) {
            auto t0 = std::chrono::steady_clock::now();
            ggml_backend_graph_compute(be, gf);
            auto t1 = std::chrono::steady_clock::now();
            t.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count() / C);   // per matrix
        }
        std::sort(t.begin(), t.end());
        double med = t[t.size() / 2];
        printf("%s,%lld,%lld,%d,%s,%d,%.4f,%.4f,%.4f,%.2f\n", argv[1], (long long) K, (long long) M, nth,
               wbuft_name.c_str(), n, med, t.front(), t.back(), wbytes / (med * 1e-3) / 1e9);
        fflush(stdout);
        ggml_backend_buffer_free(abuf);
        ggml_free(ctx);
    }
    ggml_backend_buffer_free(wbuf);
    ggml_free(wctx);
    ggml_backend_free(be);
    return 0;
}
