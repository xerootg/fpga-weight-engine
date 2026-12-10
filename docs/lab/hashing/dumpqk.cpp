// dumpqk: prefill a long prompt and dump attention Q/K/V (post-RoPE) of the full-attention layers,
// plus FFN input / SwiGLU activations for a few layers and the final hidden state (result_norm), as raw f16 files for offline analysis.
//
// K and V are dumped for every prompt token; Q and the FFN tensors only for the last QLAST tokens
// (decoded as the final chunk). Env: DUMP_DIR (output dir), QLAST (default 256),
// FFN_LAYERS (comma list, default "11,31,51").
// Build: see build-dumpqk.sh. GPL-3.0-only.
#include "arg.h"
#include "common.h"
#include "log.h"
#include "llama.h"
#include "ggml.h"
#include "ggml-backend.h"

#include <clocale>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <vector>

struct dump_state {
    std::string dir;
    bool capture_last = false;          // true while the final chunk runs
    std::set<int> ffn_layers;
    std::map<std::string, FILE *> files;
    std::set<std::string> seen;          // keys written in the current graph (Vcur has three same-data nodes)
    std::vector<uint8_t> buf;
    std::vector<ggml_fp16_t> h;
};

static bool want(const dump_state & s, const ggml_tensor * t, std::string & key, bool & last_only) {
    const char * n = t->name;
    int il = -1;
    char base[64] = {0};
    if (strcmp(n, "result_norm") == 0) {
        last_only = true; key = "result_norm"; return true;
    }
    const char * dash = strrchr(n, '-');
    if (!dash) return false;
    size_t bl = dash - n;
    if (bl >= sizeof(base)) return false;
    memcpy(base, n, bl);
    il = atoi(dash + 1);
    std::string b(base);
    last_only = false;
    if ((b == "Qcur" || b == "Kcur") && t->op == GGML_OP_ROPE) {
        last_only = (b == "Qcur");
    } else if (b == "Vcur" && t->op != GGML_OP_ROPE) {
        // Vcur is named twice on the same tensor; accept it once (it is not a rope node)
    } else if ((b == "attn_post_norm" || b == "ffn_swiglu") && s.ffn_layers.count(il)) {
        last_only = true;
    } else {
        return false;
    }
    key = b + "-" + std::to_string(il);
    return true;
}

static bool cb(ggml_tensor * t, bool ask, void * ud) {
    auto * s = (dump_state *) ud;
    std::string key; bool last_only;
    if (!want(*s, t, key, last_only)) return false;
    if (last_only && !s->capture_last) return false;
    if (ask) return true;
    if (!s->seen.insert(key).second) return true;
    if (t->type != GGML_TYPE_F32 || !ggml_is_contiguous(t)) {
        LOG_WRN("skip %s type=%d contiguous=%d\n", t->name, t->type, ggml_is_contiguous(t));
        return true;
    }
    const size_t nb = ggml_nbytes(t);
    const float * src;
    if (ggml_backend_buffer_is_host(t->buffer)) {
        src = (const float *) t->data;
    } else {
        s->buf.resize(nb);
        ggml_backend_tensor_get(t, s->buf.data(), 0, nb);
        src = (const float *) s->buf.data();
    }
    const int64_t ne = ggml_nelements(t);
    s->h.resize(ne);
    ggml_fp32_to_fp16_row(src, s->h.data(), ne);
    FILE *& f = s->files[key];
    if (!f) {
        std::string p = s->dir + "/" + key + ".f16";
        f = fopen(p.c_str(), "wb");
        // shape sidecar: ne0 ne1 per token
        std::string ps = s->dir + "/" + key + ".shape";
        FILE * g = fopen(ps.c_str(), "w");
        fprintf(g, "%lld %lld %lld\n", (long long) t->ne[0], (long long) t->ne[1], (long long) t->ne[2]);
        fclose(g);
    }
    fwrite(s->h.data(), sizeof(ggml_fp16_t), ne, f);
    return true;
}

int main(int argc, char ** argv) {
    std::setlocale(LC_NUMERIC, "C");
    dump_state st;
    st.dir = getenv("DUMP_DIR") ? getenv("DUMP_DIR") : ".";
    const int qlast = getenv("QLAST") ? atoi(getenv("QLAST")) : 256;
    {
        std::string fl = getenv("FFN_LAYERS") ? getenv("FFN_LAYERS") : "11,31,51";
        size_t p = 0;
        while (p < fl.size()) {
            size_t q = fl.find(',', p); if (q == std::string::npos) q = fl.size();
            st.ffn_layers.insert(atoi(fl.substr(p, q - p).c_str())); p = q + 1;
        }
    }
    common_params params;
    common_init();
    if (!common_params_parse(argc, argv, params, LLAMA_EXAMPLE_COMMON)) return 1;
    llama_backend_init();
    params.cb_eval = cb;
    params.cb_eval_user_data = &st;
    params.warmup = false;
    auto init = common_init_from_params(params);
    auto * model = init->model();
    auto * ctx = init->context();
    if (!model || !ctx) { LOG_ERR("init failed\n"); return 1; }
    const llama_vocab * vocab = llama_model_get_vocab(model);
    std::vector<llama_token> toks = common_tokenize(ctx, params.prompt, llama_vocab_get_add_bos(vocab), true);
    const int n = (int) toks.size();
    LOG_INF("prompt tokens = %d\n", n);
    {
        FILE * f = fopen((st.dir + "/tokens.i32").c_str(), "wb");
        fwrite(toks.data(), sizeof(llama_token), n, f); fclose(f);
    }
    const int nb = params.n_batch;
    const int split = n - qlast;
    int64_t t0 = ggml_time_us();
    for (int off = 0; off < n;) {
        int len = std::min(nb, (off < split ? split : n) - off);
        st.capture_last = off >= split;
        st.seen.clear();
        common_batch b(ctx);
        for (int i = 0; i < len; ++i) {
            // every token of the final chunk produces output, so result_norm has all its rows
            b.add(toks[off + i], off + i, 0, st.capture_last || off + i == n - 1);
        }
        if (llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, b.get())) { LOG_ERR("decode failed at %d\n", off); return 1; }
        off += len;
        LOG_INF("done %d/%d  %.1f tok/s\n", off, n, off / ((ggml_time_us() - t0) / 1e6));
    }
    for (auto & kv : st.files) fclose(kv.second);
    llama_perf_context_print(ctx);
    llama_backend_free();
    return 0;
}
