# 04. Decoders, model plugins and hardware plugins

Written Saturday 2026-12-19 from the code as it stands. Status: planning input only; nothing here
is started. Every claim cites a file and line, a document section, or a URL. Items marked
**unverified** were not checked on hardware or come from a secondary source.

Repos and pins used:

| Short name | Path | Pin |
|---|---|---|
| fwe | `~/repos/fwe-engine` | main `da59cc9` |
| fork | `~/repos/llama-fork-bankinv` | main `028082ef8` |
| k3s | `~/repos/kimi-k3-spark` | main `f1c047a` |
| argo | `~/repos/argo-things` | main `9866e0c` |
| plan | `fwe-notes/docs/glm-on-fwe-plan-2026-12-18.md` | sections 1.2 (velocity), 3 (exactness), 5 (PR table), 11 (rules) |

Hours below use plan section 1.2: a math port with a reference is 0.5 to 1.5 h; a CUDA kernel or
offload is 0.5 to 2.5 h plus one hardware run; a server feature is 1 h of writing but two to three
PRs; one fix PR per two feature PRs. The measured base is M0: 8 PRs in 11.75 h (`git log`
`eef02ef` to `da59cc9`, plan section 1.1).

---

## 1. Quant inventory

### 1.1 What the cluster serves or plans to serve

| Box | Model file | Types in the file | Source |
|---|---|---|---|
| Spark (production) | `GLM-5.3-Flash-UD-Q2_K_XL` (4 shards) | F32 638, Q8_0 346, Q2_K 2, Q3_K 1, Q4_K 1, Q5_K 181, Q6_K 117, IQ2_XS 82, IQ3_XXS 41, IQ4_XS 3; no BF16 | `argo configs/kimi-k3/glm53-spark.yaml:96`; fwe `docs/spec/glm-5.3-flash/README.md:77-78` |
| Spark, store | `glm53flash-q2.k3xs` (K3XS v1 expert store; same expert types, repacked) | IQ2_XS, IQ3_XXS, IQ4_XS, Q2_K, Q3_K records | `glm53-spark.yaml:178, 213` |
| GH200 (failover) | `GLM-5.3-Flash-UD-Q4_K_XL` (6 shards) | F32 (norms, hc bases and scales, ssm_a, ssm_dt, conv1d, exp_probs_b, gate_inp, indexer proj and norm, ape); Q8_0 everything dense incl. embed, output, attn_k_b, attn_v_b, nextn.eh_proj; experts gate and up Q4_K (42 layers) or Q5_K (1), down Q5_K (40) or Q6_K (3); no BF16 | `argo configs/glm53-gh200/llama-server.yaml:99`; spec README:71-75 |
| GH200, store | `glm53flash-q4.k3xs` | Q4_K, Q5_K, Q6_K records | `glm53-gh200/llama-server.yaml:182` |
| Both | `mmproj-BF16.gguf` (vision projector) | BF16 | `glm53-spark.yaml:101`, `glm53-gh200/llama-server.yaml:104`; plan "Later" row (vision, 3 PRs) |
| nuc1 / nuc2 (parked, 0 replicas) | `glm53-q2-v2.k3xs` served by `g53x` (SYCL) or `f53q` (CPU) | the Q2 expert types above, computed in the Spark's CUDA order with MUFU tables | `argo configs/kimi-k3/glm-nuc2.yaml:38, 57`; `kimi-k3/README.md:579-590`; memory `project_inference_platform_core.md` ("f53q-warm.service on nuc2 and nuc1") |
| Spark (retired, 0 replicas) | `Kimi-K3-UD-IQ1_S` (14 shards) | IQ1_S experts, twelve layers with IQ2_XXS parts, dense Q6_K spine | `argo configs/kimi-k3/llama-server.yaml:35, 82`; `kimi-k3/README.md:14, 189, 432` |
| Planned (weight compiler) | `UD-IQ3_4_KT-imat` and friends, `.k3lnk` linked stores | IQ3_KT (type 44), IQ4_KT (type 45), WidenedInt8 records | k3s `docs/WEIGHT_COMPILER.md:55-57, 87-93, 141-147`; `docs/roadmap.md:510-516`; fork `ggml/include/ggml.h:263-264` |
| seattle-4 (dev, fwe today) | Qwen3.8-27B IQ4_XS; Qwen4-35B-A3B UD-Q4_K_XL | IQ4_XS; Q4_K family | fwe `bench/results.csv:2-4` |
| FPGA (fwe only) | CPTC 2-bit trellis bundles | fwe's own format, not a GGML type | fwe `crates/core/src/cptc.rs`; `tensor.rs:35` |

EVO-X5 Pro has no model assigned yet; with 192 GB unified memory it can hold the Q4 file (about
190 GB store per memory `project_inference_platform_core.md`, "Q4 store ... (190 GB)") only if the
BIOS carve-out is changed, see section 3.4. Not decided.

### 1.2 Type table: fwe status, fork decoder, port hours

fwe today: `QuantType` has 13 variants (`crates/core/src/ggml_quant.rs:15-28`), every one with
`dequantize_block` (`:217`) and the Q8_K K-column dot (`:127`); the CUDA GEMV covers 10 of them
(`crates/backend-cuda/src/lib.rs:287-301`, kernels `kernels/qwen35_gemv.cu:112-777`). Status
letters: **C** = fwe-core decoder and dot exist; **G** = CUDA GEMV exists; **X** = x86 SIMD kernel
exists (`backend-cpu/src/simd_mixed_x86.rs`, `scalar_fma_x86.rs`); **-** = missing. None of the
existing decoders has yet been compared with ggml bits (plan correction 2 and G2's gate).

| Type (ggml id) | Where used | fwe status | Fork decoder: CPU dequant / CPU dot (x86) / CUDA dot | Port h | Note |
|---|---|---|---|---|---|
| F32 (0) | all norms, islands, both GLM files | C G | n/a | 0 | G7 loader gate keeps islands F32 |
| F16 (1) | KV cache option; fork K cache f16 | C, no G GEMV | `ggml-quants.c` (conversion in `ggml.c`) | 0.5 | CUDA GEMV only if a model stores F16 weights; none does today |
| BF16 (30) | `mmproj-BF16.gguf` (vision, later) | C, no G | `ggml-quants.c` / `arch/x86/quants.c` | 0.5 | needed by the vision row only |
| Q8_0 (8) | 346 tensors in Q2, every dense tensor in Q4 | C G X | `ggml-quants.c:557` / `arch/x86/quants.c:1437` / `vecdotq.cuh:877` | 0 (bit check in G2) | the spine type on both boxes |
| Q2_K (10) | 2 tensors Q2; fixture | C G | `:971` / `:1703` / `vecdotq.cuh:894` | 0 | |
| Q3_K (11) | 1 tensor Q2; fixture | C, no G | `:1316` / `:1895` / `vecdotq.cuh:930` | 0.75 | CUDA GEMV missing |
| Q4_K (12) | GH200 experts gate and up (42 layers); Qwen4 | C G X | `:1540` / `:2167` / `vecdotq.cuh:973` | 0 (bit check) | |
| Q5_K (13) | GH200 experts (41 layers), Spark spine 181 | C G | `:1742` / `:2345` / `vecdotq.cuh:1023` | 0 (bit check) | nuc exact Q5_K AVX-VNNI kernel exists in k3s (`f53q`), bit-exact at 64-74 GB/s (memory `project_inference_platform_core.md`) |
| Q6_K (14) | both files (117 and 3 down layers) | C G | `:1950` / `:2555` / `vecdotq.cuh:1074` | 0 (bit check) | |
| IQ2_XS (17) | **Spark's main expert type** (82 tensors) | **-** | `:2533` / `:2907` / `vecdotq.cuh:1146` | 1.0 | plan G2 (already 1.0 h there); grid table `iq2xs_grid` in `ggml-common.h` |
| IQ3_XXS (18) | Spark experts (41) | C G | `:2592` / `:3389` / `vecdotq.cuh:1235` | 0 (bit check) | grid at `ggml_quant.rs:588` |
| IQ4_XS (23) | Spark (3), Qwen3.8, FPGA burst format | C G X | `:2776` / `:4133` / `vecdotq.cuh:1420` | 0 (bit check) | the reference row-slice job type (`backend.rs:97-105`) |
| IQ4_NL (20) | none served | C G | `:2758` / `:4049` / `vecdotq.cuh:1396` | 0 | keep; Qwen3.8 origin |
| IQ3_S (21) | none served | C G | `:2624` / `:3513` / `vecdotq.cuh:1274` | 0 | grid at `ggml_quant.rs:848` |
| IQ2_XXS (16) | Kimi K3 (retired), 12 layers | - | `:2505` / `:2789` / `vecdotq.cuh:1111` | 0.75 | only if K3 returns; 66-byte block, see `kimi-k3/README.md:189` |
| IQ1_S (19) | Kimi K3 (retired) experts | - | `:2683` / `:3723` / `vecdotq.cuh:1316` | 1.0 | `iq1s_grid` plus delta table; only if K3 returns |
| IQ1_M (29) | Kimi K3 quality swap (never deployed) | - | `:2708` / `:3842` / `vecdotq.cuh:1349` | 1.0 | skip unless decided |
| IQ2_S (22) | none | - | `:2560` / `:3204` / `vecdotq.cuh:1187` | 0.75 | skip |
| **IQ3_KT (44)** | weight compiler, planned | - | `ggml-quants.c:2665` (calls the shared header); CPU dot `ggml-cpu/quants.c:1387` (generic only, no x86 or arm specialisation: `arch/x86/quants.c` has no kt symbol); CUDA `ggml-cuda/kt-trellis.cu`, `mmvq.cu:303, 346, 2192`, `mmq.cu:353, 628` | 1.5 | canonical spec is one C header `ggml/src/ggml-kt-trellis.h:1-10` (LCG `0xCBAC1FED`, 100-byte superblock, 4-byte `row_d`); fwe-core has zero deps so the Rust port is the procedural LCG; the 768 KiB codebook is a backend speed option |
| **IQ4_KT (45)** | weight compiler, planned | - | `ggml-quants.c:2673`; `quants.c:1488`; same CUDA files | (in the 1.5 above) | 128-byte superblock, signed `ls - 64` sub-scales (`WEIGHT_COMPILER.md:57, 163`) |
| Q8_K (15) | fwe and fork CPU activation type | C X | `ggml-quants.c:2840` | 0 | ggml CPU order, M1 stage |
| Q8_1 (9) | fork CUDA activation type | - | `ggml-cuda/quantize.cu` | in plan B5 (1.5) | CUDA order, M2 stage; `cuda_order.rs` |
| WidenedInt8 (`.k3lnk` record 3) | planned local tiers | - | k3s `tools/weight-link` (`ARCHITECTURE.md:75`) | 0.75 | `[f32 row_d][i8 sub_scales][i8 weights]`; decodes to the same bits as KT by construction |
| MXFP4 (39), NVFP4 (40), F8_E4M3 (43), TQ1_0, TQ2_0, Q4_0 family | fork has them (`ggml.h:221-262`, `vecdotq.cuh:310, 334`) | - | | 0 | nothing on the cluster uses them; do not port on speculation |
| CPTC trellis | FPGA only | fwe-own (`cptc.rs`, 577 lines) | none in the fork | 0 | KL-gated, not bit-parity (`ARCHITECTURE.md` "Exactness Contract") |

Totals: on the GLM path, 1.0 h (IQ2_XS, already in G2) plus 0.75 h for a Q3_K CUDA GEMV. For the
weight compiler, 1.5 h for both KT types plus 0.75 h for WidenedInt8. The Kimi K3 types (2.75 h)
are not scheduled unless K3 returns to production.

Fork backend coverage of the GLM-specific ops, for the hardware tracks in section 3: CUDA
`gated_delta_net.cu`, `ssm-conv.cu`, `lightning-indexer.cu`, `top-k.cu`, `dsv4-hc.cu`,
`topk-moe.cu`, `fusion.cu` all exist (`ls ggml/src/ggml-cuda`); SYCL has `gated_delta_net.cpp`
(646 lines) and `dsv4-hc.cpp` (338); OpenCL has `gated_delta_net.cl` (337) and `dsv4_hc.cl`
(101); HIP reuses the CUDA sources (section 3.3). No non-CUDA backend has a KT trellis kernel:
SYCL, OpenCL and Vulkan each only reject the type (`ggml-sycl.cpp:7643`, `ggml-opencl.cpp:1295`,
`ggml-vulkan.cpp:17905`).

### 1.3 How a decoder plugs in (the contract as it exists, written down)

There is no runtime decoder registry and there should not be one: the Rust directive wants closed
enums and exhaustive matches (AGENTS.md section 1, "Compile-time encapsulation"). A new type is one
PR that touches four owners, in this order, each gated:

1. `fwe-core`: a `QuantType` variant with `block_elements`, `block_bytes` (`ggml_quant.rs:31-66`),
   a `dequantize_block` arm and a `dot_row_k_columns` arm, plus any grid table as a `pub const`.
   Gate: dequant row and Q8_K dot bit-equal to the G1 op dump for that type (G2's gate).
2. `fwe-formats`: the `GgmlType` mapping in `gguf.rs` and the K3XS record kind in
   `expert_store.rs` (ES1, merged as `41e5f59`).
3. `fwe-backend-cpu`: `MoeExpertMatrix::Mixed` already carries `qtype` and raw bytes
   (`backend-cpu/src/lib.rs:36-50`); a SIMD arm is optional, the scalar path comes from core.
4. Each GPU backend: one `extern "C" __global__` GEMV per type (`kernels/qwen35_gemv.cu` pattern,
   `kernels/README.md`), listed in `supports_quant` (`backend-cuda/src/lib.rs:287-301`), gated by
   `fwe verify-cuda` against core, and from B5 onward against the fork's CUDA-order rows.

The fixture already cycles routed experts through every production type
(`crates/glm5-fixture/src/lib.rs:9-12`), so step 1 has its golds the day it lands.

Missing piece worth one PR (0.5 h): `WeightFormat` (`tensor.rs:26-36`) is IQ4_XS-only plus CPTC and
is what `DeviceCapabilities::supported_formats` advertises (`backend.rs:10-17`). The planner cannot
express "this device runs Q4_K and IQ2_XS natively". Either `WeightFormat` grows a `Ggml(QuantType)`
variant or capabilities list `QuantType`s; the owner is `fwe-core::tensor`.

---

## 2. Model-plugin contract

### 2.1 What exists today

| Layer | Qwen3.8 (`qwen35`) | Qwen4 (`qwen4exp`) | Generic already? |
|---|---|---|---|
| Spec (core) | `ModelConfig`, `AttentionSpec`, `LinearAttentionSpec`, `RopeSpec`, `MtpSpec` (`config.rs:29-298`) | `Qwen4Config`, `HyperConnectionSpec`, `QsaIndexerSpec`, `PleSpec`, `MoeSpec` (`qwen4.rs:32-409`) | No. Two unrelated config types; shared pieces are the math modules (`attention.rs`, `gdn.rs`, `rope.rs`, `ops.rs`, `ggml_quant.rs`) |
| Weight provider (runtime trait) | `Qwen35Weights`: `ProjectionOp` enum + 14 norm getters + 2 accel hooks (`runtime/src/model.rs:25-130`) | `Qwen4WeightProvider`: per-block named methods (`qwen4_model.rs:544-1000`) | No, and it should stay per model: the trait is the model's op list |
| Runner | `Qwen35Runner` (`model.rs:337-1485`) | `Qwen4Runner` (`qwen4_model.rs:1321-3460`) | No. Same method set, copy-pasted: `new_boxed`, `new_sequence`, `swap_sequence`, `reset`, `allocate_trunk_snapshot`, `restore_trunk_snapshot`, `rollback_mtp_to`, `trunk_position`, `forward_columns`, `forward_prefill_chunk`, `forward_mtp_draft_from_trunk_col`, `forward_mtp_draft_from_mtp_hidden`, `sync_mtp_kv_from_trunk_col` (`model.rs:353-1199`, `qwen4_model.rs:1344-3224`) |
| Layer cache | `HybridLayerCache` + `TrunkSnapshot` (`cache.rs:243-544`) | `Qwen4Cache` + `Qwen4TrunkSnapshot` (`qwen4_model.rs:51-406`) | No; same verbs (`reset`, `rollback_mtp_to`, `allocate_trunk_snapshot`, `restore_trunk`) |
| Conversation state | `SeqState<HybridLayerCache>` | `SeqState<Qwen4Cache>` | **Yes**: `SeqState<C>` with `SeqFamily` (`seq_state.rs:155-200`), SV02 merged as `e2244f8` |
| MTP | runner methods above; `MtpSpec` in config | runner methods above; `Qwen4MtpWeights` (`cli/src/qwen4_model.rs:643`) | No shared trait; n-gram drafter is generic (`speculate.rs:14`) |
| Engine switch (cli) | `ActiveEngine::Qwen35 { model, runner, snap }` | `ActiveEngine::Qwen4 { .. }` | No: two-variant enum (`cli/src/engine.rs:23-35`), `EngineSeq` twin (`:40-50`), `arch_label` and `load` ladders (`:152, 206-209`), `--call-trace` is qwen35-only (`:279`) |
| Slot engine (serve) | `ModelSlot` over `ActiveEngine` | same | **Yes**: `SlotEngine` trait (`serve/slot.rs:66-87`) is model-neutral; `FakeEngine` proves it (SV01, `777b3f8`) |
| Loader (cli) | `GgufCpuModel` + `Qwen35Weights` impl (`gguf_model.rs:1077-1985`) | `Qwen4GgufModel` + provider impl (`qwen4_model.rs:665-2267`) | No; both expose `cuda_vram_allocated_bytes`, profile toggles, FPGA stats by copy |
| Tokenizer | `BpeTokenizer::from_gguf` (`formats/src/tokenizer.rs:70`) | same | Pre-tokenizer is hard-coded to the Qwen2 regex (`tokenizer.rs:670`); GLM needs the `glm4` pre-type (plan G5) |
| Chat template | `render_qwen38_chat_prompt` (`chat.rs:293`) | the same function, used for both by `serve/routes.rs:235` | One hand-written ChatML renderer, no dialect abstraction; GLM gets its own in SV11 |
| Sampling, splitter, stops | `TokenSampler`, `StreamContentSplitter` | same | **Yes** (`sampling.rs`, `chat.rs:592`) |
| Digests | `--logits-fnv` planned in G7; fork basis documented in spec README | | Not present in either runner today (grep for `fnv`/`digest` in runtime is empty); G6 names "stage digests" |

The GLM plan already decided the shape of the third model: `Glm5Spec` in core (G3a),
`Glm5Runner` in runtime written against `SeqState` (G6), `crates/cli/src/glm5_model.rs` loader and
`ActiveEngine::Glm5` (G7), GLM dialect in `serve/chat/glm.rs` (SV11), and
`ActiveEngine::Glm5 implements SlotEngine` (SV17). Plan section 11 says a third runner makes the
`ActiveEngine` ladder a smell and the extraction is "one cleanup PR of about an hour, not a
blocker".

### 2.2 Proposed trait set

All traits are thin over method names that already exist in both runners, so adopting them is a
rename, not a rewrite, and the exactness tests (Qwen4 256-token md5, fixture golds) stay as they
are. Names are proposals.

| Trait | Crate | Methods (from the two runners) | Implemented by |
|---|---|---|---|
| `ModelSpec` | `fwe-core` | `num_layers`, `layer_kinds`, `hidden`, `vocab`, `mtp_layers`, `eos_ids`, `arch_name() -> &'static str` | `ModelConfig`, `Qwen4Config`, `Glm5Spec` |
| `LayerCache` | `fwe-runtime` | `reset`, `rollback_mtp_to(n)`, `mtp_seq_len`, `allocate_trunk_snapshot() -> Box<Self::Snapshot>`, `capture_trunk_snapshot(&mut Snapshot)`, `restore_trunk(&Snapshot)`, `allocated_bytes` | `HybridLayerCache`, `Qwen4Cache`, GLM's cache (KDA `S` + conv window, latent rows, open-pool rows, tail count: G6) |
| `ModelRunner` | `fwe-runtime` | `type Cache: LayerCache; type Weights: ?Sized;` `new_sequence`, `swap_sequence`, `reset`, `trunk_position`, `trunk_hidden_col`, `forward_columns`, `forward_prefill_chunk`, `project_logits` | `Qwen35Runner`, `Qwen4Runner`, `Glm5Runner` |
| `DraftHead` | `fwe-runtime` | `forward_mtp_draft_from_trunk_col`, `forward_mtp_draft_from_mtp_hidden`, `sync_mtp_kv_from_trunk_col`, `rollback_mtp_to` | the three runners (GLM: G9, fork-only semantics) |
| `StageDigest` | `fwe-runtime` | `fn stage_digests(&self) -> &[(StageId, u64)]` filled when enabled; FNV-1a 64 with the fork's basis `1469598103934665603` (spec README) | runners; consumed by `fwe generate --stage-digests` (G7) |
| `WeightProvider` | per model, as today | unchanged (`Qwen35Weights`, `Qwen4WeightProvider`, GLM's) | loaders |
| `ChatDialect` | `fwe-cli` (`serve/chat/`) | `render(&ChatCompletionRequest) -> RenderedChatPrompt`, `stop_token_ids(&BpeTokenizer)`, `splitter() -> StreamContentSplitter`, `tool_call_grammar()` | `ChatMl` (Qwen3.8 and Qwen4 today), `Glm5` (SV11) |
| `PreTokenizer` | `fwe-formats` | `split(&str, &mut Vec<Range>)`; chosen from GGUF `tokenizer.ggml.pre` | `Qwen2Split` (today's `tokenizer.rs:670`), `Glm4Split` (G5) |
| `ModelLoader` | `fwe-cli` | `fn detect(gguf) -> Option<&'static str>` from `general.architecture` (`gguf.rs:545`), `fn load(args) -> (BpeTokenizer, Box<dyn EngineHandle>)` | `qwen35`, `qwen4exp`, `glm5-next` |

`ActiveEngine` then becomes one generic `Engine<R: ModelRunner, W>` behind a `Box<dyn EngineHandle>`
object used by `ModelSlot`; the `EngineSeq` enum collapses into `Box<dyn Any>`-free parked state by
keeping `SeqState<R::Cache>` inside the generic (the `SeqFamily` check at `model.rs:416` already
rejects a foreign sequence at runtime).

Not generic, on purpose: the weight-provider trait and the per-layer forward. The per-model op list
is the model. Forcing GLM's mHC, KDA and k-pool indexer through a Qwen-shaped provider is the
"bend the Qwen4 `HyperConnectionSpec`" mistake G3a forbids.

### 2.3 PR list to extract it

| Id | Title | Depends on | Gate | h |
|---|---|---|---|---|
| E1 | `LayerCache` trait in `fwe-runtime`; `HybridLayerCache` and `Qwen4Cache` implement it; `SeqState<C: LayerCache>` | SV02 (merged) | `cargo test -p fwe-runtime --lib`; Qwen4 and Qwen3.8 256-token md5 unchanged; snapshot and rollback tests unchanged | 0.75 |
| E2 | `ModelRunner` + `DraftHead` traits; both runners implement them by renaming; `ActiveEngine` enum replaced by `Engine<R>` behind `EngineHandle`; `EngineSeq` removed | E1 | serve loopback tests (SV01) unchanged; `fwe generate` ids identical on both models (s4, ten minutes); `--call-trace` keeps working for qwen35 through a capability method, not a match arm | 1.0 |
| E3 | `ModelLoader` registry keyed by `general.architecture`; `engine.rs:152` ladder removed | E2 | unknown architecture gives one error naming the three known ones; existing auto-detection tests pass | 0.5 |
| E4 | `PreTokenizer` trait selected by `tokenizer.ggml.pre`; `Qwen2Split` is the existing code | none | existing `qwen_pretokenizer_*` tests pass unchanged (`tokenizer.rs:1037`) | 0.5 |
| E5 | `ChatDialect` trait; `ChatMl` wraps `render_qwen38_chat_prompt`; `routes.rs:235` dispatches by dialect | none | `chat.rs:906` and `serve/tests.rs:109` unchanged | 0.5 |
| E6 | `StageDigest` trait with the fork FNV basis; `fwe generate --stage-digests` prints per-stage lines for both existing models | E2 | digest of a fixed prompt stable across runs and thread counts on CPU | 0.5 |
| | **Total** | | | **3.75** (plus about two fix PRs, 1.5 h, by the section 1.2 rule) |

Where to slot them against the GLM plan: E1, E2 and E6 before G6 (G6 then writes `Glm5Runner`
against the trait once, instead of writing it as a third copy and extracting later); E4 beside G5
(G5 adds `Glm4Split` as the second implementation); E5 before SV11 (SV11 adds `Glm5` as the second
dialect); E3 with G7. That moves about 2.25 h of CI-only work ahead of the first GLM runner PR and
removes the later "cleanup PR of about an hour" from section 11. Net cost against the plan: about
+1.5 h, and the fourth model (whatever it is) costs loader + weights + runner only.

Rules carried from plan section 11: no default trait method may stand in for a mandatory check
(AGENTS.md "Ownership and Transitions"), so `LayerCache::restore_trunk` is required, not defaulted;
no dual paths, so the enum goes in the same PR the trait lands.

---

## 3. Hardware-plugin contract

### 3.1 What the three backends share today

| Shared in `fwe-core::backend` (`backend.rs`) | Lines | Used by |
|---|---|---|
| `DeviceCapabilities { device, name, memory_bytes, sustained_bandwidth_gbps, on_chip_sram_bytes, supported_formats }` | 10-95 | planner (`runtime/src/planner.rs:21-76`), all three backends |
| `RowSliceJob` (IQ4_XS blocks x Q8_K activations, `eval_reference`) | 97-162 | CPU and FPGA `RowSliceBackend` impls; CUDA does **not** implement it |
| `trait RowSliceBackend { type Pending; capabilities; submit_row_slice; finish_row_slice }` | 164-182 | `CpuBackend` (`backend-cpu/src/lib.rs:614`), `FpgaBackend` (`backend-fpga/src/lib.rs:959`) |
| `BackendError` incl. `DeviceCodeCompile { unit, target, status, log }` and `UnsupportedComputeArch` | 185-250 | already compiler-neutral wording (B2, `92785f0`) |
| `DeviceKind { Cpu, Cuda, Fpga }`, `WeightFormat` | `tensor.rs:18-36` | |

Everything else is an inherent API per backend, called directly by the CLI loaders:
`CpuBackend` (about 20 methods, `backend-cpu/src/lib.rs:66-614`), `CudaBackend` (about 40
methods incl. model-named fused ops `execute_qwen4_shared_expert_fused`,
`execute_qwen4_hc_mix_fused`, `backend-cuda/src/lib.rs:1651, 1864`), `FpgaBackend`
(`backend-fpga/src/lib.rs:412-959`). The loaders hold backend handles inside weight structs
(`cli/src/gguf_model.rs:975-995`: `cuda_gdn: Option<CudaGdnLayerHandle>`). `fwe-runtime` depends
on no backend (ARCHITECTURE.md firewall 3; `runtime/Cargo.toml` lists only `fwe-core`). So the
hardware choice is a compile-time call in the CLI, not a trait; the only trait, `RowSliceBackend`,
covers one type and one op.

### 3.2 The reusable CUDA skeleton

The CUDA crate is already split the way a second GPU crate needs:

| Piece | File | What generalises |
|---|---|---|
| Symbol table loaded with `dlopen` | `backend-cuda/src/sys.rs:44-240` (`CudaDriverApi`, `NvrtcApi`; `cuMemHostAlloc`, `cuModuleLoadData`, `cuModuleGetFunction`, `cuLaunchKernel` at 219-231) | same shape for `libamdhip64.so` + `libhiprtc.so`, and for `libze_loader.so` |
| Compiler front | `nvrtc.rs`: `ComputeArch` (16-60), `NvrtcOptions { arch, fast_math }` (73-104), `KernelUnit { name, source }` (108-135), `CompiledPtx` (142-158), `clamp_arch` (163), `supported_archs` (184), `compile_to_ptx` (192) | `DeviceCodeCompiler` trait below |
| RAII | `raii.rs`: `CudaContext::retain` (41), `CudaStream` (181), `CudaBuffer` (231), `CudaPinnedBuffer::alloc_f32` (453-470), `CudaModule::compile_and_load` + `get_function` + `launch_2d` (548-600) | `Allocator`, `Stream`, `Module` traits |
| Kernel bundle | `KERNEL_UNITS: [KernelUnit; 2]` (`nvrtc.rs:139`), `kernels/qwen35_gemv.cu`, `kernels/qwen35_state.cu`, `extern "C" __global__` only (`kernels/README.md`) | `KernelBundle` |
| Kernel handles | `GemvKernels` (`lib.rs:233-250`), `StateKernels::load` (`state.rs:27-57`) | resolved by name at init; same for every backend |
| Verification | `fwe verify-cuda` (tolerance today, `main.rs:1612`; bit-exact from B6), `fwe verify-nvrtc` (B2) | `fwe verify-<backend>` and `fwe verify-<compiler>` per crate |

### 3.3 What a HIP or Level Zero backend must implement

Proposed traits in `fwe-core::backend` (zero deps, no unsafe; the unsafe lives in each backend
crate, as today):

```text
trait DeviceTarget      { fn id(&self) -> &str /* "compute_121", "gfx1151", "arl" */;
                          fn lane_width(&self) -> u32 /* 32, 32 (RDNA wave32), 16 or 32 (Xe) */;
                          fn shared_bytes(&self) -> usize; fn unified_memory(&self) -> bool; }
trait KernelBundle      { fn units(&self) -> &[KernelUnit]; fn entry_points(&self) -> &[&CStr];
                          fn prelude(&self, target: &dyn DeviceTarget) -> &str; }
trait DeviceCodeCompiler{ fn targets(&self) -> Result<Vec<String>>;
                          fn compile(&self, unit: &KernelUnit, target: &str, opts: &CompileOptions)
                              -> Result<CompiledModule, BackendError /* DeviceCodeCompile */>; }
trait DeviceAllocator   { fn alloc_device(&mut self, bytes) -> Result<DevPtr>;
                          fn alloc_host(&mut self, bytes, HostKind::{Pinned, Coherent, Mapped}) -> Result<HostBuf>;
                          fn register_host(&mut self, &[u8]) -> Result<DevPtr> /* the expert bank */;
                          fn free(..); }
trait Launch            { fn load(&mut self, CompiledModule) -> Result<ModuleHandle>;
                          fn function(&self, ModuleHandle, &CStr) -> Result<FnHandle>;
                          unsafe fn launch(&self, FnHandle, grid: [u32;3], block: [u32;3], args: &[*mut c_void], stream) -> Result<()>;
                          fn synchronize(&self, stream) -> Result<()>; }
trait DigestHook        { fn readback_digest(&self, DevPtr, bytes) -> Result<u64> /* FNV-1a 64, fork basis */; }
```

`CudaBackend` adopts them first (H1 below) so the contract is proven on the Spark and GH200 before
a second vendor exists.

Per-vendor facts that decide the implementation:

**AMD HIP (EVO-X5 Pro, gfx1151).**

- The fork's own HIP backend is the CUDA sources compiled as HIP through a 384-line macro shim
  (`ggml/src/ggml-cuda/vendors/hip.h`; `ggml-hip/CMakeLists.txt:60-66` globs `../ggml-cuda/*.cu`).
  That is strong evidence fwe's `.cu` kernels can be one source per op with a vendor prelude, which
  is what `KernelBundle::prelude` is for. Differences the shim papers over: 64-bit thread masks
  (`hip.h:14`), host-memory flag names (`hip.h:83-96`: `hipHostMallocMapped`, `hipHostRegister`,
  `hipMallocManaged`), and arch-conditional code (`common.cuh:339-345` for CDNA MFMA and RDNA4).
  Minimum HIP 6.3 in the fork (`ggml-hip/CMakeLists.txt:52-54`).
- Runtime compiler: hipRTC is a separate `libhiprtc.so` since ROCm 7.0, the API sequence is
  `hiprtcCreateProgram`, `hiprtcCompileProgram`, `hiprtcGetCodeSize`/`hiprtcGetCode`, then
  `hipModuleLoadData` and `hipModuleGetFunction`; `--gpu-architecture` (alias `--offload-arch`)
  is "compulsory if compilation is done on a system without AMD GPUs supported by HIP runtime";
  Comgr caches unless `AMD_COMGR_CACHE=0`
  (<https://rocm.docs.amd.com/projects/HIP/en/latest/how-to/hip_rtc.html>, HIP 7.17.0 docs). So
  `fwe verify-hip-rtc` can run in CI with no GPU, like `verify-nvrtc` (B2).
- OS and kernel: AMD's RDNA3.5 APU page (ROCm 10.2.0 docs) lists **Ubuntu 26.04 Generic** as
  stable for ROCm 7.2.1 through 10.1.0, and marks **ROCm 7.1.x and 6.4.x as unsupported** for
  these APUs; gfx1151 has "additional kernel version requirements" (Ubuntu 24.04 HWE
  6.17.0-19 or OEM 6.14.0-1018, or 6.18.4 elsewhere)
  (<https://rocm.docs.amd.com/en/latest/how-to/system-optimization/strixhalo.html>). The box
  runs Ubuntu 26.04.1 on kernel 7.0 (memory `project_evo_x5_pro.md`), which satisfies that. A
  community guide says Ubuntu 26.04 Universe ships ROCm 7.1.0 (**unverified**,
  <https://mortenoh.github.io/msai-setup/ai/gpu/rocm-installation/>); if true, the distro package
  is exactly the version AMD marks unsupported, so install from AMD's repository.
- Memory model: AMD says memory on these APUs is "mapped rather than physically partitioned";
  GTT defaults to about half of system RAM; AMD advises keeping the BIOS VRAM reservation small
  ("for example, 0.5 GB") and raising the TTM limit (`/sys/module/ttm/parameters/pages_limit`)
  instead (same AMD page). The box shipped with 128 GB fixed as GPU memory and the OS seeing 61 GB
  (memory `project_evo_x5_pro.md`). This is a decision: small carve-out plus GTT (one address space
  for the expert bank, `register_host` works) versus large carve-out (plain `hipMalloc`,
  GTT-limited host side). llama.cpp issues on this exact platform report the UMA detection
  limiting GPU memory to `MemAvailable` (<https://github.com/ggml-org/llama.cpp/issues/18159>) and
  host-buffer selection failing on integrated GPUs (patch for issue #25992 in
  <https://github.com/kyuz0/amd-strix-halo-toolboxes>); both are the `HostKind::Coherent` versus
  `Mapped` question the allocator trait must answer explicitly, not by heuristics.
- Exactness: the fork's NVIDIA round-to-nearest intrinsics are compiled out under HIP
  (`ggml-cuda/kt-trellis.cu:18-22`, `KT_CUDA_RN_INTRINSICS` is 0 when `GGML_USE_HIP`), and the
  GPU table-based reciprocal and exp of plan correction 1 are NVIDIA MUFU behaviour. So the
  "CUDA order" golds of B5 and B6 are **not** what an AMD build produces by default. Two options:
  (a) AMD gets its own order and own golds (the fork's HIP build on the same box, same rule as M2
  on the Spark), or (b) fwe emulates MUFU on AMD the way k3s's SYCL `k3x` does on Intel (next
  bullet). Option (a) is the plan's existing rule applied to a third box; (b) buys one
  cross-vendor bit identity at kernel cost. Decision for Haley.

**Intel Level Zero / SYCL (nuc1, nuc2, Arrow Lake-H iGPU).**

- The cluster already has a bit-exact Intel GPU expert server: `k3x` / `g53x`, SYCL, compiled with
  `icpx -fsycl ... -Xclang -fexperimental-strict-floating-point`, pinned to oneAPI 2026.1.1,
  Level Zero loader 1.28.2, compute-runtime 26.18.38308.1, IGC 2.34.4, and the Dockerfile states
  "IGC JIT-compiles the kernels at startup, so the IGC version is part of the bit-exactness claim"
  (k3s `docker/k3x-serve.Dockerfile:3-6, 16, 46, 54-55`; `tools/glm53/NUC-DEPLOY.md:6-8`). Its
  spec forbids `reduce_over_group`, `native::exp` and correctly rounded division, and reproduces
  the Spark's CUDA order through MUFU emulation tables (`tools/glm53/SPEC-glm.md:33, 134, 150`;
  `tools/bitexact/sycl/k3x_mufu.h`). This is the reference and the port source for an fwe Intel
  backend; it is the one place where cross-vendor identity to the CUDA order has been proven
  (memory `project_inference_platform_core.md`: "bit-exact (105k remote rows, md5 identical)").
- Level Zero has no source-level JIT: `zeModuleCreate` takes SPIR-V IL or a native binary
  (LLVM offload plugin sets `ZE_MODULE_FORMAT_IL_SPIRV`,
  <https://llvm.googlesource.com/llvm-project/+/0af78ee63db4e4e0feff8bd124daafdd644a9c4f/offload/plugins-nextgen/level_zero/src/L0Program.cpp>).
  So `DeviceCodeCompiler` for Intel is either (a) build-time: OpenCL C to SPIR-V with `clang`
  or `ocloc -spv_only`, SPIR-V embedded in the crate, IGC finishes it at `zeModuleCreate`
  (the fork's own SYCL build already uses `ocloc` for AOT, `ggml-sycl/fused-gemm.cpp:131`); or
  (b) runtime through the OpenCL runtime's `clCreateProgramWithSource` and `clBuildProgram`, as the
  fork's OpenCL backend does with a program cache (`ggml-opencl/cl-program-cache.cpp:385`), then
  Level Zero for memory and launch via interop. (a) keeps one compiler path and makes the IGC
  version the only JIT variable, matching the k3x claim. Recommend (a).
- Kernel driver: Arrow Lake-H graphics (Xe-LPG+) are served by `i915`; Canonical backported
  "i915: support ARL-H gpu" to the Noble (6.8) kernel in mid 2025
  (<https://lists.snapcraft.io/archives/kernel-team/2025-August/161829.html>), and `g53x` already
  runs on nuc2's `/dev/dri` under that kernel (memory `project_inference_platform_core.md`,
  NUC-DEPLOY.md:66). Intel's own i915 table reportedly lists device 7D51 as "Ubuntu 24.04+ (6.9)"
  (**unverified**; the page did not render for me,
  <https://dgpu-docs.intel.com/overview/supported-hardware/i915-driver-gpus.html>). Newest
  compute-runtime is 26.44.40734.8 (26 Nov), listing Arrow Lake as Production with Level Zero
  loader v1.34.0 (<https://github.com/intel/compute-runtime/releases>); the k3x pin (26.18) is
  older, so the first fwe Intel PR must re-pin and re-prove the golds.
- Allocation: the fork's SYCL backend uses `sycl::malloc_host` and `malloc_device`
  (`ggml-sycl.cpp:1940, 1351`); on an iGPU the Level Zero equivalents are `zeMemAllocHost`
  (coherent) and `zeMemAllocShared`; the Intel `HostKind::Coherent` is the natural home for a
  resident K3XS bank read by the GPU, which is what `g53x` does with `mlockall`
  (`glm-nuc2.yaml:49-58`: `K3X_MAX_GB 44`, `G53X_MLOCKALL 1`).
- `lane_width` is 16 or 32 on Xe and the k3x spec says a 16-lane subgroup does not reproduce the
  CUDA 32-lane reduction (`SPEC-glm.md:134`), so the reduction order must be written out in the
  kernel, not left to the sub-group width. The trait exposes the width so the kernel source can
  assert it.

**NVIDIA (Spark sm_121, GH200 sm_90, gpu node sm_89).** Already covered by the plan's B2 to B13.
The gpu node's RTX 4060 Ti is a 8 GB, PCIe x8 (about 13 GB/s) card on a busy production node
(memory `project_gpu_node_4060ti.md`); it is a CI-style verify target for `verify-cuda-order` on
Ada, not a serving box. Note that memory says 8 GB, the task brief says 16 GB; the memory file is
the measured one.

### 3.4 PR list for the hardware tracks

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| H1 | `fwe-core` device traits (`DeviceTarget`, `KernelBundle`, `DeviceCodeCompiler`, `DeviceAllocator`, `Launch`, `DigestHook`); `CudaBackend` implements them; `QuantType`-based capabilities (section 1.3) | fwe `nvrtc.rs`, `raii.rs`, `sys.rs` | all five gates; `verify-cuda`, `verify-cuda-state`, Qwen4 md5 unchanged on s4 | 1.5 | s4 |
| H2 | Kernel bundle split: shared op sources + per-vendor prelude (`lane_width`, shuffle, mask type); `.cu` stays `extern "C" __global__` only | fork `vendors/hip.h:1-100`, `common.cuh:471-503` | `verify-nvrtc` still compiles every unit for 86, 90, 121 | 1.0 | CI |
| H3 | New crate `fwe-backend-hip`: `dlopen` of `libamdhip64.so` and `libhiprtc.so`, RAII context, stream, buffers, module; `fwe verify-hip-rtc` (no GPU) | HIP RTC docs above; fwe `sys.rs`, `raii.rs` | every unit compiles for `gfx1151` in CI with ROCm 7.2.1+ and no device | 2.5 | CI, then EVO-X5 one window |
| H4 | HIP GEMV for every GLM type equal to `fwe-core` rows bit for bit; `fwe verify-hip` | fwe `qwen35_gemv.cu` via H2 | zero differing bits, K 1 to 8, all types in section 1.2 with status G | 1.5 | EVO-X5 |
| H5 | HIP allocator: `HostKind::Coherent` and `Mapped`, `register_host` for the expert bank; BIOS carve-out and TTM limit written down as a runbook | fork `ggml-cuda.cu:1798-1802` (host register flags), AMD APU page | bank registered at two sizes, same digests; GTT and carve-out numbers recorded | 1.0 | EVO-X5 |
| H6 | AMD exactness decision implemented: either HIP-order golds from the fork's HIP build on the box, or MUFU emulation | fork HIP build; k3s `k3x_mufu.h` | 256 tokens identical to the chosen reference | 1.5 (a) or 3.0 (b) | EVO-X5, one to two windows |
| H7 | New crate `fwe-backend-levelzero`: `dlopen` of `libze_loader.so`, context, queue, SPIR-V module load; build-time OpenCL C to SPIR-V; `fwe verify-l0-spirv` (no GPU) | k3s `k3x-serve.Dockerfile`, L0 plugin code above | SPIR-V for every unit validated with `spirv-val` in CI | 2.5 | CI, then nuc2 |
| H8 | Level Zero GEMV in the k3x reduction order, MUFU emulation reused; `fwe verify-l0` | k3s `tools/bitexact/sycl/k3x.cpp`, `k3x_mufu.h`, `SPEC-glm.md` | rows equal `fwe-core` and the Spark's CUDA-order golds (B5), zero bits | 2.0 | nuc2 (no users) |
| H9 | Level Zero coherent bank (`zeMemAllocHost`) serving K3XS records; remote-expert wire later | `glm-nuc2.yaml`, k3s `f53q` | same bytes at two bank sizes; 44 GB resident with `mlock` | 1.0 | nuc2 |
| | **Total** | | | **14.5 to 16.0** (plus about five fix PRs, about 4 h) | EVO-X5 three to four windows (no users yet, so no waiting), nuc2 two |

Order: H1 and H2 first (they also make B6 to B10 land on the trait instead of on inherent methods),
then H3 to H6 on the EVO-X5 as soon as ROCm is on it, H7 to H9 after, since the NUCs already have a
working exact server and the EVO-X5 has nothing.

---

## 4. Findings that change the picture

1. **The fork's "CUDA order" is NVIDIA-specific; the one proven cross-vendor identity is k3x on
   Intel, done with MUFU emulation.** Under HIP the fork compiles the round-to-nearest intrinsics out
   (`kt-trellis.cu:18-22`). Before any AMD kernel is written Haley has to pick: AMD gets its own golds
   (plan rule, cheap) or emulates NVIDIA MUFU (one order everywhere, dearer). Section 3.3, H6.
2. **Ubuntu 26.04's packaged ROCm may be the version AMD marks unsupported for this APU.** AMD's
   table marks 7.1.x unsupported for RDNA3.5 APUs; the distro package is reported as 7.1.0
   (unverified). Install from AMD's repository, 7.2.1 or newer. The BIOS 128 GB carve-out is the
   opposite of AMD's advice (0.5 GB plus a raised TTM limit).
3. **Level Zero has no source JIT.** An Intel backend compiles OpenCL C to SPIR-V at build time and
   lets IGC finish it, which makes the IGC version part of the exactness claim exactly as k3x
   already states; the first Intel PR must re-pin from compute-runtime 26.18 to 26.44.
4. **Decoder gap on the GLM path is small:** IQ2_XS (G2, 1.0 h) and a Q3_K CUDA GEMV (0.75 h). The
   KT trellis pair is 1.5 h once the weight compiler ships a model. The Kimi K3 types are not worth
   porting unless K3 returns.
5. **The model-plugin extraction is 3.75 h and pays for itself if E1, E2 and E6 land before G6**, so
   `Glm5Runner` is written once against the trait. `SlotEngine` and `SeqState` are already generic;
   the copy-paste is in the runner method set, the two caches, the two loaders and the
   `ActiveEngine` ladders.

## 5. Unverified items

- Ubuntu 26.04 Universe ROCm version (community page only).
- Intel's i915 table entry for device 7D51 ("Ubuntu 24.04+ (6.9)"): page did not render; the
  practical fact that `g53x` runs on nuc2's 6.8 kernel is from memory notes, not re-run here.
- Whether hipRTC on gfx1151 accepts fwe's `.cu` units unchanged beyond the prelude: not tried.
- EVO-X5 GTT and TTM limits after a BIOS change: not measured; nothing was run on the box.
- The 4060 Ti's memory size: memory file says 8 GB, the brief says 16 GB.
