// SPDX-License-Identifier: GPL-3.0-only
//
// fwe-ref: greedy reference decode for the M1 step-5 correctness check (docs/m1-step5.md).
// Loads the model with the lab's place8k placement (all layers on the GPU, ffn_gate/up/down weights on the CPU),
// prefills a raw prompt, then generates N tokens greedily, one llama_decode per token (single-column matmuls, the
// path the FPGA hook takes). Per step it writes the token id, a 64-bit FNV-1a hash over the bits of every logit,
// and the top-k logits as exact hex floats; the final step's full logits go to <out>.last.f32.
// Two runs agree bit for bit when every line of the .tsv files and the .last.f32 files are identical.
//
// usage: fwe_ref -m model.gguf -f prompt.txt -o out_prefix [-n 128] [-t 8] [-c 4096] [-ngl 99] [-k 20]
//                [-ctk q8_0|f16] [--no-ffn-cpu]
// The prompt file is used verbatim (already chat-formatted; special tokens parsed, no BOS added), as the lab's
// client.py sends it to llama-server. Generation does not stop at end-of-generation tokens.

#include <algorithm>
#include <chrono>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "ggml-backend.h"
#include "llama.h"

static void die(const std::string & msg) {
    fprintf(stderr, "fwe_ref: %s\n", msg.c_str());
    exit(1);
}

static uint64_t fnv1a(const void * p, size_t n) {
    const uint8_t * b = (const uint8_t *)p;
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < n; ++i) { h ^= b[i]; h *= 0x100000001b3ull; }
    return h;
}

static double now_s() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

int main(int argc, char ** argv) {
    std::string model, prompt_file, out;
    int n_predict = 128, n_threads = 8, n_ctx = 4096, ngl = 99, top_k = 20;
    bool ffn_cpu = true;
    ggml_type kv_type = GGML_TYPE_Q8_0;
    for (int i = 1; i < argc; ++i) {
        const std::string a = argv[i];
        auto next = [&]() -> const char * { if (i + 1 >= argc) die("missing value for " + a); return argv[++i]; };
        if (a == "-m") model = next();
        else if (a == "-f") prompt_file = next();
        else if (a == "-o") out = next();
        else if (a == "-n") n_predict = atoi(next());
        else if (a == "-t") n_threads = atoi(next());
        else if (a == "-c") n_ctx = atoi(next());
        else if (a == "-ngl") ngl = atoi(next());
        else if (a == "-k") top_k = atoi(next());
        else if (a == "-ctk") { const std::string v = next(); kv_type = v == "f16" ? GGML_TYPE_F16 : GGML_TYPE_Q8_0; }
        else if (a == "--no-ffn-cpu") ffn_cpu = false;
        else die("unknown argument " + a);
    }
    if (model.empty() || prompt_file.empty() || out.empty()) die("need -m, -f and -o");

    std::ifstream pf(prompt_file, std::ios::binary);
    if (!pf) die("cannot open prompt file " + prompt_file);
    std::stringstream ss;
    ss << pf.rdbuf();
    const std::string prompt = ss.str();

    llama_backend_init();

    ggml_backend_dev_t cpu_dev = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU);
    if (!cpu_dev) die("no CPU device");
    const llama_model_tensor_buft_override overrides[] = {
        {"blk\\.[0-9]+\\.ffn_(gate|up|down)\\.weight", ggml_backend_dev_buffer_type(cpu_dev)},
        {nullptr, nullptr},
    };

    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = ngl;
    if (ffn_cpu) mp.tensor_buft_overrides = overrides;
    llama_model * mdl = llama_model_load_from_file(model.c_str(), mp);
    if (!mdl) die("model load failed");
    const llama_vocab * vocab = llama_model_get_vocab(mdl);
    const int n_vocab = llama_vocab_n_tokens(vocab);
    if (top_k > n_vocab) top_k = n_vocab;

    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = (uint32_t)n_ctx;
    cp.n_batch = 2048;
    cp.n_ubatch = 512;
    cp.n_threads = n_threads;
    cp.n_threads_batch = n_threads;
    cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    cp.type_k = kv_type;
    cp.type_v = kv_type;
    cp.no_perf = false;
    llama_context * ctx = llama_init_from_model(mdl, cp);
    if (!ctx) die("context creation failed");

    std::vector<llama_token> toks(prompt.size() + 16);
    const int n_prompt = llama_tokenize(vocab, prompt.data(), (int32_t)prompt.size(), toks.data(), (int32_t)toks.size(),
                                        /*add_special=*/false, /*parse_special=*/true);
    if (n_prompt <= 0) die("tokenize failed");
    toks.resize(n_prompt);
    if (n_prompt + n_predict > n_ctx) die("prompt + n_predict exceeds the context");

    const double t_pp0 = now_s();
    for (int i = 0; i < n_prompt; i += (int)cp.n_batch) {
        const int n = std::min((int)cp.n_batch, n_prompt - i);
        if (llama_decode(ctx, llama_batch_get_one(toks.data() + i, n)) != 0) die("prompt decode failed");
    }
    llama_synchronize(ctx);  // llama_decode may return with work pending; the timers must include it
    const double t_pp = now_s() - t_pp0;

    FILE * ft = fopen((out + ".tsv").c_str(), "w");
    if (!ft) die("cannot open output " + out + ".tsv");
    fprintf(ft, "# model=%s prompt=%s n_prompt=%d n_predict=%d threads=%d ctx=%d kv=%s ffn_cpu=%d\n", model.c_str(),
            prompt_file.c_str(), n_prompt, n_predict, n_threads, n_ctx, ggml_type_name(kv_type), (int)ffn_cpu);
    fprintf(ft, "step\ttoken\tlogits_fnv64\ttop%d(id=logit)\n", top_k);

    std::vector<int> idx(n_vocab);
    std::string text;
    double t_tg = 0;
    for (int step = 0; step < n_predict; ++step) {
        const float * logits = llama_get_logits_ith(ctx, -1);
        if (!logits) die("no logits");
        int best = 0;
        for (int v = 1; v < n_vocab; ++v) if (logits[v] > logits[best]) best = v;
        for (int v = 0; v < n_vocab; ++v) idx[v] = v;
        std::partial_sort(idx.begin(), idx.begin() + top_k, idx.end(), [&](int a, int b) {
            return logits[a] > logits[b] || (logits[a] == logits[b] && a < b);
        });
        fprintf(ft, "%d\t%d\t%016" PRIx64 "\t", step, best, fnv1a(logits, sizeof(float) * (size_t)n_vocab));
        for (int k = 0; k < top_k; ++k) fprintf(ft, "%s%d=%a", k ? "," : "", idx[k], logits[idx[k]]);
        fprintf(ft, "\n");
        if (step == n_predict - 1) {
            FILE * fl = fopen((out + ".last.f32").c_str(), "wb");
            if (!fl || fwrite(logits, sizeof(float), (size_t)n_vocab, fl) != (size_t)n_vocab) die("cannot write logits");
            fclose(fl);
        }
        char piece[256];
        const int np = llama_token_to_piece(vocab, best, piece, sizeof(piece), 0, true);
        if (np > 0) text.append(piece, np);
        if (step + 1 < n_predict) {
            llama_token t = best;
            const double t0 = now_s();
            if (llama_decode(ctx, llama_batch_get_one(&t, 1)) != 0) die("decode failed");
            llama_synchronize(ctx);
            t_tg += now_s() - t0;
        }
    }
    fclose(ft);

    FILE * fx = fopen((out + ".txt").c_str(), "w");
    if (fx) { fwrite(text.data(), 1, text.size(), fx); fclose(fx); }
    printf("fwe_ref %s: n_prompt=%d prefill %.2f s (%.1f t/s), %d single-token decodes %.2f s (%.3f t/s)\n",
           out.c_str(), n_prompt, t_pp, n_prompt / t_pp, n_predict - 1, t_tg, (n_predict - 1) / t_tg);

    llama_free(ctx);
    llama_model_free(mdl);
    llama_backend_free();
    return 0;
}
