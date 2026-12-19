# GLM-5.3-Flash on fwe-engine: the plan

Written Friday 2026-12-18. Revised the same evening against the model's own files and papers
(see "Model ground truth" below). Replaces the effort figures in `fwe-vs-fork-gap-2026-12-18.md`.
Status: plan only. Nothing here has been started, built or run. The spec and reference files it
points at do exist (uncommitted, in `fwe-engine/docs/spec/glm-5.3-flash/`).

## Short version

- **Work:** about 58 planned PRs plus about 29 follow-up fix PRs. About 125 agent-hours in total (about 99 planned, about 26 follow-up). The evening revision added about 12 hours, nearly all in M1: the mHC, KDA, MLA and k-pool indexer each turned out to be a separate port with its own reference, not one PR each for "A" and "B".
- **Calendar:** about three and a half weeks to the Spark cutover if each production box gets one window a day. About six weeks at three windows a week. The first GLM tokens (tiny model, in CI) come after about 25 agent-hours of PRs (SV01, SV02, G1 to G7 = 25.25), about 10 hours on the longest chain, so day two or three with one driver.
- **What sets the calendar:** hardware windows on the Spark and the GH200 (about 15 to 17 on the Spark, about 10 to 11 on the GH200, counted from the tables in section 5), not writing. Writing was never the bound in any measured PR.
- **Not "months", and not "two hours".** A new architecture on the existing skeleton is hours (Qwen4: 3 PRs, 2.5 to 4.5 h). A production server feature set, held to byte-identical output on two production boxes, is days of PRs and weeks of windows.
- **The GLM-5 technical report does not describe this model.** Flash's architecture ground truth is `config.json` plus the transformers `glm5_next` code; the papers give rationale, and MTP rests on the fork alone. Details in the next section.
- **Unknown until milestone M2:** how fast fwe runs GLM on the Spark and GH200. No number exists. The plan promises parity with the fork as the target, not a gain.
- **The fork keeps serving the whole time.** fwe only runs inside windows, then as a canary beside the fork behind llm-router. Rollback is one reverted PR.

## Model ground truth (read before the tables)

Every architectural claim below rests on these, in this order of authority. Where two sources
disagree, the plan says which one fwe follows and why.

| Source | Where | What it settles |
|---|---|---|
| **Spec** `fwe-engine/docs/spec/glm-5.3-flash/SPEC.md` (13 sections, every claim cites file:line) | written 2026-12-18 from the files below; `README.md` beside it lists origins, pinned commits and licences | the engine's ground truth: shapes, layer schedule, norms and fp32 islands, mHC, KDA, DSA with k-pool, MoE, tokenizer, template, MTP (fork-only), vision |
| **Model files** HF `zai-org/GLM-5.3-Flash` at commit `46a050be` (MIT) | `fwe-engine/docs/spec/glm-5.3-flash/{config.json,generation_config.json,tokenizer_config.json,chat_template.jinja,processor_config.json}`; full copies incl. `tokenizer.json` and the safetensors index under `fwe-notes/docs/refs/glm/hf/` | the 45-layer schedule (34 KDA at i%4!=3, 11 DSA at 3,7,..,43), dense layers 0 to 2, 288 experts top-8 plus one shared, NextN layer 45, vocab 154880, eos ids, sampling defaults |
| **Model code** transformers `src/transformers/models/glm5_next/` at `2905ee39` (Apache-2.0); the HF repo ships no modeling code of its own | `fwe-engine/docs/spec/glm-5.3-flash/{configuration,modeling,processing,image_processing,video_processing}_glm5_next.py`; modular file, `masking_utils.py`, `cache_utils.py`, `conversion_mapping.py` under `fwe-notes/docs/refs/glm/transformers_*` | the arithmetic: Sinkhorn order and floors, KDA gate `g = -5 * sigmoid(exp(A_log) * g_raw)`, k-pool grouping and tail carry, router sigmoid plus bias then x2.5, SwiGLU clamp 10, bf16 cast points, NoPE everywhere in text. **It ignores layer 45**, so it is no reference for MTP. |
| **Papers** (PDF, `pdftotext` and abstract page each) | `fwe-notes/docs/refs/glm/papers/`, index and sha256 in `refs/glm/SOURCES.md` | rationale and trained budgets only: GLM-5 report 2602.15763 (**covers GLM-5 744B, never mentions KDA, hyper-connections, k-pool or Flash**; its one engine-relevant fact is that DSA was trained at top-k 2048, which Flash's `index_topk` matches); Kimi Linear 2510.26692 §3 (KDA eq. 1, 3:1 ratio, NoPE MLA); DeepSeek-V3.2 2512.02556 §2.1 (lightning indexer, top-k 2048, MQA-mode MLA; Flash differs: pools of 4, LayerNorm-with-bias keys, no RoPE); mHC 2512.24880 §4 (sigmoid / 2 sigmoid / Sinkhorn t_max 20, fp32 coefficients); MTP 2404.19737 (citation only); third-party 2609.15030 (hybrid-state snapshot alignment bug on this exact model), 2609.09793 (weights census: 34 KDA + 11 DSA, 288 experts, 4-wide residual), 2611.10219 (expert offloading) |
| **Fork** `~/repos/llama-fork-bankinv` at main `355f5aa2` | `src/models/glm5-next.cpp`, `src/llama-model.cpp`, `conversion/glm.py`, `ggml/src/ggml-cuda/{gated_delta_net,ssm-conv,lightning-indexer,top-k,dsv4-hc}.cu`, `ggml/src/ggml-cpu/ops.cpp` | **the parity target.** Verified equal to the model code line by line for Sinkhorn, KDA gate, L2 norm, kq scale, pooled key, tail rule, router, clamp (SPEC §5.3, 6.3, 7.4, 8.2). Differs in rounding: f32 hc path and f32 expert accumulation (model casts to bf16), RMSNorm weight multiply before the bf16 cast (model after), plain router division (model +1e-20), k_b absorbed into q with a latent-only cache (model expands kv_b). Only source for MTP. |
| **Z.ai** blog and `zai-org/GLM-5` README | `fwe-notes/docs/refs/glm/zai/` | benchmarks, reasoning-effort levels (low / high / max, default max), `clear_thinking`; no architecture numbers beyond 320B / 18B |

What this changes for the plan: fwe's byte parity is defined against the fork, and the fork's
rounding is not the HF model's. A fork bug would be copied faithfully, so G8 carries one
informational (never gating) top-1 agreement check against HF logits. Where the plan says "model
code" it means the transformers files above; "paper" means the PDFs; "fork" means the llama.cpp
fork. SPEC §13 lists the four points no source settles (indexer tie order, vision rope theta, MTP
semantics, bf16 cast points); each has a step below.

## 1. Calibration evidence (check the estimates against this)

All from git and `gh`, December 2026, US Pacific.

### 1.1 Base rates

| What | Measured | Source |
|---|---|---|
| fwe-engine overall | 33 merged PRs in six days | bootstrap c9a5545 (Sunday 13th, 01:42) to Friday evening |
| Bootstrap to a live Qwen3.8 server | 17 PRs, 18 h 46 min, 36,045 lines added | #1 to #17 |
| Busy stretch | 13 PRs in 8 h: one PR per 37 min, about 2,200 lines each | Sunday 12:21 to 20:28 |
| New architecture (Qwen4) to a loadable engine | 3 PRs, 16,407 lines, 2 h 23 min first commit to merge; 4 h 26 min upper bound | #18, #19, #20 |
| Qwen4 review share | 12 Copilot rounds, about 90 of the 143 minutes | same |
| Qwen4 speed follow-up | 6 PRs, 23 h wall, decode 5.1 to 9.75 tok/s | #21 to #27 |
| Math port with a reference and golden rows | 1 h, 5 commits | kimi-k3-spark #47 (f53q Q2 kernels) |
| Whole Go router | 4,244 lines, 16 min first commit to merge | llm-router #1 |
| fwe CI per push | about 1 min (no GPU, no model, x86 only) | ci.yml |
| Fork CI per push | CPU 32 min, CUDA leg about 2 h | fork #23, #24, #27 |

### 1.2 Rules of thumb used below

| Kind of PR | Agent-hours | Evidence |
|---|---|---|
| Math port with a reference | 0.5 to 1.5 | fwe #3, #5, #8, #18 to #20; kimi-k3-spark #47 |
| CUDA kernel or offload | 0.5 to 2.5, plus one hardware run | #6, #10, #11, #22, #24; fork #16 (4.2 h) |
| Server feature | 1 h to write, but 2 to 3 PRs each | disk cache = fork #21 + #22 + #23; fwe #13 had 18 review findings |
| Perf tuning | 0.5 to 4 per attempt; about half pay off | paid: #11, #12, #14, #21, #22, #27, #31. Did not: #24, FPGA #28 to #34, fork #26 |
| Review | Copilot 8 to 10 min a round, 3 to 5 rounds; subagent 2 to 3 rounds in 5 to 15 min | #17 to #20 |
| Follow-ups | about 1 fix PR per 2 feature PRs | fork #22, #26, #27; fwe #26 |

### 1.3 What actually bounded wall time (in order)

1. **Windows on boxes that serve users.** Fork #25: 56 min of work, 11 h waiting for the Spark.
2. **Long runs.** One 30k Qwen3.8 prefill = 88 min; the bench suite = 14.5 h; a 36 GB download; a 95 GiB store load.
3. **Fork CI.** Turned one-hour features into 9 to 11 h PRs (#23, #24).
4. **Idle gaps.** #25 sat 6.5 h and #27 sat 7.6 h overnight. The Qwen4 production switch waited Tuesday to Friday for a decision.
5. **Rework after "done".** Canary-found bugs (fork #27), post-merge fixes.

### 1.4 What the Qwen4 number does NOT carry over

| Gap | Why it matters here |
|---|---|
| Qwen4 was accepted on "sensible output" | GLM in the fork is held to md5 golds. No fwe kernel has ever been compared with ggml bits. Expect fix PRs like fork #27 on every backend path. |
| All fwe hardware testing was on seattle-4 (no users, x86, 6 GB sm_86) | Every GLM GPU check moves to the Spark and GH200: production, aarch64, sm_121 and sm_90, unified memory, 64 KiB pages on the GH200. No base rate exists for this first contact. |
| fwe has one slot and a FIFO queue | Production runs five slots with classes, elastic KV and two cache tiers. |

## 2. Corrections found while reading the code

These change the plan and were wrong or missing in the rejected gap doc and in parts of the area plans.

1. **Two arithmetics exist.** fwe computes in ggml's CPU order (Q8_K activations, 8-lane reduction). The fork's production output comes from its CUDA order (`quantize_q8_1`, four-warp / one-warp / MMQ row orders, `-use_fast_math`, GPU table-based reciprocal and exp). No fwe output can equal a fork gold md5 until fwe computes in the CUDA order. `f53q.cpp` and `g53exact.h` already write that order down for CPU.
2. **fwe's CUDA path is not bit-exact today.** `fwe verify-cuda` passes on a tolerance (`crates/cli/src/main.rs:1633`, `max_norm_err > 1e-5`). Only CPU, FPGA and fwe-core agree bit for bit.
3. **On the Spark and GH200 the GPU does all weight math.** NEON kernels are not on the GLM critical path. CUDA is.
4. **fwe already builds on Arm in principle**: every x86 kernel has a scalar fallback. "Absent on Arm" overstated it. Slow, not missing. Not yet proven (CI is x86 only).
5. **IQ2_XS is missing.** Checked: `crates/core/src/ggml_quant.rs` has no IQ2 type. It is the Spark's main expert type. (One area plan said it was there. It is not.)
6. **The client-class policy is in `tools/server/server-context.cpp`**, not `server-slot-sched.cpp`.
7. **The remote tier is off in production** (commented out in `glm53-spark.yaml`) and measured slower at Q2 (12.2 to 13.0 against 16.0 to 16.6 tok/s). It is not on the path to replacing the fork. The store is.
8. **The Spark needs the store before it can run the full model at all.** The Q2 experts are about 95 GiB on a 121 GiB box. So the store's first five PRs are scheduled before the first full-model Spark window, not after it.
9. **In milestone M2 fwe's GLM GPU path is the fork's kernels re-hosted** under a Rust driver and compiled by NVRTC. That is why parity is plausible. It is also why no speed gain should be expected from the port itself.
10. **The fork's own prefill and decode do not round the same way on the GPU.** The CPU KDA is the token-sequential recurrence (`ops.cpp:11814`, loop over tokens); the CUDA prefill is the chunked `gated-delta-net-mma.cu` path; the CUDA indexer converts q to `half2` for MMA (`lightning-indexer.cu:109,136-139`) where the CPU keeps f32. So "prefill equals token at a time" is a CPU fact. On the GPU the gate is "equals the fork's prefill at the same chunk width" (B13), and M1 golds are not reused in M2 for any op, not just the GEMVs.
11. **Three top-k tie policies exist and fwe can match one at a time.** Fork CPU: `std::partial_sort` with `data[a] > data[b]` (`ops.cpp:8971-9012`, libstdc++ heap-select order, unspecified on ties). Fork CUDA: the radix/bitonic `top-k.cu`. fwe today: descending score then ascending block index (`qwen4.rs:1576`). Exact ties are plausible, since the indexer score is a sum of ReLU terms and a group where every ReLU is zero scores exactly 0.0. Copying libstdc++'s order in M1 and the radix order in M2 would be the dual path section 11 forbids. So fwe keeps its one documented policy and every fixture proves ties are absent (G1 tie detector, gates in G4b); a tie in a real-weight run (G8) is recorded as a known fork divergence, not a fwe bug.
12. **fwe has no MTP anywhere.** `fwe #19` is the Qwen4 runner skeleton, not a port source. The fork is the only MTP reference (transformers ignores layer 45, `modeling_glm5_next.py:1420`), so G9 cites only the fork and no model-code cross-check is possible.
13. **The model's `A_log` and `dt_bias` are per channel.** fwe's `gdn.rs` decay is a scalar per head through `softplus(dt + bias) * (-exp(A))` (`gdn.rs:17-30`); KDA needs a `[128]` per-head vector with the lower-bound sigmoid form. That generalisation is its own PR (G3b), not a parameter.

## 3. One exactness contract, two stages

| Stage | fwe computes in | Reference | Needs a production window |
|---|---|---|---|
| M1 (CPU, one slot) | ggml CPU order | the fork's own CPU-only x86 build, same file, pinned flags | No |
| M2 onward (GPU) | the fork's CUDA order | the fork at a pinned SHA on the same box, golds regenerated in the same window | Yes |

Why both: M1 proves the graph (46 blocks, KDA, MLA, k-pool indexer, hyper-connections, router) with a first-difference tool and no window. M2 then only has to prove kernels, because the graph is already known good. The cost of having M1: its CPU reduction-order work is not what production runs. That is decision 1.

Three things the two stages do not share (corrections 10 and 11):

- **No M1 gold is reused in M2 for any op.** The CPU oracle exists for every GLM op (`ops.cpp`: gated_delta_net 11668, lightning_indexer 13280, dsv4_hc_* 11931-12250, top_k, top_k_mask, ssm_conv), so M1 is complete on its own. But the CUDA KDA prefill is chunked where the CPU is sequential, and the CUDA indexer rounds q to `half2`. M2 regenerates every gold from the fork's GPU build in the same window.
- **The tie policy is fwe's own** (descending score, ascending position). Fixtures prove ties never occur; neither fork order is copied.
- **Precision target.** Both stages target the fork's rounding, not the HF model's (f32 hc path and expert accumulation, RMSNorm weight multiply before the bf16 cast, plain router division, absorbed k_b). The HF model is a tolerance cross-check only (G8, informational).

Rules that hold at every stage (ported from the fork, built in from the first PR, not fixed afterwards):

- A speed number without a digest line is not a result.
- A token's bytes do not depend on what shares its batch, on bank size, on slot position, or on which box computed a row.
- A perf PR that does not move its number is closed, not merged.

## 4. Roadmap

| Milestone | Works at the end, checked against the fork | PRs | Agent-hours | Windows |
|---|---|---|---|---|
| M0 Ground work | Reference rig makes golds from the fork with a tie detector and a template diff; fwe builds and tests on arm64 in CI; kernels compile for sm_90 and sm_121 with no GPU; arm64 image; server split with N interleaved slots on Qwen4 | 8 | 10.25 | none |
| M1 GLM exact, one slot, x86 CPU | Full UD-Q2_K_XL: tokens and logit-digest chain identical to the fork CPU build, with and without MTP; every component (mHC, KDA, FFN, MLA, k-pool indexer) bit-equal to the fork's CPU op dumps on its own | 11 | 24 | none (seattle-4) |
| M2 GLM exact on the GPUs | 256 tokens identical to the fork on the Spark (Q2, through the bank) and the GH200 (Q4); first real speed number | 13 | 21 | Spark 4, GH200 4 (B4, B6, B16, B11) |
| M3 Full-size prompts at fork speed | 12.8k and 21.9k prompts md5-equal at two bank sizes; prefill and decode within five percent of the fork, or the gap is stated | 5 | 14 | Spark 6 (B12, B13 with ES8, ES10 twice, B17 twice), GH200 3 (B12, B13, B17). Folding B12 into the B8 to B10 window and ES10 into B17's windows would save up to three Spark windows. |
| M4 Multi-slot, caches, scheduling | Five slots; each stream equals its solo run; classes, reserve, elastic KV, RAM and disk cache; restore-then-generate at every pool phase; one 1M-token read | 11 | 19.25 | Spark 1 to 2, GH200 2 |
| M5 API parity and canary | Anthropic and OpenAI surface, GLM template, grammar, metrics; canary PASS; 24 h behind llm-router on one box | 9 | 9.5 | 1 on the canary box |
| M6 Cutover | Second box switched; fork manifests kept for rollback | 1 | 0.75 | 1 to 2 |
| **Core total** | | **58** | **98.75** | |
| Follow-up fix PRs (one per two) | | about 29 | about 26 | about 3 extra windows |
| **Total to cutover** | | **about 87** | **about 125** | **Spark 15 to 17, GH200 10 to 11** (planned: Spark 12 to 14, GH200 10; plus about 3 extra) |
| Later, not blocking | Vision (3 PRs, 5 h), LoRA (2 h), NEON (1.5 h), GH200 HBM tier (1.5 h), remote tier (4 PRs, 6.5 h), linked store (1.5 h) | 11 | 18 | few |

## 5. PR table, in dependency order

Ids keep the area letters: G = model graph, B = backends, ES/ER = expert store and remote, SV = serving.
"s4" = seattle-4 (no users; stop `fwe-serve` during runs, restart and check the 401 after).
Paths under `fork/` are in `~/repos/llama-fork-bankinv`; `k3s/` is `~/repos/kimi-k3-spark`.

### M0 Ground work (no production box)

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| G1 | Commit the spec (`docs/spec/glm-5.3-flash/`, already written); tiny GGUF fixture; reference rig (`tools/glm5-ref/{make_tiny_gguf.py,opdump.cpp,run_fork.sh}`, `golden.json`); **tie detector** in the op dump (records every query whose 512th and 513th indexer scores are equal, and every token whose 8th and 9th router scores are equal); **template diff**: dump the GGUF's `tokenizer.chat_template` and diff it against `chat_template.jinja` from HF, result recorded in the spec README | k3s `tools/glm53/{glmdump.cpp,batchdump.cpp,inventory.py,SPEC-glm.md}`; fork `conversion/glm.py:409`, `src/llama-context.cpp:1160`; SPEC §2, §3 for the 45+1 layer shapes the fork loader asserts | Fork CPU build loads the tiny GGUF; two runs give the same `golden.json` at 1 and 16 threads; every fixture reports zero ties; inventory says which quant types really occur; template diff result written down (equal, or the exact hunks). | 2.5 | any x86 |
| B1 | arm64 CI leg; 64 KiB page audit; `MODEL_BUNDLE_ALIGNMENT` 4096 to 65536; one `page_size()` owner | none | All five gates green on x86_64 and aarch64, every bit-exact test included | 0.75 | CI |
| B2 | NVRTC hardening: arch clamp, `NvrtcOptions { arch, fast_math }`, compiler log in errors, `fwe verify-nvrtc` | fork `ggml-cuda/CMakeLists.txt:195`; k3s `docker/llamacpp-spark.Dockerfile:26` | `fwe verify-nvrtc --arch 86,90,121` compiles every `.cu` on both arches in CI with CUDA 13.0.1, no device | 1.0 | CI |
| B3 | arm64 and amd64 image, publish workflow | k3s `docker/llamacpp-spark.Dockerfile`, `pulsar-spark.Dockerfile` | Final arm64 image passes `verify-nvrtc` in CI | 0.75 | CI |
| SV01 | Split `crates/cli/src/server.rs` (2,530 lines) into `serve/`; `SlotEngine` trait; deterministic `FakeEngine` | none (refactor) | Loopback HTTP tests (chat, SSE, auth reject, cancel). Qwen4 256-token md5 unchanged. | 0.75 | s4, ten minutes |
| SV02 | `crates/runtime/src/seq_state.rs`: conversation state out of the runners; `--parallel N`, interleaved | fork one KV stream per seq (`llama-memory-hybrid-idx.cpp`) | Two interleaved Qwen4 conversations each equal their solo md5, CPU and CUDA; single-client decode within two percent of 17.8 tok/s | 2.5 | s4, half an hour |
| ES1 | `crates/formats/src/expert_store.rs` (K3XS v1), `fwe pack-experts`, `inspect-store`, `verify-store` | k3s `tools/repack-experts.py`; fork `llama-moe-cache.cpp:972-1040` | fwe-packed fixture sha256-equal to `repack-experts.py` output; existing GH200 store verifies against its GGUF | 1.0 | s4; GH200 read-only disk job |
| ES2 | `crates/core/src/expert_bank.rs`: groups, slots, decaying LFU, fill planner; `fwe bench-bank` | fork `llama-moe-cache.cpp:168-470`, `:3783-4020` | Property tests; replay of the routing trace at 78,000 MiB within half a point of the measured 97.5 to 97.9 percent hit rate | 1.0 | CI |

### M1 GLM exact, one slot, x86 CPU

Each G3 and G4 PR is one component with one reference; the plan's own rate for a math port with a reference is 0.5 to 1.5 h, and these each hold two to four such ports. The "model" column of every gate means the transformers code in `docs/spec/glm-5.3-flash/`; "fork" means the CPU op dumps from G1.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| G2 | `QuantType::Iq2Xs` decoder and dot; first ggml-bit check of existing decoders | fork `ggml-quants.c:2533`, `arch/x86/quants.c:505,2907`; k3s `flash/f53q.cpp` | Dequant rows and Q8_K dots bit-equal to G1 dumps for IQ2_XS, IQ3_XXS, IQ4_XS, Q5_K, Q6_K, Q8_0, BF16 | 1.0 | CI |
| G3a | `crates/core/src/glm5.rs`: config (`Glm5Spec` from SPEC §1 to §3: 45 layers, `layer_types`, `mlp_layer_types`, 288 experts, NextN count 1), new `McHyperConnection` module: 4-stream residual, unweighted RMSNorm over 16384, `[24,16384]` fp32 projection, pre = sigmoid + 1e-6, post = 2 sigmoid, Sinkhorn (column first, then 19 x row, column, +1e-6 floors), combine `post * y + C^T @ residual`, embed replicated x4 at entry, `hc_mean` then final norm at exit. **Do not bend the Qwen4 `HyperConnectionSpec`** (it is a gated residual with no Sinkhorn, no comb matrix, no stream carry). | model `modeling_glm5_next.py:217-223,288-332,1336-1385,1526,1542`; paper mHC §4.1, §4.3.1; fork `glm5-next.cpp:414-590`, `ops.cpp:11931-12250` (dsv4_hc_*) | Each of pre, post, comb, collapsed, combined bit-equal to the fork CPU op dumps for 3 recorded tokens; Sinkhorn after 20 iterations has rows and columns summing to 1 within the model's own 1e-6 floor; `hc_mean` plus final norm equals the dump | 2.5 | CI |
| G3b | KDA in `gdn.rs`: generalise the decay from a scalar per head to a `[128]` vector per head; add `GateForm::LowerBoundSigmoid { bound: -5.0 }` so `g = bound * sigmoid(exp(A_log) * g_raw)` (fork form `lower_bound * sigmoid(-(g_raw * ssm_a))` with `ssm_a = -exp(A_log)`, equal); causal depthwise conv k=4 then SiLU per projection, fp32 weights; L2 norm as `x / sqrt(sum + 1e-6)` (fork `rms_norm(eps/n) * n^-0.5`, equal); q scale 128^-0.5; `RMSNormGated` with sigmoid gate; beta = sigmoid(b_proj x) | model `modeling_glm5_next.py:335-365,370-389,503-565,724-857`; paper Kimi Linear §3 eq. 1; fork `glm5-next.cpp:193-227,953-1025`, `ops.cpp:11668-11930` (gated_delta_net, sequential), `ssm_conv`; fwe `gdn.rs` (today scalar `softplus` decay, `GdnDecayConvention`) | Conv state, gate vector, beta, normed q/k, state `S` after each token, output and gated norm each bit-equal to the fork CPU dumps for 3 recorded steps, single and 4-sequence; Qwen4 GDN tests unchanged (the generalisation must not move a Qwen4 bit) | 3.0 | CI |
| G3c | FFN: sigmoid router (scores = sigmoid(logits), select top-8 on scores + `e_score_correction_bias`, weights = unbiased scores / sum, x2.5, plain division as the fork); shared expert (inter 2048) added to the routed sum; clamped SwiGLU (gate max 10, up in [-10, 10]) on dense (layers 0 to 2, inter 12288), shared and routed; router top-8 with fwe's documented tie policy | model `modeling_glm5_next.py:103-105,110-190,203-214`; fork `glm5-next.cpp:793-798`, `llama-graph.cpp:2245-2256,2424-2580,2698`; fwe `moe_route_top_k` (Qwen: softmax before top-k, eps 2^-14; parameterise scoring, bias, scale, clamp, shared-expert count) | Router ids exact and weights bit-equal to the fork dumps on 64 recorded tokens including the dense layers; dense, shared and routed outputs bit-equal; a built input that would hit the clamp is in the fixture; Qwen4 MoE tests unchanged | 1.5 | CI |
| G4a | MLA latent attention, new module (not `gqa_decode_step`, which assumes per-head K/V): `q_a` then `q_a_layernorm` then `q_b` to 64 heads x 256; `kv_a_proj_with_mqa` to 512, `kv_a_layernorm`; k_b absorbed into q (`q_absorbed [512,64,T]`), one 512-wide latent cached as K = V, `v_b` after attention, `o_proj`; kq scale 256^-0.5; sparse mask from the indexer (0 at selected, dtype min elsewhere); **no positional encoding of any kind** (the model's validator rejects a rope dim > 0) | model `modeling_glm5_next.py:1170-1311,1534-1535`, `masking_utils.py:1635-1657`; paper DSv3.2 §2.1, Kimi Linear §3 (NoPE MLA); fork `glm5-next.cpp:1170-1304` (absorbed path at 1205-1206, 1283, 1293) | Attention output bit-equal to the fork dumps at 1, 3, 4, 5 and more than 2048 tokens (dense when under 2048); latent cache row bit-equal; a test asserts the attention path has no rotation applied | 2.5 | CI |
| G4b | `KpoolIndexerCache` and selection: q_I = `wq_b(q_resid)` 32 x 128; k_I = LayerNorm128 + bias of `wk x` (the only LayerNorm in the text model); gates = x @ `compress_gate`^T; pools of 4 consecutive tokens, pooled key = softmax over the 4 members of (gate + `ape`) weighted sum, stored at the pool's last member; open-pool rows (key + gate, up to 3) and the tail count carried across decode steps; score = sum_h (w_h * 32^-0.5) ReLU(128^-0.5 q_h . K_g) with scale folded as the fork does; top 512 groups by fwe's policy (descending score, ascending position), expanded x4, tail positions appended; valid-count rule under padding kept from the model | model `modeling_glm5_next.py:860-1130`, `cache_utils.py:326-409`; paper DSv3.2 §2.1 eq. 1; fork `glm5-next.cpp:230-395,1027-1168`, `llama-memory-hybrid-idx.cpp:694-900,1088-1100` (tail rule), `ops.cpp:8971-9012,13280` (top_k, lightning_indexer); fwe `QsaIndexerCache` (block mean + RMSNorm + rope pooled keys: shape reusable, pooling math is not) | Scores, pooled keys, selected cells and tail list bit-equal to the fork dumps at 1, 3, 4, 5, 2047, 2048, 2049 and 4 x 2048 + {0,1,2,3} tokens; zero ties in every fixture (G1 detector); a built fixture where a complete group closes mid-step still selects the same cells as the fork | 3.0 | CI |
| G5 | `extract_glm5_config()`; GLM pre-tokenizer (`glm4` pre-type regex: the fork writes the contractions as explicit `[sS]` classes, `tokenizer.json` as `(?i:...)`, equivalent); `ignore_merges` honoured; `byte_fallback` false; no BOS; eos ids 154820, 154827, 154829 | fork `llama-vocab.cpp:424,740,2611-2615`; model `tokenizer_config.json`, `tokenizer.json` (`refs/glm/hf/`), SPEC §9 | Tiny config equal; token ids equal to fork `llama-tokenize` on a 1 MB mixed corpus (first shard only); every special id in SPEC §9 round-trips; a merge that `ignore_merges` would skip is in the fixture | 1.25 | any x86 |
| G6 | `crates/runtime/src/glm5_model.rs`: `Glm5Runner`, per-layer state (KDA `S` and 3-wide conv window, DSA latent rows, open-pool indexer rows and pooled keys, tail count), snapshot and restore, stage digests. **Written against `SeqState` (after SV02).** | fork `glm5-next.cpp:724-949`; model layer order `modeling_glm5_next.py:1336-1385`; fwe `Qwen4Cache` snapshot plumbing (shape only) | K-column prefill bit-identical to one token at a time (a CPU fact, see correction 10); embed x4, `hc_mean` and final norm each equal the fork dumps; snapshot at N for N mod 4 in {0,1,2,3}, restore, 64 more tokens equal the uninterrupted run; a deliberate N-1 restore fails the gate; debug-build stack test | 2.5 | CI |
| G7 | `crates/cli/src/glm5_model.rs` loader; `ActiveEngine::Glm5`; `fwe generate --logits-fnv --stage-digests` | fork `glm5-next.cpp:61-184`, `conversion/glm.py` (fp32 islands: `hc_*`, `indexer_compressor_*`, `ssm_a`, `ssm_dt`, `exp_probs_b` forced F32; `indexer.*`, `ssm_f_a/f_b/g_a/g_b/beta`, `attn_kv_a_mqa` never quantised; `q_a`, `q_b`, `nextn.eh_proj` floored at Q8_0); fwe #20 | **First end-to-end gate, in CI:** tiny GGUF, 3 prompts, 64 greedy tokens, ids and digest chain equal `golden.json`; loader gate: every tensor's type equals the GGUF's, no implicit re-quantisation, the F32 islands stay F32 | 2.25 | CI |
| G8 | Real weights: 4-layer slice, then full UD-Q2_K_XL with lazy expert reads. Fix PRs only. Plus one informational check: top-1 agreement rate against HF greedy on the 4-layer slice (transformers 5.16, bf16, FP8 dequantised), reported in the PR and never gated; skipped with a note if the FP8 slice cannot be run on seattle-4 | k3s `tensor_firstdiff.py`, `exact_test.py`; model code for the HF slice | 256-token and 2k fixtures: tokens and digest chain identical to the fork CPU build, twice, at 1 and N threads; tie detector count reported (a non-zero count is a recorded fork divergence) | 3.0 | s4: one-time copy of about 109 GB, then 2 to 4 h unattended |
| G9 | NextN (MTP) layer, lossless speculation. **Fork-only semantics, no model-code cross-check exists:** e = enorm(embed(next)), h = hnorm(trunk hidden after `hc_mean` and final norm), x = eh_proj(cat(e, h)); plain residual adds (no HC; layer 45 has no `hc_*` tensors); full DSA with its own latent cache and indexer; MoE plus shared; logits = lm_head(shared_head.norm(x)); embed and head shared with the trunk; one NextN block asserted | fork `glm5-next.cpp:597-722` (graph_mtp), `exact_verify` path (one attention call per token so verify equals decode arithmetic); SPEC §10 | With `--use-mtp`, ids and digest chain equal G8's golds; draft-head digest equals the fork's | 1.5 | s4, one hour |

### M2 GLM exact on the GPUs

ES3 to ES5 need no window and are built during M1 so the first full-model Spark window can use the bank.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| B4 | `CudaDeviceProfile::from_device`; `cuMemHostRegister_v2`; first run on both boxes with Qwen4 and existing kernels; capture GPU fixture rows and tables for B5 | k3s `tools/bitexact/mufu/mufu_tables.cu`, `flash/flashrow_mmq.cpp` | `verify-cuda`, `verify-cuda-state` pass; Qwen4 generate completes; ids hash compared with seattle-4's | 1.0 | **Spark 45 min, GH200 30 min** |
| B5 | `crates/core/src/cuda_order.rs`: Q8_1 quantize, flush-to-zero helpers, table type, per-type dot sequences, `RowOrder::{FourWarp, OneWarpMoe, Mmq}`; rewrite "Exactness Contract" in `ARCHITECTURE.md` | k3s `tools/glm53/g53exact.h`, `mufu_emu.h`, `f53q.cpp`, `tools/exacttp/SPEC-q5k.md` | Reference rows equal committed GPU golden rows, zero differing bits, six expert types, both GPU families | 1.5 | none beyond B4 |
| B6 | `kernels/glm_mmvq.cu`: decode GEMV in fork order, dense and MoE, all GLM types; `fwe verify-cuda-order` | fork `mmvq.cu` (rule at 1640-1693), `vecdotq.cuh`, `quantize.cu`, `mmvf.cu` | GPU rows equal fwe-core rows and fork dumps, zero bits, K 1 to 8. Also proves NVRTC equals nvcc; if not, switch to nvcc-built PTX. | 2.0 | s4 to iterate; **Spark 45 min, GH200 30 min** |
| ES3 | New crate `crates/expert-store`: `BankRegion`, `DirectFile`, `PreadPool`, `ExpertBank::resolve`; `fwe bench-store` | fork `llama-moe-cache.cpp:1049-1380,1983,2038,5317,5552` | Landed bytes equal file bytes; a read error is an error, never a stale slot; 10,000 random fills, zero mismatches | 1.5 | s4 |
| ES4 | `MoeExpertMatrix::Banked`; `--expert-store`, `--expert-bank-mib`; waves when a union exceeds a group | fork `tests/test-moe-bank-invariant.cpp`, commit d8ffcd10c, `get_slot_map` 7627 | Bank-invariance test in CI. Qwen4 ids identical at 100, 50 and 10 percent bank; at 100 percent within two percent of 17.8 tok/s | 2.0 | s4, one to two hours |
| ES5 | K3SN snapshot codec, save and restore, bundle manifest entry, metrics lines | fork `llama-moe-cache.cpp:6838-7050` | Round trip; a fork-written snapshot loads; hit rate after restart within one point | 1.0 | s4 |
| B7 | `crates/backend-cuda/src/bank.rs` `CudaExpertBank`: one fused launch per layer over a registered host bank; `fwe bench-cuda-moe` | fork `llama-moe-cache.cpp` (`get_slot_map` 7627; `run_staged` 1115 is the disk reader and belongs to ES3), `mmvq.cu` MoE path, `moe-weighted-reduction.cu` | 96 cases equal B6 rows and fork dumps, identical across bank sizes; at least 133 GB/s on registered memory | 2.0 | **Spark 60 min** (share with B6) |
| B8 | `kernels/glm_state.cu`: KDA recurrence, prologue, conv state; `fwe verify-glm-state` | fork `gated_delta_net.cu`, `ssm-conv.cu` | Per-op digests equal fork dumps for 3 recorded steps, single and 4-sequence | 2.0 | **Spark 45 min**, shared by B8, B9, B10 |
| B9 | `kernels/glm_indexer.cu`: lightning indexer with the fork's `half2` q conversion for MMA (`lightning-indexer.cu:109,136-139`), exact radix top-k, 128-cell chunked MLA attention | fork `lightning-indexer.cu`, `top-k.cu:320-577`, `fattn-common.cuh`, `glm5-next.cpp:1106-1262` | Scores, index lists and attention equal fork GPU dumps at 2k, 32k and 200k context, alone and beside four others; tie detector reports zero ties on every fixture (the radix order is not copied) | 2.5 | shared |
| B10 | `kernels/glm_small.cu`: hyper-connections, router, norms; model-neutral `HcMixKernels` | fork `dsv4-hc.cu`, `topk-moe.cu`, `fused-small.cu` | Per-op digests equal; router ids exact, weights bit-equal | 1.5 | shared |
| ES6 | Bank registered as CUDA-readable host memory; aarch64 O_DIRECT; whole-page ranges; `--expert-store` in the GLM loader | fork `store_region_alloc` 2038, `slots_page_range` 3230 | Same md5 at 78,000 and 45,000 MiB bank, cold and warm; hit rate at least 97 percent | 1.5 | **Spark**, inside the B11 window |
| B16 | NUMA binding so pinned memory cannot spill into the GH200's HBM node; huge-page option per box; second allocation class for host KV | fork bank allocation flags; `LLAMA_KV_HOST` path | GH200: zero bank pages on node 1 and an 8 GiB device alloc still succeeds; digests unchanged | 1.0 | **GH200 45 min** |
| B11 | Wire B6 to B10 behind `Glm5Runner`; Q8 reuse and shared-expert-early launch order; `fwe verify-glm-decode --gold` | fork `fusion.cu`, `tests/test-cuda-q8-reuse.cpp`, `glm5-next.cpp:760-925` | **M2 gate:** short prompts, 256 tokens identical to the fork at the pinned SHA, Spark Q2 and GH200 Q4, one stream and four concurrent. tok/s recorded beside the fork's. | 1.5 | **Spark 2 to 3 h, GH200 1 h** |

### M3 Full-size prompts at fork speed

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| B12 | `kernels/glm_mmq.cu`: prefill tiles in the fork's MMQ order, up to 2048 (Spark) and 4096 (GH200) columns | fork `mmq.cu`, `mmq-few.cu`, `mmq-load-tiles.cuh`, `mmq-config-blackwell.cuh` | Rows equal fwe-core MMQ rows and GPU dumps at 9, 32, 512, 2048 tokens | 2.5 (could reach 4) | s4 to iterate; **Spark 30 min, GH200 30 min** |
| B13 | Batched state ops for T tokens; `prefill_layers(range, token_range)`; bank-size-invariant prefill | fork `ssm-conv.cu` long-token path, `gated-delta-net-mma.cu`, commits d8ffcd10c, f55c21922, e91ed9ad1 | **M3 gate:** 12,790 and 21,851-token prompts md5-equal to the fork **GPU prefill at the same chunk width** at two bank sizes (not "prefill equals decode": the fork's chunked `gated-delta-net-mma.cu` path rounds differently from its own token-at-a-time decode, correction 10); speed compared with 330 to 350 tok/s (Spark) and about 1,600 (GH200) | 2.0 | **Spark 90 min, GH200 60 min** |
| ES8 | `PrefillLanding`: prompt batches through the store without evicting the decode set | fork `fill_prefill` 7469, `fill_bank` 5210 | 22k cold prompt md5 unchanged; decode hit rate after the prompt within one point | 2.0 | **Spark**, with B13 |
| ES10 | Two attempts: io_uring reader; reads overlapped with compute | fork `io_pool read_all` 1415-1500; `fill_early` 5646, `fill_late` 5891 | Same md5; keep each only at plus two percent decode or better | 2.5 | **Spark, one hour per attempt** |
| B17 | Speed pass, four attempts: launch fusion, overlapped streams, multi-slot launch set, prefetch kernel. GLM rows in `bench/results.csv`. | fork `fusion.cu`; branch `moe-vec-k-fast` b18631d | md5 unchanged on each; target within five percent of the fork (Spark 17.4 to 18.2 single; GH200 about 62) | 5.0 | **Spark two windows, GH200 one** |

### M4 Multi-slot, caches, scheduling

SV03 to SV10 are built and proven on seattle-4 with Qwen4 from day two, in parallel with M1 to M3. Only SV17, ES7 and SV22 wait for GLM on the GPUs.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| SV03 | `serve/sched.rs`: classes, reserve, slot choice, prompt turns, time shares (pure) | fork `server-slot-sched.cpp:1500-1696`; `server-context.cpp:302-370,2399-2440,4060-4200,4735-4775` | Scenario tables from `test_ctx_per_slot.py`, cross-checked once against a fork CPU build | 1.0 | none |
| SV04 | Multi-key auth, `--ctx-per-slot`, class-ordered wait list, `/slots` and `/props` for the router, 503 on no fit | fork PR #24; `llm-router/internal/balancer/{backend.go,decide.go}` | FakeEngine: 300k request lands in the 1M slot; reserve holds; router gauge matches | 1.5 | s4 |
| SV05 | `ColumnPlan`; `forward_decode_batch` across conversations; step loop (prefill chunk or decode batch, never both) | fork `glm5-next.cpp:746-751`; `server-context.cpp:4738` | Four streams each md5-equal to solo, staggered, one ending early; four clients at least 1.5 times one | 2.0 | s4, 45 min |
| SV06 | Per-column state pointers in the fused CUDA kernels | fork `FUSE_GDN_STATE_MULTI`, `BI_ATTN_CHUNK`, `KV_STREAM_HOLES` | Two streams md5-equal to solo under churn; sync round trips do not grow with K | 2.0 (up to two attempts) | s4 |
| SV07 | `SeqCheckpoint` ring; partial prefix reuse. A checkpoint at token N holds every KDA `S` and 3-wide conv window, every DSA latent row, the open-pool indexer rows (key and gate, up to 3), pooled keys and the tail count, at one exact token boundary; lookup is strict-prefix with exact token alignment | fork `server-slot-sched.cpp:31-80`; paper 2609.15030 (on this model, a snapshot credited at N-1 while holding N tokens diverged at generated token 11); SPEC §7.3 | Turn two re-reads only tokens after the checkpoint; md5 equals a cold run; **restore-then-generate:** checkpoint at N for N mod 4 in {0,1,2,3}, restore, generate 64 tokens, digest chain equals the uninterrupted run; a deliberate N-1 credit fails the gate | 1.5 | s4 |
| SV08 | Elastic KV: reserve address space, commit on demand, refuse with 503 | fork `llama-kv-cache.h:341-394`, `elastic_policy` 1556 | RSS grows with tokens used, not configured context; forced low memory returns 503 and other slots keep serving | 2.5 | s4; GPU-reads-host path proven in the SV17 window |
| SV09 | Streamed state serialisation; RAM prompt cache as a move of ownership | fork `server-slot-sched.cpp:82-500`; SV07's state list | Park and return reads only new tokens; round trip is byte-identical state; the SV07 restore-then-generate gate repeated through the serialised form at N mod 4 in {0,1,2,3} | 1.75 | s4 |
| SV10 | Disk prompt cache, streamed entries, directory lock, eviction | fork PRs #21, #22, #23 (`server-slot-sched.cpp:506-1491`) | Ported `test_prompt_cache_disk.py` cases; restart serves a 30k conversation from disk and its next 64 tokens equal the uninterrupted run | 1.5 | s4 |
| SV17 | GLM adopts `ColumnPlan`; per-column pointers in the GLM CUDA kernels; `ActiveEngine::Glm5` implements `SlotEngine` | fork `glm5-next.cpp:197-260,956-1000,1213-1260`; fork PRs #18, #20 | **M4 gate:** five slots; four concurrent streams each equal solo and equal the fork's gold; tok/s at 1, 2, 5 clients beside the fork | 2.5 | **GH200 2 h; Spark leg in the ES7 window** |
| ES7 | `MemoryValve`, `ExpertBank::make_room` for a growing KV | fork `llama-moe-cache.cpp:2993-3460` | Four 180k conversations and one 300k at once: none refused, MemAvailable above the reserve, md5 unchanged after release and re-arm | 1.5 | **Spark 2 h** |
| SV22 | Host-pinned KV with staged device copy; prefill sized by engine chunk width; resume a long read from disk | fork `llama-kv-cache.cpp:297,382`; `ggml-cuda.cu:4069` | One synthetic 1M-token prompt read to the end; kill at 600k and resume | 1.5 | **GH200 3 to 4 h** |

### M5 API parity and canary

All but SV20 need no production box.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| SV11 | GLM chat dialect: `serve/chat/glm.rs` renderer, stop tokens, tool-call splitter (absorbs graph step G10). Renders the **HF `chat_template.jinja`** (SPEC §9): `[gMASK]<sop>`, `<|system|>Reasoning Effort: Low|High|Max` (default Max), tools block, `<|assistant|><think>` generation prompt, `clear_thinking`, `<|observation|>` results reordered by tool-call id, tool-call grammar `<tool_call>NAME(<arg_key>K</arg_key><arg_value>V</arg_value>)*</tool_call>`; hand-written renderer (decision 13) | model `chat_template.jinja` (uses `namespace`, `unique`, `sort`, `tojson`, `selectattr`, `string`, `.items()`, all of which the fork's `common/jinja` implements); fork `tests/test-chat.cpp:5221-5240` are GLM-4.6 cases and the fork has only `GLM-4.6.jinja` and `GLM-4.7-Flash.jinja`, so the 40-conversation corpus is made fresh | 40-conversation corpus renders to the same token ids as the oracle; tool-call parses equal. **Oracle depends on G1's template diff:** if the GGUF-embedded template equals the HF one, the oracle is the fork's `/apply-template`; if not (unsloth quants sometimes ship an edited template), the oracle is transformers `apply_chat_template` on the HF template and the fork is noted as divergent | 2.0 | none |
| SV12 | Reasoning budget; `min_p`, penalties, `logit_bias`, `tool_choice` | fork `common/reasoning-budget.cpp` | Ported test vectors; budget zero forces the end tag | 0.75 | none |
| SV13 | GBNF grammar in the sampler (`crates/runtime/src/grammar.rs`) | fork `src/llama-grammar.cpp` | Ported parser and integration vectors; decode within five percent of unconstrained | 1.25 | s4 |
| SV14 | JSON schema to grammar; `response_format` | fork `common/json-schema-to-grammar.cpp` | GBNF text byte-identical to the fork's for every test schema plus hef-posters' | 1.0 | none |
| SV15 | `/v1/messages` and `/v1/messages/count_tokens` | fork `server-chat.cpp:355-690`; `server-task.cpp:734-900` | Ported `test_compat_anthropic.py`; `count_tokens` equals the fork's; a Claude Code session edits a file | 1.5 | s4 |
| SV16 | `/metrics`, `/tokenize`, `/detokenize`, `/apply-template` | fork `get_metrics` | Same metric names as the fork; `bench.py` runs unmodified | 0.5 | none |
| SV18 | Graceful shutdown: stop accepting, flush cache, write snapshot, exit inside 30 s (image is B3) | manifest `preStop` behaviour | `docker stop` under 30 s; next start restores a conversation | 0.5 | s4 |
| SV19 | Canary harness and gold table (`canary-fwe.sh`, `gate.py`), parameterised, no box names in the public repo | k3s `docs/evidence/glm-windows-2026-10-30/kw/canary80.sh` | Dry run passes on Qwen4; a deliberately wrong digest exits nonzero | 1.0 | s4 |
| SV20 | First box: argo-things manifest at replicas zero, canary, switch, rollback drill | argo-things `configs/glm53-gh200/llama-server.yaml` | **M5 gate:** canary PASS, every digest; 24 h behind llm-router with the other box on the fork; rollback done once in under ten minutes | 1.0 | **2 h canary, then the soak is production** |

### M6 Cutover

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| SV21 | Second box: manifest, canary, replica swap; fork Deployment kept | argo-things `configs/kimi-k3/glm53-spark.yaml` (every arg and env line translated or dropped on purpose, listed in the PR) | Gold digests, holes test, five mixed clients none refused, speed beside the fork's on the same box | 0.75 | **Spark 2 h, expect a second window** |

### Manifest lines no step above covers (added in review, 2026-12-18)

Found by reading both manifests line by line against the tables. Each needs a home in a step, or a "dropped on purpose" line in SV20 / SV21.

| Manifest line | Box | What it is | Suggested home |
|---|---|---|---|
| `LLAMA_EXPERT_STORE_SELF_PREFETCH=1`, `PREFETCH_INPUT=3` | Spark | Next layer's router predicts which experts to read early. The Spark's 17.4 to 18.2 tok/s reference has it on. | ES10 (a third attempt) or its own PR |
| `LLAMA_EXPERT_STORE_SECOND_CHANCE=3` | Spark | Eviction detail on top of LFU. ES2's hit-rate replay cannot land within half a point without it. | ES2 |
| `LLAMA_EXPERT_STORE_SPLIT=1`, `SPLIT_LATE`, `SPLIT_COLS`, `SPLIT_COLS_MIN=3`, `SPLIT_SKIP_ZERO` | Spark (set on the GH200 too, but inert there: the fork turns the split off when the HBM tier is on) | Split GEMV with early and late fills. ES10 prices it as one optional attempt, but production has it on. | ES10, not optional on the Spark |
| `LLAMA_EXPERT_STORE_HBM_MIB=48000`, `HBM_DECAY`, `HBM_SPARE`, `HBM_RESERVE_MIB`, `GPU_SLOTS=1` | GH200 | HBM hot tier. Listed under Later as ES9. | Decision 6 |
| `GGML_CUDA_MMQ_ID_TILING=1` | GH200 | Prefill tiling for routed experts. | B12 |
| `LLAMA_EXPERT_STORE_BYTE_STRIDE=1` | both | Slot addressing by bytes, not padded stride (`llama-moe-cache.cpp:3783`). Changes how many experts fit in the bank. | ES2 |
| `LLAMA_PROMPT_CACHE_DISK_QUEUE`, `..._MIN_FREE_PCT=20`, `..._MIB` | both | Writer queue depth and free-space floor of the disk cache. | SV10 |
| `--temp 1.0 --top-p 0.95` | GH200 | Server-side sampling defaults. | SV12 |
| `--cache-ram 65536` against `0` | GH200 / Spark | RAM prompt cache size is a per-box flag. | SV09 |
| `IPC_LOCK` (mlocked bank), `ulimit -c 0`, startup probe of up to one hour on `/health` | both | Pod-level behaviour. `/health` exists in fwe today; it must answer during the store load. | SV20, SV21 |
| The 1,048,576-token slot | Spark | SV22 reads one million tokens only on the GH200. ES7's largest Spark case is 300k. | ES7 gate, or say it is not tested |

### Later (not blocking the cutover unless a decision says so)

| Id | Title | h | Note |
|---|---|---|---|
| SV23, SV24, SV25 | Vision: preprocessing, tower and projector kernels, image parts in the API | 5.0 | Only part with a tolerance gate, not an exact one. Both production servers load `--mmproj` today and hef-posters sends images. See decision 8. Separable for text-only inference: the text GGUF drops every `visual.` tensor (fork `conversion/base.py:1968`), image vectors only enter through `masked_scatter` into `<|image|>` placeholders when pixels are present (`modeling_glm5_next.py:2057-2064`), and the NoPE text model has no multimodal position ids. SV23: `smart_resize` to multiples of 28 with 16 to 8000 tokens, bicubic, CLIP mean/std (SPEC §11); its own tolerance. SV24: the 2D axial RoPE theta is **not in `config.json`**, take it from the transformers default; reference is the fork `tools/mtmd` `PROJECTOR_TYPE_GLM5V` output (`mtmd-model.cpp:930`) on the same image, gate is a stated tolerance. |
| SV26 | Runtime LoRA | 2.0 | The fork does not serve it with the store either. |
| B14 | NEON K-column kernels | 1.5 | For Qwen on Arm and CPU share. Not on the GLM path. |
| ES9 | GH200 hot tier in HBM | 1.5 | Tier off against 48 GiB was 22.8 to 32.1 tok/s (+41 %) on the 2026-11-02 stack; no newer off-against-on number exists (the 2026-11-30 window only compared 40960 with 48000 MiB: +4 to 5 %). The tier is ON in the GH200 manifest (`LLAMA_EXPERT_STORE_HBM_MIB=48000`) and the 61.7 to 62.6 tok/s reference was measured with it. So without ES9 the GH200 will most likely miss decision 9's five percent bar: ES9 is not really "later" if the GH200 goes first. Decision 6. |
| ER1, B15, ER2, ER3 | Remote tier: client, CUDA-order CPU rows, `fwe expert-serve`, tuning | 6.5 | Off in production today. Decision 7. |
| ER4 | Linked store format | 1.5 | Only when a trellis model or trace-driven tiers are wanted. |

## 6. What runs in parallel

Four tracks start on day one. None needs a production box until B4.

| Track | Chain | First join |
|---|---|---|
| G, graph | G1, then G2 / G3a / G3b / G3c / G4a / G4b / G5 side by side (G4b after G4a), then G6, G7, G8, G9 | G6 waits for SV02 and all of G3, G4 |
| B, backends | B1, B2, B3, B4, B5, B6, then B7 / B8 / B9 / B10 / B12 side by side, then B11, B13, B17 | B8 to B11 need G7's loader |
| E, store | ES1 and ES2 side by side, then ES3, ES4, ES5, then ES6 | ES6 joins B11's Spark window |
| S, serving | SV01, SV02, then three branches: SV03 to SV06; SV07 to SV10; SV11 to SV16 | SV17 needs B11 |

Limits on parallelism:

- **seattle-4 is one box.** G8's CPU runs, ES4's benches, SV02 to SV10 checks and B6 iteration all want it. Runs must queue behind a lock file. This is the hidden serial resource in the first week.
- **One window per box at a time.** Batch steps into windows as the tables show (B6 with B7; B8, B9, B10 together; B11 with ES6; B13 with ES8).
- **Every failed exactness gate costs another window.** That is where the "about 3 extra windows" comes from.

## 7. Wall-clock

| Case | To first GLM tokens (CI) | To M1 (CPU exact) | To M2 (first GPU speed number) | To first-box canary | To second-box cutover |
|---|---|---|---|---|---|
| One window per box per day, someone driving daily | day two or three | day five or six | about day nine | about week two | about three and a half weeks |
| Three windows per box per week | same | same | about week two and a half | about week four | about six weeks |

The M1 shift (from day three-or-four to day five-or-six) is the evening revision: M1 went from 13 to 24 agent-hours once each component was priced as its own port. Review share grows with per-op digest gates (Qwen4 spent about 90 of 143 minutes in review with no bit gates at all).

What these rest on:

- M0 and M1 are bounded by the one-time copy of about 105 GB to seattle-4 and by unattended CPU reference runs, not by writing.
- M2 to M6 are bounded by window count. At 45 minutes to 3 hours each they do not stack on one day because each needs production stopped.
- Today is Friday the 18th of December. The holiday fortnight is either free window time or dead time, depending on you.
- Not in the estimate because there is no base rate: the first contact with aarch64, sm_121, unified memory and 64 KiB pages (B4, B11, B16, SV08). If lazy KV commit under CUDA registration fails on the Spark, the fallback is one more PR of about two hours and one more window.

## 8. How production stays safe

1. **The fork keeps serving.** Its manifests, image and pins are not touched by any PR in this plan until SV20.
2. **fwe runs on production boxes only inside declared windows** until M5, using the existing window practice: lock file, memory watchdog, health wait, production scaled to zero first where memory requires it. Warm restart only on the Spark, never a remote power-off.
3. **Byte gates before speed.** Every step's gate is a digest against the fork at a pinned SHA on the same box, regenerated in the same window. Historic golds (ce2fc95752, 145c14aa8b, ac764a84a9, 8e312d7bdd) are a cross-check, not the reference, because the fork head has moved.
4. **Canary beside the fork behind llm-router.** One box moves first. The other stays on the fork and takes the traffic during windows and during the 24-hour soak.
5. **Rollback is one reverted PR.** The fwe Deployment is added at replicas zero with the same selector; cutover changes two replica numbers. The rollback is rehearsed once in SV20 before the soak counts.
6. **Things the canary checks on purpose because they bit before:** the auth and client-class flag (dropped in a past deploy), a late state read under slot churn (fork crash on 2026-12-05), bank-size invariance (fork #27).
7. **Public repo hygiene.** fwe-engine is public. No hostnames, addresses or box identities go into it. Box-specific canary values live in argo-things and kimi-k3-spark.
8. **Stop rule.** If fwe is exact but slower than the bar in decision 9 after B17's four attempts, the box stays on the fork and the gap is reported with the profile. No cutover on a promise.

## 9. Honest unknowns

| Unknown | When it is answered | If it goes badly |
|---|---|---|
| fwe's GLM speed on the Spark and GH200 | B11 (end of M2) | B17 is four attempts; history says about half pay off |
| Whether NVRTC and nvcc produce the same bits | B6 | Switch to nvcc-built PTX in the image; one PR |
| Whether the GPU table values are the same on sm_90 and sm_121 | B5 | Per-family assets (already planned) |
| Whether fwe's existing K-quant dot order equals ggml's AVX2 order | G2 | One more PR of about 1.5 h |
| Whether CPU flash-attention's f16 path can be reproduced exactly | G4, G8 | One fix PR; or pin the reference with it off |
| Whether `llama-quantize` will make IQ2_XS from random weights | G1 | Write the blocks from Python |
| Whether exact indexer or router ties occur on real weights | G1 (fixtures), G8 (real) | Recorded as a fork divergence; fwe keeps its one policy (correction 11) |
| Whether the GGUF-embedded chat template equals the HF one | G1 | SV11's oracle becomes transformers, not the fork |
| Whether the HF 4-layer FP8 slice can run on seattle-4 for G8's informational check | G8 | Skip with a note; the check never gates |
| Whether the Qwen4 GDN tests survive the per-channel decay generalisation unchanged | G3b | Separate `KdaStep` beside `GdnStep` sharing only the delta rule |
| Lazy KV commit under CUDA host registration on the Spark | SV17 or ES7 window | Fixed-size KV segments with a pointer table: one PR, about 2 h |
| Registering 78 GB of host memory with the driver (the fork saw a 15-minute teardown) | ES6 | Follow-up PR; a longer window |
| A 1M-token read end to end | SV22 | Least calibrated item in the plan |
| seattle-4's free disk and RAM for G8 | before G8 | Wait for the Zen 5 box, or run a smaller slice |
| Vision exactness (resize filter, dense kernel order) | SV23, SV24 | Gate stays a stated tolerance |

Not checked for this plan (read-only task, no server access): anything live on the boxes, including free disk, whether libnvrtc is present in the running image, and current fork gold values at the bank-invariance head.

## 10. Decisions for Haley

In the order they block work. The first four are needed before anything starts.

| # | Decision | My recommendation |
|---|---|---|
| 1 | Exactness in two stages (section 3): M1 against the fork's CPU build, M2 onward against the fork's CUDA output on the same box. The alternative is fwe's own order everywhere, which can never match a fork md5 and cannot use f53q. | Two stages. Costs about 5.5 agent-hours that exist only for fork-exactness. |
| 2 | Windows: how many per week on the Spark and on the GH200, and when? May kernel-level checks run on the GH200 beside production inside its 8 GiB HBM reserve? | This sets the calendar more than anything else. |
| 3 | May the Q2 shards and a fork CPU build be copied to seattle-4 (unsloth UD-Q2_K_XL, 4 shards, about 109 GB, once, from the Spark over the LAN, throttled, sha256 verified)? | Yes. Otherwise M1's real-weight gate waits for the Zen 5 box. |
| 4 | Review mode. The hours assume two subagent rounds plus up to three Copilot rounds per PR. Subagent-only cuts roughly a fifth of the hours. | Copilot on the PRs that carry unsafe or exactness code (ES3, B6, B7, B11, SV02, SV08); subagent-only elsewhere. |
| 5 | Which box goes first? The GH200 is roomier and its file needs no IQ2_XS on the GPU path, but it is on loan. The Spark is owned and is the tightest box. | GH200 canaries first, Spark second, with no GH200-only tuning (see 6). |
| 6 | GH200-only work: the HBM hot tier (ES9), host-pinned KV for five 1M slots (SV22), NUMA work (B16). | B16 is needed for correctness there. Leave ES9 out; decide SV22 by whether 1M slots matter on the owned boxes. |
| 7 | Remote tier in scope? It is off in production and slower at Q2. | Out. Later, if the Zen 5 box changes the numbers. |
| 8 | Vision. Block the cutover on it, or cut over text-only while one box stays on the fork and takes image requests? hef-posters needs images. | Keep one box on the fork until SV25 lands. Whether llm-router can route by image content is not checked. |
| 9 | Speed bar for cutover. | Within five percent of the fork on the same box, single client and five clients. |
| 10 | Merge fork PR #27 first so the reference is a fixed main SHA? Its CUDA CI leg failed after a 2 h run. | Yes, before B4's fixture capture. |
| 11 | NVRTC at start-up, or nvcc-built PTX? | NVRTC; switch on B6's result without asking again. |
| 12 | Bundle alignment goes from 4 KiB to 64 KiB in B1; the `.fwe` bundles on seattle-4 must be re-packed (no compatibility reader). | Yes. |
| 13 | New dependencies: a Jinja crate for the chat template, an image-decoding crate for vision. | Hand-written template renderer; allow one image-decoding crate. |
| 14 | Anthropic API inside fwe (SV15) or translated in llm-router? | Inside fwe; `count_tokens` needs the engine's tokenizer. |
| 15 | Licence: G1 commits GLM reference material (config, template text, transformers modeling code) to the public GPL-3.0 repo. | Checked 2026-12-18: model files are MIT (Z.AI, `LICENSE` copied), transformers files Apache-2.0 with headers; both allow redistribution with notices kept, no weights involved. The spec README records it. Commit as written. |
| 16 | Image home: `ghcr.io/xerootg/fwe-engine` from fwe's own CI, or pinned through kimi-k3-spark? | fwe's own CI. |
| 17 | Zen 5 box role: serve GLM fully resident with no store, or act as an expert box? | Decide when it arrives; M1's gate repeats there fully resident either way. |
| 18 | Scheduling: port both box policies as they are (hold-prompts on the Spark, time shares on the GH200)? | Yes, as they are. |
| 19 | Speculation stays single-client only (production runs with it off). | Yes. |
| 20 | Qwen's CUDA kernels stay tolerance-checked for now. | Yes; not needed to ship GLM. |
| 21 | Store format: keep reading the K3XS files already on the boxes. | Yes; linked format later. |

## 11. Rules every PR follows

From `fwe-engine/AGENTS.md`, the `owner-rust-style` skill and the Rust engineering directive:

- Zero legacy: no compatibility readers, no dual paths, no mode switches for exactness.
- Crate firewalls: `fwe-core` has no serde, I/O, unsafe or dependencies. OS and unsafe code for the store lives only in the new `fwe-expert-store` crate. `.cu` files are `extern "C" __global__` loops only.
- Backends match the `fwe-core` reference bit for bit; tests are self-contained with committed fixtures.
- The five gates (fmt, two clippy passes, runtime lib test, workspace test) on x86_64 and, from B1, aarch64.
- A third runner makes the `ActiveEngine` match ladder a smell; extracting a common engine trait is one cleanup PR of about an hour, not a blocker.

## 12. Review log (2026-12-18)

Changes made by the critique pass, each provable from this file's own tables or from the code:

- Window totals recounted from section 5: Spark 12 to 14 planned plus about 3 extra (the total said 10 to 13), GH200 10 plus up to 1 (said 7 to 8). Calendar lines moved to match.
- "First GLM tokens after about 9 agent-hours" was M0's total, not the path to G7. The path is 13.75.
- ES9 was filed under Later, but the tier is on in the GH200 manifest and inside the GH200 speed reference. Note added; the placement is left for decision 6.
- SV11's cited tests are GLM-4.6, not GLM-5.3. B7's `run_staged` is a disk reader.
- New table: manifest lines no step covers.

### Evening revision (2026-12-18, against the model's own files and papers)

Sources: `fwe-engine/docs/spec/glm-5.3-flash/SPEC.md` and `fwe-notes/docs/refs/glm/` (see "Model ground truth"). Changes:

- New "Model ground truth" section up front; corrections 10 to 13 added (GPU prefill versus decode rounding, three tie policies, no MTP in fwe or in transformers, per-channel KDA decay).
- Section 3: M1 golds are not reused in M2 for any op; tie policy is fwe's own with fixtures proving ties absent; precision target is the fork, HF is a tolerance cross-check.
- G1: spec already written, so G1 is fixture, rig, tie detector and GGUF-versus-HF template diff; 1.5 h became 2.5 h.
- M1 split from 8 PRs at 13 h to 11 PRs at 24 h: G3 became G3a (mHC, embed x4, `hc_mean`), G3b (KDA generalisation of `gdn.rs`), G3c (router, shared expert, clamped SwiGLU, dense layers 0 to 2); G4 became G4a (MLA latent attention) and G4b (k-pool indexer cache and selection). "NextN fuse" removed from G4; MTP lives only in G9 and cites only the fork.
- G5 gate names `ignore_merges`, no byte fallback and the three eos ids. G6 gate names embed x4, `hc_mean`, final norm and the restore-then-generate check at N mod 4. G7 gets a loader type gate (fp32 islands stay F32, no implicit re-quantisation). G8 adds the informational HF top-1 agreement check and the tie count.
- B9 names the `half2` q conversion; B13's gate is equality with the fork's chunked GPU prefill, not with token-at-a-time decode.
- SV07, SV09, SV10: restore-then-generate gates at N mod 4 in {0,1,2,3} with a deliberate N-1 failure case (2609.15030); the snapshot's content list written out. SV07 1.25 became 1.5, SV09 1.5 became 1.75.
- SV11: renders the HF template; its oracle depends on G1's template diff.
- Vision row: separable for text-only; rope theta from transformers defaults; reference is fork mtmd GLM5V on the same image.
- Totals: core 55 PRs / 86.25 h became 58 / 98.75; with follow-ups about 87 PRs / about 125 h. First GLM tokens after about 25 agent-hours of PRs (was 13.75); M1 on day five or six at one driver (was three or four). Window counts unchanged.
- Decision 3 names the model (unsloth UD-Q2_K_XL, about 109 GB per the 2026-11-03 Spark window). Decision 15 resolved: MIT and Apache-2.0, commit as written.

Spot-checked and correct: 30 file and line references in the fork (all files exist; `get_slot_map` 7627, `fill_prefill` 7469, `fill_bank` 5210, `fill_early` 5646, `fill_late` 5891, `store_region_alloc` 2038, `slots_page_range` 3230, snapshot 6838, valve 2993, `mmvq.cu:1640`, `top-k.cu:320`, `ggml-quants.c:2533`, x86 `quants.c:505,2907`, `CMakeLists.txt:195`, `LLAMA_KV_HOST` 297/382, `ggml-cuda.cu:4069`, `server-context.cpp:302`, commits d8ffcd10c / f55c21922 / e91ed9ad1 / b18631d), and in fwe: no IQ2 type, `MODEL_BUNDLE_ALIGNMENT` 4096, `verify-cuda` tolerance at `main.rs:1633`, `server.rs` 2,530 lines, CI is one x86 job.

