# Cluster runtime, track 1: hardware and toolchains per target

Written Saturday 2026-12-19 (US Pacific) from the laptop only. Nothing was run on the Spark,
the GH200, the NUCs or the EVO-X5 Pro; every hardware fact about them comes from the memory
files, the ops repos, or a vendor page, and is cited as such. Web facts were read on 2026-12-19.

Legend used throughout:

- **verified**: read directly in a file or a vendor page on 2026-12-19, cited `path:line` or URL.
- **observed**: measured earlier on the box and written into a memory file or ops doc (cited).
- **unverified**: inferred, second-hand (search snippet, community post), or needs a command on
  the box. Each of these is also collected in section 8 with the command that settles it.

No hostnames or addresses appear in this file. Box names (Spark, GH200, nuc1, nuc2, EVO-X5 Pro,
gpu node) are fine.

## 1. The table

| Box | GPU, architecture | API | Kernel language | Compiler at runtime | Memory model | Bandwidth, theoretical / observed |
|---|---|---|---|---|---|---|
| EVO-X5 Pro | Radeon 8065S, gfx1151, RDNA 3.5 (GFX11.5), 40 CU | HIP (ROCm 10.2.0; Ubuntu archive 7.1.0) | HIP C++ (`extern "C" __global__`, same shape as `.cu`) | hipRTC (`libhiprtc.so`) to a code object, `hipModuleLoadData` | One LPDDR5X pool. BIOS "UMA frame buffer" carve-out is fixed VRAM; the rest reaches the GPU as GTT, capped by `ttm.pages_limit` (default half of RAM) | 273 GB/s (LPDDR5X-8533, 256-bit) / not measured |
| nuc1, nuc2 | Intel Arc 130T, Xe-LPG+ (NEO: Xe-HPG core), 7 Xe cores, XMX present | Level Zero (compute-runtime 26.44, loader 1.34) | OpenCL C to SPIR-V (`__kernel`) | `zeModuleCreate` from SPIR-V (IGC JIT in the driver); OpenCL C compiled in-process by `libocloc.so` (`oclocInvoke`) or by the OpenCL ICD; spec 1.22 also defines `ZE_MODULE_FORMAT_OCLC` (driver support unverified) | One DDR5 pool. Host USM, shared USM and device USM are all system RAM; coherent only at command boundaries | 89.6 GB/s (2 x DDR5-5600) / CPU 64 to 74 GB/s, iGPU 38 GB/s (single-channel sibling), 75 GB/s (dual-channel laptop sibling) |
| gpu node | RTX 4060 Ti, AD106, sm_89 | CUDA driver API | CUDA C (`extern "C" __global__`) | NVRTC to PTX, driver JIT | Discrete GDDR6 over PCIe 4.0 x8 (13.4 GB/s host to GPU observed); pinned host via `cuMemHostAlloc` | 288 GB/s (128-bit GDDR6 18 Gbps); +11 percent decode with the memory offset in production |
| Spark | GB10, sm_121, aarch64 | CUDA driver API (CUDA 13.0.1 image) | CUDA C | NVRTC 13.x (lists `compute_121`) | One LPDDR5X pool, 128 GB, GPU and CPU share it | 273 GB/s / 227 GB/s mmvq-shaped, 248 GB/s streaming ceiling |
| GH200 | GH200 96 GB HBM3, sm_90, aarch64, 64 KiB pages | CUDA driver API (nvcc 12.8, driver 580) | CUDA C | NVRTC 12.8 to `compute_90` | HBM3 is NUMA node 1; LPDDR5X host memory is node 0; NVLink-C2C 900 GB/s between them | HBM 4,023 GB/s; LPDDR5X 384 to 512 GB/s depending on source |

Row sources: EVO-X5 Pro `memory/project_evo_x5_pro.md:10-11,54-56`, [STH on the PRO 400 series](https://www.servethehome.com/amd-reveals-ryzen-ai-max-pro-400-series-192gb-ram-for-ai-systems/), [ROCm 10.2.0 release notes](https://rocm.docs.amd.com/en/latest/about/release-notes.html), [AMD RDNA3.5 system optimization](https://rocm.docs.amd.com/en/latest/reference/system-optimization/rdna3-5.html), kernel `ttm_device.c` (section 2.4). NUCs `kimi-k3-spark/docs/experiments.md:625-627,1037`, `memory/project_inference_platform_core.md:56`, `kimi-k3-spark/docs/glm53-kernels.md:85`, [compute-runtime 26.44 release](https://github.com/intel/compute-runtime/releases). gpu node `memory/project_gpu_node_4060ti.md:11-12,36-37`. Spark `memory/project_inference_platform_core.md:41,116,129-130`, `kimi-k3-spark/docker/llamacpp-spark.Dockerfile:17,26`, [NVIDIA DGX Spark hardware](https://docs.nvidia.com/dgx/dgx-spark/hardware.html). GH200 `~/.claude/CLAUDE.md` (gh200-dev section), [GH200 datasheet](https://dam-cdn.nvd.orangelogic.com/AssetLink/tkno03fa645gb7f33w60rf200d330420.pdf), [GH200 benchmark guide](https://docs.nvidia.com/gh200-superchip-benchmark-guide.pdf).

## 2. EVO-X5 Pro: gfx1151 under ROCm on Ubuntu 26.04

### 2.1 What the chip is

- **Ryzen AI Max+ PRO 495, codename Gorgon Halo, Radeon 8065S, 40 CU, LLVM target gfx1151, RDNA 3.5.** Verified: `memory/project_evo_x5_pro.md:10-11` (seen in BIOS and Windows); AMD's compatibility matrix lists "Ryzen AI Max+ PRO 495 (Radeon 8065S)" under gfx1151 with codename "Gorgon Halo" ([ROCm compatibility matrix](https://rocm.docs.amd.com/en/latest/compatibility/compatibility-matrix.html), [ROCm 10.2.0 release notes](https://rocm.docs.amd.com/en/latest/about/release-notes.html)). Gorgon Halo is Strix Halo silicon with faster memory ([STH](https://www.servethehome.com/amd-reveals-ryzen-ai-max-pro-400-series-192gb-ram-for-ai-systems/)).
- **Architecture family name.** LLVM calls it "GCN GFX11.5 (RDNA 3.5)"; the gfx1151 row is marked APU, example product Radeon 8060S, features `cumode`, `wavefrontsize64`, architected flat scratch, packed work-item IDs; **no xnack and no sramecc entries** ([LLVM AMDGPUUsage](https://llvm.org/docs/AMDGPUUsage.html)). The fork classifies `__gfx1151__` as `RDNA3_5`, a sub-case of `RDNA3` (`llama-fork-bankinv/ggml/src/ggml-cuda/vendors/hip.h:238-248`), and keys MMQ tuning on `GGML_CUDA_CC_IS_RDNA3_5` (`ggml/src/ggml-cuda/mmq.cuh:250,284`; macros `common.cuh:136-138`).
- **`lspci` names it "Strix Halo [Radeon 8050S..."** because pci.ids lags (observed, `memory/project_evo_x5_pro.md:56`). Do not trust the marketing name from `lspci`; trust `rocminfo`'s `gfx1151`.
- **RAM: 192 GB LPDDR5X-8533** (`memory/project_evo_x5_pro.md:10-11`). STH: 8533 MT/s, "about 273 GB/s", up to 160 GB allocatable to the GPU (under Windows; Linux limits are in 2.4).

### 2.2 ROCm version and OS support

- **AMD's current release is ROCm Core SDK 10.2.0, dated 2026-11-18**, built with TheRock "since ROCm 7.14" ([release notes](https://rocm.docs.amd.com/en/latest/about/release-notes.html)). The version jump from 7.x to 10.x is not explained on that page; `develop` docs still say 7.14.0 ([install page, develop](https://rocm.docs.amd.com/en/develop/install/rocm.html)). Unverified: whether 10.x is a renumbering of the TheRock line. Treat "10.2.0" as the string to pin.
- **gfx1151 is on the official matrix in 10.2.0** for the Ryzen AI Max PRO 400, PRO 300 and 300 series, with "Ubuntu 26.04.1 (kernel GA 7.0)" and "Ubuntu 24.04.5 (kernel HWE 7.0)", "inbox driver in the supported Ubuntu version", no RHEL row ([compatibility matrix](https://rocm.docs.amd.com/en/latest/compatibility/compatibility-matrix.html)). Earlier in 2026 it was not on the matrix (community guides, [Big Iron](https://www.bigiron.cc/guides/rocm-on-strix-halo-gfx1151-for-llm-inference-the-silent-failures), unverified), so pin 10.2.0 or later.
- **Kernel requirement for gfx1151 specifically:** Ubuntu 24.04 HWE 6.17.0-19.19~24.04.2 or later, Ubuntu 24.04 OEM 6.14.0-1018 or later, other distributions 6.18.4 or later; "Fedora 43, Ubuntu 26.04, and Arch Linux 2026.02.01 include the required fixes in their native packaging" ([AMD RDNA3.5 system optimization](https://rocm.docs.amd.com/en/latest/reference/system-optimization/rdna3-5.html)). The box runs **Ubuntu 26.04.1, kernel 7.0.0-48** (observed, `memory/project_evo_x5_pro.md:51`), which satisfies both.
- **Two ways to install on 26.04:** the Ubuntu archive (`sudo apt install rocm`) ships **ROCm 7.1.0**, with 7.2 being packaged and 7.13+ uncertain for in-place upgrade ([Canonical blog, 2026-06-03](https://canonical.com/blog/amd-rocm-on-ubuntu)); AMD's own repo via `amdgpu-install` has supported Ubuntu 26.04 since Radeon Software 26.12 and 26.04.1 since the October release ([AMD RN 26.12](https://www.amd.com/en/resources/support-articles/release-notes/RN-AMDGPU-UNIFIED-LINUX-26-12.html), [AMD RN 26.16](https://www.amd.com/en/resources/support-articles/release-notes/RN-AMDGPU-UNIFIED-LINUX-26-16.html), both from search snippets, unverified). **Recommendation: AMD repo, 10.2.0**, because the archive's 7.1.0 predates the gfx1151 matrix entry and the APU fixes in 10.2.0 (next bullet).
- **10.2.0 fixes that matter here** (from the release notes): HIP "correctly uses system-memory AQL rings on APUs"; on "integrated (unified-memory) GPUs" large host-to-device transfers "now use a staging-copy fallback"; hipRTC removed `HIPRTC_USE_RUNTIME_UNBUNDLER` ("the runtime unbundler path is now always used").

### 2.3 Runtime kernel compilation: hipRTC

Verified from [HIP: hipRTC](https://rocm.docs.amd.com/projects/HIP/en/latest/how-to/hip_rtc.html):

- `hiprtcCreateProgram(source, name, headers)` then `hiprtcCompileProgram(options)`; logs via `hiprtcGetProgramLogSize/Log`; binary via `hiprtcGetCodeSize/GetCode`; `hiprtcDestroyProgram`. The output is a **code object**, loaded with `hipModuleLoadData`, resolved with `hipModuleGetFunction`, launched with `hipModuleLaunchKernel`. This is the same three-call shape fwe uses on CUDA (`cuModuleLoadData`, `cuModuleGetFunction`, `cuLaunchKernel`), so `fwe-backend-cuda`'s RAII layer ports one-to-one.
- Target selection: `--gpu-architecture=gfx1151` (equivalent to `--offload-arch`); required when no AMD GPU is present at compile time, otherwise hipRTC detects the device. There is **no forward-compatible IL** like PTX: a code object is per-`gfx` target. (With `-fgpu-rdc` you get LLVM bitcode instead, which must go through `hiprtcLinkCreate/AddData/Complete` and is only compatible with the same ROCm version.) So the `ComputeArch` fallback in `fwe-engine/crates/backend-cuda/src/nvrtc.rs:3-8` has no HIP analogue; the HIP backend must either compile for the exact `gfx` string from `hipDeviceGetAttribute`/`hipGetDeviceProperties(gcnArchName)` or fail loudly.
- `-mcumode` overrides WGP mode on RDNA (relevant to reduction order if a kernel depends on wave scheduling; note for the exactness contract).
- Kernels found by name must be `extern "C"` (otherwise `hiprtcAddNameExpression` / `hiprtcGetLoweredName`), which matches the `.cu` rule in `fwe-engine/crates/backend-cuda/kernels/README.md:3-7`.
- Standard headers are not available; only headers passed to `hiprtcCreateProgram`. Device code lives in the `__hip_internal` namespace and some integer types are `__hip`-prefixed.
- **Library:** `libhiprtc.so` (SONAME by major version), a separate library since ROCm 7.0; `libamdhip64.so` still re-exports the symbols "but this will be removed". fwe should `dlopen` both `libamdhip64.so` and `libhiprtc.so` the way `sys.rs` does for `libcuda.so.1` and `libnvrtc.so` (`fwe-engine/crates/backend-cuda/src/sys.rs:1,183-196,240-258`).
- Comgr caches compilations; `AMD_COMGR_CACHE=0` forces a full recompile (useful for a `verify-hiprtc` subcommand).
- The fork's HIP build is ahead-of-time (`find_package(hip hipblas rocblas)`, `GPU_TARGETS` into `CMAKE_HIP_ARCHITECTURES`, `llama-fork-bankinv/ggml/src/ggml-hip/CMakeLists.txt:35-48`); fwe is the first thing on this cluster that would compile HIP at runtime. hipRTC on gfx1151 specifically: **unverified** until a probe runs on the box (section 8).

### 2.4 Unified memory on the APU: carve-out, GTT, TTM, and the HIP allocators

What the box looks like today (observed, `memory/project_evo_x5_pro.md:54`): "BIOS ships with 128 GB fixed as GPU memory: amdgpu `VRAM 131072M`, GTT 31 GB, OS sees only 61 GB RAM. Change in BIOS Advanced > GFX Configuration (not yet done)."

How the pieces fit (verified):

- **Carve-out ("UMA frame buffer", BIOS):** fixed VRAM the OS never sees. AMD: "It's recommended to keep the dedicated VRAM reservation in BIOS small (for example, 0.5 GB)" and raise the shared TTM/GTT limit instead; "there's no performance distinction like that of discrete GPUs", and a reservation "permanently reduc[es] available system memory" ([AMD RDNA3.5 system optimization](https://rocm.docs.amd.com/en/latest/reference/system-optimization/rdna3-5.html)).
- **GTT:** GPU-mapped system memory. "If the GTT size is larger than the VRAM, the AMD GPU driver performs VRAM allocations using GTT" (same AMD page). GTT allocations are dynamic and reclaimable.
- **How big GTT is:** `amdgpu_ttm_init` sets `gtt_size = ttm_tt_pages_limit() << PAGE_SHIFT`; the old `amdgpu.gttsize` override still works but warns "Configuring gttsize via module parameter is deprecated, please use ttm.pages_limit" and "GTT size has been set as %llu but TTM size has been set as %llu, this is unusual" ([amdgpu_ttm.c](https://raw.githubusercontent.com/torvalds/linux/master/drivers/gpu/drm/amd/amdgpu/amdgpu_ttm.c)). The kernel docs mark `gttsize` "deprecated and will be removed" ([amdgpu module parameters](https://docs.kernel.org/gpu/amdgpu/module-parameters.html)).
- **TTM default is half of RAM:** `ttm_device.c`: "Limit the number of pages in the pool to about 50% of the total system memory", `num_pages = totalram >> PAGE_SHIFT; num_pages /= 2;` then `ttm_tt_mgr_init(num_pages, ...)`, where `if (!ttm_pages_limit) ttm_pages_limit = num_pages;` ([ttm_device.c](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/plain/drivers/gpu/drm/ttm/ttm_device.c), [ttm_tt.c](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/plain/drivers/gpu/drm/ttm/ttm_tt.c) lines 52-60, 473-485). That is exactly the observed 31 GB GTT on a 61 GB visible system.
- **The knob:** `ttm.pages_limit=<pages>` (4 KiB pages; e.g. 31457280 = 120 GiB, 33554432 = 128 GiB) in `/etc/modprobe.d/ttm.conf` plus initramfs rebuild; AMD ships an `amd-ttm` helper that writes it ([AMD RDNA3.5 page](https://rocm.docs.amd.com/en/latest/reference/system-optimization/rdna3-5.html); community guides [strixhalo.wiki](https://strixhalo.wiki/AI/AI_Capabilities_Overview/), [kyuz0 toolboxes](https://deepwiki.com/kyuz0/amd-strix-halo-vllm-toolboxes/7.3-kernel-parameters-and-unified-memory)). `ttm.page_pool_size` pre-allocates and is "not available to the system" (strixhalo.wiki); leave it alone.
- **Plan for this box (192 GB):** BIOS carve-out to the minimum, `ttm.pages_limit` sized to what fwe plus the OS can afford (the memory file's "up to 160 GB to the GPU" is the Windows figure; on Linux the limit is whatever is left after the OS). A gfx1151 ROCm detail from llama.cpp: its UMA detection "limits the available GPU memory to system RAM's MemAvailable" on APUs ([llama.cpp issue 18159](https://github.com/ggml-org/llama.cpp/issues/18159), unverified), so fwe should size from `ttm.pages_limit` and its own budget, not from a vendor "free memory" query.

HIP allocators and coherence (verified, [HIP coherence control](https://rocm.docs.amd.com/projects/HIP/en/latest/how-to/hip_runtime_api/memory_management/coherence_control.html) and [HIP unified memory](https://rocm.docs.amd.com/projects/HIP/en/latest/how-to/hip_runtime_api/memory_management/unified_memory.html)):

| Allocation | Coherence | Backing on this APU |
|---|---|---|
| `hipMalloc` / `hipExtMallocWithFlags(hipDeviceMallocDefault)` | coarse-grained (visible after sync) | carve-out VRAM first, then GTT once VRAM is exhausted (AMD page above) |
| `hipExtMallocWithFlags(hipDeviceMallocFinegrained)` | fine-grained | same pool, uncached or limited-cache policy ("many AMD GPUs use a limited cache policy ... leaving these allocations uncached by the GPU") |
| `hipHostMalloc(hipHostMallocCoherent)` or `(hipHostMallocMapped)` | fine-grained, zero-copy from the device, "not migrated" | pinned system RAM mapped into the GPU (GTT) |
| `hipHostMalloc(hipHostMallocNonCoherent)` | coarse-grained | pinned system RAM |
| `hipHostMalloc(hipHostMallocDefault)` | the page's table says fine-grained, its footnote says coarse-grained unless `HIP_HOST_COHERENT=1`; **pass an explicit flag and never rely on the default** | |
| `hipMallocManaged` | fine-grained by default; `hipMemAdviseSetCoarseGrain` flips it | page-fault migration needs `HSA_XNACK=1` and an HMM kernel; gfx1151 lists no xnack feature (LLVM), so expect **no migration, plain shared mapping** on this APU. **Unverified**: probe in section 8 |

What this means for fwe's expert store and arenas: on this box "device memory" and "pinned host memory" are the same DRAM at the same bandwidth (AMD's own statement), so the natural layout is one big coarse-grained `hipMalloc` arena for weights (GPU-cached) and small fine-grained `hipHostMallocCoherent` regions for control words, exactly the roles `DecodeArena` and the staging rings play on CUDA (`fwe-engine/ARCHITECTURE.md`, Execution Model). `hipMemcpy` host to device is a real copy on an APU (the 10.2.0 note about a "staging-copy fallback" for large transfers confirms it is a copy, not a remap), so weight loading should write into the arena directly (mmap plus `hipHostRegister`, or read into the arena) rather than `hipMemcpy` from a malloc buffer. Which of these is fastest is **unverified** until a bandwidth probe.

### 2.5 Matrix hardware: WMMA on RDNA 3.5

- RDNA 3 class GPUs have **WMMA**, 16x16x16 tiles only, wave32 or wave64, via compiler builtins: `__builtin_amdgcn_wmma_f32_16x16x16_f16_w32`, `..._bf16_w32`, `__builtin_amdgcn_wmma_f16_16x16x16_f16_w32`, `..._bf16_16x16x16_bf16_w32`, `__builtin_amdgcn_wmma_i32_16x16x16_iu8_w32`, `..._iu4_w32`; A/B fragments take 8 VGPRs for f16/bf16, 4 for iu8, 2 for iu4; in wave32 the A/B fragments are replicated across lanes 0-15 and 16-31 ([GPUOpen: WMMA on RDNA 3](https://gpuopen.com/learn/wmma_on_rdna3/)). Precisions: f16 or bf16 in, f32 or 16-bit accumulate; int8 or int4 in, int32 accumulate. **No MFMA** (CDNA only; the fork's `GGML_HIP_MMQ_MFMA` is "for CDNA", `llama-fork-bankinv/ggml/CMakeLists.txt:222`).
- The fork uses exactly these non-gfx12 builtins when `RDNA3` is defined (`ggml/src/ggml-cuda/mma.cuh:1389,1424,1480,1564`) and `amd_wmma_available(cc)` is true for all RDNA3 including 3.5 (`ggml/src/ggml-cuda/common.cuh:428-429`), so gfx1151 takes the WMMA flash-attention paths (`ggml/src/ggml-cuda/fattn.cu:310,865,872`). rocWMMA lists i8/f16/bf16 16x16x16 for "gfx11" and states the table "does not indicate hardware support" ([rocWMMA data types](https://rocm.docs.amd.com/projects/rocWMMA/en/latest/api-reference/data-type-support.html)). The RDNA 3.5 ISA PDF is the authoritative instruction list ([AMD RDNA3.5 ISA](https://www.amd.com/content/dam/amd/en/documents/radeon-tech-docs/instruction-set-architectures/rdna35_instruction_set_architecture.pdf), not read for this note; **unverified** that gfx1151 adds nothing beyond RDNA 3's WMMA set).
- Integer dot products: on RDNA3 the fork's `ggml_cuda_dp4a` is `__builtin_amdgcn_sudot4(true, a, true, b, c, false)` (`common.cuh:889-890`), and `v_dot2_f32_f16` is available (`common.cuh:934-936`). These are the instructions fwe's Q8_1-activation GEMV would use for the CUDA-order parity target.
- Peak: community figure 59.4 FP16 TFLOPS theoretical at 2.9 GHz for 40 CU, "tested performance is substantially lower"; one community WMMA GEMM reached about 21.6 TFLOPS ([strixhalo.wiki](https://strixhalo.wiki/AI/AI_Capabilities_Overview/), [wmma_ops](https://github.com/glovepost/wmma_ops); both unverified). Decode is bandwidth-bound here anyway (273 GB/s).

### 2.6 Rust bindings for HIP

| Crate | Latest (crates.io, 2026-12-19) | Notes |
|---|---|---|
| `cubecl-hip-sys` | 7.14.6085002, 2026-11-18, about 2.8 M downloads | Raw bindings for `amdhip64` and `hiprtc`; a Cargo feature per HIP patch level and per ROCm release; **links at build time** (`build.rs` looks for `ROCM_PATH`) and falls back to the newest bindings when no HIP is installed so clippy still compiles ([docs.rs](https://docs.rs/crate/cubecl-hip-sys/latest/features)). Version "7.14" tracks ROCm 7.14; no 10.2 feature yet. |
| `hip-sys` / `hip_runtime-sys` | 0.1.2, 2026-09, cjordan | Small, bindgen-style; no hiprtc split visible from the index. |
| `cust` | 0.3.2, 2022 | CUDA only, stale; not relevant to HIP. |
| `cudarc` | 0.19.10, 2026-09 | CUDA; has a `dynamic-loading` mode but no HIP. |

Recommendation: do what `fwe-backend-cuda` already does and keep **zero link-time deps**: a hand-written `dlopen` table for the dozen `hip*`/`hiprtc*` entry points (`fwe-engine/crates/backend-cuda/src/sys.rs:44-152` is the template). `cubecl-hip-sys` is useful as a reference for signatures and as a check that the function list is right, not as a dependency, because it links `libamdhip64` at build time and the ROCm version then leaks into the build.

### 2.7 Known gotchas, AMD APU

1. **Carve-out versus GTT.** A large BIOS carve-out hides RAM from Linux for nothing (AMD, 2.4). Today the box has 128 GB carved out and 61 GB visible; fix in BIOS before any benchmark.
2. **GTT is capped by TTM, not by `amdgpu.gttsize`.** The two must agree or the kernel warns; use `ttm.pages_limit` only (2.4).
3. **`hipMemcpy` on unified memory is a copy, not a remap**; large transfers now go through a staging-copy fallback (10.2.0 notes). Load weights into the arena directly.
4. **No PTX-like IL**: hipRTC output is per-gfx. Compile for the exact `gcnArchName` string (2.3).
5. **`hipHostMalloc` default coherence is documented ambiguously** (2.4). Pass `hipHostMallocCoherent` or `hipHostMallocNonCoherent` explicitly.
6. **Managed memory migration needs XNACK**, which gfx1151 does not list; treat `hipMallocManaged` as "shared mapping, fine-grained" until probed (2.4).
7. **Vendor memory queries lie on APUs** (llama.cpp issue 18159, unverified): size the budget from `ttm.pages_limit` and fwe's own accounting.
8. **ROCm package provenance.** Ubuntu 26.04's archive ROCm is 7.1.0; the matrix entry for gfx1151 is on 10.2.0 from AMD's repo (2.2). Pin one and record it in the ops repo, not in fwe.
9. **HIP speed on Strix Halo has a history of being behind Vulkan** in llama.cpp ([issue 13565](https://github.com/ggml-org/llama.cpp/issues/13565), old; strixhalo.wiki says rocWMMA flash attention is 2x Vulkan at prefill and `ROCBLAS_USE_HIPBLASLT=1` is "sometimes faster"). fwe will not use rocBLAS, so only the kernel-level lesson matters: bandwidth-bound GEMV is fine, WMMA paths need care.
10. **`-mcumode`** (CU versus WGP mode) is a runtime compile flag that changes scheduling; fix it in `NvrtcOptions`'s HIP twin so parity runs are reproducible (2.3).

## 3. nuc1, nuc2: Arrow Lake-H integrated graphics under Level Zero on Ubuntu 24.04

### 3.1 What the GPU is

- **Core Ultra 5 225H, iGPU "Intel Arc 130T", PCI device 8086:7d51, 7 Xe cores, running on i915** (observed on nuc2, `kimi-k3-spark/docs/experiments.md:625-627`; nuc3's sibling 8086:7dd1 reports as plain "Intel Graphics", same silicon). `memory/project_inference_platform_core.md:53` confirms both NUCs are NUC 15 Pro with 64 GB each.
- **Architecture: Xe-LPG+.** Press: 225H has 7 Xe cores (112 vector engines) at 2.2 GHz; the 140T in the 255H has 8; "the new Arc Graphics 140T and 130T now incorporate XMX engines" ([Tom's Hardware](https://www.tomshardware.com/pc-components/cpus/intel-core-ultra-5-225h-delivers-14-percent-better-single-core-and-16-percent-improved-igpu-performance-than-meteor-lake-per-early-benchmarks-the-cpu-still-falls-short-of-its-lunar-lake-counterparts), [Notebookcheck 140T](https://www.notebookcheck.net/Intel-Arc-Graphics-140T-analysis-Arrow-Lake-H-iGPU-gains-frame-generation-support.960242.0.html); press, unverified against Intel's own spec sheet). Intel's driver groups Arrow Lake with Meteor Lake under `SUPPORT_XE_HPG_CORE` ([compute-runtime devices_base.inl](https://raw.githubusercontent.com/intel/compute-runtime/master/shared/source/dll/devices/devices_base.inl): `NAMEDDEVICE(0x7D51, IGFX_ARROWLAKE, "Intel(R) Arc(TM) Graphics")`, also 0x7DD1, 0x7D41, 0x7D67), and the SYCL matrix extension lists `architecture::intel_gpu_arl_h` with the DG2 (Arc A-series) XMX combinations ([sycl_ext_oneapi_matrix](https://github.com/intel/llvm/blob/sycl/sycl/doc/extensions/experimental/sycl_ext_matrix/sycl_ext_oneapi_matrix.asciidoc)). So for compute purposes ARL-H is **Xe-HPG class with XMX**, not Xe2.
- **RAM:** 2 x DDR5-5600 (nuc2: "62 GB DDR5-5600, 2 channels", `experiments.md:626`; nuc1 upgraded to 62 GiB visible, `memory/project_glm_distributed_10gbe.md:14`). Peak 89.6 GB/s (the laptop note derives the same figure for 2 x DDR5-5600, `kimi-k3-spark/docs/glm53-kernels.md:85-86`). Observed: CPU exact Q5_K kernel 64 to 74 GB/s on nuc2 (`memory/project_inference_platform_core.md:56`); iGPU reads from host USM 38 GB/s on the single-channel nuc3 and 75 GB/s streaming on the dual-channel laptop sibling (`experiments.md:1037`, `glm53-kernels.md:85`). An iGPU bandwidth number on nuc2 itself does not exist yet.

### 3.2 Kernel driver: i915 or xe

- **Today: i915** (observed, `experiments.md:627`). One later note says "Check it on the NUC (xe KMD there ...)" (`glm53-kernels.md:354`); that contradicts the inventory and was written from the laptop. **Unverified which is loaded right now**; the command is in section 8.
- Ubuntu 24.04's kernel is 6.8. Intel's hardware table (search snippet, page itself is JavaScript-rendered and could not be read) puts Arrow Lake-H and -U at kernel 6.9 for i915 ([Intel hardware table](https://dgpu-docs.intel.com/devices/hardware-table.html), unverified); Ubuntu's 6.8 carries the IDs since the box works. Meteor Lake's i915 `force_probe` requirement was removed in late 2023 ([intel-gfx patch](https://lists.freedesktop.org/archives/intel-gfx/2023-October/337303.html)).
- **xe on 6.8 needs `force_probe`** for these platforms: `i915.force_probe=!7d51 xe.force_probe=7d51` is the documented transition pattern ([Fedora discussion](https://discussion.fedoraproject.org/t/how-to-use-intel-xe-graphics-driver-on-fedora-linux/141540), [NixOS issue](https://github.com/NixOS/nixos-hardware/issues/1278), community). compute-runtime detects the xe KMD by default "on Linux 6.8+ kernels" since 24.13 ([Phoronix](https://www.phoronix.com/news/Intel-CR-24.13.29138.7), snippet; 403 on direct fetch) and gained xe VM-bind handling fixes in 26.09 ([Phoronix](https://www.phoronix.com/news/Intel-Compute-26.09.37435.1)). So **Level Zero works on the iGPU without i915**, but only on a kernel where xe probes the device and with a NEO new enough for that kernel's uAPI.
- **Recommendation: stay on i915 with the 6.8 kernel for now.** Every tuning fact the k3x/g53x work established is i915-specific: the forcewake keep-awake path under debugfs `i915_forcewake_user` (`experiments.md:1006,1040`), `EnableGemCloseWorker=0` and `DispatchCmdlistCmdBufferPrimary=0` NEO keys (`glm53-kernels.md:334,340`), the GEM-mmap minor-fault behaviour (`glm53-kernels.md:351-353`), and the `I915_GEM_EXECBUFFER2` EFAULT failure mode (`experiments.md:786,938-944`). Switching to xe resets all of it and is a separate, measured decision (after an HWE kernel lands, not via `force_probe`).

### 3.3 Level Zero / compute-runtime / IGC versions

- **Upstream:** compute-runtime 26.44.40734.8 (week 44 of 2026; the releases page omits the year) bundles Level Zero loader v1.34.0 and IGC v2.43.9; Arrow Lake is "Production"; it exposes Level Zero 1.18 and OpenCL 3.1; packages built with `NEO_ENABLE_I915_PRELIM_DETECTION=1` ([releases](https://github.com/intel/compute-runtime/releases), [README](https://github.com/intel/compute-runtime/blob/master/README.md)). Binary names: `libze-intel-gpu1`, `intel-opencl-icd`, `intel-ocloc` (+ `-dev`) ([Launchpad source](https://launchpad.net/ubuntu/+source/intel-compute-runtime)). NEO needs permission on `/dev/dri/renderD*` (README), which is why nuc2 runs were under `sudo` ("xero is not in the render group", `memory/project_inference_platform_core.md:121-122`).
- **Loader:** oneapi-src/level-zero v1.37.0 implements spec 1.22.20; v1.36.0 1.21.26; v1.35.0 1.20.41 ([releases](https://github.com/oneapi-src/level-zero/releases)). Header `ZE_API_VERSION_CURRENT = 1.22` ([ze_api.h](https://raw.githubusercontent.com/oneapi-src/level-zero/master/include/ze_api.h), line 1594).
- **Ubuntu archive is far behind:** noble (24.04) has `intel-compute-runtime` 23.43.27642.40 and `level-zero` 1.16.1; resolute (26.04) has 26.05.37020.3 and 1.28.2 ([Launchpad intel-compute-runtime](https://launchpad.net/ubuntu/+source/intel-compute-runtime), [Launchpad level-zero](https://launchpad.net/ubuntu/+source/level-zero)). On 24.04 use Intel's apt repository or the GitHub `.deb`s.
- **What already ran on the NUCs:** nothing installed on the hosts; the user-mode driver was "compute-runtime 26.18 + IGC 2.34.4 ... extracted next to the binary" (`experiments.md:656-657`, `glm53-kernels.md:81-82`), oneAPI 2026.1.1 container on the laptop (26.22 / IGC 2.36.3). The fork's SYCL CI is on oneAPI 2026.2 and Level Zero SDK 1.34.0 (`llama-fork-bankinv/docs/backend/SYCL.md:55-56`). **For fwe, pin 26.44 + loader 1.34** as the first known-good pair and ship it in the container, keeping the host untouched, as k3x did.

### 3.4 Runtime kernel compilation paths

fwe's rule is "kernels compiled at runtime like NVRTC" with no C++ host code. On Intel there are four ways, all verified in headers or specs:

1. **SPIR-V into `zeModuleCreate(ZE_MODULE_FORMAT_IL_SPIRV)`.** The driver (IGC) JIT-compiles at module creation; `pBuildFlags` accepts `-ze-opt-level`, `-ze-opt-greater-than-4GB-buffer-required`, `-ze-opt-large-register-file`, `-g` ([ze_api.h](https://raw.githubusercontent.com/oneapi-src/level-zero/master/include/ze_api.h), `ze_module_format_t` and `ze_module_desc_t`). The driver **does not cache modules on disk**; cache `zeModuleGetNativeBinary` output yourself and reload it as `ZE_MODULE_FORMAT_NATIVE` ([Level Zero programming guide](https://oneapi-src.github.io/level-zero-spec/level-zero/latest/core/PROG.html)). This is the PTX analogue: SPIR-V is portable across Intel GPUs, the native binary is per-device.
2. **OpenCL C source into `zeModuleCreate(ZE_MODULE_FORMAT_OCLC)`.** Defined in spec 1.22 ("Format is OpenCL C source"; `pBuildFlags` then also accepts `-D`, `-cl-std`), and the programming guide says `zeModuleCreate` compiles when the format is IL, PISA or OpenCL C. **Unverified whether compute-runtime 26.44 implements OCLC** (no search hit, 3.4 probe in section 8). If it does, this is the exact NVRTC shape: source string in, module out, no second library.
3. **OpenCL C into SPIR-V or native with `libocloc.so`.** `oclocInvoke(argv, sources, headers, outputs)` is a C entry point in `intel-ocloc` ([ocloc_api.h](https://raw.githubusercontent.com/intel/compute-runtime/master/shared/offline_compiler/source/ocloc_api.h)); libCEED loads it with `dlopen` and compiles OpenCL C at runtime ([libCEED online_compiler](https://fluid.colorado.edu/source/raw/libCEED/backends/sycl/online_compiler.sycl.cpp)). `-device arl-h` (or the IP version 12.74.x) selects the target; the fork's CMake uses these names (`llama-fork-bankinv/ggml/src/ggml-sycl/CMakeLists.txt:294-297`). This is the fallback if OCLC is not implemented: `dlopen("libocloc.so")`, compile OpenCL C to SPIR-V once, then path 1.
4. **The OpenCL ICD** (`clCreateProgramWithSource` + `clBuildProgram`) also compiles online, but drags in a second runtime and the ICD loader; not needed if 2 or 3 works.

Kernel language for fwe on Intel: **OpenCL C** (the `__kernel` boundary is the `extern "C" __global__` boundary), not SYCL/DPC++, because SYCL needs the DPC++ compiler at build time and C++ host glue, which `AGENTS.md` forbids for backends. Intel-specific pieces the existing exact kernels needed: `__builtin_IB_dp4a_ss` (IGC builtin; cut the IQ1_S kernel from 10,328 to 4,037 instructions, `experiments.md:785`), sub-group size 16 (`GGML_SYCL_WARP_SIZE=16`, fork `CMakeLists.txt:225`), and the 4 GiB buffer flag. For XMX from OpenCL C the Intel extension `cl_intel_subgroup_matrix_multiply_accumulate` is the route; **unverified** that ARL-H exposes it (probe: `clGetDeviceInfo(CL_DEVICE_EXTENSIONS)` or `zeDeviceGetModuleProperties`).

### 3.5 Memory model on the iGPU

Verified semantics ([Level Zero programming guide](https://oneapi-src.github.io/level-zero-spec/level-zero/latest/core/PROG.html)): `zeMemAllocHost` ("owned by the host ... out of system memory", accessible to host and devices, not expected to migrate), `zeMemAllocDevice` ("out of device local memory, if present"; on the iGPU that is system RAM too), `zeMemAllocShared` (migrates between host and device). Concurrent-access capabilities "make no guarantees about coherency or memory consistency". Immediate command lists are "both a command list and an implicit command queue"; regular lists go through `zeCommandQueueExecuteCommandLists`.

Observed on this silicon (nuc3 probes and nuc2 serving, `experiments.md:1033-1040`, `glm53-kernels.md:328-353`):

- GPU read bandwidth from host USM **equals** device USM (38 vs 37 GB/s on the single-channel box). There is no reason to copy weights into "device" memory; the whole expert set can live in host USM and be visible to the CPU at malloc speed.
- Host USM is **coherent only at command boundaries**: CPU stores made while a kernel runs are never seen, even with system-scope atomics; an in-kernel completion flag gave stale rows; a 3 s spinning kernel hung the GPU. The only protocol that worked: CPU writes inputs, submits, waits on the event, reads outputs. Per-boundary cost about 23 to 35 us.
- Default Level Zero mode batched command lists; a host-USM flag written by a kernel "is never seen unless something queries an event"; `UR_L0_USE_IMMEDIATE_COMMANDLISTS=1` fixed it under SYCL. For raw Level Zero fwe chooses the list type itself; the g53x path ended on an in-order queue with `zeCommandQueueExecuteCommandLists` (`glm53-kernels.md:335-336`).
- i915 GEM mmaps are 4 KiB PTEs only (no 2 MiB pages from this runtime), are PFN maps that `mlockall` does not pin, and the shrinker can zap them under memory pressure (1 to 3 minor faults per 1200 requests on a loaded laptop).
- Residency: `MakeIndirectAllocationsResidentAsPack=1` returned all-zero rows under pressure; the fix was `DisableIndirectAccess=1` plus `zeContextMakeMemoryResident` on every buffer.
- **Silent zero rows above roughly 55 to 65 percent of MemAvailable** at start (`I915_GEM_EXECBUFFER2` EFAULT, never surfaced to the program). Mitigation that shipped: startup self-check, NaN for any all-zero row, unpadded layout, dropping the page cache while loading. This is the single most dangerous Intel gotcha for an exactness-first engine: the failure is silent and data-dependent.
- Allocations above 4 GiB need `-ze-intel-greater-than-4GB-buffer-required` at compile time (fork `CMakeLists.txt:230`) and, through the SYCL/UR path, `UR_L0_ENABLE_RELAXED_ALLOCATION_LIMITS=1` (`SYCL.md:847`); with raw Level Zero fwe sets the relaxed-size descriptor itself.
- Power: the iGPU idles hard between requests; forcewake plus a "memwarm" spinner cut engine round trip 1.97 to 1.26 ms (`experiments.md:1006,1040`). Expect the same on a decode loop that calls the GPU for a few hundred microseconds per layer.

### 3.6 Matrix hardware: XMX on Xe-LPG+ (DPAS)

- The fork's SYCL backend documents ARL-H as Xe-HPG class for XMX: "8x8x16 sub-group-8 (Xe-HPG: Arc A-series, ARL-H; there it works on 16 rows a thread and reads with 1D block loads, since that architecture has half the register file and no 2D block loads)" versus "8x16x16 sub-group-16 of f16 or bf16 (Xe2, Xe-HPC)" (`llama-fork-bankinv/docs/backend/SYCL.md:836`); the AOT build picks sub-group 8 for `arl-h` / `12.74.` (`ggml/src/ggml-sycl/CMakeLists.txt:288-297`); joint_matrix shapes on Xe-HPG: f16 8x8x16 and bf16 8x8x16 (`SYCL.md:839`). Operand types f16, bf16 (tf32 needs Xe2 or newer), accumulation always f32 (`SYCL.md:840`). The s8 x s4 / s8 x s8 DPAS flash-attention path is Xe2-only (`ggml/src/ggml-sycl/fattn-dpas.hpp:6`, `SYCL.md:821`).
- Intel's matrix extension lists `intel_gpu_arl_h` in the same combination group as `intel_gpu_dg2_g10/g11/g12`, with int8 (u8/s8 mixes to s32) and fp16/bf16 (to f32 or 16-bit) combinations, K = 32 for int8 and 16 for 16-bit types ([sycl_ext_oneapi_matrix](https://github.com/intel/llvm/blob/sycl/sycl/doc/extensions/experimental/sycl_ext_matrix/sycl_ext_oneapi_matrix.asciidoc); the N column read as 16 in a garbled table render, while Intel's own sample code keys DG2 on `nsize == 8` ([Intel joint_matrix guide](https://www.intel.com/content/www/us/en/docs/oneapi/optimization-guide-gpu/current/programming-intel-xmx-using-sycl-joint-matrix.html)); take N = 8 as the working assumption, **verify by querying `matrix_combinations` on the NUC**).
- So: **int8 DPAS exists on ARL-H**, which is what a Q8_1-activation x Q4/Q5/Q6 dequant GEMM would want; the g53x work used only `dp4a` so far (`experiments.md:785`). The fork's `GGML_SYCL_XMX_AOT_SG` logic and `xmx-compat.hpp` emulation (`CMakeLists.txt:219-221`) show how shape mismatches were handled; fwe needs one XMX tile shape per target, chosen at runtime from the device query, no emulation.

### 3.7 Rust bindings for Level Zero and OpenCL

| Crate | Latest (crates.io, 2026-12-19) | Notes |
|---|---|---|
| `level-zero-sys`, `ze-sys`, `level_zero`, `oneapi-level-zero-sys`, `levelzero` | **do not exist** on crates.io | (`ze` 0.1.0 is a German-words crate.) |
| `oxicuda-levelzero` | 0.5.5, 2026-08-13, 564 downloads | "pure Rust, libloading", loads `libze_loader.so`; part of a CUDA-emulation project; tiny user base. Useful only as a reference. |
| `opencl3` / `cl3` | 0.12.4 (2026-10-24) / 0.13.3 (2026-12-17), about 0.8 M downloads each | Mature OpenCL 3.0 bindings; `cl3` is the raw layer. Would pull in the OpenCL ICD path (3.4 route 4). |
| `cl-sys` | 0.4.3, 2023 | Stale FFI. |

Recommendation: no suitable Level Zero `-sys` crate exists, so fwe writes its own `dlopen` table for `libze_loader.so.1` (about twenty entry points: driver/device enumeration, context, `zeMemAlloc{Host,Device,Shared}`, `zeContextMakeMemoryResident`, `zeModuleCreate/GetNativeBinary/Destroy`, `zeKernelCreate/SetArgumentValue/SetGroupSize`, command list create/append/close, queue execute, event and fence) plus `libocloc.so` (`oclocInvoke`, `oclocFreeOutput`), generated from `ze_api.h` 1.22 and reviewed by hand. Same pattern as `sys.rs`.

### 3.8 Known gotchas, Intel iGPU

1. **Silent all-zero rows under memory pressure** (3.5). Self-check at startup and a NaN sentinel per row are mandatory, not optional.
2. **No coherence inside a running kernel** (3.5): no mailbox kernels, no GPU-side spin waits, hand over at command boundaries only.
3. **i915 versus xe** (3.2): everything measured so far is i915; do not flip to xe via `force_probe` on 6.8.
4. **Archive packages are two years old** on 24.04 (3.3); ship the runtime in the image.
5. **Render group** permission on `/dev/dri/renderD*` (3.3).
6. **4 GiB buffers** need the compile flag and relaxed allocation limits (3.5).
7. **Level Zero does not cache compiled modules on disk** (3.4): fwe must own the native-binary cache, keyed by source hash plus driver/IGC version.
8. **Idle power management** adds about a millisecond per request without a keep-awake (3.5).
9. **Minor faults on GEM mmaps** are not pinned by `mlockall` (3.5), relevant to the "zero faults" gate.
10. **4 KiB PTEs only** for USM mappings (3.5): TLB pressure on a 40 GB expert set is real; layout for locality.

## 4. The CUDA family: 4060 Ti, Spark, GH200

### 4.1 What is already true

fwe's CUDA backend `dlopen`s `libcuda.so.1` and `libnvrtc.so` (13, 12, unversioned, then `/usr/local/cuda/lib64`), never links CUDA (`fwe-engine/crates/backend-cuda/src/sys.rs:1,185,242-246`); NVRTC compiles each `.cu` unit to PTX for the newest `compute_XY` the loaded NVRTC supports that is not above the device, and the driver JITs it ("Compiling needs only `libnvrtc`, never a GPU, which is what `fwe verify-nvrtc` relies on", `nvrtc.rs:1-8`); engine options are no fast math and `--fmad=true`, with `--use_fast_math` only for the verify path that proves units also compile the way llama.cpp builds them (`nvrtc.rs:66-73`). The plan's correction 2 stands: `fwe verify-cuda` is tolerance-based today (`glm-on-fwe-plan-2026-12-18.md`, section 2, item 2).

### 4.2 Per box

- **gpu node, RTX 4060 Ti.** The memory file records **8 GB**, PCI `10de:2803`, AD106, PCIe 4.0 x8, ReBAR on with an 8 GiB BAR1 (`memory/project_gpu_node_4060ti.md:11-12,18`). The PCI ID repository maps `2803` to "AD106 [GeForce RTX 4060 Ti]" and `2805` to "AD106 [GeForce RTX 4060 Ti 16GB]" ([pci-ids 2803](https://admin.pci-ids.ucw.cz/read/PC/10de/2803), [pci-ids 2805](https://admin.pci-ids.ucw.cz/read/PC/10de/2805)). **The task text's "16 GB" conflicts with the box's own ID; the memory file and the PCI ID say 8 GB.** Both variants share the 128-bit GDDR6 bus at 18 Gbps, 288 GB/s ([TechPowerUp 16 GB review](https://techpowerup.com/review/nvidia-geforce-rtx-4060-ti-16-gb), [Gigabyte spec](https://www.gigabyte.com/Graphics-Card/GV-N406TWF2-16GD/sp)). Driver: the open-source `nvdriver` with Ubuntu 580.196.07 userspace, `gpu-unlock`, memory offset +2000 (soak-tested; +3000 failed), fwe Qwen4 run at 25.75 tok/s decode using 2.9 GB VRAM (`memory/project_gpu_node_4060ti.md:36-37,76`). Host to GPU 13.4 GB/s measured; NVMe to VRAM P2P 7.47 GB/s via the fork's `vram-p2pmem` branch (`:44-48`). This box is the small-VRAM role-split case `ARCHITECTURE.md` was written for.
- **Spark, GB10.** 128 GB LPDDR5X, 256-bit, 273 GB/s rated ([NVIDIA DGX Spark hardware](https://docs.nvidia.com/dgx/dgx-spark/hardware.html)); observed 227 GB/s in mmvq-shaped reads, 248 GB/s streaming ceiling, 184 GB/s average over a token (`memory/project_inference_platform_core.md:116,129-130`); about 121 GB usable (`experiments.md:626`). Production image: `nvidia/cuda:13.0.1-devel-ubuntu24.04`, `CMAKE_CUDA_ARCHITECTURES=90;121` (`kimi-k3-spark/docker/llamacpp-spark.Dockerfile:17-18,26,41`). CUDA 13.0 "supports all NVIDIA architectures from Turing through Grace Blackwell", NVRTC component 13.0.48, Maxwell/Pascal/Volta removed ([CUDA 13.0 release notes](https://docs.nvidia.com/cuda/archive/13.0.0/cuda-toolkit-release-notes/index.html)); current NVRTC docs list `compute_121`, `sm_121`, `compute_121a/f` ([NVRTC 13.5 docs](https://docs.nvidia.com/cuda/nvrtc/index.html)). Older toolkits (12.8) fail NVRTC for sm_121 ([NVIDIA forum](https://forums.developer.nvidia.com/t/cupqc-sdk-0-4-1-crashes-on-dgx-spark-gb10-sm-121-does-blackwell-support-exist/361506), anecdotal); fwe's fallback to the newest known `compute_XY` would land on `compute_120` with a 12.8 NVRTC, which is **unverified to run on GB10** (sm_120 versus sm_121 compatibility is disputed in forum posts). Pin NVRTC 13.x in the fwe image. Unified memory: one pool, so `cuMemHostAlloc` versus `cuMemAlloc` is a cache-policy choice, not a bandwidth one; the fork has a UVM experiment doc (`kimi-k3-spark/docs/uvm-experiment.md`, not re-read here).
- **GH200.** 96 GB HBM3 at "up to 4 TB/s" (datasheet) and 4,023 GB/s peak (benchmark guide); LPDDR5X "up to 480 GB, up to 512 GB/s" on the datasheet but 384 GB/s for the 480 GB configuration in the benchmark guide; NVLink-C2C 900 GB/s ([datasheet](https://dam-cdn.nvd.orangelogic.com/AssetLink/tkno03fa645gb7f33w60rf200d330420.pdf), [benchmark guide](https://docs.nvidia.com/gh200-superchip-benchmark-guide.pdf)). The box: 64 Neoverse-V2 cores, 525 GiB RAM with HBM as NUMA node 1, **64 KiB pages**, driver 580.105.08 (CUDA 13 capable), `nvcc` 12.8 (`~/.claude/CLAUDE.md`, gh200-dev section). The fork's HBM tier binds pages to the HBM node with `mbind`, which Docker's default seccomp blocks ("binding ... to the HBM node failed: Operation not permitted", `memory/project_inference_platform_core.md:292-293`); Kubernetes runs unconfined. With NVRTC 12.8, `compute_90` is native, so no fallback is exercised there.

### 4.3 CUDA-family gotchas

1. **The 4060 Ti is 8 GB by its PCI ID**, not 16 GB; recheck before planning VRAM budgets.
2. **64 KiB pages on the GH200** break binaries that assume 4 KiB (`CLAUDE.md`); any page-granular arena math in fwe must read `sysconf(_SC_PAGESIZE)`.
3. **NVRTC version must know `compute_121`** on the Spark (13.x); the "newest known arch" fallback is unverified on GB10.
4. **HBM NUMA binding needs seccomp unconfined** in Docker on the GH200.
5. **Two production arithmetics** (plan section 2, item 1): parity means the fork's CUDA order, and fwe's CUDA path is still tolerance-checked.

## 5. What the three native backends share, and what they do not

| | CUDA (today) | HIP | Level Zero |
|---|---|---|---|
| Runtime loader | `dlopen libcuda.so.1`, `libnvrtc.so` | `dlopen libamdhip64.so`, `libhiprtc.so` | `dlopen libze_loader.so.1`, `libocloc.so` (if OCLC unsupported) |
| Source unit | `.cu`, `extern "C" __global__` | `.hip` (same text, HIP headers) | `.cl`, `__kernel` |
| Portable IL | PTX (forward compatible) | none (per-gfx code object; bitcode tied to ROCm version) | SPIR-V (portable), native binary per device |
| Module load | `cuModuleLoadData` | `hipModuleLoadData` | `zeModuleCreate` + `zeKernelCreate` |
| Launch | `cuLaunchKernel` | `hipModuleLaunchKernel` | `zeCommandListAppendLaunchKernel` on an immediate list, or a closed list on a queue |
| Compile cache | driver JIT cache | Comgr cache (`AMD_COMGR_CACHE`) | none in the driver; fwe owns it |
| Warp / wave / sub-group | 32 | 32 (wave32 WMMA) or 64 (`wavefrontsize64` feature listed for gfx1151) | 16 (fork uses 16; XMX tile sub-group 8 on Xe-HPG) |
| int8 dot | `__dp4a` | `__builtin_amdgcn_sudot4` | `__builtin_IB_dp4a_ss` |
| Matrix unit | tensor cores (mma) | WMMA 16x16x16 | XMX/DPAS 8-row tiles |
| Host-coherent memory | `cuMemHostAlloc` | `hipHostMallocCoherent` (fine-grained) | `zeMemAllocHost` (coherent at command boundaries only) |

The exactness contract (`glm-on-fwe-plan-2026-12-18.md`, section 3) is per reduction order, and the three dot-product instructions above round identically for int8 x int8 into int32 (exact integer math), so the Q8_1-activation GEMV order can be the same on all three; the float parts (scales, accumulation order, `fma` contraction) are where `--fmad`, `-ffp-contract` (HIP/clang) and IGC's defaults differ. Settle the contraction flag in each backend's `Options` twin of `NvrtcOptions` before any kernel is written.

## 6. Cross-box bandwidth summary

| Box | Pool | Theoretical | Observed | Source |
|---|---|---|---|---|
| EVO-X5 Pro | LPDDR5X-8533, 256-bit | 273 GB/s | none yet | STH; AMD spec is 256 GB/s for the 8000 MT/s 395 ([AMD](https://www.amd.com/en/products/processors/laptop/ryzen/ai-300-series/amd-ryzen-ai-max-plus-395.html)) |
| nuc1 / nuc2 | 2 x DDR5-5600 | 89.6 GB/s | CPU 64 to 74; iGPU unmeasured on nuc2 (38 on single-channel nuc3, 75 on dual-channel laptop) | `experiments.md:626,1037`; `memory/project_inference_platform_core.md:56`; `glm53-kernels.md:85` |
| gpu node | GDDR6 128-bit 18 Gbps | 288 GB/s | +11 percent decode at +2000 offset; DDR5-5200 host 53.4 GB/s | `memory/project_gpu_node_4060ti.md:37,70-71` |
| Spark | LPDDR5X 256-bit | 273 GB/s | 227 mmvq-shaped, 248 streaming | `memory/project_inference_platform_core.md:116,129-130` |
| GH200 | HBM3 96 GB; LPDDR5X 480 GB | 4,023 GB/s; 384 to 512 GB/s | not in notes | NVIDIA datasheet and benchmark guide |

## 7. What this means for the plug-in model (short)

- Three native backends, one trait, as `ARCHITECTURE.md` already draws it. Each backend crate owns: a `dlopen` table, an `Options` type fixing contraction and fast-math, a `KernelUnit` set in its own language, a module cache policy, and an allocator that knows which memory is coherent when.
- The `.cu` rule generalises: device source files are flat `extern "C"` kernels in the vendor's C dialect, no host code, no vendor BLAS. HIP source can literally be the `.cu` text with `#include <hip/hip_runtime.h>`; OpenCL C is a rewrite, and a shared generator is the wrong first step (see "zero legacy": write the three, then factor what is provably identical).
- Memory planners differ most: discrete (gpu node), unified-with-carve-out (EVO-X5), unified-flat (Spark, NUCs), two-tier NUMA (GH200). `DeviceCapabilities` needs a memory topology field before a second native backend lands.

## 8. Unverified items and the command that settles each (do not run without a window where one is needed)

| # | Claim | Box | Command |
|---|---|---|---|
| 1 | gfx1151 reported, no xnack | EVO-X5 Pro | `rocminfo \| grep -A3 gfx1151` (look for `xnack` in the ISA name) |
| 2 | hipRTC compiles for gfx1151 and the module runs | EVO-X5 Pro | small C or Rust probe: `hiprtcCompileProgram` with `--gpu-architecture=gfx1151`, `hipModuleLoadData`, launch |
| 3 | `hipMallocManaged` is a shared mapping, no migration; `hipHostMallocCoherent` read bandwidth equals `hipMalloc` | EVO-X5 Pro | bandwidth probe over the three allocators |
| 4 | GTT after the BIOS change and `ttm.pages_limit` | EVO-X5 Pro | `cat /sys/module/ttm/parameters/pages_limit; cat /sys/class/drm/card*/device/mem_info_gtt_total /sys/class/drm/card*/device/mem_info_vram_total` |
| 5 | Which KMD drives 00:02.0 | nuc1, nuc2 | `cat /sys/bus/pci/devices/0000:00:02.0/driver/module/name` (or `lspci -k -s 00:02.0`) |
| 6 | compute-runtime implements `ZE_MODULE_FORMAT_OCLC` | nuc2 (or laptop with the same NEO) | `zeModuleCreate` with format 3 on a one-line kernel; check for `ZE_RESULT_ERROR_INVALID_ENUMERATION` |
| 7 | XMX combinations and sub-group sizes on ARL-H | nuc2 | `sycl-ls --verbose` from the oneAPI container, or `zeDeviceGetModuleProperties` and the SYCL `matrix_combinations` query |
| 8 | iGPU streaming read bandwidth on a dual-channel NUC | nuc2 | the `bw.cpp` tool from `~/glm53-work` (laptop) rebuilt for nuc2 |
| 9 | `cl_intel_subgroup_matrix_multiply_accumulate` present | nuc2 | `clinfo \| grep matrix` |
| 10 | 4060 Ti VRAM size | gpu node | `nvidia-smi --query-gpu=memory.total,pci.device_id --format=csv` |
| 11 | NVRTC in the fwe image lists `compute_121` | Spark (image build, no window) | `fwe verify-nvrtc` against NVRTC 13.x in the arm64 image |
| 12 | sm_120 PTX runs on GB10 (fallback path) | Spark | compile one unit to `compute_120` with NVRTC 13 and launch; only if 11 ever needs the fallback |

The laptop can settle 6 and 7 for the same NEO version if its Meteor Lake iGPU (Xe-LPG, no XMX) is enough; it is not enough for 7's XMX rows.

## 9. Sources not cited inline

- Community gfx1151 guides consulted for the GTT picture and ROCm history, all unverified: [tinycomputers ROCm 7.0 to 7.2](https://tinycomputers.io/posts/upgrading-rocm-7.0-to-7.2-on-amd-strix-halo-gfx1151.html), [howquant ROCm 7.14](https://howquant.dev/guides/install-rocm-7-14-strix-halo/), [ollama issue 14855](https://github.com/ollama/ollama/issues/14855), [Framework Desktop Fedora guide](https://community.frame.work/t/amd-strix-halo-llama-cpp-installation-guide-for-fedora-42/75856), [webonomic Ubuntu guide](https://dev.webonomic.nl/setting-up-unified-memory-for-strix-halo-correctly-on-ubuntu-25-04-or-25-10), [level1techs half-memory thread](https://forum.level1techs.com/t/rocm-can-only-use-half-of-the-unified-memory-on-my-strix-halo/253152).
- Intel press for the 225H iGPU: [Wccftech Arc 130T](https://wccftech.com/intel-arrow-lake-xe-lpg-arc-130t-igpu-faster-lunar-lake-xe2-arc-140v-igpu-benchmark/), [Notebookcheck 130T](https://www.notebookcheck.net/Intel-Arc-130T-Benchmarks-and-Specs.942051.0.html).
- Intel compute-runtime 26.18 release (the NUCs' pinned user-mode driver): [26.18.38308.1](https://github.com/intel/compute-runtime/releases/tag/26.18.38308.1).
- Phoronix on ROCm in Ubuntu 26.04: [Canonical to distribute ROCm](https://phoronix.com/news/AMD-ROCm-Ubuntu-26.04-LTS), [Radeon Software 26.12](https://phoronix.com/news/radeon-software-linux-26.12).
