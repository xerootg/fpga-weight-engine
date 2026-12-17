// ffnsparse: measure and perturb FFN activation sparsity in llama.cpp models (SwiGLU FFN).
//
// Teacher-forces a token stream (text file, special tokens parsed) through the model once with no
// change (baseline), then once per masking config. In each run an eval callback sees the SwiGLU
// output a = silu(gate) * up of every layer ("ffn_swiglu-L") before ffn_down reads it, keeps the top
// K neurons by a policy-specific score and zeroes the rest in place. Zeroing a neuron is exactly what
// skipping its ffn_down column (and, for predictor policies, its gate/up rows) would compute.
//
// Config string (FS_CONFIGS, ';' separated), each "policy:keep[:lmin-lmax]":
//   oracle   score |a_i|                       (post-hoc; can only save ffn_down bytes)
//   oraclew  score |a_i| * ||W_down[:,i]||     (needs FS_WNORM file)
//   gate     score |silu(g_i)|                 (gate computed in full; saves up + down)
//   up       score |u_i|
//   prev     score |a_i| of the previous token, same layer (temporal reuse)
//   lr       score |silu(g^_i) * u^_i| with low-rank g^,u^ from FS_LOWRANK (saves all three)
//   lrg      score |silu(g^_i)| from FS_LOWRANK
//   random   random keep set (control)
//   thresh   keep |a_i| >= keep * max|a|       (variable count)
//   gpos     keep g_i > keep (threshold on the true gate pre-activation; variable count)
//   lrpos    keep g^_i > keep (threshold on the low-rank gate estimate; variable count)
//   relu     replace silu(g) by relu(g) (exact zeros where g <= keep, keep=0), no fine-tune
// Outputs per config: KLD vs baseline, top-1 agreement, NLL of the actual next token, and a per-layer CSV
// (kept fraction, recall of the oracle top-K set, energy kept sum_kept a^2 / sum a^2, rel L2 error of a).
// A 4th field sets TEAL-style input sparsity on the FFN input x: "none:1:all:0.5" keeps the top half of |x|
// (so half of the gate/up weight columns are not needed), combinable with any policy on a. A 5th field does the
// same on the attention-block input (attn_norm output: feeds attn_qkv/attn_gate/q/k/v/ssm_alpha/ssm_beta).
// FS_DUMP=dir in the baseline run writes x (ffn input), g, u per layer as fp16.
//
// SPDX-License-Identifier: GPL-3.0-only

#include "arg.h"
#include "common.h"
#include "llama.h"
#include "ggml.h"
#include "ggml-backend.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <random>
#include <sstream>
#include <string>
#include <vector>

static std::string env(const char * k, const char * d = "") { const char * v = getenv(k); return v ? v : d; }

struct seg_t { float keep; int lmin, lmax; };
struct cfg_t { std::string pol; float keep = 1.0f; int lmin = 0, lmax = 1 << 20; std::string str; std::vector<seg_t> segs; float xkeep = 1.0f, akeep = 1.0f; };

struct layer_acc { double kept = 0, recall = 0, energy = 0, relerr = 0; long n = 0; double xenergy = 0; long xn = 0; };

struct state_t {
    int n_layer = 0, n_ff = 0, n_embd = 0;
    cfg_t cfg; bool active = false;
    std::vector<std::vector<float>> x, g, u;      // stashed per layer for current ubatch (col-major T x dim)
    std::vector<std::vector<float>> last_a;        // last column of a per layer (for prev across ubatches)
    std::vector<layer_acc> acc;
    // low-rank factors per layer: Bg (r x d), Ag (n_ff x r), Bu, Au
    int r = 0; std::vector<std::vector<float>> Bg, Ag, Bu, Au;
    std::vector<std::vector<float>> wnorm;
    std::string dump; std::map<std::string, FILE *> files;
    std::map<int, std::vector<double>> cov; long cov_n = 0;   // FS_COV: sum of x x^T for selected layers
    std::mt19937 rng{1234};
};

static int layer_of(const char * name, const char * prefix) {
    size_t n = strlen(prefix);
    if (strncmp(name, prefix, n) != 0 || name[n] != '-') return -1;
    return atoi(name + n + 1);
}

static void to_vec(const ggml_tensor * t, std::vector<float> & v) {
    GGML_ASSERT(t->type == GGML_TYPE_F32);
    GGML_ASSERT(ggml_backend_buffer_is_host(t->buffer));
    const int64_t n0 = t->ne[0], n1 = ggml_nrows(t);
    v.resize(n0 * n1);
    for (int64_t j = 0; j < n1; j++) memcpy(v.data() + j * n0, (const char *) t->data + j * t->nb[1], n0 * sizeof(float));
}

static void dump_f16(state_t & S, const std::string & name, const std::vector<float> & v) {
    if (S.dump.empty()) return;
    FILE *& f = S.files[name];
    if (!f) f = fopen((S.dump + "/" + name + ".f16").c_str(), "wb");
    std::vector<ggml_fp16_t> h(v.size());
    ggml_fp32_to_fp16_row(v.data(), h.data(), v.size());
    fwrite(h.data(), 2, h.size(), f);
}

static inline float silu(float z) { return z / (1.0f + expf(-z)); }

static void mask_layer(state_t & S, int il, ggml_tensor * t) {
    const int nf = S.n_ff;
    const int64_t T = ggml_nrows(t);
    const cfg_t & c = S.cfg;
    float keep = c.keep; bool inseg = il >= c.lmin && il <= c.lmax;
    if (!c.segs.empty()) { inseg = false; for (auto & sg : c.segs) if (il >= sg.lmin && il <= sg.lmax) { keep = sg.keep; inseg = true; } }
    const bool apply = S.active && inseg && c.pol != "none";
    const int K = std::max(1, (int) lroundf(keep * nf));
    std::vector<float> score(nf), absa(nf);
    std::vector<int> idx(nf), oidx(nf);
    std::vector<char> keepm(nf), om(nf);
    std::vector<float> ghat, uhat;
    if (apply && (c.pol == "lr" || c.pol == "lrg" || c.pol == "lrpos")) {
        // low-rank prediction for all columns: z = B x (r), pred = A z (n_ff)
        const int r = S.r, d = S.n_embd;
        ghat.assign((size_t) T * nf, 0.f); uhat.assign((size_t) T * nf, 0.f);
        const auto & X = S.x[il];
        std::vector<float> zg((size_t) T * r), zu((size_t) T * r);
        #pragma omp parallel for collapse(2)
        for (int64_t j = 0; j < T; j++) for (int k = 0; k < r; k++) {
            const float * xr = X.data() + j * d; const float * bg = S.Bg[il].data() + (size_t) k * d; const float * bu = S.Bu[il].data() + (size_t) k * d;
            float sg = 0, su = 0; for (int i = 0; i < d; i++) { sg += bg[i] * xr[i]; su += bu[i] * xr[i]; }
            zg[j * r + k] = sg; zu[j * r + k] = su;
        }
        #pragma omp parallel for collapse(2)
        for (int64_t j = 0; j < T; j++) for (int i = 0; i < nf; i++) {
            const float * ag = S.Ag[il].data() + (size_t) i * r; const float * au = S.Au[il].data() + (size_t) i * r;
            float sg = 0, su = 0; for (int k = 0; k < r; k++) { sg += ag[k] * zg[j * r + k]; su += au[k] * zu[j * r + k]; }
            ghat[j * nf + i] = sg; uhat[j * nf + i] = su;
        }
    }
    std::vector<float> prevcol = S.last_a[il];
    for (int64_t j = 0; j < T; j++) {
        float * a = (float *) ((char *) t->data + j * t->nb[1]);
        double e_all = 0; float amax = 0;
        for (int i = 0; i < nf; i++) { absa[i] = fabsf(a[i]); e_all += (double) a[i] * a[i]; amax = std::max(amax, absa[i]); }
        std::vector<float> cur(a, a + nf);
        if (apply) {
            bool have = true;
            if (c.pol == "oracle" || c.pol == "thresh") for (int i = 0; i < nf; i++) score[i] = absa[i];
            else if (c.pol == "oraclew") for (int i = 0; i < nf; i++) score[i] = absa[i] * S.wnorm[il][i];
            else if (c.pol == "gate") for (int i = 0; i < nf; i++) score[i] = fabsf(silu(S.g[il][j * nf + i]));
            else if (c.pol == "up") for (int i = 0; i < nf; i++) score[i] = fabsf(S.u[il][j * nf + i]);
            else if (c.pol == "prev") { if (prevcol.empty()) have = false; else for (int i = 0; i < nf; i++) score[i] = fabsf(prevcol[i]); }
            else if (c.pol == "lr") for (int i = 0; i < nf; i++) score[i] = fabsf(silu(ghat[j * nf + i]) * uhat[j * nf + i]);
            else if (c.pol == "lrg") for (int i = 0; i < nf; i++) score[i] = fabsf(silu(ghat[j * nf + i]));
            else if (c.pol == "random") for (int i = 0; i < nf; i++) score[i] = std::uniform_real_distribution<float>(0, 1)(S.rng);
            // sign/threshold policies: score is the gate pre-activation (true or low-rank), keep is the threshold
            else if (c.pol == "gpos" || c.pol == "relu") for (int i = 0; i < nf; i++) score[i] = S.g[il][j * nf + i];
            else if (c.pol == "lrpos") for (int i = 0; i < nf; i++) score[i] = ghat[j * nf + i];
            else { fprintf(stderr, "bad policy %s\n", c.pol.c_str()); exit(1); }
            int Kj = K;
            if (c.pol == "thresh") { Kj = 0; for (int i = 0; i < nf; i++) Kj += absa[i] >= keep * amax; Kj = std::max(Kj, 1); }
            const bool bythr = c.pol == "gpos" || c.pol == "relu" || c.pol == "lrpos";
            if (bythr) { Kj = 0; for (int i = 0; i < nf; i++) Kj += score[i] > keep; Kj = std::max(Kj, 1); }
            if (c.pol == "relu") // ReLU-fied what-if (no fine-tune): a = relu(g) * u instead of silu(g) * u
                for (int i = 0; i < nf; i++) { const float g = S.g[il][j * nf + i]; if (g > 0) a[i] = g * S.u[il][j * nf + i]; }
            std::fill(keepm.begin(), keepm.end(), 1);
            if (have) {
                for (int i = 0; i < nf; i++) idx[i] = i;
                std::nth_element(idx.begin(), idx.begin() + Kj, idx.end(), [&](int p, int q) { return score[p] > score[q]; });
                std::fill(keepm.begin(), keepm.end(), 0);
                for (int k = 0; k < Kj; k++) keepm[idx[k]] = 1;
            }
            // oracle top-Kj set for recall
            for (int i = 0; i < nf; i++) oidx[i] = i;
            std::nth_element(oidx.begin(), oidx.begin() + Kj, oidx.end(), [&](int p, int q) { return absa[p] > absa[q]; });
            std::fill(om.begin(), om.end(), 0);
            for (int k = 0; k < Kj; k++) om[oidx[k]] = 1;
            long kept = 0, hit = 0; double e_keep = 0, e_err = 0;
            for (int i = 0; i < nf; i++) {
                if (keepm[i]) { kept++; hit += om[i]; e_keep += (double) a[i] * a[i]; }
                else { e_err += (double) a[i] * a[i]; a[i] = 0.f; }
            }
            layer_acc & L = S.acc[il];
            L.kept += (double) kept / nf; L.recall += have ? (double) hit / Kj : 1.0;
            L.energy += e_all > 0 ? e_keep / e_all : 1; L.relerr += e_all > 0 ? sqrt(e_err / e_all) : 0; L.n++;
        }
        // temporal reuse uses the previous token's activations as computed in this run (unmasked values)
        prevcol = cur;
    }
    S.last_a[il] = prevcol;
}

// TEAL-style input sparsity for gate/up: zero all but the top xkeep fraction of |x| in each token's FFN input.
// Skipping x_j means W_gate[:, j] and W_up[:, j] are never read (needs input-channel-major weight storage).
static void mask_x(state_t & S, int il, ggml_tensor * t, float keep, bool stats) {
    const cfg_t & c = S.cfg;
    if (!S.active || keep >= 1.0f || il < c.lmin || il > c.lmax) return;
    const int d = t->ne[0];
    const int K = std::max(1, (int) lroundf(keep * d));
    std::vector<int> idx(d);
    for (int64_t j = 0; j < ggml_nrows(t); j++) {
        float * x = (float *) ((char *) t->data + j * t->nb[1]);
        for (int i = 0; i < d; i++) idx[i] = i;
        std::nth_element(idx.begin(), idx.begin() + K, idx.end(), [&](int p, int q) { return fabsf(x[p]) > fabsf(x[q]); });
        double e_all = 0, e_keep = 0;
        for (int i = 0; i < d; i++) e_all += (double) x[i] * x[i];
        std::vector<char> keepm(d, 0);
        for (int k = 0; k < K; k++) keepm[idx[k]] = 1;
        for (int i = 0; i < d; i++) { if (keepm[i]) e_keep += (double) x[i] * x[i]; else x[i] = 0.f; }
        if (stats) { S.acc[il].xenergy += e_all > 0 ? e_keep / e_all : 1; S.acc[il].xn++; }
    }
}

static bool cb_eval(ggml_tensor * t, bool ask, void * ud) {
    state_t & S = *(state_t *) ud;
    int il;
    if (ask) {
        return layer_of(t->name, "attn_post_norm") >= 0 || layer_of(t->name, "attn_norm") >= 0 || layer_of(t->name, "ffn_swiglu") >= 0 ||
               layer_of(t->name, "ffn_gate") >= 0 || layer_of(t->name, "ffn_up") >= 0;
    }
    if (ggml_nelements(t) == 0) return true;
    if ((il = layer_of(t->name, "attn_post_norm")) >= 0 && il < S.n_layer) {
        to_vec(t, S.x[il]); dump_f16(S, "x_" + std::to_string(il), S.x[il]); mask_x(S, il, t, S.cfg.xkeep, true);
        auto it = S.cov.find(il);
        if (it != S.cov.end()) {
            const int d = S.n_embd; const int64_t T = ggml_nrows(t); const float * X = S.x[il].data(); double * C = it->second.data();
            #pragma omp parallel for schedule(dynamic, 16)
            for (int p = 0; p < d; p++) for (int64_t j = 0; j < T; j++) { const double xp = X[j * d + p]; const float * xr = X + j * d;
                for (int q = 0; q <= p; q++) C[(size_t) p * d + q] += xp * xr[q]; }
            if (il == S.cov.begin()->first) S.cov_n += T;
        }
    }
    else if ((il = layer_of(t->name, "attn_norm")) >= 0 && il < S.n_layer) mask_x(S, il, t, S.cfg.akeep, false);
    else if ((il = layer_of(t->name, "ffn_gate")) >= 0 && il < S.n_layer) { to_vec(t, S.g[il]); dump_f16(S, "g_" + std::to_string(il), S.g[il]); }
    else if ((il = layer_of(t->name, "ffn_up")) >= 0 && il < S.n_layer) { to_vec(t, S.u[il]); dump_f16(S, "u_" + std::to_string(il), S.u[il]); }
    else if ((il = layer_of(t->name, "ffn_swiglu")) >= 0 && il < S.n_layer) mask_layer(S, il, t);
    return true;
}

static std::vector<float> read_f32(const std::string & path, size_t n, size_t off) {
    std::vector<float> v(n);
    FILE * f = fopen(path.c_str(), "rb"); GGML_ASSERT(f);
    fseek(f, off, SEEK_SET); GGML_ASSERT(fread(v.data(), 4, n, f) == n); fclose(f);
    return v;
}

int main(int argc, char ** argv) {
    common_params params;
    common_init();
    if (!common_params_parse(argc, argv, params, LLAMA_EXAMPLE_COMMON)) return 1;
    llama_backend_init();

    static state_t S;
    params.cb_eval = cb_eval;
    params.cb_eval_user_data = &S;
    params.warmup = false;

    auto init = common_init_from_params(params);
    llama_model * model = init->model();
    llama_context * ctx = init->context();
    GGML_ASSERT(model && ctx);
    const llama_vocab * vocab = llama_model_get_vocab(model);
    const int n_vocab = llama_vocab_n_tokens(vocab);

    S.n_layer = std::stoi(env("FS_NLAYER", "64"));
    S.n_ff = std::stoi(env("FS_NFF", "17408"));
    S.n_embd = llama_model_n_embd(model);
    S.x.resize(S.n_layer); S.g.resize(S.n_layer); S.u.resize(S.n_layer); S.last_a.resize(S.n_layer); S.acc.resize(S.n_layer);

    std::ifstream fin(params.prompt_file); std::stringstream ss; ss << fin.rdbuf();
    std::vector<llama_token> toks = common_tokenize(ctx, ss.str(), false, true);
    const int T = std::min<int>(toks.size(), std::stoi(env("FS_MAXTOK", "4096")));
    const int skip = std::stoi(env("FS_SKIP", "16"));   // positions excluded from quality metrics
    fprintf(stderr, "tokens: %d\n", T);

    if (!env("FS_WNORM").empty()) {
        S.wnorm.resize(S.n_layer);
        for (int l = 0; l < S.n_layer; l++) S.wnorm[l] = read_f32(env("FS_WNORM"), S.n_ff, (size_t) l * S.n_ff * 4);
    }
    if (!env("FS_LOWRANK").empty()) {
        FILE * f = fopen(env("FS_LOWRANK").c_str(), "rb"); GGML_ASSERT(f);
        int32_t h[4]; GGML_ASSERT(fread(h, 4, 4, f) == 4); fclose(f);
        GGML_ASSERT(h[0] == S.n_layer && h[2] == S.n_embd && h[3] == S.n_ff);
        S.r = h[1];
        const size_t nb = (size_t) S.r * S.n_embd, na = (size_t) S.n_ff * S.r;
        size_t off = 16;
        S.Bg.resize(S.n_layer); S.Ag.resize(S.n_layer); S.Bu.resize(S.n_layer); S.Au.resize(S.n_layer);
        for (int l = 0; l < S.n_layer; l++) {
            S.Bg[l] = read_f32(env("FS_LOWRANK"), nb, off); off += nb * 4;
            S.Ag[l] = read_f32(env("FS_LOWRANK"), na, off); off += na * 4;
            S.Bu[l] = read_f32(env("FS_LOWRANK"), nb, off); off += nb * 4;
            S.Au[l] = read_f32(env("FS_LOWRANK"), na, off); off += na * 4;
        }
        fprintf(stderr, "low-rank factors r=%d loaded\n", S.r);
    }

    const int n_batch = llama_n_batch(ctx);
    if (!env("FS_COV").empty()) {
        // calibration mode: accumulate the second-moment matrix of the FFN input for some layers over a long text,
        // in independent segments of n_batch tokens; no logits kept. Writes <FS_COV>/cov_L.f64 (lower triangle filled).
        std::stringstream ls(env("FS_COVLAYERS", "8,24,40,56")); std::string li;
        while (std::getline(ls, li, ',')) S.cov[std::stoi(li)].assign((size_t) S.n_embd * S.n_embd, 0.0);
        llama_batch b = llama_batch_init(n_batch, 0, 1);
        const int64_t tc = ggml_time_us();
        for (int p0 = 0; p0 + 16 < T; p0 += n_batch) {
            const int n = std::min(n_batch, T - p0);
            llama_memory_clear(llama_get_memory(ctx), true);
            b.n_tokens = n;
            for (int i = 0; i < n; i++) { b.token[i] = toks[p0 + i]; b.pos[i] = i; b.n_seq_id[i] = 1; b.seq_id[i][0] = 0; b.logits[i] = i == n - 1; }
            if (llama_decode(ctx, b)) { fprintf(stderr, "decode failed\n"); return 1; }
            fprintf(stderr, "cov: %d / %d tokens, %.0f s\n", p0 + n, T, (ggml_time_us() - tc) / 1e6);
        }
        for (auto & kv : S.cov) {
            FILE * f = fopen((env("FS_COV") + "/cov_" + std::to_string(kv.first) + ".f64").c_str(), "wb");
            fwrite(kv.second.data(), 8, kv.second.size(), f); fclose(f);
        }
        printf("cov done: %ld tokens\n", S.cov_n);
        llama_batch_free(b);
        return 0;
    }
    llama_batch batch = llama_batch_init(n_batch, 0, 1);

    // run the stream; returns log-softmax rows for all positions (T x n_vocab) in out
    auto run = [&](std::vector<float> & lp) {
        llama_memory_clear(llama_get_memory(ctx), true);
        for (auto & v : S.last_a) v.clear();
        lp.assign((size_t) T * n_vocab, 0.f);
        for (int p0 = 0; p0 < T; p0 += n_batch) {
            const int n = std::min(n_batch, T - p0);
            batch.n_tokens = n;
            for (int i = 0; i < n; i++) {
                batch.token[i] = toks[p0 + i]; batch.pos[i] = p0 + i; batch.n_seq_id[i] = 1;
                batch.seq_id[i][0] = 0; batch.logits[i] = 1;
            }
            if (llama_decode(ctx, batch)) { fprintf(stderr, "decode failed\n"); exit(1); }
            for (int i = 0; i < n; i++) {
                const float * lg = llama_get_logits_ith(ctx, i);
                float mx = -INFINITY; for (int v = 0; v < n_vocab; v++) mx = std::max(mx, lg[v]);
                double s = 0; for (int v = 0; v < n_vocab; v++) s += exp(lg[v] - mx);
                const float lse = mx + log(s);
                float * o = lp.data() + (size_t) (p0 + i) * n_vocab;
                for (int v = 0; v < n_vocab; v++) o[v] = lg[v] - lse;
            }
        }
    };

    if (!env("FS_GEN").empty()) {
        // generation mode: dense prompt processing, then greedy decode FS_GEN tokens one at a time with the policy
        // active (the decode path is where skipping saves bandwidth). Reports the first divergence from the dense run
        // and writes each continuation to <FS_OUT>_gen_<config>.txt.
        const int ngen = std::stoi(env("FS_GEN"));
        const std::string out = env("FS_OUT", "results");
        llama_batch b = llama_batch_init(std::max(n_batch, 1), 0, 1);
        auto generate = [&](bool active, std::vector<llama_token> & gen) {
            llama_memory_clear(llama_get_memory(ctx), true);
            for (auto & v : S.last_a) v.clear();
            S.active = false;
            for (int p0 = 0; p0 < T; p0 += n_batch) {
                const int n = std::min(n_batch, T - p0);
                b.n_tokens = n;
                for (int i = 0; i < n; i++) { b.token[i] = toks[p0 + i]; b.pos[i] = p0 + i; b.n_seq_id[i] = 1; b.seq_id[i][0] = 0; b.logits[i] = i == n - 1; }
                if (llama_decode(ctx, b)) { fprintf(stderr, "decode failed\n"); exit(1); }
            }
            S.active = active;
            gen.clear();
            for (int k = 0; k < ngen; k++) {
                const float * lg = llama_get_logits_ith(ctx, -1);
                const llama_token tk = std::max_element(lg, lg + n_vocab) - lg;
                gen.push_back(tk);
                if (llama_vocab_is_eog(vocab, tk)) break;
                b.n_tokens = 1; b.token[0] = tk; b.pos[0] = T + k; b.n_seq_id[0] = 1; b.seq_id[0][0] = 0; b.logits[0] = 1;
                if (llama_decode(ctx, b)) { fprintf(stderr, "decode failed\n"); exit(1); }
            }
        };
        auto detok = [&](const std::vector<llama_token> & g) { std::string r; for (auto t : g) r += common_token_to_piece(ctx, t); return r; };
        std::vector<llama_token> ref, cur;
        generate(false, ref);
        { FILE * f = fopen((out + "_gen_dense.txt").c_str(), "w"); fputs(detok(ref).c_str(), f); fclose(f); }
        FILE * fs = fopen((out + "_gen.csv").c_str(), "a");
        fprintf(fs, "# prompt=%s prompt_tokens=%d dense_tokens=%zu\nconfig,first_divergence,gen_tokens,identical\n", params.prompt_file.c_str(), T, ref.size());
        std::stringstream cs(env("FS_CONFIGS", "oracle:0.5")); std::string item;
        while (std::getline(cs, item, ';')) {
            if (item.empty()) continue;
            cfg_t c; c.str = item;
            std::vector<std::string> parts; std::stringstream is(item); std::string p;
            while (std::getline(is, p, ':')) parts.push_back(p);
            c.pol = parts[0];
            if (parts.size() > 1 && parts[1].find('@') != std::string::npos) {
                std::stringstream ks(parts[1]); std::string seg;
                while (std::getline(ks, seg, '+')) { seg_t sg; sscanf(seg.c_str(), "%f@%d-%d", &sg.keep, &sg.lmin, &sg.lmax); c.segs.push_back(sg); }
            } else if (parts.size() > 1) c.keep = std::stof(parts[1]);
            if (parts.size() > 2 && parts[2] != "all") sscanf(parts[2].c_str(), "%d-%d", &c.lmin, &c.lmax);
            if (parts.size() > 3) c.xkeep = std::stof(parts[3]);
            if (parts.size() > 4) c.akeep = std::stof(parts[4]);
            S.cfg = c;
            const int64_t t1 = ggml_time_us();
            generate(true, cur);
            size_t div = 0; while (div < ref.size() && div < cur.size() && ref[div] == cur[div]) div++;
            const bool same = cur == ref;
            fprintf(fs, "%s,%zu,%zu,%d\n", item.c_str(), div, cur.size(), same); fflush(fs);
            FILE * f = fopen((out + "_gen_" + item + ".txt").c_str(), "w"); fputs(detok(cur).c_str(), f); fclose(f);
            printf("%-34s first divergence at %zu of %zu (%s) %.0f s\n", item.c_str(), div, ref.size(), same ? "identical" : "differs", (ggml_time_us() - t1) / 1e6);
            fflush(stdout);
        }
        fclose(fs);
        llama_batch_free(b);
        return 0;
    }

    std::vector<float> base, cur;
    S.dump = env("FS_DUMP");
    S.active = false;
    const int64_t t0 = ggml_time_us();
    run(base);
    fprintf(stderr, "baseline run %.1f s\n", (ggml_time_us() - t0) / 1e6);
    for (auto & kv : S.files) fclose(kv.second);
    S.files.clear(); S.dump.clear();

    auto nll_of = [&](const std::vector<float> & lp) {
        double s = 0; int n = 0;
        for (int p = skip; p + 1 < T; p++) { s -= lp[(size_t) p * n_vocab + toks[p + 1]]; n++; }
        return s / n;
    };
    const double base_nll = nll_of(base);
    std::vector<int> base_top(T);
    for (int p = 0; p < T; p++) { const float * b = base.data() + (size_t) p * n_vocab; base_top[p] = std::max_element(b, b + n_vocab) - b; }

    const std::string out = env("FS_OUT", "results");
    FILE * fs = fopen((out + "_summary.csv").c_str(), "a");
    fprintf(fs, "# text=%s tokens=%d base_nll=%.5f\n", params.prompt_file.c_str(), T, base_nll);
    fprintf(fs, "config,kld,top1,nll,dnll,kept,recall,energy,relerr,x_energy\n");
    fflush(fs);
    printf("base nll %.4f\n", base_nll);

    std::stringstream cs(env("FS_CONFIGS", "oracle:0.5"));
    std::string item;
    while (std::getline(cs, item, ';')) {
        if (item.empty()) continue;
        cfg_t c; c.str = item;
        std::vector<std::string> parts; std::stringstream is(item); std::string p;
        while (std::getline(is, p, ':')) parts.push_back(p);
        c.pol = parts[0];
        if (parts.size() > 1 && parts[1].find('@') != std::string::npos) {
            // per-layer-range keep list: keep@lmin-lmax+keep@lmin-lmax+...
            std::stringstream ks(parts[1]); std::string seg;
            while (std::getline(ks, seg, '+')) { seg_t sg; sscanf(seg.c_str(), "%f@%d-%d", &sg.keep, &sg.lmin, &sg.lmax); c.segs.push_back(sg); }
        } else if (parts.size() > 1) c.keep = std::stof(parts[1]);
        if (parts.size() > 2 && parts[2] != "all") { sscanf(parts[2].c_str(), "%d-%d", &c.lmin, &c.lmax); }
        if (parts.size() > 3) c.xkeep = std::stof(parts[3]);
        if (parts.size() > 4) c.akeep = std::stof(parts[4]);
        S.cfg = c; S.active = true;
        for (auto & a : S.acc) a = layer_acc();
        const int64_t t1 = ggml_time_us();
        run(cur);
        double kld = 0; int agree = 0, n = 0;
        for (int p = skip; p < T; p++) {
            const float * b = base.data() + (size_t) p * n_vocab; const float * q = cur.data() + (size_t) p * n_vocab;
            double k = 0; for (int v = 0; v < n_vocab; v++) { const float pb = expf(b[v]); if (pb > 0) k += pb * (b[v] - q[v]); }
            kld += k; n++;
            agree += (std::max_element(q, q + n_vocab) - q) == base_top[p];
        }
        const double nll = nll_of(cur);
        double kept = 0, rec = 0, en = 0, re = 0, xe = 0; int nl = 0, nx = 0;
        for (int l = 0; l < S.n_layer; l++) if (S.acc[l].xn) { xe += S.acc[l].xenergy / S.acc[l].xn; nx++; }
        FILE * fl = fopen((out + "_layers_" + item + ".csv").c_str(), "w");
        fprintf(fl, "layer,kept,recall,energy,relerr\n");
        for (int l = 0; l < S.n_layer; l++) {
            const layer_acc & L = S.acc[l]; if (!L.n) continue;
            fprintf(fl, "%d,%.5f,%.5f,%.5f,%.5f\n", l, L.kept / L.n, L.recall / L.n, L.energy / L.n, L.relerr / L.n);
            kept += L.kept / L.n; rec += L.recall / L.n; en += L.energy / L.n; re += L.relerr / L.n; nl++;
        }
        fclose(fl);
        nl = std::max(nl, 1);
        fprintf(fs, "%s,%.5f,%.4f,%.5f,%+.5f,%.4f,%.4f,%.4f,%.4f,%.4f\n", item.c_str(), kld / n, (double) agree / n, nll, nll - base_nll,
                kept / nl, rec / nl, en / nl, re / nl, nx ? xe / nx : 1.0);
        fflush(fs);
        printf("%-22s kld %.4f top1 %.3f dnll %+.4f kept %.3f recall %.3f energy %.4f (%.0f s)\n", item.c_str(), kld / n, (double) agree / n,
               nll - base_nll, kept / nl, rec / nl, en / nl, (ggml_time_us() - t1) / 1e6);
        fflush(stdout);
    }
    fclose(fs);
    llama_batch_free(batch);
    llama_backend_free();
    return 0;
}
