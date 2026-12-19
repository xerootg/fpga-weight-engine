# Prior art: the fork's HIP and SYCL backends, mapped onto two new fwe crates

Written Saturday 2026-12-19. Input to the cluster-runtime plan: fwe-engine as the one inference
runtime on the home cluster, with native AMD (HIP/ROCm) and Intel (Level Zero / SYCL) backends.
Every claim below cites a file:line in the fork at `~/repos/llama-fork-bankinv` main `028082ef8`
(`fork/`), in `~/repos/fwe-engine` main `da59cc9` (`fwe/`), or a URL. Anything not checked is
marked **unverified**. No hostnames or addresses; box names only.

Context this doc assumes: the plan `glm-on-fwe-plan-2026-12-18.md` §2 item 9 says the M2 GPU path
is "the fork's kernels re-hosted under a Rust driver and compiled by NVRTC", and §3 says GPU parity
is defined against the fork's CUDA rounding order. Both facts shape every recommendation here.

---

## 0. The three findings that matter most

1. **The fork's HIP build is not fast-math, so a HIP port of the fork's kernels does not reproduce
   the CUDA golds bit for bit.** CUDA is compiled with `-use_fast_math`
   (`fork/ggml/src/ggml-cuda/CMakeLists.txt:195`), which implies `--ftz=true --prec-div=false
   --prec-sqrt=false --fmad=true` ([nvcc `--help` as quoted by NVIDIA staff](https://forums.developer.nvidia.com/t/how-does-use-fast-math-affect-division-precision-in-cuda/355548)).
   The HIP CMake adds no math flags at all (`fork/ggml/src/ggml-hip/CMakeLists.txt`, whole file:
   only `-O2`/`-O3` from the build type and the feature defines), and the fork's own CI log shows
   the device compile linking `oclc_daz_opt_off`, `oclc_unsafe_math_off`, `oclc_finite_only_off`,
   `oclc_correctly_rounded_sqrt_on` (job log of run 50437009527, job 155623954238, line 1090).
   Clang's HIP default for contraction is `-ffp-contract=fast` ([clang change deprecating
   fast-honor-pragmas](https://lists.llvm.org/pipermail/cfe-commits/Week-of-Mon-20240819/612419.html)).
   So on AMD the fork itself is a *third* arithmetic (not CPU, not CUDA). fwe's exactness contract
   needs an explicit decision: either the AMD reference is "the fork's HIP build on the same box"
   (one more gold set, same as M2 did for CUDA), or fwe pins its own rounding
   (`__fmul_rn`-style, FTZ off, no contraction) on every GPU backend and stops promising fork-equal
   bytes on AMD and Intel. Section 6 recommends the second.

2. **The fork's HIP CI has been red on every run since at least 2026-12-12 and its AMD hardware CI
   never ran.** The `hip` job (`fork/.github/workflows/build-cuda-ubuntu.yml:99-136`, container
   `rocm/dev-ubuntu-22.04:6.3.4`, target `gfx1030`) dies in `clang-18` (`roc-6.3.4`) with a
   segfault in `AMDGPU DAG->DAG Pattern Instruction Selection` on
   `mul_mat_q<GGML_TYPE_MXFP4, 8, true, ...>` from `template-instances/mmq-instance-mxfp4.cu`
   (job log lines 1084-1135). `gh run list --workflow build-cuda-ubuntu.yml` shows `failure` on all
   19 runs from 2026-12-12 06:45 to 2026-12-19 03:20 (the task text said 12-13; the first failing
   run in the list is 12-12). The self-hosted `gpu-hrx (gfx1151)` and `gpu-hrx (gfx1201)` jobs
   (`fork/.github/workflows/ci-self-hosted-hrx.yml:56-66`) need runners labelled
   `strix-halo` / `radeon-r9700` that the fork does not have: run 50437009432 is `queued` with both
   jobs `queued`, older ones `cancelled`. The only green AMD job is `hip-quality-check`
   (`fork/.github/workflows/hip-quality-check.yml`), which builds for `gfx942` and `gfx908` under
   ROCm 7.2.4 and compares VGPR/occupancy records; it runs nothing. **The fork has zero executed
   AMD tests.** Any fwe HIP crate starts with no inherited test evidence; the EVO-X5 Pro is the
   first AMD box that will ever run this code.

3. **The Intel side does not have a "port the CUDA kernels" path.** ggml-sycl is a separate
   28k-line codebase (`wc -l` of the GLM-relevant files alone is 28,385) built around a
   `dpct/helper.hpp` compatibility shim (3,782 lines), sub-group size 16
   (`fork/ggml/src/ggml-sycl/CMakeLists.txt:225`, `GGML_SYCL_WARP_SIZE=16`), a weight re-layout
   ("reorder", `fork/ggml/src/ggml-sycl/quants.hpp:24-373`), ESIMD and XMX (`dpas`) kernels, and
   oneMKL/oneDNN. None of that fits fwe's rule of `extern "C"` loops plus a Rust host. The fwe
   Intel backend should be written directly: OpenCL C (or SYCL device code) compiled to SPIR-V
   offline or at first use, loaded through Level Zero `zeModuleCreate`, host in safe Rust over
   `libze_loader`. The fork's SYCL files are then a *reference for math and layout*, not a port
   source. Arrow Lake-H's iGPU has XMX (Intel's own quick-reference guide:
   [Core Ultra 200H/200U QRG](https://cdrdv2-public.intel.com/842536/Intel%20Core%20Ultra%20200H%20and%20200U%20Series%20Processors%20-%20Quick%20Reference%20Guide%20v1.1.pdf),
   "NEW Integrated Intel XMX (Only on H-SKUs)"), but for decode the kernels are GEMVs and XMX is
   irrelevant; sub-group reductions and 16-byte loads are what matter.

---

## 1. How ggml-cuda becomes ggml-hip

### 1.1 Build

`fork/ggml/src/ggml-hip/CMakeLists.txt` compiles the **same** `.cu` files as CUDA:

- `file(GLOB GGML_SOURCES_ROCM "../ggml-cuda/*.cu")` plus `template-instances/mmq*.cu`,
  `template-instances/mmf*.cu` and the fattn instances (lines 66-74). No file is excluded; the
  exclusions are all inside the sources under `#if defined(GGML_USE_HIP)`.
- Each source is marked `LANGUAGE HIP` (line 143) and built with CMake's HIP language
  (`enable_language(HIP)`, line 46), compiler `clang` from ROCm's LLVM (the legacy `hipcc` path
  prints a warning, lines 23-32). Requires ROCm/HIP 6.3 or newer (line 56).
- Defines: `GGML_USE_CUDA` (public, "TODO: do not use CUDA definitions for HIP", lines 85-88) and
  `GGML_USE_HIP` (line 90). Options forwarded as defines: `GGML_CUDA_FORCE_MMQ`,
  `GGML_CUDA_FORCE_CUBLAS`, `GGML_CUDA_NO_PEER_COPY`, `GGML_HIP_GRAPHS` (default ON),
  `GGML_HIP_NO_VMM` (default ON), `GGML_HIP_NO_MMQ_MFMA` (when `GGML_HIP_MMQ_MFMA` is OFF),
  `GGML_USE_NCCL` for RCCL, `GGML_CUDA_NO_FA` (lines 92-126; option defaults at
  `fork/ggml/CMakeLists.txt:217-223`).
- Links `hip::host`, `roc::rocblas`, `roc::hipblas` (line 158). Static linking is refused
  (line 149).
- **Math flags: none.** `-ffast-math`, `-munsafe-fp-atomics`, `-ffp-contract` do not appear in any
  CMake file (`grep` over `ggml/CMakeLists.txt`, `ggml/src/CMakeLists.txt`, `ggml-hip`,
  `ggml-cuda`, `ggml-sycl`, `cmake/*.cmake`: no hits). Compare CUDA:
  `set(CUDA_FLAGS -use_fast_math -extended-lambda)` (`ggml-cuda/CMakeLists.txt:195`).
- `GGML_HIP_EXPORT_METRICS` adds `-Rpass-analysis=kernel-resource-usage --save-temps`
  (lines 118-120); this is what `hip-quality-check` consumes.
- The CI's HIP job installs `rocwmma-dev` (`build-cuda-ubuntu.yml:110`) but nothing in
  `ggml-cuda` includes rocWMMA: `grep -rn rocwmma ggml/src/ggml-cuda` finds nothing. The fork's
  tensor-core path on AMD is the hand-written `mma.cuh` (section 1.3), so the package is dead
  weight in CI.

### 1.2 The header that does the mapping: `vendors/hip.h`

`fork/ggml/src/ggml-cuda/vendors/hip.h` (384 lines), included from `common.cuh:77-83` in place of
`vendors/cuda.h`:

- Line 3: `#define HIP_ENABLE_WARP_SYNC_BUILTINS 1` before `<hip/hip_runtime.h>`. This is what
  makes `__shfl_xor_sync` / `__shfl_down_sync` / `__ballot_sync` exist on HIP; fwe's
  `qwen35_gemv.cu` and `qwen35_state.cu` use `__shfl_down_sync(0xffffffffu, ...)` and
  `__shfl_sync` throughout (`fwe/crates/backend-cuda/kernels/qwen35_gemv.cu:23,56-61`,
  `qwen35_state.cu` block reductions). With a 32-bit mask on a wave64 device the mask is wrong;
  on gfx11 (wave32) it is right. The fork sidesteps this with its own `ggml_cuda_shfl*` wrappers
  taking a `uint64_t` mask (`hip.h:14` `typedef uint64_t ggml_cuda_thread_mask_t;`,
  `common.cuh:493-503`).
- Lines 16-173: one-for-one `#define cudaX hipX` for runtime, driver (`cuMem*` VMM), cuBLAS,
  events, streams, graphs (`cudaGraph* -> hipGraph*`, lines 136-160). `cublasSetMathMode` is a
  no-op (line 44). `__trap()` becomes `abort()` (line 164).
- Line 194: `#define __CUDA_ARCH__ 1300` — every `__CUDA_ARCH__ >= X` test in the CUDA code passes
  on HIP. Real AMD capability goes through the family macros defined next.
- Lines 196-264: family macros from the compiler's `__gfxNNNN__` / `__GFX11__` / `__GFX12__`
  defines: `GCN4`, `GCN5`, `GCN`, `CDNA1..4`, `CDNA`, `RDNA1..4`, `RDNA3_5` (gfx1150-1153, line
  233: **the EVO-X5's gfx1151 is `RDNA3_5`, which also sets `RDNA3`**), `RDNA4_M` (gfx1170/1171).
- Lines 270-273: `nv_bfloat16 -> __hip_bfloat16`, `__nv_fp8_e4m3 -> __hip_fp8_e4m3`,
  `FP8_AVAILABLE`.
- Lines 275-328: software `__vsubss4`, `__vsub4`, `__vcmpeq4`, `__vcmpne4` (CUDA SIMD-in-a-word
  intrinsics that AMD lacks).
- Lines 331-384: `ggml_hip_perm` (`v_perm_b32`, `__builtin_amdgcn_perm`), DPP control codes,
  `ggml_hip_dpp_update` and `ggml_hip_swizzle` (`__builtin_amdgcn_update_dpp`,
  `__builtin_amdgcn_ds_swizzle`). These are the AMD-native warp reductions.

### 1.3 Where the device code diverges under `GGML_USE_HIP`

Counts of `GGML_USE_HIP` per file (grep): `common.cuh` 68, `ggml-cuda.cu` 28,
`gated-delta-net-mma.cu` 16, `mmvq.cu` 8, `mmq.cuh` 8, `fattn-tile.cuh` 8, `convert.cuh` 6,
`vecdotq.cuh` 5, `ssm-scan.cu` 5, `mmq-load-tiles.cuh` 4, `kt-trellis.cu` 3, `top-k.cu` 2,
`softmax.cu` 2, `mmvf.cu` 2, `fattn*.cuh` 2 each, `allreduce.cu`, `batch-copy.cu`,
`internal-ops.cu`, `sleep.cu` 2 each, `mma.cuh`, `graph.cuh`, `fp8.cu` 1. **Zero** in
`gated_delta_net.cu`, `dsv4-hc.cu`, `ssm-conv.cu`, `lightning-indexer.cu`, `quantize.cu`: those
kernels are portable as written, through the helpers in `common.cuh`.

What `common.cuh` decides:

- **Warp size.** `#define WARP_SIZE 32` unconditionally (line 90).
  `ggml_cuda_get_physical_warp_size()` returns 64 only for `__GFX9__`/`__GFX8__` (GCN, CDNA),
  else 32 (lines 471-477). **gfx1151 is wave32**, same as NVIDIA; the host side reads the real
  value from the device (`ggml_cuda_info().devices[id].warp_size`, used at `mmq.cuh:1525`,
  `gated_delta_net.cu:338`). Kernels that hard-code 32: `lightning-indexer.cu:185` ("one ugly
  assumption ... WARP_SIZE is equal to 32"), fwe's own kernels (all of them).
- **Compute capability.** AMD devices get `cc = GGML_CUDA_CC_OFFSET_AMD + gfx id` parsed from
  `prop.gcnArchName` (`ggml-cuda.cu:356-388,573-577`); the `GGML_CUDA_CC_IS_RDNA3_5(cc)` etc.
  predicates (`common.cuh:133-147`) drive host-side tuning tables.
- **Tensor cores.** `AMD_MFMA_AVAILABLE` only on CDNA (`common.cuh:339-341`),
  `AMD_WMMA_256B_AVAILABLE` on RDNA3 incl. 3.5 (lines 347-349), `AMD_WMMA_128B_AVAILABLE` on
  RDNA4 (lines 343-345). `mma.cuh` implements the `tile<>` abstraction for each with
  `__builtin_amdgcn_*` intrinsics and documents the different C-matrix layouts
  (`mma.cuh:71-95,107-215,311-351`). No rocWMMA.
- **dp4a.** `ggml_cuda_dp4a` (`common.cuh:884-920`): `__builtin_amdgcn_sdot4` on CDNA/RDNA2,
  `__builtin_amdgcn_sudot4` on RDNA3/RDNA4 (**the gfx1151 path**), inline asm on RDNA1/gfx900,
  scalar on the rest. Same integer result on every path (it is an exact integer dot).
- **Reductions.** `warp_reduce_sum_impl` on HIP uses DPP row ops plus a swizzle/bcast
  (`common.cuh:570-601`) instead of a butterfly of `shfl_xor`. The sum is the same association
  order only by accident of the lane pairing; for float it is a *different* reduction tree from
  the CUDA `shfl_xor` loop (lines 603-608). `warp_prefix_inclusive_sum` likewise
  (lines 683-712). **This alone breaks float bit-parity between the fork's CUDA and HIP builds**
  wherever a float is warp-reduced (every GEMV epilogue, `quantize_q8_1`'s `sum`, softmax).
- **Max copy width** 16 bytes on HIP (lines 480-489).
- **Excluded on HIP**: NVML (`ggml-cuda.cu:107-110,444-500`), cuBLASLt (line 1217), host
  zero-copy attribute checks (538), the Linux UMA `cudaDevAttr*` probe (5896-5915), the async
  host-bank path `GGML_CUDA_HOST_BANK_ASYNC_SUPPORTED` (2513-2515: VMM-based, and HIP VMM is off
  by default). `hipMemAdviseSetCoarseGrain` is applied to managed allocations and errors ignored
  "on some APU/iGPU configs" (331-349). The VMM pool keeps a mapping list to work around a
  ROCR bug (841-906).
- **`__launch_bounds__`**: 35 uses in `ggml-cuda`. Those that matter for GLM are expressed in
  the physical warp size: `gated_delta_net.cu:44`
  `__launch_bounds__((warp < S_v ? warp : S_v) * 4, 2)`, `mmvq.cu:1083,1269`
  (`calc_nwarps(...) * physical_warp_size`), `mmq.cuh:1052` (`ggml_cuda_mmq_get_nthreads`,
  `..._get_occupancy`), `topk-moe.cu`, `fwht.cu`, `mmid.cu`. On HIP the second argument is
  "min waves per EU", not blocks per SM; the fork passes the CUDA meaning through unchanged
  (**unverified** whether clang reinterprets it; `hip-quality-check` watches the resulting VGPR
  counts instead).

Per-architecture tuning tables (host side, no math change):

- MMVQ: `mmvq.cu:96-150` maps `RDNA3_5` and `RDNA4_M` to `MMVQ_PARAMETERS_RDNA2` (not RDNA3_0);
  `mmvq.cu:414-420` has a `switch` "tuned on Radeon 8060S (gfx1151)" (Q8_0 to `ne11 <= 6`); the
  MoE one-warp kernel's max batch per table `get_mmvq_mmid_max_batch_rdna3` (`mmvq.cu:257,327`).
- MMQ: `mmq.cuh:275-290` selects `ggml_cuda_mmq_get_config_rdna3_5` for `RDNA3_5` (and for
  `RDNA4_M`); on HIP the MoE grid puts row tiles innermost because column-innermost "schedules
  poorly on AMD GPUs, see #31599" (`mmq.cuh:1120-1127,1539-1548`).
- top-k thresholds "not measured on HIP/MUSA" (`top-k.cu:6-24`); the CUB path is NVIDIA only.
- `gated-delta-net-mma.cu` (the chunked KDA prefill) has a HIP tile layout with padding
  (`alloc = C + 4`, lines 12-25) and MFMA-only transposed loads (80-113); on RDNA it falls to the
  WMMA tile types (66-74).
- Lightning indexer: the MMA kernel is chosen when `amd_wmma_available(cc)` (RDNA3+) and K is
  not f32/bf16 (`lightning-indexer.cu:554,592,630`), i.e. on gfx1151 the indexer runs the
  `half2` WMMA path, the same rounding class as CUDA's `half2` MMA path (plan §2 item 10).

### 1.4 What this means for a `fwe-backend-hip`

fwe's kernels are far simpler than ggml's and already avoid most of the trouble:

| fwe kernel (`fwe/crates/backend-cuda/kernels/`) | HIP status by inspection |
|---|---|
| `qwen35_gemv.cu`: `fwe_gemv_{f32,q8_0,iq4_nl,iq4_xs,q2_k,q4_k,q5_k,q6_k,iq3_xxs,iq3_s}_k_col` (lines 112-777), `fwe_swiglu_mul_in_place` 797, `fwe_sigmoid_scale_cols_in_place` 811, `fwe_hc_extract_and_scale_silu` 834, `fwe_hc_gates_mean_and_alpha` 863 | Pure f32 FMA (`fmaf`) over dequantised nibbles, `__ldg`, one warp per row with `idx += 32u` strides and a 5-step `__shfl_down_sync` reduction (`warp_reduce_store`, lines 50-70). Compiles under hipcc with `HIP_ENABLE_WARP_SYNC_BUILTINS` **except** `f16_to_f32`, which is PTX inline asm `cvt.f32.f16` (lines 35-39): replace with `__half2float(__ushort_as_half(bits))` or a bit-twiddle. `__constant__ KVALUES_IQ4NL` plus `__shfl_sync` LUT lookup (11-24) works on wave32. Hard-coded 32 lanes is correct for gfx1151, wrong for CDNA. |
| `qwen35_state.cu`: `fwe_kv_append_{f32,f16,q8_0}` 181-254, `fwe_gqa_decode_{f32,f16,q8_0}` 276-392, `fwe_qsa_indexer_score` 464, `fwe_gdn_conv1d_silu` 512, `fwe_gdn_recurrent_step` 545 | Block reductions assume `tid >> 5` warps and `__shared__ float warp_sums[8]` (256 threads); `expf` in the online softmax (lines 440-444). Same `f16_to_f32` asm issue. Portable otherwise. |

So "ports by header" is literally true for fwe's own kernels: one `fwe_device.h` with the
f16 conversion, the warp mask type and the lane count behind `FWE_WARP` would let the same `.cu`
text compile under NVRTC and hipRTC. But note the plan's correction 2: fwe's CUDA kernels are
f32-activation GEMVs checked on a tolerance (`fwe/crates/cli/src/main.rs:1642`,
`max_norm_err > 1e-5`), and M2's `glm_mmvq.cu` (plan B6) is meant to be the fork's Q8_1/dp4a
order instead. **Which arithmetic the HIP crate ports is therefore the first decision**
(section 6).

The fork's kernels that a GLM decode on AMD needs, and their HIP exposure:

| Fork kernel | Lines | HIP-specific content |
|---|---|---|
| `quantize.cu` `quantize_q8_1` | 118-169 | none; uses `warp_reduce_max<QK8_1>`, `warp_reduce_sum<QK8_1, true>` which on HIP take the DPP path (float rounding differs from CUDA) |
| `mmvq.cu` `mul_mat_vec_q` (dense, 1-8 cols, four-warp K partition) | 744-900 | table ids (`get_device_table_id`), `rows_per_cuda_block`, `calc_nwarps` per family; `mmvq_zero_scales_finite` 736-742 |
| `mmvq.cu` `mul_mat_vec_q_moe` (one warp per token, batch-invariant) | 1270-1520 | `get_mmvq_mmid_max_batch_for_device` per family (498-514) |
| `mmvq.cu` Q6_K TMA kernel | 1052-1261 | `#if !GGML_USE_HIP && __CUDA_ARCH__ >= HOPPER` — NVIDIA only, falls back to `mul_mat_vec_q` |
| `vecdotq.cuh` dots: `vec_dot_q8_0_q8_1_impl` 246, `vec_dot_q4_K_q8_1_impl_vmmq` 509, `vec_dot_q6_K_q8_1_impl_mmvq` 628, `vec_dot_iq2_xs_q8_1` 1146, `vec_dot_iq3_xxs_q8_1` 1235, `vec_dot_iq4_xs_q8_1` 1420 | | `get_int_from_table_16` uses `v_perm_b32` on HIP (35-60); Q1_0/Q2_0 unpacking (709-789); grids `iq2xs_grid`, `iq3xxs_grid`, `ksigns64` from `ggml-common.h:524,627,1017` |
| `gated_delta_net.cu` (token-sequential KDA, decode) | 44-360 | none beyond `physical_warp_size` in launch bounds and lane math |
| `gated-delta-net-mma.cu` (chunked prefill) | 12-140 | HIP tile padding, MFMA vs WMMA loads |
| `ssm-conv.cu` | 368 total | none |
| `lightning-indexer.cu` | 20-680 | WMMA tile types via `mma.cuh`; non-MMA fallback hard-codes 32 lanes |
| `top-k.cu` (radix/bitonic, CUB on NVIDIA) | 1-40 | thresholds differ; CUB excluded |
| `dsv4-hc.cu` (hyper-connection pre/comb/post, `__fmul_rn`/`__fadd_rn`) | 232, 416-419 | none; the `_rn` intrinsics exist in HIP and are the one place the fork already pins rounding |
| `topk-moe.cu`, `mmid.cu` | | launch bounds in physical warp size |

Toolchain facts for the EVO-X5 Pro (gfx1151, 40 CU, 192 GB LPDDR5X; memory
`project_evo_x5_pro.md`):

- ROCm 7.2.1 is the first release whose Radeon/Ryzen Linux matrix lists `gfx1150 / gfx1151`
  (Ryzen AI Max+ 395 / Max 390) and it supports Ubuntu 24.04.4 only
  ([AMD compatibility matrix](https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/compatibility/compatibilityryz/native_linux/native_linux_compatibility.html)).
  **Ubuntu 26.04 is not listed anywhere** in that matrix. The box is being installed with Ubuntu
  26.04.1 and kernel 7.0 (memory). So either the ROCm user-space `.deb`s are forced onto 26.04
  (common, unsupported) or the HIP work runs in a container with the ROCm userspace and the
  in-tree `amdgpu` driver of kernel 7.0 — the latter is the usual route for a cluster node and
  matches how the Spark runs the fork today (container, host driver). **Unverified** until tried:
  whether ROCm 7.2.x's `libhsa-runtime64` accepts the 7.0 in-tree KFD interface.
- The BIOS currently gives the GPU a fixed 128 GB carve-out and the OS sees 61 GB (memory). For a
  unified-memory runtime that is backwards: set the carve-out small and allocate with
  `hipMallocManaged` / `hipHostMalloc`-coherent memory so experts can live in the 192 GB pool.
  A WSL-focused guide reports `hipMallocManaged` returning `hipErrorNotSupported` on gfx1151
  ([wsl-rocm](https://github.com/andweng/wsl-rocm)); **unverified on native Linux**, and the
  fork's own code treats `hipMemAdviseSetCoarseGrain` failures on APUs as expected
  (`ggml-cuda.cu:331-349`). This is the first thing to measure on the box.
- Runtime compilation exists: hipRTC (`<hip/hiprtc.h>`, `hiprtcCompileProgram` with
  `--offload-arch=gfx1151`, output loaded by `hipModuleLoadData`), analogous to NVRTC. Since
  ROCm 7.0 it is a separate library that must be linked explicitly; comgr caches compilations
  (`AMD_COMGR_CACHE=0` to disable) ([HIP RTC guide, docs-7.2.4](https://rocm.docs.amd.com/projects/HIP/en/docs-7.2.4/how-to/hip_rtc.html)).
  fwe's `nvrtc.rs` pattern (dlopen `libnvrtc`, compile per unit, `fwe verify-nvrtc` with no GPU,
  `fwe/crates/backend-cuda/src/nvrtc.rs:1-100`) transfers one-for-one to `libhiprtc`.
- Alternative AMD runtime the fork already carries: `ggml-hrx` (`fork/ggml/src/ggml-hrx/`, Loom
  kernels compiled at first use, "ROCm is not required", `fork/docs/build.md:442-460`; SDK
  `hrx-system` v0.2.0). AMD describes HRX/Loom as early-access and experimental
  ([ROCm/hrx-system](https://github.com/ROCm/hrx-system)). Not a day-one target for an exactness
  contract; worth a benchmark later because it removes the ROCm userspace dependency.

---

## 2. ggml-sycl: structure, dispatch, MoE

### 2.1 Layout

`fork/ggml/src/ggml-sycl/` (file list in the appendix): one op per `.cpp/.hpp` pair, mirroring
ggml-cuda's file names (`mmvq.cpp`, `mmq.cpp`, `dmmv.cpp`, `vecdotq.hpp`, `dequantize.hpp`,
`gated_delta_net.cpp`, `lightning-indexer.cpp`, `dsv4-hc.cpp`, `ssm_conv.cpp`, `topk-radix.cpp`,
`top-k-mask.cpp`, `topk-moe.cpp`), plus:

- `dpct/helper.hpp` (3,782 lines): the Intel "DPC++ Compatibility Tool" shim that lets CUDA-shaped
  code (`item_ct1`, `permute_sub_group_by_xor`, `dpct::queue_ptr`, memory helpers) compile as SYCL.
  Every older kernel in the backend is a mechanical CUDA translation on top of it
  (`mmvq.cpp:265-360`, the non-reorder `mul_mat_vec_q`).
- `common.hpp` (1,224) and `presets.hpp:19` (`#define WARP_SIZE GGML_SYCL_WARP_SIZE`): the
  sub-group size is a compile-time **16** for the INTEL target (`CMakeLists.txt:225`). Kernels
  declare `[[sycl::reqd_sub_group_size(WARP_SIZE)]]` (`mmvq.cpp:386`, `quantize.hpp:130`).
- `quants.hpp:24-373` `namespace ggml_sycl_reordered`: per-type **reordered weight layouts**
  (`block_q_t<GGML_TYPE_Q4_0|Q2_K|Q3_K|Q4_K|Q5_K|Q6_K|IQ3_XXS|IQ3_S|IQ4_NL|IQ4_XS|IQ2_XXS|IQ2_XS|IQ2_S|Q8_0|MXFP4>`)
  that split quants from scales so a sub-group reads contiguous 16-lane stripes. The fast MMVQ
  path (`mul_mat_vec_q_reorder`, `mul_mat_vec_q_reorder_ncols`, `mmvq.cpp:64-262`) reads this
  layout; the activation is Q8_1 (`quantize.hpp:27-130`, `sycl::half2(d, sum)` like CUDA) and the
  dot is `reorder_vec_dot_q_sycl::apply/dot` with `sycl::reduce_over_group(sub_group)`
  (`mmvq.cpp:108,248-251`). This is exactly the "native weight layout per backend" idea fwe already
  has (`fwe/ARCHITECTURE.md` firewall 4).
- `esimd.hpp` (1,419), `fused-gemm-esimd.cpp` (1,779), `xmx-compat.hpp` (307): Intel "explicit
  SIMD" kernels (`[[intel::sycl_explicit_simd]]`, `simd<float, N>`, `block_load`) for the
  dequant-matvec and a `dpas` (XMX) fused GEMM; `xmx-compat.hpp` emulates `dpas` in software for
  debugging (`GGML_SYCL_XMX_EMULATION`, `docs/backend/SYCL.md:794`). Runtime knobs
  `GGML_SYCL_ENABLE_ESIMD`, `GGML_SYCL_MMID_ESIMD`, `GGML_SYCL_ENABLE_XMX_ESIMD`,
  `GGML_SYCL_XMX_*` (`ggml-sycl.cpp:112-127,449-469`).
- `sycl_hw.cpp:8-36`: a table from `gpu_arch` to family; `intel_gpu_arl_h` (Arrow Lake-H) is
  `GPU_FAMILY_IGPU_XE`, next to `mtl_h` and `lnl_m`.
- oneMKL BLAS is a hard link dependency (`CMakeLists.txt:234-239`), oneDNN optional but
  default-on for flash attention (lines 143-209), Level Zero API optional for allocation
  (lines 110-128, `GGML_SYCL_SUPPORT_LEVEL_ZERO_API`).

### 2.2 Compile model

`-fsycl` from `icpx` or open-source `clang++` (`CMakeLists.txt:7-18,99-103`). Default is JIT:
device code ships as SPIR-V and the Level Zero driver compiles it at load
("SYCL backend always runs on Level Zero running time", `docs/backend/SYCL.md:796`). AOT via
`-fsycl-targets=spir64_gen` and `ocloc -device <arch>` when `GGML_SYCL_DEVICE_ARCH` is set
(`CMakeLists.txt:255-290`), with two hard-won notes in the file: AOT ignores the ESIMD
`grf_size<256>` property, so the fork passes `-ze-opt-enable-auto-large-GRF-mode` (lines 256-264);
and the XMX tile sub-group size is **8 on Xe-HPG/ARL-H**, 16 on Xe-HPC/Xe2 (lines 288-300,
`arl-h` matched to `_sg 8`). `GGML_SYCL_SUPPORT_XMX=OFF` is the documented escape for iGPUs without
XMX (`SYCL.md:791`).

### 2.3 Dispatch

`ggml_sycl_mul_mat` (`ggml-sycl.cpp:5321-5420`) chooses among `dequantize_mul_mat_vec` (dmmv,
f16 activations), `mul_mat_vec_q` (Q8_1 activations), `mul_mat_q`, oneMKL/oneDNN GEMM, with
`GGML_SYCL_PRIORITIZE_DMMV` (line 462) and `GGML_SYCL_DISABLE_OPT` style toggles. The three
`can_use_*` predicates are at 5277-5320.

MoE (`GGML_OP_MUL_MAT_ID`, `ggml_sycl_mul_mat_id`, 5922-6000):

1. Decode (`ne12 == 1`): the **fused MMVQ fast path** `ggml_sycl_mul_mat_id_mmvq_fused`
   (5793), eligibility at 5766-5790 (f32 src1/dst, contiguous, `ids` I32, one id row, ne11 is 1
   or equal to the number of ids per token). This is the Intel analogue of the fork's CUDA
   `mul_mat_vec_q_moe`.
2. Prefill: a **device MoE schedule** `ggml_sycl_grouped_dequant_gemm_device`
   (`ggml_sycl_mul_mat_id_device_sched_eligible`, 5910-5920; call at 5949-5985), optionally
   through the XMX gather path, with a trailing kernel zeroing rows whose expert id is -1.
3. Fallback: copy `ids` to host (5987-5995, a blocking wait the graph code has to special-case,
   7238-7330), build `routed_row_src` per expert on the host (5880-5908), run per-expert GEMMs.

GLM ops: `ggml_sycl_op_gated_delta_net_fused_cache` (7048; ESIMD variant at
`gated_delta_net.cpp:8-60`, `S_v == 128`, 16-wide work-groups over state columns; column-blocked
SPMD kernel otherwise, history in `git log`: #32456, #31762, #32944), `ssm_conv` fusion with
ADD/SiLU (7113-7125), `dsv4_hc_pre/comb/post` (6389-6395), `lightning_indexer` (6398;
`lightning-indexer.cpp:147`, keys read as `sycl::half` and widened to float, 45-60), `TOP_K`
and `TOP_K_MASK` (6657-6660, 8051-8060, radix in `topk-radix.cpp`). All present; none proven
bit-equal to CUDA (the backend has no cross-backend bit test in-tree).

### 2.4 CI

`build-sycl.yml` runs on `ubuntu-26.04` with oneAPI Deep Learning Essentials 2026.2.0, oneDNN
2026.1 and the Level Zero SDK (lines 51-80); it builds and runs CPU-visible tests only (no Intel
GPU runner). `build-opencl.yml` is Windows-on-Arm Adreno only (lines 43-92). The fork therefore
has **no executed Intel GPU test either**.

### 2.5 What writing it directly would take (OpenCL C or SYCL to SPIR-V, loaded through Level Zero)

Facts:

- Level Zero accepts OpenCL-flavoured SPIR-V (`Kernel` execution model) in `zeModuleCreate`;
  GLSL/Vulkan `GLCompute` SPIR-V is rejected. Producers: `clang -target spir64` (OpenCL C) or
  `ocloc` (OpenCL C to SPIR-V or to a device binary) ([Rust Level Zero crate test notes](https://docs.rs/crate/ironaccelerator-levelzero/2.2.0/source/tests/dispatch.rs)).
  The loader is `libze_loader.so`, dlopen-able like `libcuda`.
- Intel's compute-runtime lists Arrow Lake as a supported integrated platform and states that
  production platforms expose OpenCL 3.1 and Level Zero 1.18; `.deb`s for Ubuntu 24.04 with
  `intel-ocloc`, `intel-opencl-icd` and IGC are the install path
  ([intel/compute-runtime](https://github.com/intel/compute-runtime),
  [latest release](https://www.github.com/intel/compute-runtime/releases/latest)). The NUCs run
  Ubuntu 24.04 kernel 6.8 (memory `project_inference_platform_core.md`), which is the validated
  stack ("validated on Ubuntu 24.04 LTS with stock kernel 6.8.0-48-generic", release page).
- The fork's OpenCL backend is prior art for the **kernel text**: 298 `.cl` files in
  `fork/ggml/src/ggml-opencl/kernels/`, including `gemv_moe_{q4_k,q6_k,q5_k,q4_0,...}_f32_ns.cl`,
  `gemm_moe_q4_k_q8_1_dp4a.cl`, `gemv_noshuffle_iq2_xs_f32.cl`, `gemv_noshuffle_iq3_xxs_f32.cl`,
  `gemv_noshuffle_iq4_xs_f32.cl` (listing in this doc's shell log). It detects Intel devices
  (`ggml-opencl.cpp:445-446`) and requires `cl_khr_subgroups` or `cl_intel_subgroups`
  (484-489). These kernels are tuned for Adreno; the math (dequant order, Q8_1 dp4a) is ggml's.
- Arrow Lake-H iGPU: Xe-LPG+ with XMX on H SKUs (Intel QRG, cited in section 0); the Core Ultra 5
  225H has 7 Xe cores (112 vector engines) at 2.2 GHz
  ([Tom's Hardware](https://www.tomshardware.com/pc-components/cpus/intel-launches-arrow-lake-mobile-family-with-core-ultra-200hx-and-200h-processors)).
  It shares the 64 GB LPDDR/DDR5 pool with the CPU; decode on it is bandwidth-bound exactly like
  the CPU path that serves Q2 experts from the NUCs today. The win is not FLOPs; it is taking the
  expert GEMVs off the P-cores so they can do network and scheduling, and (maybe) a better
  achieved fraction of DRAM bandwidth. **Measure before committing**: an OpenCL `clpeak`-style
  read-bandwidth test on the iGPU versus the measured 64-74 GB/s of the exact AVX-VNNI Q5_K
  kernel (memory `project_inference_platform_core.md`, NUC section).

What it takes, per kernel: an OpenCL C translation of the dp4a/Q8_1 GEMV is mechanical
(`sub_group_reduce_add`, `intel_sub_group_shuffle`, `dot(char4, char4)` is `cl_intel_dot` or a
manual multiply-add; OpenCL C has no `__dp4a`, so write the four products and adds explicitly:
exact integers, same result). The float epilogue (`d * d8 * sumi` chains, softmax `exp`) is
where rounding is decided; OpenCL's `-cl-fast-relaxed-math` must stay **off** and `fma()` must be
written explicitly where fwe-core's reference uses it (OpenCL C contracts `a*b+c` only when
`#pragma OPENCL FP_CONTRACT ON`; default is implementation-defined, so pin it with the pragma
OFF and explicit `fma()`). SYCL device code instead of OpenCL C buys sub-group templates and
`sycl::ext::oneapi::bfloat16`; it costs a `clang++ -fsycl` toolchain in CI and the dpct-style
dependency on Intel's LLVM. For `extern "C"`-style kernels loaded by a Rust host, OpenCL C to
SPIR-V via plain upstream `clang -target spir64 -cl-std=CL3.0` is the smaller dependency.

---

## 3. Warp size, launch bounds, flags: the port checklist

| Concern | CUDA (fwe today) | HIP gfx1151 | HIP CDNA | Intel L0 |
|---|---|---|---|---|
| Lanes | 32 | 32 (wave32 default, `common.cuh:471-477`) | 64 | sub-group 8/16/32 chosen per kernel (`reqd_sub_group_size`), ggml uses 16 |
| Shuffle mask | 32-bit `_sync` | `_sync` via `HIP_ENABLE_WARP_SYNC_BUILTINS`, mask type 64-bit | same | `sub_group_shuffle*`, no mask |
| Float warp reduce | `shfl_down` ladder (fwe) / `shfl_xor` (fork) | fork: DPP tree (`common.cuh:570-601`), different association | same | `sub_group_reduce_add`: order unspecified by the spec |
| int8 dot | `__dp4a` | `__builtin_amdgcn_sudot4` | `sdot4` | manual 4 MACs or `cl_intel` dot; exact either way |
| f16 bits to f32 | PTX `cvt.f32.f16` (fwe `qwen35_gemv.cu:35-39`) | `__half2float` | same | `vload_half` / `as_half` |
| Contraction | `--fmad=true` default; fork adds `-use_fast_math` | clang `-ffp-contract=fast` default, no fast-math unless asked | same | `FP_CONTRACT` pragma, default implementation-defined |
| FTZ, div, sqrt | fork: FTZ on, approx div/sqrt (fast-math); fwe: off | CI log: `daz_opt_off`, `correctly_rounded_sqrt_on`, `unsafe_math_off` | same | default IEEE unless `-cl-fast-relaxed-math` / `-cl-denorms-are-zero` |
| `exp`, `rcp` | fork golds use MUFU tables (plan §2 item 1, k3s `mufu_tables.cu`) | `ocml` `__expf` is a different polynomial | same | IGC `native_exp` vs `exp` differ |
| Launch bounds | `__launch_bounds__(threads, minBlocks)` | same syntax, second arg semantics differ (**unverified**) | same | `reqd_work_group_size` attribute |
| Runtime compile | NVRTC (`nvrtc.rs`) | hipRTC, separate lib since ROCm 7.0 | same | `clang -target spir64` offline, or `zeModuleCreate` from SPIR-V at load (driver JIT); AOT via `ocloc` |

The last three rows are the exactness problem in one place: **a kernel text that is bit-equal to
CUDA fast-math golds cannot also be bit-equal on AMD or Intel without emulating MUFU tables and
FTZ in software**, which the fork already did once for CPU (plan: `g53exact.h`, `mufu_emu.h`,
`f53q.cpp`). The reverse direction is cheap: a kernel written with `fma()`, `__fmul_rn`-class
operations, IEEE `exp` and no FTZ gives the same bits on all three vendors wherever the
reduction order is fixed in the source (as fwe-core's reference already requires).

---

## 4. Recommended crate layout

Follows `fwe/ARCHITECTURE.md` firewalls and `AGENTS.md` §2 (one OS-boundary crate per vendor,
`fwe-core` untouched by vendor code).

```
crates/
  core/                 unchanged: WeightFormat, reduction-order reference, DeviceCapabilities,
                        RowSliceBackend (backend.rs:10,164). Add nothing vendor-specific.
  backend-gpu-kernels/  NEW, no_std-free, no deps: the kernel *sources* as include_str! units plus
                        one `fwe_device.h` that defines FWE_WARP, fwe_shfl_down, fwe_f16_to_f32,
                        fwe_fma for CUDA/HIP (same .cu text) and the OpenCL C mirror (.cl text).
                        Host-side table of kernel names and launch geometry. Tests: parse-only.
  backend-cuda/         existing: libcuda + libnvrtc RAII, loads the .cu units.
  backend-hip/          NEW: safe RAII over libamdhip64 (hipModuleLoadData, streams, events,
                        hipHostMalloc coherent, hipMallocManaged probe) + libhiprtc, same shape
                        as backend-cuda/src/{sys,raii,nvrtc,state}.rs. Compiles the *same* .cu
                        units with `--offload-arch=gfx1151`. `fwe verify-hiprtc` with no GPU.
  backend-l0/           NEW: safe RAII over libze_loader (zeInit, zeDeviceGet, zeContextCreate,
                        zeModuleCreate(SPIRV), zeKernelCreate, zeCommandList*, zeMemAllocShared
                        for the unified pool). Kernel text is the .cl mirror compiled to SPIR-V
                        by `clang -target spir64` at pack time (committed .spv per kernel set) or
                        by the driver at load; `fwe verify-l0` with no GPU = SPIR-V validation
                        (spirv-val) of every unit.
  runtime/              unchanged contract: plans against DeviceCapabilities, dispatches through
                        RowSliceBackend. Gains one more variant in the match ladder the plan
                        already flags as a smell (§11): extract the engine trait first.
```

Why one shared kernel-source crate: the fork's whole HIP strategy is "same source, vendor
header" (`ggml-hip/CMakeLists.txt:66-74` + `vendors/hip.h`), and it works because CUDA C++ and
HIP C++ are the same language. fwe's kernels are already `extern "C" __global__` loops with no
host glue (`fwe/crates/backend-cuda/kernels/README.md`), so the header trick costs one file.
OpenCL C is not the same language, so the Intel mirror is a second text per kernel, kept next to
the first so a reviewer sees both diffs in one PR; the golden-row test in fwe-core is what proves
they agree.

Why not SYCL for the Intel host: the Rust host would have to call into C++ (`sycl::queue`,
`sycl::buffer`), breaking "zero C++ host orchestration" (`AGENTS.md` §2, backend-cuda). Level Zero
is a C API with the same shape as the CUDA driver API, which is what `backend-cuda` already
wraps.

What to borrow from the fork regardless of path:

- `vendors/hip.h:3,14` (warp-sync builtins on, 64-bit mask type) and `:196-264` (family macros),
  for `fwe_device.h`.
- `quants.hpp:24-373` reorder layouts as the Intel native weight layout (16-lane stripes).
- `mmvq.cu:1636-1693` batch-invariance rule (one-warp MoE kernel for every width, dense in
  chunks of four columns) — this is a contract rule in the plan (§3 "a token's bytes do not depend
  on what shares its batch") and should be in `fwe-core`, not per backend.
- `mmq.cuh:1120-1127` note on AMD block scheduling for MoE grids (rows innermost).
- `dsv4-hc.cu:232,416-419` as the model for pinned rounding (`__fmul_rn`/`__fadd_rn`).

---

## 5. Kernel list per backend for GLM decode, ordered by what unblocks a first token

Shapes from `fwe/docs/spec/glm-5.3-flash/SPEC.md`: hidden 4096 (§1), 4-stream mHC residual
(16384) (§2 line 43), KDA 64 heads x 128 with conv kernel 4 (§3.3), MLA q_lora 1536, kv_lora
512, 64 heads x 256 nope, no rope (§3.4), indexer 32 heads x 128, top-k 2048 in pools of 4
(§3.4), dense FFN 12288 on layers 0-2 (§3.5), 288 experts x 2048 top-8 plus one shared 2048
(§3.6, §8.1), vocab 154,880 (§1).

Production quant types: Spark `UD-Q2_K_XL` (experts IQ2_XS / IQ3_XXS / IQ4_XS), GH200
`UD-Q4_K_XL` (Q4_K / Q6_K / Q8_0 and bf16 islands) (plan §2 items 5 and 8; brief lines 122,
151). The inventory step G1 is the authority on which types really occur; the list below covers
the union the task named.

Order (each step is one PR per backend; a "first token" needs 1-7; MoE at 8 makes it the real
model; 9-12 complete the decoder):

| # | Kernel | Why this position | CUDA (exists?) | HIP | Intel L0 |
|---|---|---|---|---|---|
| 1 | `quantize_q8_1` (activation to Q8_1, per 32, `half2(d, sum)`) | every dp4a GEMV needs it; one warp-reduce defines the first rounding point | fork `quantize.cu:118-169`; fwe has none (f32 activations) | same text | `.cl` mirror, `sub_group_reduce_max/add` replaced by an explicit 16-lane tree so the order is fixed |
| 2 | dense GEMV Q8_0 (embedding, `lm_head` when Q8_0, hc projection if quantised) | simplest dot (`vec_dot_q8_0_q8_1_impl`, `vecdotq.cuh:246`); proves the GEMV skeleton, K=1..8 columns | fwe `fwe_gemv_q8_0_k_col` (f32 order); fork `mmvq.cu:744` | same text | `.cl` |
| 3 | dense GEMV Q4_K, Q6_K | GH200 attention/dense weights; `vec_dot_q4_K_q8_1_impl_vmmq` 509, `vec_dot_q6_K_q8_1_impl_mmvq` 628; Q6_K TMA path is NVIDIA-only (`mmvq.cu:1060`) and is skipped | fwe has f32-order versions (450, 612) | same text | `.cl` (fork OpenCL has `gemv_noshuffle_q4_k_f32`, `q6_k` as layout prior art) |
| 4 | RMSNorm, mHC pre/comb/post (`dsv4-hc`: sigmoid+eps, 2*sigmoid, Sinkhorn 20 iters, combine) | first layer input; the fork pins rounding here with `_rn` intrinsics (`dsv4-hc.cu:232,416-419`), the template for all three vendors | fwe `fwe_hc_extract_and_scale_silu`, `fwe_hc_gates_mean_and_alpha` are Qwen4's different HC (plan G3a warns not to bend it); fork `dsv4-hc.cu` 538 lines | same text | `.cl` |
| 5 | KDA recurrence, decode form (token-sequential, `S_v=128`, per-channel `A_log`/`dt_bias`, lower-bound sigmoid gate, L2 norm, gated RMSNorm) + depthwise conv k=4 with SiLU | 34 of 45 layers; first token runs 34 of these | fork `gated_delta_net.cu:44-360`, `ssm-conv.cu`; fwe `fwe_gdn_recurrent_step` (545) is Qwen's scalar decay (plan G3b) | same text; launch bounds in `FWE_WARP` | `.cl`; fork SYCL `gated_delta_net.cpp` column-blocked kernel (#32456) is the closest reference for a 16-lane layout |
| 6 | MLA decode attention (NoPE, latent cache 512, absorbed `k_b`, 64 heads x 256) + `top_k_mask` apply | 11 DSA layers; needed before any indexer because the first few tokens have fewer than 2048 keys and select everything | fwe `fwe_gqa_decode_*` are GQA, not MLA; fork `fattn-*` (MLA via DKQ 576/DV 512 tile instances) | fattn tiles have 8 HIP guards (`fattn-tile.cuh`); write a small decode-only MLA kernel instead | `.cl` decode-only |
| 7 | dense FFN GEMVs (layers 0-2, 12288) with clamped SwiGLU (gate max 10, up in [-10,10]) + the shared expert (2048) | completes layers 0-2 and the shared path of every MoE layer | fwe `fwe_swiglu_mul_in_place` lacks the clamp; fork `ggml_swiglu_clamp` | same | same |
| 8 | **MoE one-warp GEMV** (`mul_mat_vec_q_moe`, batch-invariant: one warp per token, 8 experts, gather by `ids`, weighted reduction) for IQ2_XS, IQ3_XXS, IQ4_XS (Spark) and Q4_K, Q6_K (GH200) | the real model; 42 layers x 8 experts; this is the kernel the expert bank feeds | fork `mmvq.cu:1270-1520`, dots `vecdotq.cuh:1146,1235,1420` with grids from `ggml-common.h:524,627,1017`; fwe has no MoE device kernel (routed experts run on CPU, `fwe/crates/runtime/src/qwen4_model.rs:719-760`) and **no IQ2_XS anywhere** (plan §2 item 5) | same text; `mmq.cuh:1120` scheduling note applies to any MoE grid on AMD | `.cl`; the fork SYCL fused MMVQ MoE (`ggml-sycl.cpp:5766-5800`) and OpenCL `gemv_moe_*_f32_ns.cl` show the gather-by-id layout |
| 9 | router: sigmoid, +bias, top-8 (fwe's tie policy), normalise, x2.5 | needed with 8; tiny, but its top-k must use fwe's one documented order (plan §2 item 11) | fwe `moe_route_top_k` (CPU); fork `topk-moe.cu` | same | same |
| 10 | lightning indexer: pooled keys (k-pool 4, LayerNorm-with-bias keys, tail carry), ReLU-sum score over 32 heads x 128, then **top-k 512 groups** | DSA layers once context exceeds 2048 tokens; decode scores all pooled groups each step | fork `lightning-indexer.cu` (MMA `half2` path, 765 lines) and `top-k.cu` (radix/bitonic, CUB); fwe `fwe_qsa_indexer_score` (464) is Qwen4's pooled scorer, f32 | WMMA path exists for RDNA3 (`:554`); a plain f32 one-warp-per-group scorer is the exact and portable choice (and is what fwe's kernel already is) | `.cl` f32 scorer; top-k as a two-pass radix select written once in fwe-core order |
| 11 | `lm_head` GEMV over 154,880 rows (Q8_0 or Q6_K) + argmax/sampling prep | last op of the first token; large but it is kernel 2 or 3 again at a different shape | fwe `fwe_gemv_*` | same | same |
| 12 | MTP / NextN block (layer 45, fork-only reference) | speculative decode; after exact single-token parity | fork only (plan G9) | same | same |

Out of scope for decode but needed for prefill and listed so the layout anticipates them: MMQ
tiles (fork `mmq.cuh`, MFMA/WMMA/dp4a variants; on gfx1151 the `rdna3_5` config), chunked KDA
(`gated-delta-net-mma.cu`, WMMA on RDNA3), flash attention tiles. The plan's B12/B13 cover CUDA;
AMD and Intel prefill can start on the one-token kernels looped over columns (correct, slow) and
be tuned after the decode numbers exist.

---

## 6. Decisions this doc puts to Haley (one at a time, as the plan requires)

1. **Which arithmetic do the AMD and Intel crates compute in?** Options: (a) the fork's CUDA
   fast-math order (requires software MUFU/FTZ emulation on AMD/Intel; the CPU already did this
   once, so it is possible, but it is exactly the dual-path the rules forbid if CUDA keeps
   hardware MUFU); (b) one pinned IEEE order written into `fwe-core` (`fma`, round-to-nearest,
   IEEE `exp`, no FTZ, fixed reduction trees), used by **all** GPU backends including a rewritten
   CUDA path, with fork parity demoted to a top-1/KL check; (c) per-vendor "parity with the
   fork's own build on that vendor" (three gold sets, three arithmetics, no cross-box
   invariance). Recommendation: (b). It is the only option under which "which box computed a row"
   stops mattering (plan §3 rule 2), which is the premise of a multi-vendor cluster runtime. Cost:
   the M2 plan's "re-host the fork kernels" shortcut no longer gives free parity with production
   golds; it gives a one-time cross-check instead.

2. **First AMD target is gfx1151 on Ubuntu 26.04 with a ROCm 7.2.x userspace in a container.**
   Confirm that the kernel-7.0 in-tree `amdgpu`/KFD works with that userspace before any kernel
   PR; it is a 15-minute test on the box (`rocminfo`, `hipMallocManaged` probe, a 1 GB
   device-to-device copy for bandwidth). Also shrink the BIOS GPU carve-out so the 192 GB is one
   pool.

3. **Intel is OpenCL C to SPIR-V over Level Zero, not SYCL**, for the host-firewall reason in
   section 4. Confirm, and confirm the NUC iGPU bandwidth test comes before the first kernel.

---

## Appendix A. Files read

Fork (`~/repos/llama-fork-bankinv`, `028082ef8`): `ggml/src/ggml-hip/CMakeLists.txt`;
`ggml/src/ggml-cuda/{vendors/hip.h, common.cuh, CMakeLists.txt, mmq.cuh, mma.cuh, mmvq.cu,
vecdotq.cuh, quantize.cu, gated_delta_net.cu, gated-delta-net-mma.cu, lightning-indexer.cu,
top-k.cu, dsv4-hc.cu, ssm-conv.cu, mmid.cu, ggml-cuda.cu}`; `ggml/src/ggml-sycl/{CMakeLists.txt,
ggml-sycl.cpp, mmvq.cpp, quants.hpp, quantize.hpp, gated_delta_net.cpp, lightning-indexer.cpp,
esimd.hpp, sycl_hw.cpp, presets.hpp, dpct/helper.hpp}`; `ggml/src/ggml-opencl/{kernels/,
ggml-opencl.cpp}`; `ggml/src/ggml-hrx/`; `ggml/CMakeLists.txt`; `docs/build.md`,
`docs/backend/SYCL.md`; `.github/workflows/{build-cuda-ubuntu.yml, hip-quality-check.yml,
ci-self-hosted-hrx.yml, build-sycl.yml, build-opencl.yml}`; GitHub Actions run history of
`xerootg/llama.cpp` via `gh run list` / `gh run view --log` (run 50437009527, job 155623954238;
run 50437009432).

fwe (`~/repos/fwe-engine`, `da59cc9`): `ARCHITECTURE.md`, `AGENTS.md`,
`crates/backend-cuda/{kernels/README.md, kernels/qwen35_gemv.cu, kernels/qwen35_state.cu,
src/nvrtc.rs, src/lib.rs}`, `crates/core/src/backend.rs`, `crates/runtime/src/qwen4_model.rs`,
`crates/cli/src/main.rs:1612-1644`, `docs/spec/glm-5.3-flash/SPEC.md`.

Notes: `fwe-notes/docs/glm-on-fwe-plan-2026-12-18.md` §§1-3, 5, 11;
`glm-on-fwe-baseline-brief.md`; memory files `project_evo_x5_pro.md`,
`project_inference_platform_core.md`, `project_gpu_node_4060ti.md`,
`project_glm_distributed_10gbe.md`; `~/.claude/skills/owner-rust-style/SKILL.md`.

## Appendix B. Web sources

- AMD ROCm on Radeon/Ryzen Linux compatibility (7.2.1, gfx1151, Ubuntu 24.04.4):
  https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/compatibility/compatibilityryz/native_linux/native_linux_compatibility.html
- HIP RTC programming guide (ROCm 7.2.4; separate library since 7.0; `--offload-arch`):
  https://rocm.docs.amd.com/projects/HIP/en/docs-7.2.4/how-to/hip_rtc.html
- `hipMallocManaged` unsupported report on gfx1151 (WSL context, unverified natively):
  https://github.com/andweng/wsl-rocm
- ROCm HRX system (early access, Loom): https://github.com/ROCm/hrx-system ;
  https://phoronix.com/news/AMD-ROCm-HRX-Loom-0.1
- clang: `-ffp-contract` default `fast` for CUDA and HIP, `fast-honor-pragmas` deprecated:
  https://lists.llvm.org/pipermail/cfe-commits/Week-of-Mon-20240819/612419.html ;
  https://llvm.googlesource.com/llvm-project/clang/+/refs/heads/main/test/CodeGenCUDA/fp-contract.cu
- nvcc `--use_fast_math` implies `--ftz=true --prec-div=false --prec-sqrt=false --fmad=true`
  (NVIDIA staff quoting `nvcc --help`):
  https://forums.developer.nvidia.com/t/how-does-use-fast-math-affect-division-precision-in-cuda/355548 ;
  https://docs.nvidia.com/cuda/cuda-c-best-practices-guide/nvcc-compiler-switches.html
- Intel Core Ultra 200H/200U quick reference (Xe-LPG+, XMX on H SKUs):
  https://cdrdv2-public.intel.com/842536/Intel%20Core%20Ultra%20200H%20and%20200U%20Series%20Processors%20-%20Quick%20Reference%20Guide%20v1.1.pdf
- Core Ultra 5 225H iGPU: 7 Xe cores, 2.2 GHz:
  https://www.tomshardware.com/pc-components/cpus/intel-launches-arrow-lake-mobile-family-with-core-ultra-200hx-and-200h-processors
- Intel compute-runtime (Arrow Lake supported, OpenCL 3.1 / Level Zero 1.18, Ubuntu 24.04 debs):
  https://github.com/intel/compute-runtime ; https://www.github.com/intel/compute-runtime/releases/latest
- Level Zero takes OpenCL-style SPIR-V from `ocloc` or `clang -target spir64`:
  https://docs.rs/crate/ironaccelerator-levelzero/2.2.0/source/tests/dispatch.rs
