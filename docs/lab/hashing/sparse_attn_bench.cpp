// sparse_attn_bench: CPU cost of one full-attention layer's decode step on real dumped K/V/Q
// (Qwen3.8-27B: 24 query heads, 4 KV heads, head dim 256, f16 K/V), comparing
//   A  per-query-head dense (ggml CPU decode shape: each q head streams its KV head's keys)
//   B  GQA-grouped dense (each K/V row is loaded once for the 6 q heads that share it)
//   C  low-rank sparse: int8 r=32 projection index -> per-head top-k -> union -> grouped exact attention
// Threads split the key range (split-K) and merge (max, sum, acc) partials, like ggml's split-KV path.
// Usage: sparse_attn_bench DUMPDIR LAYER NKEYS THREADS FRAC   (NKEYS > dump length tiles the keys)
// GPL-3.0-only.
#include <immintrin.h>
#include <omp.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <string>
#include <vector>

static const int NH = 24, NKV = 4, D = 256, G = 6, R = 32;
using clk = std::chrono::steady_clock;

static std::vector<uint16_t> rd(const std::string & p) {
    FILE * f = fopen(p.c_str(), "rb"); if (!f) { perror(p.c_str()); exit(1); }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    std::vector<uint16_t> v(n / 2); if (fread(v.data(), 2, v.size(), f) != v.size()) exit(1); fclose(f); return v;
}
static inline float h2f(uint16_t h) { return _cvtsh_ss(h); }
static inline float dot_f16(const uint16_t * k, const float * q) {
    __m256 acc = _mm256_setzero_ps();
    for (int i = 0; i < D; i += 8) acc = _mm256_fmadd_ps(_mm256_cvtph_ps(_mm_loadu_si128((const __m128i *)(k + i))), _mm256_loadu_ps(q + i), acc);
    __m128 s = _mm_add_ps(_mm256_castps256_ps128(acc), _mm256_extractf128_ps(acc, 1));
    s = _mm_hadd_ps(s, s); s = _mm_hadd_ps(s, s); return _mm_cvtss_f32(s);
}
static inline void axpy_f16(float * o, const uint16_t * v, float a) {
    __m256 av = _mm256_set1_ps(a);
    for (int i = 0; i < D; i += 8) _mm256_storeu_ps(o + i, _mm256_fmadd_ps(_mm256_cvtph_ps(_mm_loadu_si128((const __m128i *)(v + i))), av, _mm256_loadu_ps(o + i)));
}
static inline void scale(float * o, float a) { for (int i = 0; i < D; i++) o[i] *= a; }

struct Part { float m, s; float acc[D]; };

// online-softmax over a list of key indices for one q head
static void attend(const uint16_t * K, const uint16_t * V, int kvh, const float * q, const int * idx, int n, Part & p) {
    p.m = -INFINITY; p.s = 0; std::fill(p.acc, p.acc + D, 0.f);
    for (int j = 0; j < n; j++) {
        int t = idx ? idx[j] : j;
        float sc = dot_f16(K + ((size_t) t * NKV + kvh) * D, q) * (1.0f / 16.0f);
        if (sc > p.m) { float c = std::exp(p.m - sc); p.s *= c; scale(p.acc, c); p.m = sc; }
        float w = std::exp(sc - p.m); p.s += w; axpy_f16(p.acc, V + ((size_t) t * NKV + kvh) * D, w);
    }
}
static void merge(Part & a, const Part & b) {
    if (b.s == 0) return;
    float m = std::max(a.m, b.m), ca = std::exp(a.m - m), cb = std::exp(b.m - m);
    for (int i = 0; i < D; i++) a.acc[i] = a.acc[i] * ca + b.acc[i] * cb;
    a.s = a.s * ca + b.s * cb; a.m = m;
}

int main(int argc, char ** argv) {
    if (argc < 6) { fprintf(stderr, "usage: DUMPDIR LAYER NKEYS THREADS FRAC\n"); return 1; }
    std::string d = argv[1]; int L = atoi(argv[2]); int N = atoi(argv[3]); int T = atoi(argv[4]); float frac = atof(argv[5]);
    omp_set_num_threads(T);
    auto k0 = rd(d + "/Kcur-" + std::to_string(L) + ".f16"), v0 = rd(d + "/Vcur-" + std::to_string(L) + ".f16"), q0 = rd(d + "/Qcur-" + std::to_string(L) + ".f16");
    int N0 = k0.size() / (NKV * D);
    std::vector<uint16_t> K((size_t) N * NKV * D), V(K.size());
    for (int t = 0; t < N; t++) for (int i = 0; i < NKV * D; i++) { K[(size_t) t * NKV * D + i] = k0[(size_t) (t % N0) * NKV * D + i]; V[(size_t) t * NKV * D + i] = v0[(size_t) (t % N0) * NKV * D + i]; }
    int nq = q0.size() / (NH * D);
    std::vector<float> Q(NH * D);
    for (int i = 0; i < NH * D; i++) Q[i] = h2f(q0[(size_t) (nq - 1) * NH * D + i]);   // last query
    // index: per KV head, PCA basis (power-iteration-free shortcut: basis from a key sample via Gram-Schmidt of
    // random projections of the key covariance; enough for a timing model) -> int8 codes
    std::vector<float> B((size_t) NKV * R * D);
    {
        // covariance of a key sample, then R steps of subspace iteration (3 rounds)
        for (int h = 0; h < NKV; h++) {
            std::vector<double> C((size_t) D * D, 0.0), mu(D, 0.0);
            int S = std::min(N0, 4096);
            for (int s = 0; s < S; s++) for (int i = 0; i < D; i++) mu[i] += h2f(k0[((size_t) (s * N0 / S) * NKV + h) * D + i]) / S;
            for (int s = 0; s < S; s++) {
                float x[D]; for (int i = 0; i < D; i++) x[i] = h2f(k0[((size_t) (s * N0 / S) * NKV + h) * D + i]) - mu[i];
                for (int i = 0; i < D; i++) for (int j = 0; j < D; j++) C[(size_t) i * D + j] += x[i] * x[j];
            }
            std::vector<double> X((size_t) R * D); srand(1);
            for (auto & x : X) x = rand() / (double) RAND_MAX - 0.5;
            for (int it = 0; it < 8; it++) {
                std::vector<double> Y((size_t) R * D, 0.0);
                for (int r = 0; r < R; r++) for (int i = 0; i < D; i++) { double s = 0; for (int j = 0; j < D; j++) s += C[(size_t) i * D + j] * X[(size_t) r * D + j]; Y[(size_t) r * D + i] = s; }
                for (int r = 0; r < R; r++) {   // Gram-Schmidt
                    for (int p = 0; p < r; p++) { double dp = 0; for (int i = 0; i < D; i++) dp += Y[(size_t) r * D + i] * Y[(size_t) p * D + i]; for (int i = 0; i < D; i++) Y[(size_t) r * D + i] -= dp * Y[(size_t) p * D + i]; }
                    double n = 0; for (int i = 0; i < D; i++) n += Y[(size_t) r * D + i] * Y[(size_t) r * D + i]; n = std::sqrt(n);
                    for (int i = 0; i < D; i++) Y[(size_t) r * D + i] /= n;
                }
                X = Y;
            }
            for (int i = 0; i < R * D; i++) B[(size_t) h * R * D + i] = X[i];
        }
    }
    std::vector<int8_t> code((size_t) N * NKV * R); std::vector<float> csc((size_t) N * NKV);
    for (int t = 0; t < N; t++) for (int h = 0; h < NKV; h++) {
        float p[R], mx = 1e-12f;
        for (int r = 0; r < R; r++) { p[r] = dot_f16(&K[((size_t) t * NKV + h) * D], &B[((size_t) h * R + r) * D]); mx = std::max(mx, std::fabs(p[r])); }
        csc[(size_t) t * NKV + h] = mx / 127;
        for (int r = 0; r < R; r++) code[((size_t) t * NKV + h) * R + r] = (int8_t) std::lround(p[r] / mx * 127);
    }
    std::vector<float> outA(NH * D), outB(NH * D), outC(NH * D);
    auto run_dense_perhead = [&]() {
        std::vector<Part> parts((size_t) T * NH);
        #pragma omp parallel
        {
            int th = omp_get_thread_num(); int c0 = (int) ((long) N * th / T), c1 = (int) ((long) N * (th + 1) / T);
            std::vector<int> idx(c1 - c0); for (int j = 0; j < c1 - c0; j++) idx[j] = c0 + j;
            for (int h = 0; h < NH; h++) attend(K.data(), V.data(), h / G, &Q[h * D], idx.data(), c1 - c0, parts[(size_t) th * NH + h]);
        }
        for (int h = 0; h < NH; h++) { Part p = parts[h]; for (int th = 1; th < T; th++) merge(p, parts[(size_t) th * NH + h]); for (int i = 0; i < D; i++) outA[h * D + i] = p.acc[i] / p.s; }
    };
    // grouped: per key row, 6 dot products then 6 axpys from the same V row (row read once from memory)
    auto attend_group = [&](int kvh, const int * idx, int n, Part * p /*G*/) {
        for (int g = 0; g < G; g++) { p[g].m = -INFINITY; p[g].s = 0; std::fill(p[g].acc, p[g].acc + D, 0.f); }
        for (int j = 0; j < n; j++) {
            int t = idx[j];
            const uint16_t * kr = &K[((size_t) t * NKV + kvh) * D]; const uint16_t * vr = &V[((size_t) t * NKV + kvh) * D];
            for (int g = 0; g < G; g++) {
                float sc = dot_f16(kr, &Q[(kvh * G + g) * D]) * (1.0f / 16.0f);
                if (sc > p[g].m) { float c = std::exp(p[g].m - sc); p[g].s *= c; scale(p[g].acc, c); p[g].m = sc; }
                float w = std::exp(sc - p[g].m); p[g].s += w; axpy_f16(p[g].acc, vr, w);
            }
        }
    };
    auto run_dense_grouped = [&](std::vector<float> & out) {
        std::vector<Part> parts((size_t) T * NH);
        #pragma omp parallel
        {
            int th = omp_get_thread_num(); int c0 = (int) ((long) N * th / T), c1 = (int) ((long) N * (th + 1) / T);
            std::vector<int> idx(c1 - c0); for (int j = 0; j < c1 - c0; j++) idx[j] = c0 + j;
            for (int h = 0; h < NKV; h++) attend_group(h, idx.data(), c1 - c0, &parts[(size_t) th * NH + h * G]);
        }
        for (int h = 0; h < NH; h++) { Part p = parts[h]; for (int th = 1; th < T; th++) merge(p, parts[(size_t) th * NH + h]); for (int i = 0; i < D; i++) out[h * D + i] = p.acc[i] / p.s; }
    };
    double t_scan = 0, t_sel = 0, t_att = 0; long union_total = 0;
    auto run_sparse = [&]() {
        auto ta = clk::now();
        // 1) scan: per KV head, 6 projected queries (R dims) x all codes -> scores
        std::vector<float> qp((size_t) NH * R);
        for (int h = 0; h < NH; h++) for (int r = 0; r < R; r++) qp[h * R + r] = 0;
        for (int h = 0; h < NH; h++) for (int r = 0; r < R; r++) { float s = 0; for (int i = 0; i < D; i++) s += Q[h * D + i] * B[((size_t) (h / G) * R + r) * D + i]; qp[h * R + r] = s; }
        std::vector<float> S((size_t) NH * N);
        #pragma omp parallel for schedule(static)
        for (int t = 0; t < N; t++) for (int kvh = 0; kvh < NKV; kvh++) {
            const int8_t * c = &code[((size_t) t * NKV + kvh) * R]; float cs = csc[(size_t) t * NKV + kvh];
            for (int g = 0; g < G; g++) { int h = kvh * G + g; float s = 0; for (int r = 0; r < R; r++) s += c[r] * qp[h * R + r]; S[(size_t) h * N + t] = s * cs; }
        }
        auto tb = clk::now();
        // 2) select: per q head top-k (nth_element), union per KV head (+4 sinks, +64 recent)
        int k = std::max(1, (int) (frac * N));
        std::vector<std::vector<int>> uni(NKV);
        #pragma omp parallel for
        for (int kvh = 0; kvh < NKV; kvh++) {
            std::vector<uint8_t> mark(N, 0);
            for (int t = 0; t < 4; t++) mark[t] = 1;
            for (int t = std::max(0, N - 64); t < N; t++) mark[t] = 1;
            std::vector<int> ord(N);
            for (int g = 0; g < G; g++) {
                const float * s = &S[(size_t) (kvh * G + g) * N];
                for (int t = 0; t < N; t++) ord[t] = t;
                std::nth_element(ord.begin(), ord.begin() + k, ord.end(), [&](int a, int b) { return s[a] > s[b]; });
                for (int j = 0; j < k; j++) mark[ord[j]] = 1;
            }
            for (int t = 0; t < N; t++) if (mark[t]) uni[kvh].push_back(t);
        }
        auto tc = clk::now();
        // 3) exact grouped attention over the union, split across threads
        std::vector<Part> parts((size_t) T * NH);
        #pragma omp parallel
        {
            int th = omp_get_thread_num();
            for (int kvh = 0; kvh < NKV; kvh++) {
                int n = uni[kvh].size(), c0 = (int) ((long) n * th / T), c1 = (int) ((long) n * (th + 1) / T);
                attend_group(kvh, uni[kvh].data() + c0, c1 - c0, &parts[(size_t) th * NH + kvh * G]);
            }
        }
        for (int h = 0; h < NH; h++) { Part p = parts[h]; for (int th = 1; th < T; th++) merge(p, parts[(size_t) th * NH + h]); for (int i = 0; i < D; i++) outC[h * D + i] = p.acc[i] / p.s; }
        auto td = clk::now();
        t_scan += std::chrono::duration<double, std::milli>(tb - ta).count();
        t_sel += std::chrono::duration<double, std::milli>(tc - tb).count();
        t_att += std::chrono::duration<double, std::milli>(td - tc).count();
        union_total = 0; for (auto & u : uni) union_total += u.size();
    };
    auto timeit = [&](auto f) { f(); auto t0 = clk::now(); const int it = 5; for (int i = 0; i < it; i++) f(); return std::chrono::duration<double, std::milli>(clk::now() - t0).count() / it; };
    double ta = timeit(run_dense_perhead), tb = timeit([&] { run_dense_grouped(outB); });
    t_scan = t_sel = t_att = 0;
    double tc = timeit(run_sparse);
    double e = 0, en = 0, eb = 0;
    for (int i = 0; i < NH * D; i++) { e += (outC[i] - outA[i]) * (outC[i] - outA[i]); en += outA[i] * outA[i]; eb += (outB[i] - outA[i]) * (outB[i] - outA[i]); }
    printf("layer=%d keys=%d threads=%d frac=%.3f | dense_perhead_ms=%.2f dense_grouped_ms=%.2f sparse_ms=%.2f (scan %.2f select %.2f attend %.2f) union_rows=%.3f relerr=%.4f grouped_vs_perhead_err=%.1e\n",
           L, N, T, frac, ta, tb, tc, t_scan / 6, t_sel / 6, t_att / 6, union_total / (double) N / NKV, std::sqrt(e / en), std::sqrt(eb / en));
    return 0;
}
