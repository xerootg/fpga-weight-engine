# Moving GLM-5.3-Flash serving from the llama.cpp fork to fwe-engine: what we would give up

Written 2026-12-18 from a code inventory of both stacks (workflow wf_b0cd53b5-25c). Effort: S = days, M = 1-2 weeks, L = a month, XL = months of agent-driven work.

## Give up (most important first)

### 1. The model itself: glm5-next graph (KDA linear attention with conv + recurrent state, MLA latent attention, DSA indexer with k-pool and exact top-k, mHC hyper-connections, sigmoid-gated MoE with shared expert)

- Why it matters: Without it fwe-engine cannot load GLM-5.3-Flash at all: any GGUF whose arch string is not qwen35 or qwen4exp is rejected. KDA is what makes 1M context cheap (about 20 GB of KV for 1M tokens, from manifest comments). Every other item below sits on top of this port. Source, verified in code: /home/xero/repos/llama-fork-bankinv/src/models/glm5-next.cpp, ggml/src/ggml-cuda/{gated_delta_net,ssm-conv,lightning-indexer,top-k,dsv4-hc}.cu; /home/xero/repos/fwe-engine/crates/cli/src/engine.rs:1,79,140-141 (re-checked in this pass). Numbers from docs (manifest comments).
- fwe-engine today: absent for GLM. Partial neighbours exist for Qwen: GDN linear attention, QSA indexer, hyper-connections and a softmax-router MoE (crates/core/src/qwen4.rs, crates/runtime/src/qwen4_model.rs). Whether that math matches GLM's was NOT verified; KDA, MLA and k-pool have no equivalent.
- Effort: L - Qwen4 (text only, fully in RAM) took about 12,000 lines and about four days of PRs #18-#27; GLM adds three ops fwe has never had, and needs CPU + CUDA versions of each.
- Blocks production: yes

### 2. Expert store for a model larger than memory: pinned host bank (--moe-cache-mib), NVMe reads (io_uring / O_DIRECT, K3XS file), decaying-LFU eviction, GH200 HBM hot tier, .k3sn warm-set snapshot, prefetch + prefill bank, memory valve

- Why it matters: The expert store is 101.7 GB at Q2 and 190 GB at Q4. The Spark has 121 GiB shared between CPU and GPU, so the model does not fit resident there next to KV; the store is what lets it run (bank 78000 MiB, hit rate 97.9 %). Measured pieces: LFU +5.5 %, prefill bank 72 to 106 tok/s on a 2048-token prompt, GH200 HBM tier 51.6-56.6 to 54.1-59.4 tok/s, valve released 41 GB during a 1M prompt and recovered. fwe-engine keeps every weight in RAM on one machine; the only lazy read is Qwen4's 11.5 GiB embedding table. Source, verified in code: /home/xero/repos/llama-fork-bankinv/src/llama-moe-cache.cpp (7,981 lines); /home/xero/repos/fwe-engine/crates/cli/src/qwen4_model.rs:4-5. Numbers from docs (both manifests' comments; several were measured on full GLM-5.3, not Flash).
- fwe-engine today: absent. No tiers, eviction, expert NVMe reads, memory budget, snapshot, mmap/mlock or huge-page handling.
- Effort: XL - the fork's version is about 8,000 lines tuned over months of canary windows; a first working bank + NVMe + eviction is L, parity with the measured numbers is XL.
- Blocks production: yes

### 3. Platform: aarch64 CPU kernels, CUDA on sm_121 (Spark) and sm_90 (GH200), 64 KiB-page handling, one container image for both

- Why it matters: Both GLM boxes are Arm. fwe-engine's fast CPU kernels are x86 AVX2 only; on Arm it falls to scalar Rust, which the notes measured about 2.6x slower than AVX2. Its CUDA layer compiles kernels at run time for the reported device, so sm_90/sm_121 may work, but it has only ever run on a 6 GB RTX 3050 and has no routed-expert GPU kernel: experts run on the CPU by design. On the Spark that would put the hot path on scalar Arm cores with the GPU mostly idle. Source, verified in code: /home/xero/repos/fwe-engine/crates/backend-cpu/src/simd_x86.rs, simd_mixed_x86.rs, gqa_x86.rs; crates/backend-cuda/src/raii.rs:638-647, lib.rs:1655; grep for aarch64/neon hits only crates/backend-fpga/src/xdma.rs (re-checked). /home/xero/repos/kimi-k3-spark/docker/llamacpp-spark.Dockerfile:26,41. Arm behaviour of fwe is inferred from code, NOT tested.
- fwe-engine today: absent on Arm (no NEON/SVE, no arm64 build or CI). Partial on x86: AVX2 only, no AVX-512, single GPU, no NUMA. The coming Zen 5 box is the only production-class machine that matches what fwe is built for.
- Effort: L - NEON ports of the K-column kernels plus GPU expert kernels sized for a 96-121 GB device; the first aarch64 + big-GPU bring-up is unproven so this could grow.
- Blocks production: yes

### 4. Five parallel slots with batched decode, per-slot context sizes (one 1M + four 200k on the Spark, five 1M on the GH200), client classes, Juno's reserved slot, prompts read in slices

- Why it matters: Biggest day-to-day loss. Spark: one client 16.5-16.8 tok/s, four clients 30.9-31.1 aggregate. GH200: two to five clients 65-75 tok/s. Juno keeps 87-101 % of her solo speed with others active; a short prompt behind a 64k prompt gets its first token in 2.4 s instead of 39 s. fwe-engine has one slot on the main thread, a queue of sixteen, then 503; two agents at once means one waits for the other's whole answer. Source, verified in code: /home/xero/repos/llama-fork-bankinv/tools/server/server-slot-sched.cpp, server-context.cpp:303-326; argo-things origin/main configs/kimi-k3/glm53-spark.yaml:137-139, configs/glm53-gh200/llama-server.yaml:120-128; /home/xero/repos/fwe-engine/crates/cli/src/server.rs:39,441,621 (re-checked). Numbers from docs (manifest comments, configs/glm53-gh200/README.md).
- fwe-engine today: absent. One InferenceSlot, total_slots 1, one API key, no priority, no reserve, no batching across conversations.
- Effort: XL - multi-sequence decode touches every kernel, the KV layout and the server; scheduling policy on top is M once batching exists.
- Blocks production: yes

### 5. Quant formats and tuned CUDA kernels: IQ2_XS (Spark's UD-Q2_K_XL), MMVQ/MMQ, decode-graph fusions, CUDA graph reuse

- Why it matters: The Spark's model uses IQ2_XS experts and fwe-engine has no IQ2_XS decoder (zero matches in crates/core/src/ggml_quant.rs, re-checked), so it cannot read that file. The GH200's Q4_K/Q5_K/Q8_0 file is readable. Speed today on the fork: Spark 17.49 tok/s single stream with prompts at about 350 tok/s; GH200 54-59 tok/s with prompts at 1,260-1,620 tok/s. fwe's best committed prefill is 30.7 tok/s on Qwen4 chat (16.8 at a 30k prompt) on a 6 GB card; there is no fwe number on any production box, so no like-for-like comparison exists. Fusions cut kernels per token from 4,488 to 3,050 (+4.0 %). Source, verified in code: ggml/src/ggml-cuda/{mmvq,mmq,fusion,fused-small}.cu, vecdotq.cuh; /home/xero/repos/fwe-engine/bench/results.md (measured, committed). Fork numbers from docs (GLM-STATUS.md, manifests).
- fwe-engine today: partial. Decoders for F32/F16/BF16/Q8_0/Q2_K-Q6_K/IQ3_XXS/IQ3_S/IQ4_NL/IQ4_XS; CUDA kernels tuned for one decode column on a small card. No IQ2_*, no IQ3_KT/IQ4_KT.
- Effort: M for the IQ2_XS decoder + kernel; L to reach the fork's prefill and fused-decode speed on a large GPU.
- Blocks production: yes

### 6. Anthropic Messages API (/v1/messages, count_tokens)

- Why it matters: Claude Code on GLM, the Paseo GLM sessions and the k3-agent workers all speak this route (ANTHROPIC_BASE_URL in /home/xero/.local/bin/claude-gh200). fwe-engine has no such route, so those sessions stop until it is written or a translating proxy is put in front. Source, verified in code: fork tools/server/server.cpp:234,252; fwe crates/cli/src/server.rs:566-656; /home/xero/repos/llm-router/internal/config/config.go:253.
- fwe-engine today: absent.
- Effort: M - route, tool_use and thinking blocks, token counting; S if done as a translating proxy in llm-router instead.
- Blocks production: yes

### 7. GLM chat template and tool calls (--jinja from the GGUF, upstream tool-call parser), reasoning budget

- Why it matters: Every agent client makes tool calls on every turn. The fork reads GLM's format from the model file. fwe-engine ignores the template in the GGUF and has one hand-written Qwen ChatML renderer with Qwen-style XML tool calls, so GLM's format would be hand-ported and kept in step by us. hef-posters also sends reasoning_budget_tokens: 0, which fwe does not have. Source, verified in code: --jinja at glm53-spark.yaml:179 and glm53-gh200/llama-server.yaml:169; /home/xero/repos/fwe-engine/crates/cli/src/chat.rs:292-431; /home/xero/repos/hef-posters/internal/llm/client.go:36-44.
- fwe-engine today: partial: think-splitting, enable_thinking, reasoning_effort and tool-call parsing exist for Qwen only. No Jinja, no reasoning budget.
- Effort: M - a hand-written GLM renderer + parser is S-M; a general Jinja engine is M-L.
- Blocks production: yes

### 8. Prompt cache beyond one live conversation: RAM tier (64 GiB on the GH200), disk tier (400 GB Spark, 600 GB GH200), context checkpoints

- Why it matters: First token after a restart is 1.2 s instead of 162 s cold; a 50k-token conversation is a 1.4 GB file written in 0.24 s and read in 0.46 s. On the GH200 it ends the one-to-six-minute re-reads of 50k-150k agent conversations. fwe-engine has all-or-nothing prefix reuse for its single slot: a second client evicts the first, nothing survives a restart, and the notes flag an open miss when thinking is off. Source, verified in code: fork tools/server/server-context.cpp:1851-1871, 2091-2107; fwe crates/cli/src/server.rs:1317-1331. Numbers from docs (glm53-spark.yaml comments, canary 2026-12-15/16).
- fwe-engine today: partial: exact in-slot prefix reuse only. No partial rewind, no parked conversations, no disk tier, no checkpoints.
- Effort: M - state serialisation for KV + recurrent state, then a RAM and disk store; depends on multi-slot for full value.
- Blocks production: yes

### 9. Long and elastic context: 1M-token slots, elastic KV with HTTP 503 refusal (Spark), KV in Grace host memory with staged device copy (GH200)

- Why it matters: Spark: elastic KV gave 13.5 to 15.4 tok/s and hit rate 90.7 to 97.9 % because unused KV memory stays with the expert bank; a slot that cannot grow gets 503 instead of the server aborting. GH200: five 1M contexts (96.25 GiB pinned) in host memory, decode at 100k 28.1 to 33.8 tok/s, prefill at 100k 649 to 1,418 tok/s. Claude Code plans against a 1M window (auto-compact at 900k). fwe-engine allocates one fixed KV at start (default 32768; 128k seen live on Qwen4 per notes) and rejects longer prompts with a 400. Source, verified in code: env LLAMA_ELASTIC_KV, LLAMA_KV_HOST, GGML_CUDA_KV_STAGE present in the fork (names found, logic not read line by line); fwe crates/runtime/src/cache.rs:22-60, crates/cli/src/server.rs:198,878-883. Numbers from docs.
- fwe-engine today: partial: fixed-size F32/F16/Q8_0 KV on host or GPU, one context. No elastic growth, no 1M verification.
- Effort: M-L - sizing to 1M is mostly memory once KDA state exists; elastic mapping and the GH200 host/staged split are L and tied to the expert bank.
- Blocks production: yes

### 10. Batch-invariant output (every client gets the bytes it would get alone) and the gold-md5 canary history

- Why it matters: This is what makes multi-client batching acceptable and what gates every production bump: a container canary must reproduce known md5s. Spark four clients 23.8 tok/s aggregate vs 14.8 one at a time; GH200 five clients 64-66 vs 44. Moving engines resets every gold, because fwe's bytes will differ from llama.cpp's. fwe has its own bit-exact contract across backends, but single-stream only, and its own results file records that Qwen4 CUDA-QSA and host-QSA diverge around token 33-36 ('not verified as a bug'). Source: fork ggml-cuda/exact-cols.cuh, fattn*.cu (verified in code); /home/xero/repos/kimi-k3-spark/AGENTS.md:35,65; /home/xero/repos/fwe-engine/ARCHITECTURE.md 'Exactness Contract', bench/results.md (verified in docs). Canary scripts live on the boxes and were not inspected.
- fwe-engine today: partial: single-stream exactness contract with tests and hashed bench ids; one known open divergence; nothing for multi-client; no committed comparison against llama.cpp output.
- Effort: M on top of multi-slot (design it in from the start); re-establishing golds is S per box but the before/after history ends at the switch.
- Blocks production: yes

### 11. Deployment: arm64 container image, pin workflow, Argo manifests, clean SIGINT shutdown, probes, init check of artifacts

- Why it matters: Rollout and rollback are a one-line image change today. Clean shutdown writes the expert snapshot and flushes the prompt cache in about 30 s instead of a 15-minute teardown. fwe-engine is one binary under systemd on one x86 host: no Dockerfile, no Kubernetes shape, no arm64 build. Source, verified in code: /home/xero/repos/kimi-k3-spark/versions.env, .github/workflows/images.yml, fork-pin.yml; glm53-spark.yaml (preStop, grace 300 s); no Dockerfile in /home/xero/repos/fwe-engine.
- fwe-engine today: absent for Kubernetes. /health exists, so probes would work.
- Effort: S-M - image and manifests are days; shutdown/snapshot behaviour depends on the expert store.
- Blocks production: yes

### 12. Vision input (--mmproj, GLM5V projector, image_url parts)

- Why it matters: hef-posters reads posters from photos with it (about five GPU minutes a day) and it is enabled on the Spark for coding with images. Cost on the fork: +2.5 GB HBM peak for 12 MP photos, text bytes unchanged. fwe-engine reports vision false and errors on a non-text content part; encoder, projector and image-token handling would be built from nothing. Source, verified in code: fork tools/mtmd/ (PROJECTOR_TYPE_GLM5V); glm53-spark.yaml:107, glm53-gh200/llama-server.yaml:103; fwe crates/cli/src/server.rs:622-624, chat.rs:217-227.
- fwe-engine today: absent.
- Effort: L - a vision tower and projector in a new engine, with CUDA kernels.
- Blocks production: no

### 13. Grammar / strict JSON schema output, full sampler chain

- Why it matters: hef-posters sends a strict json_schema on its vision calls; without it the client gets unconstrained text and needs retries. The GH200 runs GLM's recommended temperature 1.0 / top-p 0.95, which fwe supports; min-p, DRY, penalties, logprobs and logit_bias it does not. Note: fwe's speculation only runs on pure greedy requests, so its headline speeds do not apply at temperature 1.0. Source, verified in code: /home/xero/repos/hef-posters/internal/llm/client.go:46-51,111; fwe crates/runtime/src/sampling.rs:11-38,62, crates/cli/src/server.rs:1315.
- fwe-engine today: partial: greedy, temperature, top-k, top-p, repeat penalty, seed. No grammar or schema constraint.
- Effort: M - a JSON-schema-to-grammar sampler; S for the extra samplers.
- Blocks production: no

### 14. llm-router fit and the GH200-then-Spark-then-Sonnet fallback chain

- Why it matters: The router polls /slots once a second and spills between boxes with cache affinity. fwe-engine serves the same field names (n_ctx, is_processing), so it would be accepted, but as a one-slot server: with reserve_slots 1 it would show zero usable slots. The fallback chain relies on two interchangeable servers with one API, one key-class file and matching context sizes. Source, verified in code: argo-things origin/main configs/kimi-k3-gh200/router.yaml; /home/xero/repos/llm-router/internal/balancer/backend.go:19-20; configs/openclaw/openclaw-instance.yaml:374-432.
- fwe-engine today: partial: /slots, /health, /props, /v1/models exist as one-slot stubs; /props has no slots_n_ctx.
- Effort: S once multi-slot exists; nothing useful to do before.
- Blocks production: no

### 15. Upstream llama.cpp sync and the surrounding toolchain (Unsloth GGUFs, llama-quantize, imatrix, KLD, server test suite)

- Why it matters: The fork is upstream at a 2026-12-10 commit plus 272 of our commits. glm5-next itself, its template handling, the vision projector, the Anthropic route and the web UI all arrived by rebase. On fwe every new model is a hand port. The llama.cpp tree stays needed for quantize/imatrix/KLD even after a move, and fwe has no HTTP-level compatibility suite (the fork carries 34 upstream server test files). Source, verified in code: git log count in /home/xero/repos/llama-fork-bankinv; /home/xero/repos/kimi-k3-spark/versions.env; fork tools/server/tests/unit/. Which upstream CI workflows actually run on the fork was not checked.
- fwe-engine today: absent by design: fwe reads GGUF, so downloaded files stay usable, but nothing else carries over.
- Effort: Not a build item: a standing cost per new model (Qwen4 text-only was about four days).
- Blocks production: no

### 16. Runtime LoRA (--lora, per-request scale)

- Why it matters: The only planned way to serve the adapter trained today (held-out perplexity 3.71 to 2.92). Not in production yet: it still needs a converter patch and a check on the Q4 base, and whether llama.cpp LoRA works with glm5-next plus the expert store was not verified. fwe-engine has no LoRA path, so the options there are adapter math in every kernel or a merged rebuild per adapter. Source, verified in code: fork src/llama-graph.cpp:1914-2016, common/arg.cpp:3000; no --lora in either manifest. Plan and numbers from notes (memory project_repos_lora_dataset.md).
- fwe-engine today: absent.
- Effort: M for dense-layer adapters; L if routed experts are included.
- Blocks production: no

### 17. Remote expert tier (N boxes from one config, f53q on the NUCs, f53place.py, exact failover)

- Why it matters: NOT in production: the remote env block is commented out in glm53-spark.yaml (lines 393-403, re-checked). Canary 2026-12-18 at Q2: bank 45000 MiB + two NUCs gave 12.2-13.0 tok/s against 16.0-16.6 at the production bank of 78000, so it frees about 31 GB of Spark RAM for roughly 10-25 % single-stream speed; four clients were level. At Q4 it was a real gain (9.0-9.1 vs 6.9-7.1 tok/s). fwe-engine has no network tier; its only networking is the HTTP server. Source, verified in code: /home/xero/repos/llama-fork-bankinv/src/llama-moe-remote.h; kimi-k3-spark origin/main tools/glm53/flash/f53q.cpp and f53place.py (present on origin/main, re-checked; local checkout is behind). Numbers from notes (memory core note 2026-12-18).
- fwe-engine today: absent.
- Effort: L - wire protocol, placement and exact failover; or reuse the fork's wire format and f53q servers as they are.
- Blocks production: no

### 18. Bank-size invariance fix (same bytes at every --moe-cache-mib)

- Why it matters: Not something production has: the fix is on unmerged branch origin/fix/moe-cache-bank-invariant only (commits d8ffcd10c, f55c21922, e91ed9ad1). Production fork 189831ec can give different logits for a 9-32-token ubatch when the valve shrinks the bank. Listed because it is the state of the exactness contract a new engine would be measured against. Source: verified in git and commit messages; symptom from notes.
- fwe-engine today: not applicable today (no bank). A new fwe expert store would need the same property designed in.
- Effort: S on the fork (merge + canary). In fwe it is part of the expert-store work.
- Blocks production: no

### 19. Small server surface: /metrics, tokenize / detokenize / apply-template, built-in web UI feature parity, unused upstream routes (responses, embeddings, rerank, infill, slot save)

- Why it matters: Small in practice. --metrics is on in both manifests but no ServiceMonitor or scrape config was found in argo-things. Tokenize is used by canary and bench tooling (from notes, not verified in client configs). The web UI at the two public hostnames expects llama-server's /props and feature set; fwe can serve the static files but vision and several panels would not work. Source, verified in code: fork tools/server/server.cpp:226-258; fwe crates/cli/src/server.rs:566-656, 644-648.
- fwe-engine today: absent, except static file serving for the UI.
- Effort: S each.
- Blocks production: no

## Keep or gain

- **Nothing is lost on MTP / exact speculation**: The fork has it but production leaves it off: measured a net loss on GLM-5.3 and parked (/home/xero/repos/kimi-k3-spark/docs/GLM-STATUS.md, from docs; no spec flags in either manifest). fwe-engine's MTP + n-gram drafting does work on Qwen (acceptance 81-83 % MTP, 88-100 % n-gram at depth 1; measured, committed in /home/xero/repos/fwe-engine/bench/results.md). Caveat: it runs only on pure greedy requests, and GLM production runs temperature 1.0. Whether it would help GLM is unknown.
- **Nothing is lost on KV precision**: Production uses default f16 KV (no --cache-type-k in either manifest, verified). fwe-engine already has F32 / F16 / Q8_0 KV and runs Q8_0 in service (crates/runtime/src/cache.rs:22-60, verified in code).
- **Nothing is lost on trellis quants**: IQ3_KT / IQ4_KT are not in production (GH200 38-45 tok/s, Spark with NUC striping 6.3 tok/s, judged not shippable; from docs). fwe has its own 2-bit CPTC trellis codec (crates/core/src/cptc.rs, verified in code), but it has no CUDA kernel, no FPGA RTL and no committed quality number. The two codecs are incompatible.
- **Keep: OpenAI chat completions with streaming**: The one part that mostly carries over. Streaming, usage, stop strings, temperature / top-p / top-k / repeat penalty / seed, Bearer or X-API-Key auth (crates/cli/src/server.rs:566-656, chat.rs:14-44, verified in code). Juno, the RE workbench and hef-posters all call this route.
- **Keep: GGUF as input**: fwe reads GGUF v3 including sharded files, so Unsloth downloads stay usable where the quant types are covered. The GH200's Q4_K / Q5_K / Q8_0 file is; the Spark's IQ2_XS file is not (verified in code).
- **Gain: a small, strict codebase we fully own**: 152 tests; CI runs fmt, clippy with warnings as errors, and tests; workspace lints deny unwrap, expect, panic, todo, dbg; fwe-core has zero dependencies and no unsafe; the workspace depends only on serde and serde_json. No 272-commit rebase against upstream. Limit: CI is one x86 runner with no GPU or FPGA, so CUDA and FPGA paths are checked by hand (Cargo.toml [workspace.lints], .github/workflows/ci.yml, verified in code).
- **Gain: hardened request handling**: Untrusted chat text is tokenized without special-token parsing, and request size, header, chunk and connection caps are enforced (crates/cli/src/chat.rs:142-166, server.rs:34-39, verified in code).
- **Gain: K-column decode design and cross-backend exactness contract**: 'Decode once, multiply up to 8 columns' makes draft verification cheap, and there is a written contract that backends sharing a weight format match bit for bit, with tests (ARCHITECTURE.md, crates/core/src/tensor.rs:9). Honest limit: single stream only, and Qwen4 CUDA-QSA vs host-QSA currently diverge (bench/results.md).
- **Gain: FPGA backend (research asset, not a serving win)**: Bit-exact against CPU, but measured gain is about +3 % on Qwen3.8 chat (5.90 to 6.05 tok/s; measured, committed). Qwen4 + FPGA is refused at load on local main. No production box has an FPGA.
- **Gain: .fwe bundle packer and fast load**: 4 KiB-aligned bundle with parallel load; notes say the 27B packs in about 19 s and startup drops from about 11 s to about 6 s (from notes). Loads Qwen3.8 only today; Qwen4 loads from GGUF (crates/cli/src/engine.rs:48-76, verified in code).
- **Gain: a good fit for the coming Zen 5 box**: x86 with 192 GB is the one production-class machine that matches fwe's design (AVX2 CPU experts, everything resident). Inference from code, not tested. Caveat: the Q4 expert store alone is 190 GB, so GLM-5.3-Flash at Q4 would not fit resident there; Q2 at 101.7 GB would, if IQ2_XS were added.
- **Framing corrections that change the question**: (1) The two NUCs are not in the production path: the remote tier is commented out in glm53-spark.yaml. (2) The bank-size exactness fix is on an unmerged branch; production runs without it. (3) The two production servers are on different images (Spark 189831ecef18, GH200 b0f4cc06a9c6), so they do not have identical features today. (4) fwe-engine local main is one commit behind origin; local main was read.

## Roadmap options

### A. Stay on the fork for GLM

Keep llama.cpp fork serving GLM-5.3-Flash on the Spark and GH200. fwe-engine stays a separate project on seattle-4. Near-term fork work already queued: merge the bank-invariance fix, serve the LoRA, bring the GH200 image up to the Spark's.

- Pros: Zero migration cost. Keeps every measured number (Spark 17.49 tok/s single, 30.9-31.1 four clients; GH200 54-59 single, 65-75 multi), the gold-md5 history, all four client types, and free model support from upstream rebases.
- Cons: Carries a 272-commit C++ fork that must be rebased; the expert store alone is about 8,000 lines. No reuse of fwe-engine work for production. Known open hole (bank-size exactness) until the branch merges.

### B. fwe-engine for small models only

fwe-engine serves models that fit in RAM on x86 (Qwen3.8-27B, Qwen4-35B-A3B) on seattle-4 and possibly the Zen 5 box, as an extra backend. GLM stays on the fork.

- Pros: Uses fwe where it already works, with committed numbers (Qwen4 17.8 tok/s chat on a 6 GB card). No GLM port. Server gaps (Anthropic route, grammar, multi-slot) can be built at their own pace and tested on small models first.
- Cons: Two engines to run and two API surfaces for clients. One slot means it serves one conversation at a time, so its use as a shared backend is limited until multi-slot exists. Does not reduce fork maintenance at all.

### C. Port GLM to fwe-engine in stages

Stage 1: glm5-next graph, x86, text only, single slot, everything resident, compared token for token against the fork. Stage 2: IQ2_XS, NEON and big-GPU kernels. Stage 3: expert store. Stage 4: multi-slot with batch invariance, prompt cache tiers. Stage 5: Anthropic route, GLM template, vision, grammar, container image. Fork keeps serving until a stage matches it on a canary.

- Pros: Ends with one engine we fully own, with strict lints and no upstream rebase. Each stage has a clear check against the fork. Stage 1 alone answers the open question of whether fwe's design is competitive on GLM, on the Zen 5 box at Q2.
- Cons: By the estimates above: two XL items (expert store, multi-slot batching), four to five L items, and several M items before production parity; ten of the items are blockers. No evidence yet that fwe would be faster than the fork on Arm with a large GPU, since it has never run there. Gold-md5 history resets. Every future model is a hand port. The fork must still be maintained in parallel for the whole period.

### D. Hybrid: fwe pieces as expert boxes behind the fork

The fork stays the GLM server. fwe-engine's CPU kernel pool (AVX2 K-column) is offered as a remote expert server speaking the fork's existing wire protocol, on the Zen 5 box or the NUCs, in place of or beside f53q.

- Pros: Reuses fwe's strongest verified piece (x86 CPU expert math) without porting the model, server or expert store. Fits the Zen 5 box. The fork's remote tier already has exact failover (a NUC killed mid-decode left the md5 unchanged, from notes).
- Cons: The remote tier is not in production today and at Q2 it costs roughly 10-25 % single-stream speed for about 31 GB of freed RAM; it only clearly wins at Q4 (9.0-9.1 vs 6.9-7.1 tok/s). fwe would need IQ2_XS and bit-exact agreement with the fork's reduction order, which is unverified. No measurement exists showing fwe's kernels beat f53q, so the gain is unknown.

## Bottom line

Today, moving GLM-5.3-Flash to fwe-engine means giving up all of it: fwe-engine cannot load the model (only qwen35 and qwen4exp are accepted), cannot read the Spark's IQ2_XS file, has no fast CPU path on Arm, keeps every weight in RAM, and serves one conversation at a time. Ten of the nineteen gaps block production use. Two are months of work each (the expert store and multi-slot batched decode), and four more are about a month each.

What carries over is the OpenAI chat route and GGUF reading. What fwe-engine adds is a small, strict Rust codebase with no upstream rebase, and a design that suits the coming Zen 5 box.

Three things the evidence cannot answer:
- Whether fwe-engine would be faster or slower than the fork on GLM. It has never run GLM, and never run on Arm or on a large GPU.
- Whether its Qwen4 math is close enough to GLM's to reuse.
- Whether its speculation would help GLM, since production runs temperature 1.0 and fwe only speculates on greedy requests.

Three corrections to the framing:
- The two NUCs are not in production; the remote tier is commented out in the Spark manifest.
- The bank-size exactness fix is on an unmerged branch, so production runs without it.
- The Spark and GH200 are on different fork images, so they do not have identical features today.

This pass re-checked seven claims against the repos (fwe arch list, one slot, no Arm code, no IQ2_XS, remote tier commented out, both image tags, f53place.py on origin/main). Everything else is carried from the three inventories as marked. No live server was contacted and no repo was changed.

## Critic corrections and additions

CRITIC REPORT on the fwe-engine gap analysis. Read-only; no repo changed, no server contacted, no fetch run (remote-tracking refs are as last fetched).

VERDICT: the give-up list is sound. 15 spot-checks: 10 confirmed, 5 need correction. 7 additions from the manifests.

== 1. SPOT-CHECKS ==

Confirmed in code:
1. fwe accepts only qwen35 / qwen4exp; Qwen4 + FPGA refused at load. /home/xero/repos/fwe-engine/crates/cli/src/engine.rs:1,79-85,140-141.
2. fwe has no IQ2 decoder. QuantType enum in crates/core/src/ggml_quant.rs:15-28 is F32, F16, BF16, Q8_0, Q2K-Q6K, IQ3_XXS, IQ4_NL, IQ3_S, IQ4_XS. Nuance: crates/formats/src/gguf.rs:73-79,108-109 does parse the IQ2_XXS/XS/S type ids, so the file opens but the tensors cannot be decoded.
3. fwe has no Arm kernels. aarch64 appears only in crates/backend-fpga/src/xdma.rs:557,1347; all SIMD files are cfg(target_arch = "x86_64").
4. fwe is one slot: /props total_slots 1, /slots one entry, MAX_QUEUED_JOBS 16 (crates/cli/src/server.rs:39,614-636). Routes are only /health, /v1/models, /props, /slots, /v1/chat/completions, /v1/completions (server.rs:573-641). No /v1/messages, /metrics, /tokenize.
5. Router with reserve_slots 1 gives a one-slot backend zero usable slots: /home/xero/repos/llm-router/internal/balancer/decide.go:179 (`len(v.Free) <= v.Reserve`).
6. fwe has no grammar, response_format, logprobs, logit_bias, min_p, reasoning_budget, tool_choice, LoRA, Jinja (grep over crates/ returns nothing). Non-text content parts error (crates/cli/src/chat.rs:215-228). Speculation only on pure greedy (server.rs:1315).
7. hef-posters sends reasoning_budget_tokens, cache_prompt and response_format json_schema: /home/xero/repos/hef-posters/internal/llm/client.go:38-51.
8. Fork has /v1/messages and count_tokens (tools/server/server.cpp:234,252), 34 server test files, llama-moe-cache.cpp is 7,981 lines.
9. Remote tier is commented out in glm53-spark.yaml (lines 390-404). Bank-invariance fix is only on origin/fix/moe-cache-bank-invariant.
10. fwe lints, deps, CI and 152 tests are as stated (Cargo.toml:20-41, .github/workflows/ci.yml). No Dockerfile.

Corrections:
A. "fwe-engine local main is one commit behind origin" is not supported. `git status -sb` shows main level with origin/main, both at 57e8a79. Drop that framing note, or re-check after a fetch.
B. "272 of our commits" is the count for the bankinv research branch (includes the 3 unmerged fix commits and PR #25). The Spark production pin 189831ec is 268 commits over upstream; fork main ee1789f31 is 269.
C. "Remote expert tier (N boxes from one config)" is not in either production image. PR #25 (ee1789f31) is one commit after the Spark pin. Image 189831ec has the older two-variable form (LLAMA_EXPERT_STORE_REMOTE + _REMOTE_SET), which is what the commented block in the manifest uses.
D. The Spark/GH200 image difference is concrete: the GH200 image b0f4cc06 is 8 commits behind and lacks PR #23 (prompt-cache disk streaming) and PR #24 (--ctx-per-slot). That is why the GH200 uses --ctx-size 5242880 and not per-slot sizes.
E. The expert-store item overstates the GH200 case. There --moe-cache-mib is 189360, the whole 190 GB Q4 store resident in Grace memory, LLAMA_EXPERT_STORE_URING=0, and an init container requires the full snapshot. So "model larger than memory" applies to the Spark only. On the GH200 the store's job is the HBM hot tier and GPU expert kernels, not NVMe or eviction. Also on the GH200: LLAMA_EXPERT_STORE_SPLIT=1 is inert (src/llama-moe-cache.cpp:4388, `split = slots_on_gpu && !hbm`, and the manifest comment says the same), and LLAMA_ELASTIC_KV=1 does nothing for the two host KV caches (manifest comment near line 323). This matters for the roadmap: a first fwe GLM port aimed at an all-resident box needs GPU expert kernels and an HBM tier, but not the XL eviction and NVMe machinery.

Small number fixes (all from manifest comments):
- LFU: 5.41 to 5.70 tok/s is about +5.4 %, measured on full GLM-5.3, not Flash.
- Prefill bank 72 to 106 tok/s was measured at bank 84000 MiB, not the production 78000.
- Fusions: +4.0 % short prompt, +3.5 % after a 16k prompt.
- "Valve released 41 GB during a 1M prompt" is a GH200 HBM-tier measurement, not Spark.
- The fork runs routed experts on the GPU (CUDA launches reading the pinned host bank), which supports the analysis's claim that fwe's CPU-expert design would leave the Spark GPU idle. One wording fix: fwe does have a fused CUDA kernel for the Qwen4 shared expert (crates/backend-cuda/src/lib.rs:1655); only routed experts are CPU-only.

== 2. MISSING FROM THE GIVE-UP LIST ==

1. GLM tokenizer (likely blocker, effort S-M). The fork maps tokenizer.ggml.pre "glm4"/"glm5" to the CHATGLM4 pre-tokenizer (src/llama-vocab.cpp:2613-2615). fwe's tokenizer special-cases only "qwen4" (crates/formats/src/tokenizer.rs:102-105). Whether fwe's generic BPE path gives the same ids on GLM text is not verified. Wrong ids mean silently wrong output, so it needs a token-for-token test against the fork.

2. Server-side sampling defaults (blocker for agent clients, effort S). The GH200 runs --temp 1.0 --top-p 0.95 because greedy makes GLM's long reasoning loop (manifest lines 154-162, 12k-token runaways at temperature 0). fwe has no such flags and defaults to temperature 0.0 when the client sends none (server.rs:696; flag list server.rs:205-345).

3. Per-key client classes on the server (part of the multi-slot item, but a separate piece). LLAMA_CLIENT_CLASSES is a key file with priority and name per key (tools/server/server-context.cpp:303-326). fwe has one key via --api-key-env. The router also holds Juno's key as its priority client, so both layers need the keys to line up.

4. Huge pages for KV on 64 KiB-page kernels. LLAMA_KV_HOST_THP=1 is required on the GH200: without 512 MiB pages the indexer scan at 1M is 23 ms per token against 1.9 (manifest comment near line 320). Spark uses LLAMA_EXPERT_STORE_THP_BANK=1. fwe has no huge-page or mlock code outside the FPGA driver.

5. Prompt isolation and the multi-client fixes behind the batching numbers: LLAMA_PREFILL_ISOLATE (a prompt never shares a batch), LLAMA_KV_STREAM_HOLES (non-contiguous busy slots, 12.7-13.0 to 18.1-18.8 tok/s), LLAMA_KPOOL_OWN_SEQS (removed a 40 % prompt-read slowdown next to held conversations on the GH200), LLAMA_PREFILL_TURNS / SHORT_FIRST, split-by-column expert launches from three clients (SPLIT_COLS, SPLIT_COLS_MIN=3). All verified present in fork source. These are lessons a new multi-slot design would have to relearn; they support the XL estimate.

6. Prefill speed gap, stated as a number. Fork: about 350 tok/s on the Spark, 1,260-1,620 on the GH200, and --ubatch-size 2048/4096 is a tuned production setting (512 to 2048 took a 30k prompt from 21 min to 8.2 min). fwe's best committed prefill is 30.7 tok/s (bench/results.md line 33), on different hardware and model, so not like-for-like, but agent prompts of 50k-150k tokens make this the number to watch.

7. Fork-only request fields clients send today: cache_prompt (hef-posters) and reasoning_budget_tokens. fwe has no deny_unknown_fields, so they are silently ignored rather than rejected: reasoning would stay on for hef-posters' reproducible reads. The Anthropic route also needs tool_choice, which fwe lacks.

Checked and judged not worth a list item: --alias (fwe has it), --no-warmup, --fit off, --load-mode mmap, -lv 4, ulimit -c 0, probes on /health, response `timings` (fwe returns them, server.rs:1120). The router does not read /props, so the missing slots_n_ctx does not affect it.

Not verified: canary scripts on the boxes, live replica counts (Argo ignores replicas; configs/kimi-k3/k3x-nuc2.yaml has replicas 1 and the Kimi K3 server manifests have 0, so whether the fork must also stay for Kimi K3 is an open question for the "ends fork maintenance" claim in option C), and anything requiring a run.