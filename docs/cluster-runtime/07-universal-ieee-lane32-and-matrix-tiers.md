# 07. Universal `IeeeLane32` Standard, Integer Matrix-Core Prefill, and Compute Quality/Speed Tiers

Written Saturday 2026-12-26 (US Pacific) to record the cluster-wide arithmetic standardization
decision superseding the three-way per-vendor `ReferenceOrder` split in `06-cluster-runtime-plan.md`
§4.1. All hardware references use architectural descriptions only (no hostnames, addresses, paths,
or topology).

Pins: `fwe-engine` `origin/main` `5329e4f`; `llama.cpp` fork `028082ef8`.

---

## 1. Decision: `IeeeLane32` Is the Single Universal Standard Across All Backends

Previously (`06-cluster-runtime-plan.md` §4.1, `fwe-engine/ARCHITECTURE.md` "Exactness Contract"),
`fwe-engine` split production backends across three incompatible floating-point reduction orders:

1. `GgmlCpuNeon` (`ggml-cpu-neon@028082ef8`) on `aarch64` CPU (`-std=gnu11` implicit FMA
   contraction and 4-lane NEON `vaddvq_f32` reductions).
2. `CudaMmvq` (`cuda-mmvq-*-fastmath@028082ef8`) on NVIDIA CUDA (`-use_fast_math`, FTZ subnormal
   flushing, and hardware `MUFU.RCP` / `MUFU.EX2` lookup tables).
3. `IeeeLane32` (`ieee-lane32@v1`) on AMD HIP and Intel Level Zero (IEEE-754 binary32
   round-to-nearest-even, subnormals preserved, implicit contraction disabled, explicit `fma`,
   division-free Chebyshev-Newton reciprocal and Cody-Waite degree-7 Horner `exp`, and a 32-lane
   xor butterfly reduction).

**New standard (decided 2026-12-26):** **`IeeeLane32` (`ieee-lane32@v1`) is the single universal
serving standard across CUDA, HIP, Level Zero, and CPU (`x86_64` and `aarch64`), paired with
architecture-specific instruction implementations underneath.**

`GgmlCpuNeon` and `CudaMmvq` remain available solely as offline fork-parity harness orders when
cross-checking model graph ports against `llama.cpp` dumps; production serving, checkpoints,
canaries, and cross-node routing converge on `IeeeLane32` (decode and scalar state) plus its exact
integer matrix-core prefill companion `IeeeInt8Tile` (§2).

### 1.1 Why Universal `IeeeLane32` Preserves Full Native Decode Speed

Every backend accelerates the hot inner loop with its own native integer SIMD / SIMT dot-product
instructions while keeping the surrounding `f32` scale folding and special functions bit-identical:

| Target family | Native quantized byte-dot instruction | Compile / rounding discipline | Lane reduction |
|---|---|---|---|
| NVIDIA CUDA (`sm_86`, `sm_89`, `sm_90`, `sm_121`) | `__dp4a` (`dp4a.s32.s32`, 4-byte `s8 × s8 → s32` per lane) | NVRTC `--fmad=false --ftz=false`, explicit `__fadd_rn`, `__fmul_rn`, `__fmaf_rn` (`prelude_cuda.cuh`) | 32-lane `__shfl_xor_sync` butterfly (`16, 8, 4, 2, 1`) |
| AMD HIP wave32 (`gfx1100`..`gfx1201`, including 40-CU RDNA 3.5 `gfx1151`) | `__builtin_amdgcn_sudot4` (`v_dot4_i32_iu8`, 4-byte `s8 × s8 → s32` per lane) | hipRTC `-ffp-contract=off -fno-gpu-flush-denormals-to-zero -mno-cumode`, explicit `__builtin_fmaf` (`prelude_hip.cuh`) | 32-lane `__shfl_xor_sync` butterfly (`16, 8, 4, 2, 1`) |
| Intel Level Zero / SPIR-V (Xe-LPG+ and Xe2) | `dp4a` (`sub_group_dp4a` / ` __builtin_IB_dp4a_ss`, 4-byte `s8 × s8 → s32` per lane) | OpenCL C 3.0 -> SPIR-V with `#pragma OPENCL FP_CONTRACT OFF`, no `-cl-fast-relaxed-math`, IEEE denormals preserved, explicit `fma()` | 32-lane xor butterfly (native `sub_group_size(32)` or two 16-lane sub-group halves bridged in 128 B workgroup local memory) |
| Host CPU (`x86_64` AVX2 / AVX-VNNI, `aarch64` NEON / SDOT) | `vpdpbusd` (`x86_64` AVX-VNNI) / `vdotq_s32` (`aarch64` `dotprod`) | Rust IEEE binary32 (`+`/`*` never contract implicitly; fused sites use `f32::mul_add`) | Explicit 32-lane virtual lane vector reduced through the identical 5-stage xor butterfly |

Why this costs ~0 % decode throughput on memory-bound LLM decode:

1. **Integer byte-dots dominate inner-loop arithmetic** (85 %+ of arithmetic ops in `Q2_K`..`Q8_0`
   and `IQ*` decode), and 32-bit two's-complement integer addition is associative and exact across
   all four instruction sets.
2. **Decode is DRAM-bandwidth-bound** (streaming gigabytes of weights per token at low arithmetic
   intensity). The extra ~8–12 FMA instructions of `fwe_ieee_rcp_f32` (once per 32-element `Q8_1`
   activation block) and `fwe_ieee_exp_f32` (softmax, sigmoid, SiLU, KDA decay) hide behind DRAM
   read latency.
3. **Training-fidelity equivalence:** Models trained in `BF16` / `FP8` with `FP32` master weights
   and quantized to 2–8 bits per weight experience quantization step noise millions of times larger
   than the 1–2 ULP difference between strict IEEE-754 `f32` (`IeeeLane32`) and NVIDIA `-use_fast_math`
   (`FTZ` + 23-bit `MUFU`). Strict IEEE binary32 is closer to the true real-valued dot product, not
   farther.

### 1.2 Cluster Capabilities Unlocked by One Universal Order

1. **One shared GPU kernel corpus (`fwe-backend-gpu-kernels`):** `kernels/glm_mmvq.cu` and the
   upcoming state, attention, router, and MoE kernels compile unchanged on both `NVRTC` and `hipRTC`
   without maintaining a parallel `-use_fast_math` CUDA kernel tree or `cuda_order.rs` MUFU table
   emulator.
2. **Cross-vendor prefix/KV cache sharing and zero-drift mid-stream migration:** `SeqCheckpoint`
   snapshots, RAM/disk prompt caches, and `llm-router` mid-stream failover carry the same
   `ieee-lane32@v1` order tag across NVIDIA, AMD, Intel, and CPU backends.
3. **Exact heterogeneous layer-range pipelining:** Combining unified-memory nodes from different GPU
   vendors (for example, a 128 GiB unified-memory Blackwell node + a 160 GiB GTT RDNA 3.5 APU =
   288 GiB combined GPU-addressable memory) yields an **exact** multi-stage layer-range pipeline
   capable of holding full 4-bit weights (`~188 GB`) or multi-slot long-context 2-bit weights
   (`~109 GB` + large KV caches) in memory with zero NVMe paging and zero cross-vendor drift.
4. **One regression and canary gold set per `(model_sha256, order_id)`:** Eliminates per-architecture
   `MUFU` table capture across NVIDIA GPU generations.

---

## 2. Prefill Matrix Cores Across Vendors & the `IeeeInt8Tile` Exact Prefill Order

Prefill processes batches of prompt tokens (`M` weight rows × `N` prompt columns × `K` inner
dimension) and becomes compute-bound unless dispatched to hardware matrix engines. Hardware matrix
engines divide sharply into **integer matrix cores** and **floating-point matrix cores**.

### 2.1 Architectural Comparison of the Three GPU Matrix Engines

| Property | NVIDIA Tensor Cores (`sm_86`..`sm_121`) | AMD RDNA 3.5 WMMA (`gfx1151`, wave32) | Intel Xe-LPG+ / Xe2 XMX (`DPAS`) |
|---|---|---|---|
| Native execution width | 32-lane warp | 32-lane wave32 | 8- or 16-lane sub-group (systolic depth 8) |
| **Integer `INT8 × INT8 → INT32` instruction** | `mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32` (`ggml-cuda/mma.cuh:1092-1099`) | `__builtin_amdgcn_wmma_i32_16x16x16_iu8_w32` (`ggml-cuda/mma.cuh:1482-1483`) | Systolic `DPAS` (`s8 × s8 → s32`, `cl_intel_subgroup_matrix_multiply_accumulate`, `k = 32` across 8 stages × 4 bytes) |
| **Integer tile `(M × N × K)`** | `16 rows × 8 tokens × 32 bytes` (1 full `Q8_1` block per instruction) | `16 rows × 16 tokens × 16 bytes` (2 instructions cover 1 full 32-byte `Q8_1` block) | `8 rows × {8,16} tokens × 32 bytes` (1 full `Q8_1` block per instruction) |
| **Integer sub-block exactness** | **Exact two's-complement `int32` sum** | **Exact two's-complement `int32` sum** | **Exact two's-complement `int32` sum** |
| **Float `FP16` / `BF16 → FP32` instruction** | `mma.sync.aligned.m16n8k16.row.col.f32.{f16,bf16}.{f16,bf16}.f32` | `__builtin_amdgcn_wmma_f32_16x16x16_{f16,bf16}_w32` | Systolic `DPAS` (`f16/bf16 → f32`, `k = 16`) |
| **Low-bit matrix formats (`< 8-bit`)** | `FP8` (`e4m3`/`e5m2`), `INT4` (`s4`), plus Blackwell block-scaled `MXFP4` (`ue8m0`) & `NVFP4` (`ue4m3`) (`mma.cuh:1284-1296`) | Integer `IU4` (`16x16x16` / `16x16x32` `iu4`); **no `FP8` or `FP4` WMMA on RDNA 3.5** (`FP8` WMMA begins at RDNA 4 `gfx12`) | `INT4` / `INT2` `DPAS`; **no `FP8` or `FP4` XMX on Xe-LPG+** |
| **Float internal rounding** | Vendor-specific multi-term fused dot adder & internal carry bits | Vendor-specific 16-term float fused dot rounding | Vendor-specific 8-stage systolic float carry chain |

### 2.2 Why `INT8` Matrix Cores Are 100 % Bit-Identical Across All Vendors

Within a 32-element quantized block (or 16-element sub-block for formats with 16-wide sub-scales
such as `Q6_K`, `Q2_K`, `Q3_K`, `IQ2_XS`), every weight shares a single floating-point scale factor,
and every `Q8_1` activation block of 32 elements shares one floating-point scale factor. Inside that
sub-block:

1. Each weight unpacks losslessly to a signed 8-bit integer `w_i in [-128, 127]`, and each quantized
   activation is `x_i in [-127, 127]`.
2. The worst-case 32-element magnitude is `32 * 128 * 127 = 520,192`, more than 4,000× below the
   signed 32-bit integer ceiling `2,147,483,647`.
3. Two's-complement integer addition without overflow is **strictly associative**: NVIDIA's single
   `k = 32` `mma.sync`, AMD's two `k = 16` `wmma_i32_16x16x16_iu8_w32` instructions accumulated into
   the same `int32` vector, Intel's 8-stage `k = 32` `DPAS`, and CPU `vpdpbusd` / `vdotq_s32` all
   produce the **exact same 32-bit integer `int32_sum`** for every `(row, token, sub_block)`.
4. Differences in tile token-width (`N = 8` on NVIDIA vs `N = 16` on AMD WMMA) only change how many
   token columns sit side-by-side in registers; zero cross-token reductions occur in `Y = W * X`.

The **only** two places where upstream `ggml` `MMQ` diverges across vendors or from decode sit
*outside* the `INT8` matrix core:

- `Q8_1` activation quantization using `MUFU.RCP` (`1.0f / 127.0f` / `amax`) instead of a source-pinned
  IEEE reciprocal.
- Occupancy-dependent `stream-k` splitting across warps (`mmq.cuh`), which changes the outer `f32`
  block summation order when SM/WGP count changes.

### 2.3 Specification of `IeeeInt8Tile` (`ieee-int8-tile@v1`)

`IeeeInt8Tile` defines the universal prefill matrix-core companion to `IeeeLane32`:

1. **Activation quantization:** Every 32-element input block quantizes to `Q8_1` (`d_x` stored as
   IEEE `f32` or exact `f16`-rounded `f32`, plus `s_x = sum_{i=0}^{31} x_q[i]` as exact `int32` for
   formats with non-zero block min terms `m`) using `IeeeLane32`'s `div_127_ieee_seq` and
   round-ties-away-from-zero integer conversion (`ieee_lane32.rs`).
2. **Sub-block integer matrix multiply:** Each 16- or 32-element sub-block dot product
   `dots_b(row, col) = sum_{i} w_q[row, b, i] * x_q[col, b, i]` executes on the target's native
   `INT8 × INT8 → INT32` matrix engine (or SIMD byte-dot fallback when `N < tile_min`).
3. **Fixed left-to-right outer `f32` accumulation:** Parallelism partitions strictly over
   `(row_tile, col_tile)` (never `stream-k` across `K`). For each `(row, col)`, a single logical
   `f32` accumulator starts at `+0.0f` and folds sub-blocks `b = 0, 1, ..., nb - 1` in strictly
   increasing index order using explicit IEEE fused multiply-add (`fwe_fma_f32`) and unfused IEEE
   multiply/subtract (`fwe_ieee_mul_f32`, `fwe_ieee_sub_f32`) for min-term offsets.

Result: **all four architectures run prefill on their full hardware `INT8` matrix cores while
producing 100 % bit-identical `f32` prefill tensors.**

---

## 3. Compute Quality / Speed Tuning Framework (Analogous to Weight Formats)

Just as weight quantization selects an explicit point on the quality/speed frontier (`Q8_0` →
`UD-Q4_K_XL` → `UD-IQ3_4_KT` → `UD-Q2_K_XL`) and protects drift-sensitive "spine" tensors at higher
precision, compute precision can be tuned along explicit, KLD-gated tiers without introducing silent
fast-math drift.

### 3.1 Named Compute Tiers

Every distinct arithmetic contract carries its own compile-time / configuration `ReferenceOrder`
identifier (never an unrecorded fast-math toggle) and is evaluated against `Q8_0` reference logits
using the same KL-divergence (`mean KLD`, `p99 KLD`, `top-1 flip %`) and coding-fixture gates used by
the weight compiler:

| Tier | Order family | Linear projections (prefill / decode) | Sensitive "spine" compute (router, RMSNorm, RoPE, KDA state) | Long-context attention (`Q·Kᵀ`, `scores·V`, indexer) | Cross-vendor bit-exact? | Hardware support |
|---|---|---|---|---|---|---|
| **Tier 0 (Cluster Default)** | `ieee-lane32@v1` + `ieee-int8-tile@v1` | `IeeeLane32` decode + `IeeeInt8Tile` (`Q8_1 × INT8 → INT32` matrix cores) | Strict `f32` `IeeeLane32` | Strict `f32` `IeeeLane32` (or `IeeeInt8Tile` `Q8_1` tiled score) | **Yes — 100 % bit-identical across CUDA, HIP, Level Zero, CPU** | Universal (NVIDIA, AMD RDNA 3.5, Intel Xe-LPG+, CPU) |
| **Tier 1 (Fast Long-Context Attention)** | `ieee-lane32+fp16-attn@v1` | Same as Tier 0 (`INT8` matrix cores + `IeeeLane32` decode) | Strict `f32` `IeeeLane32` | Native `FP16`/`BF16 → FP32` float matrix-core FlashAttention | Within-vendor deterministic; 1–2 ULP cross-vendor float-tree delta on long prompts | Universal GPU (`mma.f32.f16`, `wmma_f32_f16`, `dpas.f32.f16`) |
| **Tier 2 (Low-Bit Matrix Compute)** | `ieee-lane32+fp4-tile@v1` (opt-in per chip) | 4-bit block-scaled activations + weights (`MXFP4`/`NVFP4` on Blackwell; `IU4` integer WMMA/DPAS where KLD-qualified) with compile-time Hadamard outlier rotation | Protected in Tier 0 (`f32` `IeeeLane32` + `INT8` spine projections) | Tier 0 or Tier 1 | Architecture-specific (`ReferenceOrder` refuses cross-tier digest comparison) | Blackwell (`MXFP4`/`NVFP4`); RDNA 3.5 / Xe-LPG+ (`INT4` integer only) |

### 3.2 "Spine Protection" Rule for Compute

In MoE + hybrid-attention architectures (such as GLM-5.3-Flash with mHC hyper-connections, KDA linear
recurrence, top-8 sigmoid+bias router, and DSA k-pool indexer):

- **Never lower compute precision on:**
  1. Router projection and top-k sigmoid + bias scoring (sub-ULP differences flip expert selection at
     tie cuts).
  2. Hyper-connection (`mHC`) Sinkhorn / collapse / combine coefficients and RMSNorm / LayerNorm
     variance reductions.
  3. KDA recurrent state updates (`S` decay and delta rule) and RoPE phase angles.
- These operations account for **under 3 % of prefill FLOPs and under 2 % of decode bytes**, so
  keeping them permanently locked to strict `f32` `IeeeLane32` preserves numerical stability at
  virtually zero wall-clock cost while letting heavy dense and routed-expert GEMMs scale across
  hardware matrix engines.

---

## 4. Theory-Verification & Hardware Benchmark Plan

Before refactoring `fwe-backend-cuda` off `CudaMmvq` and landing `IeeeInt8Tile` prefill kernels in
`fwe-backend-gpu-kernels`, four concrete experiments (`T1`–`T4`) validate every claim above on live
cluster hardware:

1. **Experiment T1 — `IeeeLane32` Cross-Vendor Decode Bit-Identity & CUDA Fast-Math Delta:**
   - Run the nine-type `IeeeLane32` decode GEMV (`Q8_0, Q4_K, Q5_K, Q6_K, Q2_K, Q3_K, IQ2_XS,
     IQ3_XXS, IQ4_XS`) across CPU, NVIDIA CUDA (`--fmad=false --ftz=false`), AMD HIP (`gfx1151`,
     `-ffp-contract=off`), and Intel Level Zero / OpenCL (`FP_CONTRACT OFF`).
   - **Pass gate:** `0` differing bits (`to_bits()` FNV-1a digest match) across all four platforms;
     measure sustained DRAM read bandwidth (GB/s) and CUDA `IeeeLane32` vs `-use_fast_math` speed
     ratio.
2. **Experiment T2 — `IeeeInt8Tile` Hardware Matrix-Core Cross-Vendor Bit-Identity & Throughput:**
   - Execute `IeeeInt8Tile` (`Q8_1` activations × unpacked `INT8` quantized blocks → `INT32` matrix
     core → fixed `0..nb` `fma` `f32` loop) using native NVIDIA `mma.sync.aligned.m16n8k32...s8`,
     AMD RDNA 3.5 `__builtin_amdgcn_wmma_i32_16x16x16_iu8_w32`, Intel Xe-LPG+ XMX (`DPAS` / subgroup
     matrix multiply), and CPU `AVX-VNNI`.
   - **Pass gate:** `0` differing bits across all four matrix implementations on identical matrices
     (including negative and subnormal `f16` block scales); record sustained TOPS / effective
     prefill tok/s speedup over SIMT GEMV.
3. **Experiment T3 — Float Matrix-Core (`FP16 → FP32`) Cross-Vendor Divergence & Throughput:**
   - Execute native `FP16 → FP32` matrix-core GEMM on identical `f16` inputs across NVIDIA Tensor
     Cores, AMD RDNA 3.5 WMMA, and Intel Xe-LPG+ XMX.
   - **Expected finding:** Confirm non-zero cross-vendor ULP divergence (`1–4 ULP` from internal
     fused dot-tree differences) alongside measured TFLOPS, empirically justifying `IeeeInt8Tile`
     for Tier 0 and reserving float matrix cores for Tier 1 attention.
4. **Experiment T4 — Compute Tier Quality/Speed Frontier & Hardware Investment Projection:**
   - Measure activation quantization fidelity (logit KLD, max abs error, cosine similarity, and
     top-1 agreement against strict `FP32` `IeeeLane32`) across `Q8_1` (`IeeeInt8Tile`), `FP16`,
     `MXFP4` (`e2m1` block-32), and Hadamard-rotated `MXFP4` on heavy-tailed LLM activation tensors.
   - Combine measured decode GB/s and prefill TOPS per device with exact active-byte and active-FLOP
     counts per token to report achievable single-node and heterogeneous-pipeline `tok/s` across the
     cluster hardware.

---

## 5. Measured Verification Results (Saturday 2026-12-26, US Pacific)

All four experiments (`T1`–`T4`) plus the Arrow Lake-H Level Zero capability measurements were
executed on live hardware using identical deterministic inputs (`SplitMix64` seed `0x20261226`,
including negative and subnormal `f16` block scales) and FNV-1a 64-bit output digests (`to_bits()`,
basis `1469598103934665603`).

### 5.1 Cross-Vendor Bit-Identity (`T1` Decode & `T2` Integer Matrix Core vs `T3` Float Matrix Core)

| Hardware architecture | `IeeeLane32` `Q8_0` (`K=1`) | `IeeeLane32` `Q4_K` (`K=4`) | `IeeeLane32` `Q2_K` (`K=4`) | `IeeeInt8Tile` `INT8` Matrix Core (`512×256×4096`) | `FP16 → FP32` Float Matrix Core (`256×256×1024`) | `FP16` element `[0]` bits |
|---|---|---|---|---|---|---|
| `x86_64` CPU (`AVX-VNNI`, 14-core Arrow Lake-H & 4-core Zen 5) | `a615039d38064e2f` | `0ce2cb04bcc54d47` | `43d9019257214544` | `9e7875e0bcd5e15b` | `6524f59c19b0c42a` (sequential IEEE `f32`) | `0x3eb71ea8` |
| NVIDIA CUDA + Tensor Core (8 GiB Ada `sm_89`, `mma.sync.m16n8k32.s32.s8`) | `a615039d38064e2f` | `0ce2cb04bcc54d47` | `43d9019257214544` | `9e7875e0bcd5e15b` | `2ab4ab61d677203d` (`98.9%` elements differ) | `0x3eb71e91` |
| AMD HIP + RDNA 3.5 WMMA (40-CU unified APU `gfx1151`, `2 × wmma_i32_16x16x16_iu8_w32`) | `a615039d38064e2f` | `0ce2cb04bcc54d47` | `43d9019257214544` | `9e7875e0bcd5e15b` | `41119527b8b80cdc` (`99.5%` elements differ) | `0x3eb71f50` |
| Intel Level Zero + Xe-LPG+ XMX (7-Xe-core Arrow Lake-H `0x7d51`, `SIMD8` `DPAS`) | `a615039d38064e2f` | `0ce2cb04bcc54d47` | `43d9019257214544` | `9e7875e0bcd5e15b` | `609dc559f9f8f411` (`95.0%` elements differ) | `0x3eb71ea0` |

- **Zero differing bits** across all four hardware vendors on every `IeeeLane32` decode test and on
  the 131,072-element `IeeeInt8Tile` hardware `INT8` matrix-core prefill GEMM.
- Every vendor's `FP16 → FP32` float matrix core produces a distinct digest (`95.0 %`–`99.5 %`
  differing output words), empirically confirming why Tier 0 uses `IeeeInt8Tile` (`INT8 → INT32`)
  and reserves float matrix cores for opt-in Tier 1 long-context attention.

### 5.2 Decode Optimization, Fast-Math Delta, and Hardware Matrix-Core Throughput

1. **Zero CUDA `-use_fast_math` penalty on `IeeeLane32` GEMV (8 GiB Ada `sm_89`, `65536 × 4096`):**
   - `Q8_0`: `303.51 GB/s` (`IeeeLane32` `--fmad=false --ftz=false`) vs `303.41 GB/s`
     (`--use_fast_math`, `+0.03 %`).
   - `Q4_K`: `301.07 GB/s` (`IeeeLane32`) vs `301.01 GB/s` (`--use_fast_math`, `+0.02 %`).
   - `Q2_K`: `298.26 GB/s` (`IeeeLane32` `dp4a`) vs `298.20 GB/s` (`--use_fast_math`, `+0.02 %`),
     and **`+54.9 %` faster** than the current scalar-byte `glm_mmvq.cu` (`192.57 GB/s`) with zero
     bit differences.
2. **40-CU RDNA 3.5 unified-memory APU (`gfx1151`, `243.13 GB/s` raw streaming ceiling):**
   - `IeeeLane32` decode GEMV (`131072 × 4096` coarse-grained unified arena): replacing scalar byte
     loads with `__builtin_amdgcn_sudot4` + vectorized 32-bit loads lifts `Q8_0` from `204.59` to
     **`219.19 GB/s`** (`90.2 %` of raw DRAM ceiling, `+7.1 %`), `Q4_K` from `137.07` to
     **`177.03 GB/s`** (`+29.2 %`), and `Q2_K` from `141.73` to **`154.36 GB/s`** (`+8.9 %`).
     `Q2_K` remains coalescing-limited by its 84-byte super-block stride across 8-lane groups (6
     cache lines per wave step); load-time wave32-interleaved arena packing targets `Q8_0`'s
     `205–220 GB/s` band without altering a single arithmetic operation.
   - **Matrix-core discovery (`2048 × 2048 × 4096`):** `IeeeInt8Tile` (`INT8` WMMA, `64×64`
     workgroup tile) sustained **`21.431 TOPS`**, **`3.24×` faster** than `FP16` WMMA on the same
     device (`6.613 TFLOPS`, against `17.691 TFLOPS` `FP16` on the discrete Ada verify GPU). For a
     320B-total / 17.4B-active MoE model (`32.26 GOP/token` trunk linear projections), `6.61 TFLOPS`
     caps float prefill at `205 tok/s` (matching observed `217–255 tok/s` float/SIMT builds), whereas
     `21.43 TOPS` `IeeeInt8Tile` raises the linear prefill ceiling to **`664 tok/s`** (`~465–565
     tok/s` projected end-to-end).
3. **Dual-channel Arrow Lake-H mini PC (`0x7d51`, 7-Xe-core iGPU + 14 CPU cores):**
   - Driver: `i915`; `subGroupSizes = [8, 16, 32]`; `ZE_MODULE_FORMAT_OCLC` supported (`true`);
     IEEE subnormals preserved (`0x00400000`, `0x00000002`); `XMX` `DPAS` executes natively in
     `SIMD8` (`1.229 TOPS` `INT8` `IeeeInt8Tile` = **`4.5×` 14-thread CPU `AVX-VNNI` `0.274 TOPS`**;
     `0.553 TFLOPS` `FP16` XMX).
   - Host-USM 512 MiB streaming read reached **`74.02 GB/s`** (`82.6 %` of `89.6 GB/s` DDR5-5600
     theoretical), tying 14-thread CPU exact GEMV (`73.7 GB/s`): Level Zero on this iGPU frees CPU
     cores and accelerates prefill `4.5×` via XMX, but adds no DRAM bandwidth over CPU decode.

### 5.3 Three Implementation Defects Caught Before Engine Refactoring

1. **NVRTC `__dp4a` linkage defect (`prelude_cuda.cuh:79`):** Without `#include <sm_61_intrinsics.h>`,
   NVRTC compiles `__dp4a(a, b, c)` as an unresolved external call `_Z6__dp4aiii` that fails at
   `cuModuleLoadData` (`ptxas` error 218). `fwe_dp4a` in `prelude_cuda.cuh` must emit inline PTX
   `asm("dp4a.s32.s32 %0, %1, %2, %3;" : "=r"(res) : "r"(a), "r"(b), "r"(c));`.
2. **OpenCL C99 external-inline linkage in SPIR-V:** Bare `inline` helpers in `.cl` units emit
   `OpCapability Linkage` `Import` attributes under Clang `--target=spirv64`, causing
   `zeKernelCreate` to fail with `ZE_RESULT_ERROR_INVALID_MODULE_UNLINKED` (`0x78000018`). All
   device helpers in `.cl` sources must be marked `static inline` and linked without `-c`.
3. **Intel IGC GenISA post-SPIR-V `mad` contraction:** Even with `#pragma OPENCL FP_CONTRACT OFF` in
   Clang SPIR-V, IGC's GenISA optimizer fuses adjacent inlined `OpFMul` + `OpFAdd` into `mad`.
   Unfused IEEE addition/multiplication helpers in the Level Zero prelude must insert an `as_uint` /
   `as_float` canonicalization barrier (or `-cl-opt-disable` per helper) to pass the contraction
   probe.
