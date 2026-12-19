# 03. Exactness across vendors: what "bit for bit" can mean on AMD and Intel

Written Saturday 2026-12-19 from source reads only. Nothing in this file was run on a GPU. Every claim
cites a file:line in `~/repos/llama-fork-bankinv` (fork, main `028082ef8`), `~/repos/fwe-engine`
(`origin/main` `6b2c0f9`), `~/repos/kimi-k3-spark` (`f1c047a`) or a URL. Anything not read from one of
those is marked **unverified**. Box names only; no addresses.

Inputs: the plan (`docs/glm-on-fwe-plan-2026-12-18.md` §2 corrections 1-2, §3 "one exactness
contract, two stages", §5 rows B4-B6, §11 rules), the G2 ISA finding (`docs/glm-ref-data/g2-isa/`,
`glm-on-fwe-log.md:28-29`), `fwe-engine/ARCHITECTURE.md` "Exactness Contract", `AGENTS.md` §1-2, and
the kimi-k3-spark exactness record (`tools/bitexact/`, `tools/exacttp/`, `tools/glm53/g53exact.h`,
`docs/EXACT_TENSOR_PARALLEL.md`).

## 0. Short version

1. **There is no such thing as "the fork's order". There are at least four, and fwe already holds one
   of them.** ggml CPU NEON (fwe-core `ggml_dot`, M1 parity), ggml CPU AVX2 (differs from NEON for every
   K and IQ type and 643 of 645 Q8_0 tensors: `fwe-engine/docs/spec/glm-5.3-flash/README.md:67-86`),
   ggml CUDA with `-use_fast_math` (production bytes; `g53exact.h`, `SPEC-q5k.md`), and ggml SYCL
   (16-lane sub-groups, true division, `reduce_over_group`; §3 below). A fork HIP build would be a
   fifth. `ARCHITECTURE.md`'s sentence "every backend reproduces fwe-core's deterministic reduction
   order bit-for-bit" is only true when fwe-core carries the order that backend implements, so
   fwe-core needs **named** orders (§2), not one.
2. **A HIP build of the fork's kernels does not reproduce the CUDA order, and no flag makes it.** Four
   independent causes, each enough on its own: the HIP CMake has no fast-math flag while the CUDA
   build has `-use_fast_math` (§1.1); the HIP `warp_reduce_sum` is a DPP/swizzle tree, not the xor
   butterfly (§1.3); the RDNA3.5 parameter table gives one warp per row where the GB10 runs four
   (§1.4); and the fused-multiply decisions are made by two different compiler backends (§1.2). Wave
   size is the one thing that is *not* a problem: gfx1151 is wave32 by default and HIP does not even
   offer wave64 on gfx10+ (§1.5), so `-mno-wavefrontsize64` is moot.
3. **CUDA-order on non-NVIDIA silicon is possible but has a price, and it is already proven once.**
   `tools/bitexact/sycl/k3x` reproduces the GB10's expert FFN bit for bit on an Intel Arc iGPU with
   explicit `fma`, contraction off, FTZ by hand and 2 GiB of MUFU lookup tables (§4.1). It ran at
   0.7 ms per expert where the exact AVX-VNNI CPU kernel ran at 0.29-0.40 ms
   (`memory/project_inference_platform_core.md:114-115`). Nothing beyond expert GEMV + activation has
   ever been certified on a non-NVIDIA GPU, and nothing at all on AMD.
4. **Recommendation (§4.3): one gold set per arithmetic order, not per box, and the order id in every
   digest line and canary row.** Spark and GH200 share the CUDA order today (both resolve to four
   warps) and so share golds. The Halo box gets its own native HIP order and its own golds unless it
   is asked to play the exact-TP "partner" role (`EXACT_TENSOR_PARALLEL.md` §0-2), in which case it
   emulates the owner's order and pays for it. Cross-box bit equality between *native* Spark CUDA and
   *native* Halo HIP is not achievable and should not be a goal.
5. **The NUC iGPU question is upside down.** The one exact kernel measured on an Arc iGPU was slower
   than the exact CPU kernel on the same NUC, and the exact AVX-VNNI Q5_K GEMV reaches 81-90 % of the
   NUC's DRAM streaming ceiling (`tools/exacttp/RESULT.md:1-10`). A Level Zero backend for the NUCs
   must first show it beats that number; otherwise "bare metal on Intel" means the CPU (§5.2).

## 1. Can a HIP build of the fork's kernels reproduce the CUDA order bit for bit? No.

The fork's HIP backend is the CUDA source compiled by clang for AMDGPU: `ggml/src/ggml-hip/CMakeLists.txt:58-74`
globs `../ggml-cuda/*.cu` and the template instances and compiles them as HIP. Every difference below is
therefore a difference in *compilation or in `#ifdef GGML_USE_HIP` branches of the same source*, not in
a separate implementation.

### 1.1 Fast math: present on CUDA, absent on HIP

- CUDA: `ggml/src/ggml-cuda/CMakeLists.txt:195` sets `-use_fast_math`. nvcc documents it as
  implying `--ftz=true --prec-div=false --prec-sqrt=false --fmad=true`
  ([nvcc manual](https://docs.nvidia.com/cuda/cuda-compiler-driver-nvcc/index.html), §`--use_fast_math`).
  The SASS reads confirm it: every FADD/FMUL/FFMA carries `.FTZ`, `1.0f/x` is `MUFU.RCP` with no
  Newton step, `roundf` is `FADD.RZ` plus truncation (`kimi-k3-spark/tools/exacttp/SPEC-q5k.md` §0, §2;
  `tools/bitexact/SPEC.md` §0, §2).
- HIP: `ggml/src/ggml-hip/CMakeLists.txt` contains no `-ffast-math`, `-fgpu-flush-denormals-to-zero`,
  `-ffp-contract` or `-fgpu-approx-transcendentals` (whole file read; the only flags are the debug
  `-g -Xarch_device -O2` at :15 and the optional `-Rpass-analysis ... --save-temps` at :113). The
  MUSA sibling does pass `-ffast-math ... -fmusa-flush-denormals-to-zero`
  (`ggml/src/ggml-musa/CMakeLists.txt:50`), which shows the maintainers treat it as a per-vendor
  choice and chose nothing for HIP.

What that changes in GLM's own kernels (the calls are plain `expf`, `rsqrtf`, `sqrtf`, `1.0f / x`,
which `-use_fast_math` lowers to approximations on CUDA and clang lowers to OCML library calls on HIP):

| op | fork call sites (CUDA source, shared by HIP) | CUDA under `-use_fast_math` | HIP as built |
|---|---|---|---|
| reciprocal | `dsv4-hc.cu:16,30,83`; `topk-moe.cu:54,339`; `softmax.cu:133,195,269` | `MUFU.RCP` (table hardware op, `SPEC-q5k.md` §0) | IEEE division (OCML `__fdividef`/division at 0 ulp per the [HIP math API](https://rocm.docs.amd.com/projects/HIP/en/latest/reference/math_api.html)) |
| exp | `dsv4-hc.cu:78,139,191,233,420`; `topk-moe.cu:44,73`; `gated_delta_net.cu:142,206,209,234,266`; `softmax.cu:116,130,185,190`; `fused-small.cu:19`; `unary.cuh:99,113` | fast `ex2.approx`-based `__expf` (nvcc `-use_fast_math` rewrites `expf`) | OCML `expf`, 1 ulp (same page; `__expf` would be 6 ulp but is not what the source calls) |
| rsqrt | `norm.cu:44,96,205,247,390,436`; `gated_delta_net.cu:39` | `MUFU.RSQ` approximation | OCML `rsqrtf`, 1 ulp |
| sqrt | `gated_delta_net.cu:431,512` | approximate (`--prec-sqrt=false`) | OCML `sqrtf`, 1 ulp |
| denormals | every FADD/FMUL/FFMA | flushed (`.FTZ`) | **IEEE by default on gfx9+**: clang's own test says "for AMDGCN target with fast FMAF (e.g. gfx900), it has ieee denormals by default and preserve-sign when ... `-fgpu-flush-denormals-to-zero`" ([flush-denormals.cu](https://llvm.googlesource.com/llvm-project/clang/+/refs/heads/main/test/CodeGenCUDA/flush-denormals.cu)) |

The hardware special functions differ too: `MUFU.RCP/EX2/RSQ` on NVIDIA and `v_rcp_f32`/`v_exp_f32`/
`v_rsq_f32` on AMD are both "about 1 ulp" table instructions with different tables. The kimi-k3-spark
work had to emulate NVIDIA's from exhaustive dumps: `rcp.bin` 2^23 entries (32 MiB), `ex2p.bin` and
`ex2n.bin` about 1 GiB each (`tools/bitexact/mufu/mufu_emu.h:1-8`). An AMD build that wants the CUDA
value of `exp` therefore cannot call *any* exp; it gathers from those tables. The reverse (CUDA
wanting AMD's `v_exp_f32`) would need AMD tables that do not exist yet (§5.1 item 3).

### 1.2 Contraction: both compilers fuse, but not the same multiplies

- nvcc: `--fmad=true` by default (same manual). clang: `-ffp-contract` defaults to `fast` for CUDA and
  HIP ([PR #105746](https://lists.llvm.org/pipermail/cfe-commits/Week-of-Mon-20240819/612419.html),
  which also deprecates `fast-honor-pragmas` into an alias of `fast`).
- Which `a*b + c` becomes one `fma` is decided per expression by each backend's instruction selection.
  The Q5_K spec marks every such site "**SASS**" because the C++ leaves it open (`SPEC-q5k.md` §0:
  "Where the C++ leaves the order to the compiler (`+=` of a product, `a*b - c*d`), the SASS decides").
  `vec_dot_q8_0_q8_1_impl` returns `d8_0*d8_1 * ((T) sumi)` (`vecdotq.cuh:257`); `vec_dot_iq2_xs_q8_1`
  returns `d * sumi` after `__half2float(bq2->d) * __low2float(...)` (`vecdotq.cuh:1179-1181`); the
  MMVQ accumulation is `tmp[j][i] += vec_dot(...)` (one `fma` on the GB10, written as
  `a = fma(d.d, float(d.s), a)` in `g53exact.h:137`). Whether AMDGPU's selector forms the same fma at the
  same place is unknowable from source; the G2 finding is the same phenomenon on CPUs ("GCC fuses
  different multiplies into adds", spec README:78-79).
- The control experiment shows the cost of guessing wrong: the same products in a different association
  differ in 4,924 of 8,192 rows by 1-2 ulp (`tools/exacttp/RESULT.md:35-37`).

Consequence: a HIP (or SYCL) kernel that must equal CUDA bits has to be written with contraction **off**
and every fused site spelled as `fma(...)`, as `g53exact.h:6-9` (`#pragma float_control(precise, on)`,
`#pragma clang fp contract(off)`) and `k3x_math.h:1-4` do. The fork's shared `.cu` source cannot be
compiled that way without changing results on CUDA too, so "a HIP build of the fork's kernels" is the
wrong artifact. fwe's own `extern "C" __global__` kernels (`crates/backend-cuda/kernels/README.md:1-11`)
are the right one: fwe owns the text.

### 1.3 Warp reductions: the HIP path is a different tree

`warp_reduce_sum_impl` (`ggml/src/ggml-cuda/common.cuh:573-608`) has two bodies:

- CUDA: `for (offset = width/2; offset > 0; offset >>= 1) x += shfl_xor(x, offset)` (:603-606): the xor
  butterfly 16, 8, 4, 2, 1 that `SPEC-q5k.md` §2 and `g53exact.h:144-145` reproduce.
- HIP (`#if defined(GGML_USE_HIP)`, :574-601): `quad_perm 1032`, `quad_perm 2301`, `row_half_mirror`,
  `row_ror_8`, then for width 32 `x + swizzle swap16` (:577-597). Same sum mathematically, different
  association, different `f32` bits. It is used for the `block_q8_1` sum (`quantize.cu:158-160`, which
  Q4_K/Q5_K/Q6_K dots read as `ds.y`) and for the row reduction of every MMVQ output (`mmvq.cu:998-1001`).
- `warp_reduce_max` is the generic xor loop on both (`common.cuh:675-680`), so `amax` and `d` agree.
- The prefix sum used by top-k also forks: DPP `row_shr` steps plus `permlanex16`/`readlane` on RDNA
  (`common.cuh:686-711`) versus `shfl_up` (:712-719).

A HIP kernel written by fwe can use `__shfl_xor` with the CUDA tree, so this is a reason the *fork's*
HIP build cannot match, not a reason a HIP backend cannot.

### 1.4 Launch geometry: one warp per row on RDNA3.5, four on the GB10

`get_device_table_id()` maps `RDNA3_5` to `MMVQ_PARAMETERS_RDNA2` (`mmvq.cu:115-116` device, `:142-143`
host). `calc_nwarps` has branches for GENERIC/Pascal, GCN, RDNA4, RDNA3_0, RDNA1, GB10 and Orin and
ends in `return 1;` (`mmvq.cu:518-668`); there is no RDNA2 branch, so gfx1151 runs **one** warp per
output row. The GB10 table falls back to GENERIC, which is 4 warps at `ncols_dst` 1-4 (`:519-536`,
`:644-646`), and production pins that by `GGML_CUDA_BATCH_INVARIANT=1` so the 8-warp `halve_iters`
promotion (`:647-660`) is never taken (`SPEC-q5k.md` §1, dump `q5k-4096x8192-nobi` differs). A 1-warp
partition of K is a different reduction tree from a 4-warp one by construction (`RESULT.md` control).

This also settles a question for fwe-core: the warp count is part of the order and must be a constant of
the named order (four), never read from a device table.

### 1.5 Wave size: not a problem, and `-mno-wavefrontsize64` is moot

- gfx10/11/12 default to wave32; gfx9 to wave64 (clang test
  [amdgpu-wavefront-size-from-subarch.cl](https://llvm.googlesource.com/llvm-project.git/+/refs/heads/main/clang/test/CodeGenOpenCL/amdgpu-wavefront-size-from-subarch.cl)).
  gfx1151 is RDNA3.5 (`common.cuh:128`; the EVO-X5 memory file names it gfx1151).
- The fork already assumes it: `ggml_cuda_get_physical_warp_size()` is 64 only for `__GFX8__`/`__GFX9__`
  and 32 otherwise (`common.cuh:471-476`), so lane geometry (`threadIdx.x` as the 32-lane K partition,
  `shfl` width 32) is the CUDA geometry on gfx1151 without any flag.
- Wave64 cannot be forced on gfx10+: clang only warns on `-mwavefrontsize64` there because "the HIP
  runtime does not support wave64 on gfx10+"
  ([PR #140185](https://lists.llvm.org/pipermail/cfe-commits/Week-of-Mon-20250707/728529.html)).
- The caveat is the other direction: a future CDNA or GCN AMD box would be wave64 and a HIP kernel that
  wants the 32-lane tree must then split the wave in software (two 32-lane half-waves) rather than take
  the physical 64. Make width 32 a constant of the order, not `warpSize`.

### 1.6 Matrix units and attention: a separate, probably irreducible, difference

Where the fork uses a matrix unit the accumulation order is inside the hardware and undocumented on
both vendors: the chunked KDA prefill (`gated-delta-net-mma.cu:65-74` chooses 16x16 accumulator tiles
on HIP versus 16x8 on CUDA, `:80-113` loads differently for MFMA), the lightning indexer's `half2` MMA
(`lightning-indexer.cu:109,136-139`, plan correction 10), and flash attention, which picks different
kernels on AMD (`fattn.cu:211,224,310,442,844-872`: `amd_mfma_available`, `amd_wmma_available`
branches). These are "same bits" only by accident. The plan already keeps prefill golds separate from
decode golds for this reason (correction 10, B13); across vendors the same split applies, and
cross-vendor equality of *prefill* bits is not worth pursuing. Decode-path ops (one token, no matrix
unit) are where equality is realistic.

### 1.7 What is the same

Integer work is exact everywhere and order-free: `dp4a` is `__builtin_amdgcn_sudot4` on RDNA3+
(`common.cuh:889-890`), `__dp4a` on NVIDIA (:915), a software loop in SYCL (`dpct/helper.hpp:1859-1868`);
`half` to `float` is exact and `float` to `half` is RNE on all three. Dequantised rows and quantised
activation bytes were identical across x86 and NEON (spec README:75-76) and will be here too. The whole
problem is the `f32` folding of scales and the reductions.

## 2. How fwe-core should name reference orders, and what fixtures gate each

### 2.1 Name the arithmetic, not the architecture

The G2 finding shows `cfg(target_arch)` is the wrong key: the x86 and NEON *builds of the same source*
disagree, and the M1 reference is "NEON" only because the parity box is aarch64 (spec README:81-83).
An order is a property of a written specification plus the fork commit and build flags it was read from
(what `golden.json` already records, README:60-61). Proposal, in `fwe-core` (zero deps, pure math, as
`AGENTS.md` §2 requires):

```text
ReferenceOrder                       one value per backend binary, never a runtime switch (plan §11)
  = GgmlCpuNeon                      today's fwe_core::ggml_dot (M1); spec = arm/quants.c @ pinned fork, gnu11 contraction
  | CudaMmvq                         production GPUs; spec = g53exact.h / SPEC-q5k.md / SPEC-glm.md
      { rows: RowOrder, float: FloatProfile::CudaFastMath }
  | HipNative                        to be written on the EVO-X5: wave32 xor tree, IEEE or FTZ (decide once), v_rcp/v_exp native
      { rows: RowOrder, float: FloatProfile::Hip { ftz: bool } }
  | LevelZeroNative                  to be written on a NUC, if it ever beats the exact CPU (§5.2)

RowOrder   = FourWarp | OneWarpMoe | Mmq        (plan B5 names; a constant per order, see §1.4)
FloatProfile = Ieee | CudaFastMath { mufu: &MufuTables } | ...
```

Rules that go with it:

- **One order per backend crate.** `fwe-backend-cuda` implements `CudaMmvq`; a `fwe-backend-hip`
  implements `HipNative`. If the Halo box is ever asked to emulate `CudaMmvq` (the exact-TP partner
  role), that is a different crate (`fwe-backend-hip-cudaorder` or a feature that changes the crate's
  single declared order at build time), not a mode flag. Two orders in one binary is the dual path §11
  forbids, and it is also what the fork's f53 protocol refuses on the wire: the request magic names the
  arithmetic mode and "a reply in another mode is refused" (`EXACT_TENSOR_PARALLEL.md` §2).
- **The order id appears in every digest line, gold file and canary row** (§4.3). A gold made under one
  order is never compared with output of another except as an informational line.
- **fwe-core holds every order's reference math** (already true for `GgmlCpuNeon` in `ggml_dot.rs`;
  B5 adds `cuda_order.rs`). `HipNative` gets `hip_order.rs` once the EVO-X5 dumps exist. Each is pure
  Rust with explicit `mul`/`add`/`fma`/`ftz` helpers, as `g53exact.h:57-66` does in C++.
- **Constants of an order are constants.** Warp count, lane width, FTZ, NaN canonicalisation
  (`g53exact.h:54-56`: NVIDIA returns `0x7fffffff`, x86/Arm/Intel propagate payloads), the `1/127`
  multiply versus division, the `roundf` lowering. None is read from `warpSize`, a device table or an
  env var.

### 2.2 Fixtures that gate an order (committed, per order, made on the hardware the order is named after)

| fixture | what it proves | source of the idea |
|---|---|---|
| dequant rows + activation bytes | the ISA-free parts (sanity; shared across orders) | spec README:75-76, `quantdump.cpp` |
| per-row dots, every production quant type, K = 1..8 | the f32 folding and the row tree | G2 gate (`ggml_dots.txt`, 774 tensors), B6 |
| one long accumulation per type | carry and cancellation over many blocks | spec README:85 |
| tie activations (values that land on `roundf` and RNE-to-half ties) | the rounding lowering, `ds.y` as half | spec README:86, `SPEC-q5k.md` §2 |
| denormal probes (inputs and products in the subnormal range) | FTZ or IEEE as declared | `SPEC-q5k.md` §0 |
| special-function probes (rcp/exp/rsqrt at table-boundary and power-of-two inputs; NaN payloads) | the `FloatProfile` | `mufu_emu.h`, `g53exact.h:67-72` |
| control: the same dot under the *wrong* warp count must fail | the test can tell orders apart | `RESULT.md:35-37` |
| op dumps for the GLM ops (q8_1 incl. `ds.y`, norms, sigmoid, softmax, KDA step, indexer, top-k with tie detector, hc pre/post/comb) | the non-GEMV ops of the decode path | plan G3/G4/B8-B10 gates |
| 64 greedy tokens on the tiny GGUF | end to end under one order | plan G7 |

The negative control is the one most teams skip and the one that catches a fixture that is too easy.

## 3. What the fork's SYCL backend rounds differently

The SYCL backend is a separate implementation (`ggml/src/ggml-sycl/`, dpct-ported), so differences are
in code, not only in compilation:

1. **Sub-group of 16, not a warp of 32.** `GGML_SYCL_WARP_SIZE=16` for the only supported target
   (`ggml-sycl/CMakeLists.txt:224-225`; `presets.hpp:19`), so `blocks_per_subgroup = ceil_div(vdr*16, qi)`
   partitions K across 16 lanes (`mmvq.cpp:81, 142, 274`). Different partition, different tree.
2. **Reductions are `sycl::reduce_over_group`** (`mmvq.cpp:108, 248, 251`; `quantize.hpp:46-47`):
   the association is left to the compiler and runtime, not written in the source. The older kernels use
   an explicit xor loop over 16 lanes (`mmvq.cpp:299-300, 358-360, 450-452`).
3. **`quantize_q8_1` arithmetic differs twice**: `d = amax / 127` is a true division (`quantize.hpp:48`)
   where CUDA multiplies by the constant `0x3C010204` (`SPEC-q5k.md` §2: "NOT a division"); and
   `sycl::round(x / d)` is an IEEE division plus library round (`quantize.hpp:52`) where CUDA is
   `MUFU.RCP` times `x`, `FADD.RZ` of `copysign(0.5)`, truncate.
4. **Transcendentals mix three accuracies**: `sycl::native::exp` in the KDA kernel and softmax
   (`gated_delta_net.cpp:186,205,321,350`; `softmax.cpp:129,157`), `sycl::exp` in top-k MoE and hc
   (`topk-moe.cpp:50,75`; `dsv4-hc.cpp:44`), plain `expf` in hc softmax (`dsv4-hc.cpp:128`), `sycl::rsqrt`
   in every norm (`norm.cpp:55,143,238,298,674,1012,1225`). Intel's `native::` functions are the
   hardware approximations, lower accuracy than the fast model
   ([Intel GPU optimization guide](https://www.intel.com/content/www/us/en/docs/oneapi/optimization-guide-gpu/2025-2/accuracy-versus-performance-tradeoffs-in-floating.html)).
5. **Compiler default is `-fp-model=fast` for device code at `-O2`** ("equivalent to `-ffast-math`",
   [DPC++ guide](https://www.intel.com/content/www/us/en/docs/dpcpp-cpp-compiler/developer-guide-reference/2026-2/floating-point-optimizations.html)),
   and the SYCL CMake adds no precise flag (`CMakeLists.txt`, read whole). So contraction is `fast` and
   reassociation is allowed: the compiler may legally reorder sums.
6. **Matrix units**: flash attention and fused GEMM use DPAS/ESIMD (`fattn-dpas.cpp:235,643` with
   `reqd_sub_group_size(16)`; `fused-gemm-esimd.cpp`); internal accumulation order unknowable.
7. **dp4a is a software loop** (`dpct/helper.hpp:1859-1868`), exact but slow; `k3x` had to reach for
   IGC's `__builtin_IB_dp4a_ss` because `dot_acc` "compiles to 32-bit multiply emulation on this iGPU"
   (`tools/bitexact/sycl/README.md:9-11`).

So the fork's SYCL output is a third order that nobody has tried to align with CUDA, and the fork's own
notes say "SYCL" is not certified for Flash (`EXACT_TENSOR_PARALLEL.md` §0; `tools/glm53/flash/README.md`).
The thing that *was* certified on Intel is not ggml-sycl at all: `k3x` is a standalone SYCL program
"not built on ggml-sycl" (`sycl/README.md:5`), compiled `-ffp-model=precise -ffp-contract=off
-fno-fast-math` (`:13`), with FTZ by hand, CUDA's 4-warp reduction order and MUFU tables, and it passed
the full 48.3 GB record set on 3 of 3 cold starts (`:33-35`). That is the existence proof for §4.

## 4. Cross-box exactness: achievable, or one gold set per box?

### 4.1 What is proven

| claim | evidence | scope |
|---|---|---|
| CUDA order reproduced bit for bit on x86 CPU | `k3ref` 512 dumped cases, all stages (`tools/bitexact/README.md:27-33`); `f53s` 32,768 rows, 0 differ (`EXACT_TENSOR_PARALLEL.md` §0); Q5_K/Q6_K GEMV 0 of 8,192 rows (`RESULT.md:28-34`) | expert FFN (IQ1_S, IQ2_XXS, IQ2_XS, IQ3_XXS), Q5_K/Q6_K dense GEMV, q8_1, SiTU, SwiGLU |
| CUDA order reproduced on aarch64 CPU | `q5k_ref` on the Spark's own CPU, 0 differ (`RESULT.md:28-34`) | Q5_K, Q6_K |
| CUDA order reproduced on an Intel iGPU | `k3x` (`sycl/README.md`) | K3 expert FFN only |
| exact CPU kernel at memory speed | 63.7-73.7 GB/s, 81-90 % of streaming (`RESULT.md:6-10`) | Q5_K |
| exact iGPU kernel slower than exact CPU | Arc 0.7 ms + 0.3/pair vs CPU 0.29-0.40 ms per expert (`memory/project_inference_platform_core.md:114-115`) | K3 experts |
| CUDA order reproduced on any AMD device | **none** | |
| KDA step, indexer, attention, norms, router in CUDA order on any non-NVIDIA device | **none** (`EXACT_TENSOR_PARALLEL.md` §1 last paragraph lists them as missing) | |

### 4.2 The two honest options

**A. One arithmetic spec, every box implements it.** The CUDA order (it is the one written down) becomes
the cluster order. NVIDIA boxes run it natively. AMD and Intel run fwe kernels that emulate it:
contraction off, explicit `fma`, FTZ by hand, 32-lane xor trees, `MufuTables` resident (32 MiB rcp,
about 2 GiB ex2) and a gather per `exp`/`rcp`. One gold set per model file; the canary digest is
box-independent; a conversation's state (`SeqCheckpoint`, plan SV07) can move between boxes. Cost:
every transcendental is a dependent memory read instead of one instruction, every reduction is pinned,
and the matrix units are unusable for anything that must match (prefill stays per-vendor regardless,
§1.6). The only speed number for this on a GPU is the Arc one, and it lost to the CPU.

**B. One native order per backend family, one gold set per order.** `CudaMmvq` on Spark and GH200,
`HipNative` on the Halo box, each with its own `golden.json` made on its own hardware with the fork at
the pinned SHA (M2's rule, plan §3, applied per order). Fastest possible per box. Cost: digests differ
across boxes; a canary gold table has one row per `(model sha, order id)`; a conversation cannot be
migrated across order boundaries without a bit change; the HF cross-check (plan G8) stays the only
cross-order comparison and stays informational.

Option A's exactness is not free of unknowns either: the MUFU tables were dumped on the GB10 and the
production image carries the same SASS for sm_90 (`tools/bitexact/README.md:35-37`), but whether the
GH200's `MUFU` units return the same values as the GB10's is **unverified** in anything I read; B4's
"capture GPU fixture rows and tables for B5" on both boxes is the check.

### 4.3 Recommendation and what it means for the k8s canary

Take **B as the default and A as a role**. Rationale: Haley's stated goal is tokens per second on each box
("as bare metal as possible on day one"); A trades that away on every non-NVIDIA box for a property
(cross-box bit equality) that only the exact-TP partner role needs, and that role has not been shown to
pay even on 10 GbE (`memory/project_inference_platform_core.md:112-115`: bit-exact remote rows, minus
10 % speed). Within one order, A's property still holds where it is cheap: Spark and GH200 already share
`CudaMmvq`.

Concretely for the cluster (`argo-things` manifests, `canary-fwe.sh` / `gate.py` from plan SV19):

1. Every fwe image reports `order_id` (e.g. `cuda-mmvq-fourwarp-fastmath@<fork-sha>`) on `/props` and in
   every `--logits-fnv` line. A gold file carries the same id and the canary **refuses** to compare across
   ids (the f53 magic rule, `EXACT_TENSOR_PARALLEL.md` §2).
2. The gold table is keyed `(model sha256, order_id)`. Spark and GH200 rows are the same row today; the
   Halo box adds a second row made in its own window. A gold row is regenerated only when the fork SHA it
   names changes (M2's rule), never copied from another order.
3. llm-router treats order ids as sticky-session classes: a conversation stays on boxes of one order.
   Failover across orders is allowed and logged as a bit change, not hidden.
4. `SeqCheckpoint`/disk prompt cache entries (SV07, SV09, SV10) are tagged with the order id and are not
   restorable under another; a mismatch is a cache miss, not a 1-2 ulp drift that surfaces eleven tokens
   later (plan SV07's cited 2609.15030 failure mode).
5. If the partner role is ever built, it is a separate image whose order id is the *owner's* id, and it
   is gated by the owner's golds (option A, scoped to the rows it serves).

## 5. What is unknowable without hardware, and the first measurements

### 5.1 EVO-X5 (gfx1151, 40 CU, 192 GB LPDDR5X-8533), in order

0. **Toolchain reality.** The box runs Ubuntu 26.04.1 with kernel 7.0 (`memory/project_evo_x5_pro.md:51-52`).
   AMD's ROCm 7.2.x pages add Ryzen AI Max (gfx1151) with "additional kernel version requirements"
   ([Strix Halo system optimization](https://rocm.docs.amd.com/en/latest/how-to/system-optimization/strixhalo.html),
   [Radeon/Ryzen support](https://rocm.docs.amd.com/projects/radeon-ryzen/)); whether any ROCm release
   installs on Ubuntu 26.04 / kernel 7.0 is **unverified** (no compatibility matrix I found lists 26.04).
   Fallbacks if it does not: the fork's HRX/Loom backend for RDNA3.5 "so ROCm is not required"
   (`docs/build.md:442-452`, experimental) or Vulkan; both are yet more orders. Also the BIOS currently
   dedicates 128 GB to the GPU and leaves 61 GB to the OS (`project_evo_x5_pro.md:54-55`): decide the
   carve-out before measuring, because host-registered expert banks (plan B7, ES6) want host memory.
1. **Device facts**: `hipDeviceProp_t.warpSize == 32`, `gcnArchName` as the fork parses it
   (`ggml-cuda.cu:356-388, 573-576`), shared memory per block (MMQ needs 48 KiB, `mmq.cu:644-650`),
   `hipHostRegister` and coherent host access (`ggml-cuda.cu:331-349` already special-cases APUs).
2. **Does the fork's own HIP build run the tiny GGUF, and how far from CUDA is it?** Build the fork with
   `GGML_HIP=ON -DGPU_TARGETS=gfx1151`, run `quantdump`-style vec_dot digests and the G1 `golden.json`
   rig. Expected: dequant and activation bytes equal, every dot different from both the NEON and the CUDA
   golds (§1.1-1.4). Also run it twice: it must at least equal itself (determinism; DPP trees are
   deterministic, but any atomic reduction would not be).
3. **Dump the special functions**: port `tools/bitexact/mufu/mufu_tables.cu` to HIP and dump
   `v_rcp_f32`, `v_exp_f32`, `v_rsq_f32`, `v_sqrt_f32` and the OCML `expf`/`rsqrtf`/`1.0f/x` lowerings over
   all 2^32 inputs; diff against the GB10 tables. Expected: differ. This decides whether `HipNative`'s
   `FloatProfile` can use native instructions (yes, if fwe writes its own golds) and what emulating
   `CudaFastMath` would cost (a gather per call).
4. **Denormals and contraction as built**: compile one fwe `.cu` kernel for gfx1151 with and without
   `-fgpu-flush-denormals-to-zero`, read the ISA (`--save-temps`; the fork's
   `GGML_HIP_EXPORT_METRICS` path at `ggml-hip/CMakeLists.txt:113` already does this) for `v_fma_f32`
   versus `v_mul_f32`+`v_add_f32` at each site in `vec_dot_q8_0_q8_1_impl` and the IQ dots, and for the
   MODE register's denormal setting. Then fix `HipNative { ftz }` once.
5. **Bandwidth**: `hipMemcpy` device to device, a plain GEMV over Q5_K bytes in device memory and in
   host-registered memory, and the CPU's own streaming number. Theoretical LPDDR5X-8533 on a 256-bit bus
   is about 273 GB/s (**computed, unverified** on this board). This is the number every "native HIP
   backend" claim will be judged against, and the number that says whether the Halo box can host
   experts in host memory the way the Spark does.
6. **First HIP kernel pair in fwe order**: `quantize_q8_1` and the Q8_0/Q4_K/Q5_K/Q6_K MMVQ in a
   declared `HipNative` order, dumps committed as that order's golds, the negative control included.
   Only after that is there anything for `fwe-backend-hip` to match.

### 5.2 A NUC (Core Ultra 5 225H, Arc 130T iGPU, 64 GB), in order

0. **Is the iGPU worth a backend at all?** The exact CPU path already reaches 63.7-73.7 GB/s of an
   82 GB/s ceiling on Q5_K (`RESULT.md:6-10`); the exact iGPU expert kernel was slower than the exact
   CPU expert kernel (§4.1). The NUCs serve Q2 experts from CPU today. A Level Zero backend has to beat
   the exact AVX-VNNI kernels on the same box on the same bytes, or it is work for its own sake. Measure
   first: the `k3x`-style CUDA-order Q5_K/IQ2_XS row kernel on the 130T versus `q5k_fast.cpp` on the
   same NUC, GB/s and p50 per row.
1. **Toolchain facts**: Intel's compute-runtime lists Arrow Lake as production with Level Zero 1.6
   ([compute-runtime releases](https://www.github.com/intel/compute-runtime/releases/latest)) validated on
   Ubuntu 24.04 with kernel 6.8, and `k3x` already ran on this NUC with a bundled runtime under `sudo`
   (`memory/project_inference_platform_core.md:120-122`), so the stack exists. Verify: `reqd_sub_group_size(32)`
   compiles and runs for the MMVQ kernel on Xe-LPG+ (the fork uses 16; CUDA order needs 32 lanes or a
   two-sub-group emulation), IGC `__builtin_IB_dp4a_ss` present, XMX present or not (**unverified**;
   one vendor listing claims XMX on the 130T, Intel's own pages I found do not say). The Xe-core count
   is reported as 7 or 8 by different sources (**unverified**); it does not matter for exactness.
2. **Fork ggml-sycl on the tiny GGUF**: same quantdump digests; expected different from NEON and CUDA
   (§3). Twice, for determinism (`reduce_over_group` ordering).
3. **Native function dumps** for `sycl::native::exp`, `sycl::exp`, `sycl::rsqrt`, division on the 130T,
   as in 5.1.3, to define `LevelZeroNative`'s profile if 5.2.0 says yes.

### 5.3 Things I could not settle from source

- Whether GH200 and GB10 `MUFU` tables are identical (§4.2).
- Which multiplies AMDGPU and IGC fuse in the IQ and K dots (§1.2) — only the ISA dump says.
- Whether `hipHostRegister`ed memory on an APU is read at DRAM speed by kernels, and whether the 128 GB
  carve-out can be shrunk without losing GTT reach (§5.1.0, 5.1.5).
- Any ROCm on Ubuntu 26.04 / kernel 7.0 (§5.1.0).
- Whether the fork's HIP path has any non-deterministic reduction (atomics) in the ops GLM uses (§5.1.2).

## 6. Concrete gate list for a backend PR (HIP or Level Zero; CUDA PRs B4-B11 already have theirs)

Every gate is a `cargo test` assertion on committed fixtures or a digest line in the PR, per plan §11
and AGENTS.md §1 ("self-contained tests"). The order id appears in every line.

| # | gate | passes when |
|---|---|---|
| 1 | **Declared order** | the crate exports exactly one `ReferenceOrder`; `fwe-core` has the matching `*_order.rs`; the order id string is in `/props`, `--logits-fnv` output and the fixture file names |
| 2 | **Build profile recorded** | the kernel compile options (contraction, denormal flag, target) are a struct in the backend, printed in `fwe verify-<backend>` and compared with the fixture's recorded profile; mismatch is an error, not a warning |
| 3 | **Device profile** | runtime asserts: lane width 32 (`warpSize` or sub-group size), `dp4a` builtin present, shared memory per block at or above what the kernel declares; a wave64 or 16-lane device is refused, not adapted |
| 4 | **Arithmetic probes** | denormal probe gives the declared FTZ/IEEE result; `fma` probe (an `a*b+c` whose single and double rounding differ) gives the declared one; special-function probes equal the order's table or native dump |
| 5 | **Dequant + activation bytes** | equal the shared ISA-free fixture for every production type (IQ2_XS, IQ3_XXS, IQ4_XS, Q2_K..Q6_K, Q8_0) |
| 6 | **Row dots** | K = 1..8 and one long row per type equal the order's golds, zero differing bits; tie activations included |
| 7 | **Negative control** | the same dots under the wrong warp count (or wrong FTZ) *fail* the comparison; a fixture that cannot fail is rejected in review |
| 8 | **Batch and bank invariance** | a row's bits do not depend on `ncols_dst` 1..8, on who shares the launch, on bank size (plan rule, `EXACT_TENSOR_PARALLEL.md` §2 "batch-invariant decode") |
| 9 | **Op dumps** | `q8_1` incl. `ds.y`; RMSNorm/L2 norm; sigmoid/softmax; KDA step (3 recorded steps, 1 and 4 sequences); indexer scores, top-k and tail with zero ties; hc pre/post/comb; router ids exact and weights bit-equal: each equals the order's dump |
| 10 | **End to end** | tiny GGUF, 3 prompts, 64 greedy tokens: ids and digest chain equal the order's `golden.json`; informational line: agreement rate against the `CudaMmvq` golds and HF top-1 |
| 11 | **Snapshot** | checkpoint at N (N mod 4 in {0,1,2,3}), restore, 64 tokens equal the uninterrupted run; restoring a checkpoint tagged with another order id is refused |
| 12 | **Speed with digest** | a tok/s and GB/s line beside the order id and digest; a number without a digest is not a result (plan §3); on a NUC the line sits beside the exact CPU kernel's number on the same box |
| 13 | **Five gates + arm64** | fmt, two clippy passes, runtime lib test, workspace test, on x86_64 and aarch64 (plan §11, B1) |
| 14 | **No network details, no box names in the public repo** | "a 40-CU RDNA3.5 APU with 192 GB unified memory", not its name (AGENTS.md §1) |

Gates 1-4 are the ones this document adds; 5-14 are the plan's existing gates restated per order. A
HIP or Level Zero PR that passes 5-14 against *CUDA* golds without 1-4 is either a miracle or a test that
cannot fail; review it as the latter until gate 7 says otherwise.
