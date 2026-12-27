# 06. Cluster runtime: plan addendum (tracks H, I, D, P, O)

> **Superseded in §4.1 and §6 item 1 on 2026-12-26 by
> [`07-universal-ieee-lane32-and-matrix-tiers.md`](./07-universal-ieee-lane32-and-matrix-tiers.md):**
> `IeeeLane32` (`ieee-lane32@v1`) + exact integer matrix-core prefill `IeeeInt8Tile`
> (`ieee-int8-tile@v1`) is now the **single universal serving standard across CUDA, HIP, Level Zero,
> and CPU**, with per-architecture instruction optimizations (`__dp4a` / `mma.sync.s32.s8`,
> `sudot4` / `wmma_i32_iu8`, `dp4a` / `dpas.s32.s8`, `vpdpbusd` / `sdot`) underneath and explicit
> KLD-gated `ReferenceOrder` tiers for optional float/low-bit compute. `GgmlCpuNeon` and `CudaMmvq`
> remain offline fork-parity harness orders only.

Written Saturday 2026-12-19 (US Pacific) on the laptop, from the five survey files in this
directory (`01` to `05`), the GLM plan (`../glm-on-fwe-plan-2026-12-18.md`, below "the plan"), the
brief (`../glm-on-fwe-baseline-brief.md`), the run log (`../glm-on-fwe-log.md`),
`fwe-engine/AGENTS.md`, `fwe-engine/ARCHITECTURE.md` and the `owner-rust-style` skill. Nothing was
run on the Spark, the GH200 (read-only `git log` of a local clone only), the NUCs or the EVO-X5.
Every factual claim cites a file and line, a survey section, or a URL; anything not read from one
of those is marked **unverified**. Box names only, no addresses or hostnames. This is an addendum:
it does not change the plan's M0 to M6 tables, it adds tracks beside them.

Pins: fwe-engine `origin/main` `dbb8dee` (G3a merged as #45; the surveys were written at `da59cc9`
and `6b2c0f9`); fork `~/repos/llama-fork-bankinv` main `028082ef8`; kimi-k3-spark `f1c047a`.

---

## 0. Decision record

Haley's decisions, as relayed in the task brief for this addendum on 2026-12-19 and in the
brief's Q27 revision (`glm-on-fwe-baseline-brief.md:8-10`): **Q27**, the development and parity box
for GLM is the GH200's CPU and disk, never its GPU outside a window, and not seattle-4; **Q28**,
fwe-engine is the single inference runtime for the home cluster, with a plug-in model for weight
formats and hardware, and with **native** backends for each vendor: HIP/ROCm for AMD and
Level Zero / oneAPI for Intel, "as bare metal as possible on day one" because every token per
second counts, riffing from the llama.cpp fork's backends as prior art (Q28's wording is from the
task text; **unverified** against a written record of hers). She wants a Kubernetes operator for it
(`05-k8s-operator.md:3-4`). No model downloads: model bytes come from boxes that already hold them
(brief §7 "Model files on the GH200 (nothing to download or copy)", `:182-198`; the Spark holds
the Q2 file, plan `:350`). This addendum takes
those as fixed and plans five tracks around the GLM milestones: **H** (HIP backend on the EVO-X5
Pro), **I** (Level Zero backend on a NUC), **D** (decoders), **P** (plugin contracts for models and
hardware) and **O** (the operator).

### 0.1 Two framing corrections before the tables

1. **The NUCs are serving Q2 experts today, from CPU, outside Kubernetes.** (Corrected in
   verification, 2026-12-19.) The surveys said the remote tier was commented out and the NUC
   manifests parked (`04-decoders-and-model-plugins.md:35`, `05-k8s-operator.md:51,56-59,70-77`);
   they read the local argo-things checkout on branch `revert-269`, whose `glm53-spark.yaml` is the
   434-line version. On `origin/main` the file is 520 lines after argo-things #281 (`713d40c`,
   "60 GB bank with the two NUC expert boxes"): the header says "Since 2026-12-18 the remote expert
   tier is on: two NUC boxes serve the experts the 60000 MiB host bank does not hold ... bit-exact
   with the local path" (`glm53-spark.yaml:18-19` on `origin/main`), `LLAMA_EXPERT_STORE_REMOTE_CONFIG`
   points at `/remote/remote.conf` (`:433-434`), that file is the ConfigMap `glm53-spark-remote`
   (`:504-520`, one `box name= addr= set=` line per NUC), and the set files are a read-only hostPath
   `/srv/glm-5.3-flash/placement/q2place-v2` (`:500-502`). The boxes answer with the exact CPU server
   `f53q` as a systemd unit `f53q-warm` on each NUC (kimi-k3-spark #47; manifest comment `:426-429`);
   the Kubernetes expert-box Deployments (`glm-nuc2.yaml`, `glm-nuc3.yaml`) are still at zero
   replicas and `k3x-nuc2.yaml` at one. Plan correction 7 and decision 7 ("Out", plan `:95`, `:354`)
   predate #281. So track I **has** a consumer, the live remote tier, and the question for the NUCs
   is not "a role" but "does the iGPU beat `f53q` on the same bytes" (section 1.2, N2); the operator
   must own the `remote.conf` equivalent and the set files (section 2.5, O6 and O13).
2. **The gpu node's RTX 4060 Ti is the 8 GB part by its PCI id** (`10de:2803`,
   `memory/project_gpu_node_4060ti.md:12`; `01-hardware-toolchains.md:202`,
   [pci-ids 2803](https://admin.pci-ids.ucw.cz/read/PC/10de/2803)). The task text says 16 GB. Until
   `nvidia-smi --query-gpu=memory.total` says otherwise, plan on 8 GB; it is a verify box, not a
   serving box (`04:353-356`).

### 0.2 What changed since the surveys were written (from the run log)

| Survey statement | Now | Source |
|---|---|---|
| `05` OP2: ES2 `expert_bank.rs` not merged, port carries its own slot arithmetic | ES2 merged as #43 `97ebb90`; `fwe_core::expert_bank` exists, production trace replay 97.654 % hit rate equals the fork planner | `glm-on-fwe-log.md:29`; `git ls-tree origin/main crates/core/src` lists `expert_bank.rs` |
| `04` D row: IQ2_XS missing, 1.0 h | G2 merged as #44 `6b2c0f9`: `QuantType::Iq2Xs` and `fwe_core::ggml_dot` (NEON order) with 774 tensors bit-equal to the fork | `glm-on-fwe-log.md:31` |
| `03` §2.1: the M1 reference order is NEON "only because the parity box is aarch64" | Confirmed by the G2 ISA check: dequant and activation bytes equal on x86 and NEON, `vec_dot` differs for every IQ and K type and 643 of 645 Q8_0 tensors | `glm-on-fwe-log.md:30`; `docs/glm-ref-data/g2-isa/` |
| `04` §2: `Glm5Spec` not yet in core | G3a merged as #45 `dbb8dee`: `fwe_core::glm5` (`Glm5Spec`, `McHyperConnection`), `fwe_core::ggml_ops` | `glm-on-fwe-log.md:32` |
| `01`, `02`, `04` disagree on the ROCm version that first lists gfx1151 (10.2.0 on 2026-11-18 per `01:40-43`; 7.2.1 per `02:229-231`; 7.2.1 to 10.1.0 for Ubuntu 26.04 per `04:281-289`) | They read three different AMD pages on the same day: the Core SDK release notes and compatibility matrix (10.2.0, gfx1151 "Gorgon Halo", Ubuntu 26.04.1 GA kernel 7.0 and 24.04.5 HWE 7.0, inbox driver), the Radeon/Ryzen native-Linux matrix (covers 7.2.1 only, Ubuntu 24.04.4 only), and the RDNA 3.5 system-optimization table (stable: 7.2.1 to 7.2.4, 7.14.x, 10.0.0, 10.1.0; unsupported: 7.1.x, 6.4.x; 10.2.0 not yet in that table). All three re-read 2026-12-19 and consistent with each other. The string to pin is **ROCm 10.2.0 from AMD's repository**; the Ubuntu archive's 7.1.0 (`01:43`, Canonical blog, **not re-read**) is the version AMD marks unsupported for these APUs | `01:40-43` ([release notes](https://rocm.docs.amd.com/en/latest/about/release-notes.html), [matrix](https://rocm.docs.amd.com/en/latest/compatibility/compatibility-matrix.html)); `02:229-231` ([Radeon/Ryzen matrix](https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/compatibility/compatibilityryz/native_linux/native_linux_compatibility.html)); `04:281-289` ([RDNA 3.5 page](https://rocm.docs.amd.com/en/latest/how-to/system-optimization/strixhalo.html)). Settled by measurement E1 below. |
| `05` §1.1: "the current manifest has no `remote.conf` ConfigMap", remote tier commented out; `04` §1.1: NUCs "parked, 0 replicas" | argo-things #281 (`713d40c`, 2026-12-18) turned the remote tier on with ConfigMap `glm53-spark-remote` (`remote.conf`), a 60000 MiB bank and two NUC boxes served by `f53q-warm` systemd units (section 0.1, item 1) | `argo-things` `origin/main` `configs/kimi-k3/glm53-spark.yaml:18-19,426-434,497-520`; `git log origin/main -- configs/kimi-k3/glm53-spark.yaml` |

---

## 1. First measurements, before any HIP or Level Zero kernel is written

Each step is thirty to sixty minutes, names the tool and the number it yields, and writes that
number into the ops repo (box-specific values never go into `fwe-engine`, `AGENTS.md` §1 "Public
privacy discipline"). The EVO-X5 steps run after it joins the cluster and after Haley or the main
agent has done E0 at the console; the NUC steps run only inside a window the main agent opens.
Steps are ordered so each one's result is an input to the next.

### 1.1 EVO-X5 Pro (40-CU RDNA 3.5 APU, 192 GB LPDDR5X)

| # | Step | Tool | Number it yields | Minutes | Source for why |
|---|---|---|---|---|---|
| E0 | **Done 2026-12-19, no step left.** The BIOS "UMA Frame buffer Size" is at its minimum, 4 GB (the BIOS offers only 4, 48 or 128 GB, so AMD's 0.5 GB is not reachable on this board), and the kernel command line sets `ttm.pages_limit=41943040` (160 GiB of GTT). Live: VRAM 4 GiB, GTT 160 GiB, about 180 GiB visible to Linux. H3 and every E step need no BIOS, TTM or reboot step. What remains is a memory budget, see the note under this table. | `cat /sys/module/ttm/parameters/pages_limit`; `cat /sys/class/drm/card*/device/mem_info_vram_total mem_info_gtt_total`; `grep -E 'MemTotal\|MemAvailable' /proc/meminfo` (read-only checks before each measurement) | Read-only confirmation of the numbers above, plus MemAvailable at measurement time | 5 | `memory/project_evo_x5_pro.md`; `01:59-70`; `05:361-368` |
| E1 | Install the ROCm 10.2.0 userspace from AMD's repository, on the host or in a container over the inbox `amdgpu` of kernel 7.0 (decision 4). | `rocminfo \| grep -A3 gfx1151`; `hipcc --version`; `ls /opt/rocm/lib/libhiprtc.so*` | The ISA string (expect `gfx1151` with no `xnack`), the ROCm version string, whether `libhiprtc.so` is present as its own library | 45 | `01:40-57` (hipRTC separate since ROCm 7.0; no xnack listed for gfx1151 in LLVM); `02:226-237` (kernel-7.0 KFD compatibility **unverified**) |
| E2 | hipRTC probe: compile one fwe `.cu` unit with a 30-line HIP prelude (`__half2float` for the PTX `cvt` asm, 64-bit mask type, `FWE_WARP 32`) for `--gpu-architecture=gfx1151`, load with `hipModuleLoadData`, launch, read back. Also record device facts. | 100-line C probe against `hiprtc.h` and `hip_runtime_api.h`; `hipGetDeviceProperties` | Pass or fail; compile time in ms; `warpSize` (expect 32), `gcnArchName`, shared memory per block (MMQ wants 48 KiB), `hipDeviceAttributeHostRegisterSupported` | 45 | `02:196-207` (fwe kernels port by one header; `f16_to_f32` asm is the one break); `03:142-155` (wave32, `-mno-wavefrontsize64` moot); `01:48-57` |
| E3 | Bandwidth sweep over the four allocators and the CPU: a 60-line HIP streaming-read kernel over 4 GiB in `hipMalloc`, `hipHostMalloc(hipHostMallocCoherent)`, `hipHostRegister` of a `malloc`'d or `mmap`'d region, and `hipMallocManaged` (expect no migration, plain shared mapping); `rocm-bandwidth-test` for copy rates; a CPU STREAM-style read for the host side. | `rocm-bandwidth-test` (ships with ROCm); the probe kernel; `perf stat` or a 20-line Rust reader for the CPU | GB/s per allocator against the 273 GB/s theoretical; the copy rate; whether registered host memory reads at the same rate as `hipMalloc` (AMD says yes on these APUs) | 60 | `01:72-83` (AMD: "no performance distinction", `hipMemcpy` is a real copy); `01:235` (273 GB/s LPDDR5X-8533, **computed, unverified** on this board); `03:365-369` |
| E4 | Arithmetic profile as hipRTC builds it: compile the Q8_0 dot unit with and without `-ffp-contract=off` and `-fgpu-flush-denormals-to-zero`, dump ISA (`--save-temps`), run a denormal probe and an `fma` probe (an `a*b+c` whose single and double rounding differ). | `hipcc --save-temps -O2 --offload-arch=gfx1151 ...`; `grep v_fma_f32 \| v_mul_f32 \| v_add_f32`; the probe binary | Three answers written into the order's device-profile fixture: denormals IEEE or flushed by default; contraction on or off by default (clang HIP default is `fast`); whether `-ffp-contract=off` yields separate `v_mul`/`v_add` at every site | 45 | `03:88-110` (contraction decided per site by the backend); `03:79` (clang: IEEE denormals by default on gfx9+); `02:395-396` |
| E5 | The fork's own HIP build on the box: `GGML_HIP=ON -DGPU_TARGETS=gfx1151`, run the G1 tiny-GGUF rig twice, and if the Q2 file is present (decision 2) `llama-bench` on it. | the fork's CMake; `tools/glm5-ref/run_fork.sh` (fwe-engine); `llama-bench` | Does it build at all (the fork's HIP CI has segfaulted in clang on every run since 2026-12-12); is it deterministic run to run; its dots versus the NEON and CUDA golds (expect: dequant equal, every dot different); and, if the file is there, **the fork's tok/s on this box**, which is the speed bar for H12 | 60 | `02:33-47`; `03:350-354`; `02:251-255` (HRX/Loom and Vulkan as fallbacks if HIP does not build) |

Only E0 to E4 gate the first kernel PR (H5). E5 is the speed reference and can run later.

**Memory budget on the EVO-X5 Pro (2026-12-19).** The box now serves production: the Spark's expert mirror (`f53q-warm`, about 43 GiB mlocked, cores 0-11) and a third GLM router head on Vulkan (`glm53-evo1`, cores 12-15, about 96 GiB of model in GTT plus KV). MemAvailable is about 25 GiB, CPU governor on performance. So: every E step and H3 onward must fit inside the free memory measured just before it runs, or wait for a window in which `glm53-evo1` is stopped (safe: glm-router fails over to the other heads). `f53q-warm` stays up in every window, because the Spark's remote tier reads from it (if it does stop, output stays exact, only slower). E3's 4 GiB buffers fit; E5 with the Q2 file (about 109 GB) and any fully resident model run need the `glm53-evo1` window. Never touch either service's memory, cores, BIOS, TTM or reboot state. **Cores:** the box has only 16 physical cores; CPUs 16-31 are the SMT siblings of 0-15, so no core is free. Siblings 16-27 would disturb `f53q-warm`'s latency; only CPUs 28-31 (siblings of `glm53-evo1`'s 12-15) are acceptable for a measurement pod, capped at 20 GiB. **Access decided 2026-12-19 (Haley): GPU work on the box happens only in windows with `glm53-evo1` stopped.**

**Window procedure (the main agent runs it; the engineer never gets host shell access).**

Device access: the box's iGPU is in the cluster's AMD NodeFeatureRule, so the AMD device plugin advertises `amd.com/gpu`
on that node. An engineer's pod requests `amd.com/gpu: 1`, pins to the node by `nodeName`, and tolerates the
`kimi-k3/reserved` taint. It is not scheduled outside a window.

1. **Before.** Check glm-router health, and check that the Spark and GH200 backends are up. Stop the `glm53-evo1`
   systemd unit on the host (`sudo systemctl stop glm53-evo1`, login details in the operator's private notes, not here).
   Confirm glm-router marks that backend down. Note the start time in US Pacific.
2. **During.** The pod's memory limit is at most 100 Gi. MemAvailable with `glm53-evo1` stopped is about 120 GiB, so
   that keeps at least 15 GiB spare. CPUs are pinned to 12-15 and 28-31 only. `f53q-warm` on cores 0-11 and their
   siblings 16-27 stays up and untouched. More cores or memory need the main agent's OK first. Keep the window as short
   as the step needs.
3. **After.** Delete the pod. Start `glm53-evo1` again (`sudo systemctl start glm53-evo1`). Wait for its local
   `/health` to return ok, confirm glm-router shows the backend healthy again, and check that `f53q-warm` is still active
   (`systemctl is-active f53q-warm`). Note the end time in US Pacific in the log.

### 1.2 One NUC (Core Ultra 5 225H, Arc 130T iGPU, 64 GB), inside a window

| # | Step | Tool | Number it yields | Minutes | Source for why |
|---|---|---|---|---|---|
| N1 | Which kernel driver has the iGPU, and the CPU exact-kernel baseline on the same day: run the `q5k_fast` exact Q5_K GEMV from kimi-k3-spark at 8 and 14 threads. | `lspci -k -s 00:02.0` (a PCI bus address, not a network address); kimi-k3-spark `tools/exacttp` recipe | `i915` or `xe` (every tuning fact so far is i915); CPU GB/s (last measured 63.7 at 8 threads, 73.7 at 14, of an 81.8 streaming ceiling) | 30 | `01:124-129`; `kimi-k3-spark/tools/exacttp/RESULT.md:1-10` |
| N2 | **The go/no-go number:** iGPU streaming read bandwidth from host USM on this dual-channel box, with compute-runtime 26.44 and the Level Zero loader 1.34 bundled in a container (host untouched, as k3x did). | the `bw.cpp` tool from `~/glm53-work` rebuilt for the box, or `clpeak --global-bandwidth` in the oneAPI container; run as a user in the `render` group | GB/s read by the iGPU against N1's CPU number. If the iGPU is not clearly above the exact CPU kernel, a Level Zero backend only frees P-cores, it does not add bandwidth | 45 | `03:376-381` (the exact Arc kernel lost to the exact CPU kernel); `01:122` (38 GB/s on the single-channel sibling, 75 on a dual-channel laptop; nuc2 itself unmeasured); `01:133-136` (pin 26.44 + 1.34) |
| N3 | Toolchain facts for the order: does `zeModuleCreate` accept `ZE_MODULE_FORMAT_OCLC` (format 3) or must OpenCL C go through `libocloc.so`; which sub-group sizes the device offers (a 32-lane order needs 32, or a two-step 16-lane emulation); `CL_DEVICE_SINGLE_FP_CONFIG` for `CL_FP_DENORM` and `CL_FP_CORRECTLY_ROUNDED_DIVIDE_SQRT`; `cl_intel_subgroup_matrix_multiply_accumulate` present. | a 150-line Level Zero probe plus `clinfo` in the same container | Four yes/no answers written into the Intel device-profile fixture | 45 | `01:140-147` (OCLC **unverified** in 26.44); `03:382-389` (16 versus 32 lanes); `04:347-350`; `02:372-382` (`FP_CONTRACT` pragma, no fast-relaxed-math) |

Total measurement time: the rows sum to **seven hours** of agent time (E0 to E5 300 minutes, N1 to
N3 120 minutes; six hours if E5 is deferred), no PRs, two boxes. (Corrected in verification; the
first draft said five and a half.)

---

## 2. Tracks and PR tables

Format as in the plan §5: Id, Title, Port from, Gate, hours, Hardware. Hours use the plan's
§1.2 rules (math port with a reference 0.5 to 1.5 h; kernel or offload 0.5 to 2.5 h plus one
hardware run; server feature 1 h but two to three PRs; perf attempt 0.5 to 4 h, half pay off;
one fix PR per two feature PRs; plan `:58-67`). Calibration: M0 was planned at 10.25 h and the
eight PRs logged 11.5 to 11.75 h (`glm-on-fwe-log.md:20-29`: 2.5 + 0.75 + 1.0 + 0.75 + 1.25 +
1.25 + 2.5 + 1.5; `04:17-20` says 11.75), and G2 plus G3a were planned at 3.5 h (1.0 + 2.5,
plan `:165-166`) and logged about 4.0 h (`log:31-32`, "~2 h" each). So planned hours have run
about twelve to fifteen percent over; section 5 shows both the planned sum and a calibrated sum at
1.15. Rows that bundled more than four math ports in the first draft (H2, H5, H6, I2, I4) are
split below so each row stays inside the rule's range; `IeeeLane32` is a new specification, not a
port with an external reference, so its rows are priced at the top of the range. Every PR follows plan §11 and `AGENTS.md`: no
milestone or track ids in code or test names, five gates on x86_64 and aarch64, self-contained
tests, no box names in the public repo.

Hardware column: "CI" means no device; "EVO-X5" means the Halo box, which has no users and so no
windows to wait for once it is in the cluster; "nuc2 window" means a window the main agent opens.
No step in this addendum touches the Spark or the GH200 GPU.

### 2.1 Track P: plugin contracts (model and hardware)

Source: `04-decoders-and-model-plugins.md` §2.3 (E1 to E6, `04:175-196`) and §3.3 to §3.4 (H1,
H2, `04:360-363`). Everything here is CI-only; the one device check rides an existing window.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| P1 | `LayerCache` trait in `fwe-runtime`; `HybridLayerCache` and `Qwen4Cache` implement it; `SeqState<C: LayerCache>` | fwe `cache.rs:243-544`, `qwen4_model.rs:51-406`, `seq_state.rs:155-200` (`04:157,179`) | `cargo test -p fwe-runtime --lib`; Qwen4 and Qwen3.8 CPU 256-token md5 on the laptop unchanged; snapshot and rollback tests unchanged | 0.75 | CI, laptop |
| P2 | `ModelRunner` and `DraftHead` traits; both runners implement them by renaming; `ActiveEngine` replaced by `Engine<R>` behind an `EngineHandle` object; `EngineSeq` removed | fwe `model.rs:337-1485`, `qwen4_model.rs:1321-3460`, `cli/src/engine.rs:23-50,152,206-209` (`04:129,133,180`) | SV01 loopback tests unchanged; `fwe generate` ids identical on both models on the laptop CPU; `--call-trace` reached through a capability method, not a match arm | 1.0 | CI, laptop |
| P3 | `StageDigest` trait with the fork's FNV basis `1469598103934665603`; `fwe generate --stage-digests` for both existing models | spec README (`04:160`); `log:19` (basis) | digest of a fixed prompt stable across runs and thread counts on CPU | 0.5 | CI |
| P4 | `PreTokenizer` trait selected by `tokenizer.ggml.pre`; `Qwen2Split` is today's code | fwe `tokenizer.rs:670` (`04:136,182`) | existing `qwen_pretokenizer_*` tests unchanged | 0.5 | CI |
| P5 | `ChatDialect` trait; `ChatMl` wraps `render_qwen38_chat_prompt`; `routes.rs:235` dispatches by dialect | fwe `chat.rs:293`, `serve/routes.rs:235` (`04:137,183`) | `chat.rs:906` and `serve/tests.rs:109` unchanged | 0.5 | CI |
| P6 | `ModelLoader` registry keyed by `general.architecture`; the `engine.rs:152` ladder removed | fwe `gguf.rs:545` (`04:164,181`) | unknown architecture gives one error naming the known ones; auto-detection tests pass | 0.5 | CI |
| P7 | `fwe-core` device traits: `DeviceTarget`, `KernelBundle`, `DeviceCodeCompiler`, `DeviceAllocator`, `Launch`, `DigestHook`; `CudaBackend` implements them; `DeviceCapabilities` advertises `QuantType`s (a `WeightFormat::Ggml(QuantType)` variant or a type list) so the planner can say "this device runs Q4_K and IQ2_XS natively" | fwe `nvrtc.rs`, `raii.rs`, `sys.rs:44-240`, `backend.rs:10-182`, `tensor.rs:26-36` (`04:204-233,114-117,240-258`) | five gates; `verify-nvrtc` unchanged; the CUDA device check (`verify-cuda`, `verify-cuda-state`, Qwen4 ids) runs on the gpu node if Haley allows (decision 7), else inside B4's first window | 1.5 | CI; one CUDA run |
| P8 | Kernel bundle split: shared op sources plus a per-vendor prelude (`FWE_WARP`, shuffle, 64-bit mask type, `fwe_f16_to_f32` replacing the PTX `cvt` asm); `.cu` stays `extern "C" __global__` only; a `DeviceCapabilities` memory-topology field (discrete, unified flat, unified with carve-out, two-tier NUMA) | fork `vendors/hip.h:1-100,196-264`, `common.cuh:471-503` (`02:98-124`; `04:363`); `01:241-245` | `verify-nvrtc` still compiles every unit for 86, 90, 121; a parse-only test per unit in the bundle crate | 1.0 | CI |
| | **Track P total** | | | **6.25** | plus about three fix PRs, about 2.5 h |

Order and timing: P1, P2, P3 first and before G6, so `Glm5Runner` is written once against the
trait (`04:187-192`); P4 beside G5; P5 before SV11; P6 with G7; P7 and P8 before B6 so the M2
kernels land on the trait instead of on inherent methods (`04:373-375`). P1 to P3 are 2.25 h of
CI-only work and the M1 engineer is about ten hours (G3b, G3c, G4a, G4b) away from G6
(plan `:167-170`), so a second engineer can land them in time. If they are not in by G7, G7 lands
on the enum and P2 extracts afterwards (plan §11's one-hour cleanup, plan `:378`); nothing breaks.

### 2.2 Track H: HIP backend on the EVO-X5 Pro

Sources: `02` §1.4 and §4 (crate layout, port checklist), `03` §2 and §6 (named orders, fourteen
gates), `04` §3.3 to §3.4 (H1 to H6). The arithmetic order is `IeeeLane32` (section 4); the first
hardware PR is H5a and depends on measurements E0 to E4. Kernel order follows `02` §5
(`02:478-495`): quantize, dense GEMV, small ops, KDA, MLA and indexer, MoE, wire, speed.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| H1 | New crate `fwe-backend-hip`: `dlopen` table for `libamdhip64.so` and `libhiprtc.so` (about a dozen entry points each), RAII context, stream, buffers, module; `HipOptions` fixing `--gpu-architecture`, `-ffp-contract=off`, denormal flag, `-mcumode` or not; `fwe verify-hip-rtc` with no GPU | fwe `sys.rs:44-152`, `raii.rs`, `nvrtc.rs:66-104` (`01:101`, `04:228-230`); [HIP RTC guide](https://rocm.docs.amd.com/projects/HIP/en/latest/how-to/hip_rtc.html) (`01:48-57`) | every unit compiles for `gfx1151` in CI with the ROCm 10.2.0 userspace in the CI container and no device (**unverified** that AMD's debs install on the ubuntu-24.04 runner; fallback: the `rocm/dev-ubuntu-24.04:10.2.0-full` image, which exists on Docker Hub as of 2026-11-18); error type is `DeviceCodeCompile` with the log. Gate type: a CI job (`fwe verify-hip-rtc`), not a cargo test | 2.5 | CI |
| H2a | `fwe-core` `ieee_lane32.rs`, part one: the `IeeeLane32` reference order (section 4) as a written spec plus `ReferenceOrder` enum with `GgmlCpuNeon`, `CudaMmvq`, `IeeeLane32`; Q8_1 activation quantize with `d = amax / 127` written as a specified sequence; dot sequences for Q8_0, Q4_K, Q5_K, Q6_K (four types); 32-lane xor tree, explicit `fma`, no flush; `ARCHITECTURE.md` "Exactness Contract" rewritten to name orders | k3s `tools/glm53/g53exact.h:57-66,137,144-145` (structure only), `tools/exacttp/SPEC-q5k.md`; fwe `ggml_dot.rs` for the dequant and integer sums (`03:187-216`). **No external reference for the float folding**: this PR is the reference, so it sits at the top of the range | committed fixtures per `03` §2.2 for the four types: dequant rows and activation bytes (shared with G2's), row dots K 1 to 8 and one long row per type, tie activations, denormal probes, and the **negative control** (the same dot under a 16-lane tree or with flush must fail); the shared dequant fixture equals G2's 774-tensor dump bytes | 1.5 | CI |
| H2b | `ieee_lane32.rs`, part two: dot sequences for Q2_K, Q3_K, IQ2_XS, IQ3_XXS, IQ4_XS (five types, grids from `ggml_quant.rs`); source-defined `exp` and reciprocal (one polynomial and one Newton sequence written in Rust and in the kernel header) with their probe fixtures | fwe `ggml_dot.rs` dequant paths; fork `vecdotq.cuh:930,1146,1235,1420` for the integer structure only | as H2a for the five types; special-function probes at table-boundary and power-of-two inputs equal the Rust sequence bit for bit; negative control per type | 1.5 | CI |
| H3 | HIP allocator and memory plan for a unified APU: `HostKind::{Pinned, Coherent, Mapped}` as explicit flags (never `hipHostMallocDefault`), `register_host` over an `mmap`'d GGUF, one coarse-grained arena for weights; the carve-out and TTM numbers from E0 and E3 recorded as a runbook in the ops repo | `01:72-83,103-114`; fork `ggml-cuda.cu:331-349` (APU special case, `02:164-165`); [HIP coherence control](https://rocm.docs.amd.com/projects/HIP/en/latest/how-to/hip_runtime_api/memory_management/coherence_control.html) | a 1 GiB region registered twice gives identical digests (cargo test behind a device feature); registering fails loudly, never falls back (test); the allocator chosen by E3's fastest path reads a 4 GiB region within five percent of E3's number (a logged bench line with the digest beside it, not a test) | 1.0 | EVO-X5 |
| H4 | Device profile and arithmetic probes at backend init: lane width 32, `sudot4` present, shared memory at or above the kernel's declaration, denormal and `fma` probes equal the declared order; a wave64 or 16-lane device is refused | `03:409-414` gates 1 to 4; `02:388-399` | `fwe verify-hip` prints the profile and fails on any mismatch; a fixture with a wrong recorded profile fails | 0.5 | EVO-X5 |
| H5a | `kernels/glm_mmvq.hip` (the shared `.cu` text through the P8 prelude): `quantize_q8_1` and dense GEMV in `IeeeLane32` for Q8_0, Q4_K, Q5_K, Q6_K, K 1 to 8; `fwe verify-hip` row gate | fwe `qwen35_gemv.cu:112-777` as skeleton (`02:198`); fork `vecdotq.cuh:246,509,628` for the dot structure (`02:217`); H2a | rows equal `ieee_lane32.rs` bits, zero differing bits, K 1 to 8, four types; negative control fails; batch invariance across `ncols_dst` 1 to 8 | 1.5 | EVO-X5 |
| H5b | GEMV for Q2_K, Q3_K, IQ2_XS, IQ3_XXS, IQ4_XS in the same kernel file (grid tables as `__constant__`) | fork `vecdotq.cuh:930,1146,1235,1420`; H2b | as H5a for the five types | 1.5 | EVO-X5 |
| H6a | HIP small ops, part one: RMSNorm, L2 norm, sigmoid and softmax, clamped SwiGLU | fwe `ggml_ops.rs` (`log:32`), `glm5.rs` | per-op digests equal `fwe-core` reference bits for the G3a and G3c fixtures | 1.0 | EVO-X5 |
| H6b | HIP small ops, part two: hyper-connection pre/comb/post (Sinkhorn included), router top-8 with fwe's one tie policy | fwe `glm5.rs` `McHyperConnection` (`log:32`); fork `dsv4-hc.cu:232,416-419` for **structure only**: its `__fmul_rn`/`__fadd_rn` do not pin rounding under HIP, because clang's `__clang_hip_math.h` defines them as plain `__x * __y` / `__x + __y` unless `OCML_BASIC_ROUNDED_OPERATIONS` is defined (verified 2026-12-19, lines 179-186 of that header), so fwe pins with `-ffp-contract=off` and explicit `fma` instead | per-op digests equal `fwe-core` for the G3a fixtures (pre, post, comb, collapse, combine at 20 sites) and G3c (router ids exact, weights bit-equal) | 1.0 | EVO-X5 |
| H7 | HIP KDA recurrence (decode form, `[128]` per-head decay, lower-bound sigmoid gate), depthwise conv k=4 with SiLU | fwe `gdn.rs` after G3b; fork `gated_delta_net.cu:44-360`, `ssm-conv.cu` (`02:218,220,487`) | state `S`, gate, beta, output bit-equal to `fwe-core` for 3 recorded steps, single and 4-sequence | 2.0 | EVO-X5 |
| H8 | HIP MLA decode attention (NoPE, 512 latent, absorbed `k_b`) and the k-pool indexer: f32 one-warp-per-group scorer, two-pass radix select in fwe's documented order, tail carry | fwe `attention.rs` MLA module after G4a, `KpoolIndexerCache` after G4b; fork `lightning-indexer.cu` non-MMA fallback, `top-k.cu:320-577` (`02:488,492`) | scores, selected cells, tail list and attention output bit-equal to `fwe-core` at 1, 3, 4, 5, 2047, 2048, 2049 and 4 x 2048 + {0..3} tokens; zero ties | 2.5 | EVO-X5 |
| H9 | HIP MoE one-warp GEMV (one warp per token, gather by id, weighted reduction, batch-invariant) over experts resident in the arena; no expert bank on this box (the Q2 file fits, decision 2) | fork `mmvq.cu:1270-1520,1636-1693` (`02:490,457-459`); fwe `MoeExpertMatrix`; rows-innermost grid note `mmq.cuh:1120-1127` (`02:182-183`) | 96 cases equal H5 rows; identical bits for every batch composition; at least seventy percent of E3's read bandwidth on the expert bytes | 2.0 | EVO-X5 |
| H10 | Wire H5 to H9 behind `Glm5Runner` through the P2/P7 traits; `fwe verify-glm-decode` on the tiny GGUF; the end-to-end regression gold for this order made on this box | plan B11 (`:195`), fwe G6/G7 | tiny GGUF, 3 prompts, 64 greedy tokens: per-op digests equal `fwe-core`; the run is deterministic across two cold starts and across one and four concurrent streams; snapshot at N mod 4 in {0..3} then 64 tokens equal the uninterrupted run; **informational** line: top-1 agreement rate against the `GgmlCpuNeon` golds and, once B11 exists, the `CudaMmvq` golds | 1.5 | EVO-X5 |
| H11 | Real weights: the Q2 file (about 109 GB) `mmap`'d and registered, fully resident; 256-token and 2k fixtures; fix PRs only | plan G8 (`:174`), decision 2 | tokens and digest chain identical across two cold starts and at one and four streams; tok/s and GB/s recorded beside the order id and beside E5's fork number if it exists | 2.0 | EVO-X5 (about one hour unattended per fixture) |
| H12 | Speed pass, two attempts: launch fusion of the small ops; overlapped streams | plan B17 (`:205`); fork `fusion.cu` | digests unchanged; keep each attempt only at plus two percent or better; target: within five percent of E5's fork number, or the gap stated with the profile (plan §8 stop rule, `:318`) | 2.0 | EVO-X5 |
| H13 | Serve: `fwe serve` on the box with `compute: hip`, `/props` reporting the order id, the SV19 canary harness run against it with golds made in H10/H11 | plan SV19, SV20 (`:238-239`); `05` §5 | canary PASS and a deliberately wrong digest fails (the SV19 harness exit code, a CI-style check); one hour of mixed clients with no refusal (a logged run, not a test) | 1.0 | EVO-X5 |
| | **Track H total** | | | **25.0** (16 PRs) | plus about eight fix PRs, about 7 h; one copy of the Q2 file from the Spark (decision 2) |

Later, not in the total: prefill tiles for RDNA 3.5 (MMQ order with WMMA, chunked KDA), 2.5 to
4 h, once decode numbers exist (`02:496-500`); the CUDA-order "partner" role (emulating `CudaMmvq`
on AMD with MUFU tables) only if the exact-TP role is ever wanted (`03:331-332`; decision 11).

### 2.3 Track I: Level Zero backend on a NUC

Conditional on N2 (section 1.2). The consumer exists: the remote tier is live on the Spark since
argo-things #281 and the NUCs answer it with the exact CPU server `f53q` (section 0.1, item 1), so
a Level Zero backend is judged against `f53q` on the same NUC, same bytes. The track is split in
two so that question is answered by four PRs, not ten. Kernel language is OpenCL C compiled to SPIR-V at build time, loaded through
`zeModuleCreate`, host in safe Rust over `libze_loader.so` (`02:49-61,524-526`, `04:322-331`);
the kernels are `.cl` mirrors of the H-track text in the same `IeeeLane32` order, so k3x's MUFU
tables are **not** reused for arithmetic (section 4); k3x remains the reference for the driver
plumbing: residency, the 4 GiB flag, in-order queues, the startup self-check and NaN sentinel
(`01:149-162`, `04:310-321`).

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| I1 | New crate `fwe-backend-levelzero`: `dlopen` table for `libze_loader.so.1` (about twenty entry points) and `libocloc.so` if N3 says OCLC is not implemented; context, in-order queue, SPIR-V module load, native-binary cache keyed by source hash plus driver and IGC version; `fwe verify-l0-spirv` with no GPU | k3s `docker/k3x-serve.Dockerfile:3-6,16,46,54-55` (`04:313-317`); `01:140-147,170-179`; [ze_api.h](https://raw.githubusercontent.com/oneapi-src/level-zero/master/include/ze_api.h) | every `.cl` unit compiles to SPIR-V with `clang -target spir64 -cl-std=CL3.0` in CI and passes `spirv-val`; the compile options struct records `FP_CONTRACT OFF` and no `-cl-fast-relaxed-math` | 2.5 | CI, then nuc2 window |
| I2a | `.cl` mirror of `quantize_q8_1` and the dense GEMV in `IeeeLane32` for Q8_0, Q4_K, Q5_K, Q6_K: explicit 32-lane tree (or the two-step 16-lane form if N3 says no 32-wide sub-group, written as a constant of the kernel, not `get_sub_group_size()`), four explicit multiply-adds in place of `dp4a`, explicit `fma()`; `fwe verify-l0` row gate; device profile and arithmetic probes as H4 | H5a kernel text; `03:239-263` (what the fork's SYCL rounds differently) | rows equal `ieee_lane32.rs` bits, zero differing bits, four types, K 1 to 8; negative control fails; **the number**: GB/s on Q5_K rows beside `f53q`'s GB/s from the same window (a logged bench line with the digest) | 1.5 | nuc2 window |
| I2b | `.cl` GEMV for Q2_K, Q3_K, IQ2_XS, IQ3_XXS, IQ4_XS | H5b kernel text; fork OpenCL `gemv_noshuffle_{iq2_xs,iq3_xxs,iq4_xs}_f32.cl`, `gemv_moe_*_ns.cl` as layout prior art (`02:356-361`) | as I2a for the five types; the IQ2_XS GB/s number beside `f53q`'s | 1.5 | nuc2 window |
| I3 | Host-USM allocator: `zeMemAllocHost` arena, `zeContextMakeMemoryResident` on every buffer, `DisableIndirectAccess`, relaxed allocation size for buffers over 4 GiB, startup self-check with the NaN sentinel for all-zero rows, page-cache drop before load; never a GPU-side spin wait | `01:149-162,181-192`; k3x `serveidx` behaviour (`kimi-k3-spark/tools/bitexact/sycl/README.md:21-33`) | a forced zero row trips the sentinel (cargo test behind a device feature); a 40 GB resident set reads back byte-equal after an hour under memory pressure (a logged digest line from the window, not a test) | 1.5 | nuc2 window |
| | **Decision point:** if I2a's GB/s is not clearly above `f53q`'s (N1), stop here; the crate stays as a verified skeleton and the rest waits for a reason | | | | |
| I4a | `.cl` small ops (as H6a) | H6a | as H6a, against `fwe-core` | 1.0 | nuc2 window |
| I4b | `.cl` hyper-connection and router (as H6b) | H6b | as H6b | 1.0 | nuc2 window |
| I5 | `.cl` KDA recurrence and conv (as H7) | H7 | as H7 | 2.0 | nuc2 window |
| I6 | `.cl` MLA decode attention and indexer (as H8) | H8 | as H8 | 2.5 | nuc2 window |
| I7 | `.cl` MoE one-warp GEMV over a resident K3XS set (the NUC cannot hold the whole file; it serves a set, as `g53x` does) | fork SYCL fused MMVQ MoE `ggml-sycl.cpp:5766-5800` (`02:490`); k3x `serveidx` | rows equal I2 rows; identical across set sizes | 2.0 | nuc2 window |
| I8 | Wire into the runner for the expert-server role (fwe `expert-serve`, plan ER3) or the full runner; end-to-end regression gold on the box | plan ER1 to ER3 (`:273`) | as H10 for the role chosen | 1.5 | nuc2 window |
| | **Track I minimum (I1 to I3)** | | | **7.0** (4 PRs) | plus about two fix PRs, about 1.5 h; two windows |
| | **Track I full** | | | **17.0** (10 PRs) | plus about five fix PRs, about 4 h; about six windows |

### 2.4 Track D: decoders

Small on purpose: G2 already landed IQ2_XS and the first ggml-bit check of every decoder
(`log:31`). Per-type GPU coverage lives inside the H5, I2 and B6 GEMV PRs, not here.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| D1 | Q3_K CUDA GEMV (the one GLM type with a core decoder and no CUDA kernel; one tensor in the Q2 file) | fork `vecdotq.cuh:930` (`04:61`) | rows equal `fwe-core`; `verify-cuda` lists it | 0.75 | CI, device check in a B-window |
| D2 | IQ3_KT and IQ4_KT (type ids 44, 45) decoder and dot in `fwe-core` as the procedural LCG from the one C header; GEMVs per backend follow when a model exists | fork `ggml/src/ggml-kt-trellis.h:1-10`, `ggml-quants.c:2665,2673`, `kt-trellis.cu` (`04:74-75`) | dequant rows bit-equal to the fork's CPU generic path for a fixture; a backend GEMV only when the weight compiler ships a file | 1.5 | CI; **only when the weight compiler ships** |
| D3 | `WidenedInt8` record for linked stores | k3s `tools/weight-link` (`04:78`) | decodes to the same bits as the KT type by construction, asserted | 0.75 | CI; with D2 |
| | **Track D now** | | | **0.75** | D2 and D3 (2.25 h) wait for a model that uses them |

Not ported on speculation: IQ1_S, IQ2_XXS, IQ1_M, IQ2_S (Kimi K3 types, 2.75 h, only if K3
returns), MXFP4, NVFP4, F8, TQ, Q4_0 family (`04:70-73,79`).

### 2.5 Track O: operator

Source: `05-k8s-operator.md` §11 (`05:588-604`), unchanged except: OP2 can call
`fwe_core::expert_bank` from day one (ES2 merged, section 0.2); OP6's golden files include the
`hip` compute kind for the Halo box from the start; OP13 is no longer conditional on a parked tier
(section 0.1): the remote tier is live, so O6 and O13 must also emit what `glm53-spark.yaml`
carries today for it. Rust with `kube` 5.3.0 / `k8s-openapi` 0.29.0 / `schemars` 1.2.x (crates.io
read 2026-12-19: kube 5.3.0 of 2026-12-05, k8s-openapi 0.29.0 of 2026-10-28, schemars 1.2.3 of
2026-10-12; kube 5.2.0 declares `k8s-openapi ^0.29` and `schemars ^1.0`, so `05:495-501`'s triple is
compatible, only the kube minor moved). Repo `xerootg/fwe-operator` (**does not exist yet**, checked
`gh repo view` 2026-12-19; O1 creates it), licence per decision 9.

| Id | Title | Port from | Gate | h | Hardware |
|---|---|---|---|---|---|
| O1 | Workspace: `fwe-place`, `fwe-operator-api`, `fwe-operator`; pins; five gates in CI; `crdgen` output committed | `05:590` | CI green amd64 and arm64; committed CRD YAML asserted equal to generated | 1.0 | CI |
| O2 | `fwe-place`: port of `f53place.py` (bank model, overlap tail, assignment, coverage) calling `fwe_core::expert_bank` for slot arithmetic | k3s `tools/glm53/flash/f53place.py:196-328` (`05:306-318,591`) | `plan.json` byte-equal to the Python on its synthetic models; the 78,000 MiB slot counts 8,912 / 421 / 204 reproduced | 1.5 | CI |
| O3 | `FweModel` CRD and controller: verify Job, per-file sha256 with size and mtime memo, `inspect-gguf` and `verify-store` parsing, `Verified` condition | `05:173-213,592` | golden Job template; changed mtime triggers one Job, unchanged none; one Job per node at a time | 1.5 | CI |
| O4 | `FweNode` status: NFD labels, sysfs probe (amdgpu `mem_info_*`, xe without them, NVIDIA via NVML), `Probed` condition; fwe PR `fwe probe-node` printing `DeviceCapabilities` JSON including the order id | `05:331-390,593`; `01:247-262` | probe output parsed from fixtures for all three vendors; run once on the gpu node if Haley allows and on the laptop; the EVO-X5 gets a `FweNode` the day it joins | 1.5 | CI; gpu node, laptop |
| O5 | `FweExpertPlacement` controller: CSV in, set ConfigMaps out, coverage status, advertised-set comparison | `05:282-329,594` | set bytes equal `fwe-place` output; a changed budget republishes only changed boxes | 1.0 | CI |
| O6 | `FweServing` CRD and Deployment template: Recreate, grace, SIGINT preStop, `ulimit -c 0`, `IPC_LOCK`, hostPath roots, slots and bank flags, per-`compute.kind` device resource and runtime class (`cuda`, `hip`, `level-zero`, `cpu`); the client-classes `Secret` and API-key `Secret` mounts as today (`glm53-spark.yaml:387-398,470-471,490-495` on `origin/main`: Secret `glm53-client-classes`, key `classes.txt`, env `LLAMA_CLIENT_CLASSES`); the remote-tier box file as an operator-owned ConfigMap mounted like today's `glm53-spark-remote` (`:433-434,463-464,504-520`: one `box name= addr= set= deadline_us= rows= weight=` line per box, set files on a read-only hostPath `:460-461,500-502`), in whatever format fwe ER1 defines; `render` subcommand; **`canary.orderId` in the schema** (section 4) | `05:215-281,595`; plan "manifest lines no step covers" (`:247-263`); argo-things #281 | golden files for cuda/sm_121, cuda/sm_90, hip/gfx1151, level-zero, cpu; every line of `glm53-spark.yaml` at `713d40c` (520 lines, remote tier on) emitted or listed as dropped, including the ConfigMap and the two Secret mounts | 1.5 | CI |
| O7 | `FweServing` state machine: Parked, Loading, Canarying, Soaking, Serving, Failed; canary Job running the SV19 image; a gold whose order id differs from the backend's is a `Failed` condition, never a comparison | `05:410-453,596`; `03:318-332` | mock-client walk with a passing and a failing canary; a failing or mismatched canary never writes the router ConfigMap | 1.5 | CI |
| O8 | Router integration: operator-owned backends ConfigMap, hash-annotation rollout; llm-router PRs `backends_file` and reload semantics (Go, 0.5 h of the 1.5) | `05:513-523,597` | merge test in llm-router; operator test: Pass adds last with `reserve_slots`, Serving reorders | 1.5 | CI |
| O9 | Metrics, `/healthz`, `/readyz`, ServiceMonitor, alert rules in argo-things | `05:558-579,598` | metric names in a test; `promtool check rules` | 0.75 | CI |
| O10 | argo-things: CRDs app in a low wave, Lua health, `ignoreDifferences` on `/spec/phase` and the router backends list, the kimi-k3 CRs at `phase: Parked`, kubeconform with vendored CRD schemas | `05:465-482,599` | render diff clean; kubeconform passes; operator Healthy with nothing to do | 1.0 | cluster, no production box |
| O11 | First box through the operator (rides SV20's window) | `05:600` | identical digests to the hand-run canary; rollback under ten minutes by `phase: Parked` | 0.75 | SV20's window |
| O12 | Second box, cutover (rides SV21's window) | `05:601` | as SV21 | 0.5 | SV21's window |
| O13 | Expert boxes under the operator. Today the producers are **systemd units on the NUC hosts** (`f53q-warm`, kimi-k3-spark #47; `glm53-spark.yaml:426-429`), not pods: `glm-nuc2.yaml` and `glm-nuc3.yaml` are at zero replicas, `k3x-nuc2.yaml` at one (all on `origin/main`). O13 moves them to pods (`fwe expert-serve`, ER3) or, until ER3 exists, records them as external backends in `FweExpertPlacement.status.served` by reading their advertised sets | `05:602`; argo-things #281 | advertised sets match the plan; the operator-written box file equals today's `remote.conf` line for line on the fixture | 1.0 | after fwe ER1 to ER3 (decision 6 now asks *when*, not *whether*) |
| | **Track O total** | | | **15.0** | plus about six fix PRs, about 6 h; zero windows of its own (`05:604` says "about 16 h"; its own rows sum to 15.0) |

---

## 3. Dependencies between the tracks and the GLM milestones

```text
M0 done ──────────────────────────────────────────────────────────────────────────────────────
M1  G3b ─ G3c ─ G4a ─ G4b ─ G5 ─ G6 ─ G7 ─ G8 ─ G9                   (engineer A, GH200 CPU)
       │               │         ▲    ▲
       │               │         │    └── P6 (loader registry) with G7
       │               │         └── P1, P2, P3 must land before G6 (else P2 extracts after G7)
       │               │
P   P1 P2 P3 ─ P4 P5 ─ P7 ─ P8 ───────────────────────────────── (engineer B, laptop + CI)
                          │     │
                          │     └─ before B6 so M2's kernels land on the trait
                          ▼
H   E0..E4 (measurements) ─ H1 ─ H2 ─ H3 ─ H4 ─ H5 ─ H6 ─ H7 ─ H8 ─ H9 ─ H10 ─ H11 ─ H12 ─ H13
                                        ▲                 ▲    ▲    ▲     ▲
         H2 needs G2's dequant fixtures ─┘    H6 needs G3a,G3c │    │     └ H10 needs G6, G7, P2
                                              H7 needs G3b ───┘    │     (CI merges, no window)
                                              H8 needs G4a, G4b ───┘
                                              H9 mirrors B7's shape (M2) but needs no M2 gold
M2  B4 ─ B5 ─ B6 ─ B7 B8 B9 B10 ─ ES6 B16 ─ B11                   (engineer A, Spark + GH200 windows)
                                            └── CudaMmvq golds: only the *informational* agreement
                                                line in H10/I8 waits for these. No H or I gate does.
M3  B12 B13 ES8 ES10 B17
M4  SV03..SV10 ─ SV17 ES7 SV22
M5  SV11..SV19 ─ SV20 ──── O7 needs SV18, SV19; O11 rides SV20
M6  SV21 ──────────────── O12 rides SV21
O   O1 O2 O4 (now) ─ O3 O5 O6 (CI, during M2/M3) ─ O7 O8 O9 O10 ─ O11 ─ O12 ─ (O13)
I   N1 N2 N3 (one window) ─ I1 ─ I2 ─ I3 ─ decision ─ I4..I8      (windows only; after H5 proves
                                                                    the shared kernel text)
D   D1 anywhere after B6; D2, D3 when a KT model exists
```

(In the diagram H2, H5, H6, I2 and I4 each stand for their a and b halves from section 2; the
dependencies are unchanged, the b half follows the a half.)

What may run in parallel with M1 by a second engineer, with no production box: all of P; H1 to
H4 the moment the EVO-X5 is in the cluster and E0 to E4 are done; H5 and H6 on the box as soon
as H2 and G3c are merged; O1, O2, O4. The second engineer's only contention with the first is the
`crates/cli` engine ladder (P2 versus G7) and `fwe-core` `backend.rs` and `tensor.rs` (P7 versus
nothing in M1), both resolved by landing P1 to P3 before G6.

What must wait for M2's GPU golds: nothing that gates. The per-family order rule (section 4)
makes the `CudaMmvq` golds NVIDIA's business. The only H and I lines that read them are the
informational agreement rates in H10 and I8, and the `RowOrder::OneWarpMoe` batch-invariance
contract that B5 writes into `fwe-core` (plan `:184`), which H9 and I7 should reuse rather than
restate; if H9 arrives first, H2 carries that rule and B5 adopts it.

What waits for M5: O7 onward (the canary image is SV19's; the operator replaces the hand-run
canary, it does not add a second one, `05:31-35`). H13 uses SV19's harness too, so on the Halo
box the first canary is after SV19 regardless.

Box ownership while the tracks overlap: GH200 CPU and disk are engineer A's (brief §6); the
EVO-X5 is engineer B's with no windows needed; the laptop is shared; the gpu node is a one-off
verify box with Haley's go (decision 7); a NUC is a window the main agent opens; the Spark is
nobody's outside the plan's M2 windows.

---

## 4. Exactness contract revision

The plan's §3 table has two stages, both against the fork (plan `:103-109`). The surveys show
that on AMD and Intel there is no fork oracle: the fork's HIP build is not fast-math (no math
flag in `ggml-hip/CMakeLists.txt`, against `-use_fast_math` at `ggml-cuda/CMakeLists.txt:195`),
uses a different reduction tree (DPP row ops plus swizzle, `common.cuh:574-601`, against the xor
butterfly at `:603-606`) and one warp per row (`RDNA3_5` maps to the RDNA2 table at
`mmvq.cu:115-116,142-143`, for which `calc_nwarps` falls through to `return 1` at `:668`), and
**the fork's CI has never executed it on an AMD device** (the `hip` job has failed in clang on
every run from 2026-12-12 to 2026-12-19, re-checked with `gh run list`; the self-hosted gfx1151
and gfx1201 jobs have no runner; `03:48-141`, `02:17-47`). Upstream ggml's HIP backend does run
on AMD hardware elsewhere; the fork's GLM kernels have no AMD execution evidence. The fork's SYCL
build is a third rounding nobody has aligned (`03:234-270`). The fork's round-to-nearest pinning
does not survive HIP either: the KT trellis compiles its `_rn` intrinsics out
(`kt-trellis.cu:18-22`, `KT_CUDA_RN_INTRINSICS` is 0 under `GGML_USE_HIP`; `04:301-308`), and
`dsv4-hc.cu`'s `__fmul_rn`/`__fadd_rn` compile but are plain `*` and `+` in clang's
`__clang_hip_math.h` unless `OCML_BASIC_ROUNDED_OPERATIONS` is defined (lines 179-186 of that
header, read 2026-12-19), so they neither round-pin nor block contraction (this corrects
`02:223`'s "the one place the fork already pins rounding"). Reproducing the CUDA order on
non-NVIDIA silicon is proven once, on an Intel iGPU, with about two gibibytes of MUFU exp tables
plus 32 MiB rcp and 480 MiB tanh, and it ran slower than the exact CPU kernel on the same box
(`03:31-36`, `kimi-k3-spark/tools/bitexact/sycl/README.md:1-6`, `mufu/mufu_emu.h:1-8`,
`memory/project_inference_platform_core.md:113-115`).

Where the surveys disagree, this is the reconciliation. `02` recommends one pinned IEEE order
for every GPU backend including a rewritten CUDA path (`02:506-516`); that would demote fork
parity on the Spark and GH200 to a cross-check and break the plan's M2 gate. `03` recommends one
native order per backend family with golds per order (`03:297-316`); `04` leaves AMD's order to
Haley (`04:301-308`). The revision below keeps `03`'s structure and uses `02`'s pinned IEEE
arithmetic for the backends that have no fork oracle.

### 4.1 Named orders

Every backend crate declares exactly one `ReferenceOrder`, a constant of the binary, never a
runtime switch (plan §11 "no mode switches", plan `:374`). `fwe-core` holds the pure reference
math for every order it names (today `ggml_dot.rs` for the first row; B5 adds the second; H2 adds
the third).

| Order id | Arithmetic it names | Backend crates | Reference in `fwe-core` | Golds come from | Boxes |
|---|---|---|---|---|---|
| `GgmlCpuNeon` | ggml's CPU order as GCC builds it for aarch64 (gnu11 contraction read from the disassembly, NEON `vec_dot` association as fixed by the G2 fixtures; `log:8,31`) | `fwe-backend-cpu` | `ggml_dot.rs`, `ggml_ops.rs`, `glm5.rs` | the fork's CPU-only build on the same box (M1 rule) | GH200 CPU, any aarch64 CPU |
| `CudaMmvq { FourWarp \| OneWarpMoe \| Mmq, CudaFastMath }` | the fork's production CUDA order: `-use_fast_math`, FTZ, MUFU tables, xor butterfly, four warps per dense row, one warp per MoE token | `fwe-backend-cuda` | `cuda_order.rs` (B5) | the fork's CUDA build at the pinned SHA on the same box in the same window (M2 rule) | Spark, GH200 GPU, gpu node |
| `IeeeLane32` | IEEE round-to-nearest-even on every `f32` op, denormals kept, contraction off with every fused site spelled `fma`, no hardware special functions (one written polynomial for `exp`, one written reciprocal sequence), 32-lane xor tree written in the source (a 16-lane device runs it as two half-steps), integer `dp4a` in any form (exact) | `fwe-backend-hip`, `fwe-backend-levelzero` | `ieee_lane32.rs` (H2) | `fwe-core`'s own reference rows and op dumps; the end-to-end regression gold is made by the backend on its own box after the per-op gates pass | EVO-X5, NUCs; any future AMD or Intel device |

Why `IeeeLane32` is one order for two vendors: the integer dots are exact everywhere
(`03:169-175`); correctly rounded IEEE add, multiply and `fma` are identical by definition once
flush and contraction are off; and the two remaining sources of difference, special functions
and reduction association, are written into the source instead of left to the hardware
(`02:401-406`: "a kernel written with `fma()`, `__fmul_rn`-class operations, IEEE `exp` and no
FTZ gives the same bits on all three vendors wherever the reduction order is fixed in the
source"). Division and square root are avoided in the kernels, because OpenCL's default division
is not correctly rounded without a flag (OpenCL C 3.0 full profile: `x / y` and `1.0 / x` are
"≤ 2.5 ulp" while `+`, `-`, `*` are "correctly rounded", so N3 checks
`CL_FP_CORRECTLY_ROUNDED_DIVIDE_SQRT`). On the HIP side clang documents `-ffp-contract`'s HIP
default as `fast-honor-pragmas`, deprecated into an alias of `fast` (clang UsersManual; `02:26`),
so `-ffp-contract=off` is mandatory, not a tidy-up. Cost: a few instructions per
`exp` and reciprocal on a decode path that is memory-bound at 273 GB/s on the Halo box and
90 GB/s on a NUC (`01:19-25`); gain: no tables, no per-vendor dumps, a reference that is plain
Rust, and cross-vendor bit equality between the AMD and Intel boxes for free. **Unverified**
until E4 and N3 run: that hipRTC with `-ffp-contract=off` and IGC with `FP_CONTRACT OFF` emit
no fused ops at any site, and that both keep denormals by default.

What `IeeeLane32` gives up: fork-equal bytes on AMD and Intel. The fork is not an oracle there
anyway (above). The HF model stays the informational cross-check (plan G8), and the agreement
rate against `CudaMmvq` is a second informational line (H10, I8). Cross-box bit equality between
the Spark (`CudaMmvq`) and the Halo box (`IeeeLane32`) is not a goal; the exact-TP partner role
that would need it is parked (decision 11).

### 4.2 Rules, replacing the plan's §3 "rules that hold at every stage" paragraph with one more

- A speed number without a digest line is not a result (plan `:120`).
- A token's bytes do not depend on what shares its batch, on bank size, on slot position, or on
  which box **of the same order** computed a row (plan `:121`, narrowed).
- A perf PR that does not move its number is closed, not merged (plan `:122`).
- **New:** the order id string (for example `cuda-mmvq-fourwarp-fastmath@<fork sha>`,
  `ieee-lane32@<spec revision>`) appears in `/props`, in every `--logits-fnv` and
  `--stage-digests` line, in every gold file's header, in every canary row, and in every
  `SeqCheckpoint` and disk prompt-cache entry. A comparison across two ids is refused, not
  reported as a difference (`03:318-332`; the f53 wire rule, `EXACT_TENSOR_PARALLEL.md` §2 as
  cited at `03:206-207`). A checkpoint tagged with another order is a cache miss.

### 4.3 Gold sets

One gold set per `(model sha256, order id)`, never per box (`03:323-325`). The Spark and GH200
share the `CudaMmvq` row today; the Halo box adds an `IeeeLane32` row made in its own session;
a NUC that serves the same file and order reuses the Halo row. A gold row is regenerated only
when the reference it names changes (the fork SHA for the first two orders, the
`ieee_lane32.rs` spec revision for the third), never copied across orders. Whether the GH200's
MUFU tables equal the GB10's is still the plan's question: B4 captures the tables on both boxes
and B5 answers it (plan `:183-184,326`, `03:304-307`).

### 4.4 Gates for a HIP or Level Zero PR

The fourteen gates in `03` §6 (`03:404-428`) apply as written, with `IeeeLane32` as the declared
order. Gates 1 to 4 (declared order, recorded build profile, device profile, arithmetic
probes) are the ones this addendum adds to the plan's set; gate 7, the negative control, is
mandatory in review: a HIP or Level Zero PR whose fixtures cannot fail under the wrong lane
count or the wrong flush setting is treated as a test that cannot fail.

### 4.5 Canary digest rule for the operator

`FweServing.spec.backends[].canary` gains `orderId`; `FweModel.status` records the order ids for
which golds exist. The `fweserving` controller runs the canary only when the backend's `/props`
order id equals the gold ConfigMap's; a mismatch is a `Failed` condition with reason
`OrderMismatch` and the backend never enters the router (O6, O7). The gold table ConfigMap is
keyed by `(model sha256, order id)` and lives in argo-things (plan `:317`; `05:420-430`).
llm-router needs nothing new for this: with one order per box and golds per order, failover
between orders is a logged bit change, not an error (`03:326-327`); making order id a routing
affinity class is a later option (decision 12).

---

## 5. Totals

| Track | Planned PRs | Planned h | Calibrated at 1.15 | Fix PRs (one per two) | Fix h | Windows | Unknowns that move it |
|---|---|---|---|---|---|---|---|
| P plugin contracts | 8 | 6.25 | 7.25 | about 4 | 3.0 | none; one CUDA check rides B4 or the gpu node | whether P1 to P3 land before G6 (else +1 h cleanup, not +risk) |
| H HIP on the EVO-X5 | 16 | 25.0 | 28.75 | about 8 | 7.0 | none (no users); about six sessions on the box | ROCm 10.2.0 on Ubuntu 26.04 / kernel 7.0 (E1); hipRTC on gfx1151 (E2); first contact with any AMD device for this code (`02:45-47`): no base rate exists; `IeeeLane32` has no external reference (H2a, H2b) |
| I Level Zero, minimum | 4 | 7.0 | 8.0 | about 2 | 1.5 | 2 NUC windows | N2 may say the iGPU does not beat `f53q` |
| I Level Zero, full | 10 | 17.0 | 19.5 | about 5 | 4.0 | about 6 NUC windows | fwe ER1 to ER3 (the remote tier's fwe side) for I8 |
| D decoders, now | 1 | 0.75 | 1.0 | 0 to 1 | 0.5 | none | none |
| D decoders, later | 2 | 2.25 | 2.5 | 1 | 0.75 | none | the weight compiler shipping a KT file |
| O operator | 13 | 15.0 | 17.25 | about 6 | 6.0 | none of its own (rides SV20, SV21) | fwe ER1's box-file format for O6/O13; llm-router reload semantics; NFD on arm64 |
| Measurements (section 1) | none | 7.0 | 7.0 | none | none | 1 NUC window; EVO-X5 console for E0 | ROCm install path |
| **All tracks, I minimum, D now** | **42** | **61.0** | **69.25** | **about 21** | **18.0** | **about 3 NUC windows; 0 Spark, 0 GH200** | |
| **All tracks, I full, D later** | **50** | **73.25** | **83.25** | **about 25** | **21.25** | **about 7 NUC windows** | |

(Totals recomputed in verification: the first draft summed the measurement rows to 5.5 h and had
H2, H5, H6, I2 and I4 as single rows; see "Verification" at the end.)

Read against the plan: the GLM plan to cutover is about 125 agent-hours and sets its calendar by
Spark and GH200 windows (plan `:10-12`). These tracks add about eighty to one hundred and five
agent-hours including fix PRs (planned plus fixes: 79 to 94.5; calibrated plus fixes: 87 to 104.5)
and **zero** production windows, so they do not move the GLM calendar; they are
bounded by having a second engineer, by the EVO-X5 joining the cluster, and by NUC windows for
track I. Honest unknowns with no base rate: first contact with AMD (every fwe hardware number so
far is NVIDIA or Intel CPU), and whether AMD's 10.2.0 userspace runs on the box's kernel 7.0
inbox driver; if it does not, the H track waits on a container image or a kernel change, and
nothing else in this addendum is blocked by that wait.

---

## 6. Open decisions for Haley

One sentence each, with the recommendation. The first five are needed before the first HIP PR.

1. **Order for AMD and Intel:** adopt `IeeeLane32` (one pinned IEEE order, `fwe-core` reference, fork parity stays NVIDIA-only, no MUFU tables) rather than native hardware special functions with per-vendor dumps or CUDA-order emulation. Recommend yes.
2. **Model for the Halo box:** copy the production UD-Q2_K_XL (about 109 GB, plan `:350`) once from the Spark over the LAN, sha256-verified, and run it fully resident with no expert store; the Q4 file (about 188 GB, brief `:160,189`) cannot fit beside the OS in 192 GB, and any other file would be a download. Recommend Q2 now, and a decision on a mid-size file later.
3. **BIOS carve-out and TTM limit (E0):** **settled and done 2026-12-19 with Haley's OK.** UMA frame buffer at the BIOS minimum of 4 GB (no 0.5 GB option on this board), `ttm.pages_limit=41943040` (160 GiB GTT); live VRAM 4 GiB, GTT 160 GiB, about 180 GiB visible. No BIOS, TTM or reboot step remains. The open constraint is memory, not downtime: the box serves production (see the memory budget note under §1.1), so measurements fit in MemAvailable or wait for a window with `glm53-evo1` stopped; `f53q-warm` stays up.
4. **ROCm delivery:** AMD-repository ROCm 10.2.0 userspace in the fwe container over the inbox `amdgpu` of kernel 7.0 (the Spark pattern), not the Ubuntu archive's 7.1.0 on the host. Recommend the container; E1 confirms it runs.
5. **Second engineer now:** start track P and track H in parallel with the M1 engineer, P1 to P3 first so G6 lands on the trait. Recommend yes, one Opus agent with the brief in section 7.
6. **The NUCs' role:** the remote tier is live since argo-things #281 (2026-12-18) with `f53q-warm` systemd units on both NUCs answering the Spark (section 0.1, item 1), so plan decision 7 ("Out") is stale and track I has a consumer. The question is whether the iGPU beats `f53q` on the same bytes (N2, I2a): if yes, I4 onward and fwe ER1 to ER3 port the tier; if no, the NUCs keep `f53q` and track I stops at the four-PR minimum. Recommend measure (N1 to N3), build I1 to I3, and decide on the number; and say when the expert boxes should move from systemd units into pods (O13).
7. **The gpu node:** confirm the 4060 Ti is 8 GB, and allow it as the CUDA verify box for P7 and for O4's probe inside a quiet hour with temperatures watched (`memory/project_gpu_node_4060ti.md:15`). Recommend yes.
8. **Prefill on the Halo box:** decode-only first, prefill as one-token kernels looped (correct, slow), RDNA 3.5 tiles later. Recommend yes; prefill tiles are a later 2.5 to 4 h row.
9. **Operator basics** (`05:623-638`): AGPL-3.0 licence (fwe-engine is GPL-3.0, `fwe/LICENSE:1` and GitHub licence metadata; llm-router and dash-operator are AGPL-3.0, both checked with `gh repo view` 2026-12-19; GPLv3 §13 lets GPL-3.0 code be combined into an AGPL-3.0 program), an API group domain she owns that is not the private one, `autoPromote` on by default, Rust; and creating `xerootg/fwe-operator`, which does not exist yet. Recommend all four as stated; the domain only she can supply.
10. **Intel pod privileges:** accept `privileged` plus a `/dev/dri` hostPath for the Level Zero backend as the K3 worker needed, until the Intel device plugin's injection is shown to suffice (`05:636-638`). Recommend accept for now.
11. **The exact-TP partner role** (CUDA-order emulation on AMD or Intel so rows can be computed on another box bit-for-bit): park it; it has never paid on 10 GbE (`memory/project_inference_platform_core.md:113-115`). Recommend park.
12. **Order id as a routing class in llm-router:** not now; failover across orders is logged as a bit change. Recommend later, if a second non-NVIDIA box serves the same model.
13. **Speed reference on the Halo box:** the fork's own HIP build on the box (E5) if it builds, else its Vulkan build. Recommend E5 as a measurement, not a dependency.
14. **Windows for track I:** how many NUC windows and when; two for the minimum, about six for the full track.

---

## 7. The next brief, and what that engineer may touch

**Brief to write:** `cluster-runtime-brief-tracks-p-h.md`, for one long-running Opus agent
("engineer B"), in the shape of `glm-on-fwe-baseline-brief.md`: mission, non-negotiables
(the brief's §2 verbatim), ground truth (this addendum's section 4 and the `03` gate list, the
`02` port checklist at `02:386-406`, the hazard list at `01:103-114` and `01:181-192`), the PR
list for P then H with gates, machines, how to report, definition of done. It must carry exact
versions and reuse targets (memory `feedback_glm_needs_specifics`): ROCm 10.2.0, hipRTC as
`libhiprtc.so`, `--gpu-architecture=gfx1151`, `-ffp-contract=off`, the reuse list from the run
log's handoff (`fwe_core::ggml_dot`, `ggml_ops`, `glm5`, the fixture `Dumps` reader,
`tools/glm5-ref/dump_ops.sh`; `glm-on-fwe-log.md:5-10`), and the fwe CUDA files it mirrors
(`sys.rs:44-240`, `raii.rs`, `nvrtc.rs:66-104`). Mission in one line: land P1 to P8, then the
first HIP backend on a 40-CU RDNA 3.5 APU with 192 GB unified memory, every row bit-equal to
`fwe-core`'s `IeeeLane32` reference, with the measurements of section 1.1 done and written to the
ops repo before the first kernel.

**Definition of done for that brief:** P1 to P8 merged with Qwen md5s unchanged; E0 to E4
numbers in the ops repo; H1 to H10 merged with every gate in `03` §6 passing including the
negative control; H11's real-weight digests identical across two cold starts; H12's tok/s beside
E5's fork number or the gap stated; no box name or address anywhere in `fwe-engine`.

**What engineer B may touch:**

| Box | Allowed | Rules |
|---|---|---|
| Laptop | yes | edits, gates, CI (check once, no polling), small fixtures |
| EVO-X5 Pro | **yes, after it joins the cluster and E0 is done** (decision 3) | no users, so no windows and no lock; still: runs under `tmux` with logs to a file, one run at a time behind a lock file, keep the box's own disk tidy; model bytes arrive by Haley's copy (decision 2), never by download; ROCm per decision 4 |
| GH200 | read-only `ls` and `cat` only (for reference data engineer A has made) | never its GPU, never its `llama-server`, never the production window lock (brief §6); it is engineer A's box |
| gpu node | only if decision 7 says yes, for one P7 device check and one O4 probe | quiet hour, temperatures watched, nothing left running |
| A NUC | **only inside a window the main agent opens** (N1 to N3, then I1 to I3) | runtime bundled in a container, host untouched; render-group user; never both NUCs at once |
| Spark, seattle-4 | **no** | the Spark is production; seattle-4 is Haley's decision (brief §6) |

The operator (track O) is a separate brief for a third agent or for engineer B after H10, since
it needs no hardware and its first three PRs can start today; its hazards are in `05` §13.

---

## 8. Verification (Saturday 2026-12-19, adversarial pass on the laptop)

Method: every file:line in this addendum was re-opened at the stated pins (fwe `origin/main`
`dbb8dee`, fork `028082ef8`, kimi-k3-spark `f1c047a`, argo-things `origin/main` `713d40c`, memory
files, plan, brief, run log); the vendor pages behind section 1 and the H and I tables were
re-fetched; crates.io and Docker Hub were queried; `gh` was used for repo and CI facts. Nothing
was run on the Spark, GH200, NUCs or EVO-X5. Verdicts: **CONFIRMED** (read again, matches),
**WRONG** (fixed in place above), **UNVERIFIABLE** (needs a box, or the source was not re-read).

### 8.1 What was WRONG and is now fixed

| # | Where | Was | Now | Evidence |
|---|---|---|---|---|
| 1 | §0.1 item 1, §0.2, §2.3 intro, §2.5 intro, O6, O13, §5, decision 6 | "The NUCs are not serving Q2 experts today"; remote tier commented out; no `remote.conf` ConfigMap; track I "has no consumer" | The remote tier is **on** since argo-things #281 (2026-12-18): ConfigMap `glm53-spark-remote` with `remote.conf`, 60000 MiB bank, set files on hostPath, `f53q-warm` systemd units on both NUCs. Survey `05` read the local `revert-269` checkout (434 lines), not `origin/main` (520 lines). The task text was right | `git show origin/main:configs/kimi-k3/glm53-spark.yaml` lines 18-19, 426-434, 460-464, 497-520; `git log origin/main -- configs/kimi-k3/glm53-spark.yaml` (`713d40c` #281); `glm-nuc2.yaml:13` and `glm-nuc3.yaml:13` `replicas: 0`, `k3x-nuc2.yaml:83` `replicas: 1` |
| 2 | §1 total | "about five and a half hours" | 7.0 h (E0 to E5 = 300 min, N1 to N3 = 120 min) | the rows' own minutes column |
| 3 | §2 calibration | "G2 plus G3a were planned at 4.0 h" | planned 3.5 h (1.0 + 2.5), logged about 4.0 | plan `:165-166`; `glm-on-fwe-log.md:31-32` |
| 4 | H2, H5, H6, I2, I4 | one row each bundling 9 or 7 math ports at 1.5 to 2.0 h | split into a and b halves (four plus five types; four plus three ops), each inside the plan's range; H total 22.0 to 25.0, I minimum 6.0 to 7.0, I full 15.5 to 17.0 | plan `:58-67` rule; the type lists in the rows |
| 5 | §5 totals and prose | 38 / 45 PRs, 55.5 / 67.25 h, "seventy to one hundred" | 42 / 50 PRs, 61.0 / 73.25 h planned, 69.25 / 83.25 calibrated, "eighty to one hundred and five" with fixes | recomputed from the tables (items 2 and 4) |
| 6 | §0 decision record | brief `:224-237` for the GH200's model bytes; decision 2 brief `:230` for 188 GB | brief §7 `:182-198`; `:160,189` | `grep -n 188 glm-on-fwe-baseline-brief.md`; `grep -n '^## '` |
| 7 | §0.2 ROCm row | "different AMD pages on different dates" | three different AMD pages, all read 2026-12-19, mutually consistent; 10.2.0 is the pin | all three pages re-fetched 2026-12-19 (URLs in the row) |
| 8 | §4 opening | the fork's HIP build "has never run on any AMD device" | the fork's **CI** has never executed it on AMD (HIP job red 2026-12-12 to 2026-12-19, self-hosted AMD jobs have no runner); upstream ggml HIP does run on AMD elsewhere | `gh run list -R xerootg/llama.cpp --workflow build-cuda-ubuntu.yml` (six latest: failure); `02:33-47` |
| 9 | §4 opening, H6b | "the fork compiles its round-to-nearest intrinsics out under HIP" (general); `02:223` "dsv4-hc.cu `_rn` is the one place the fork pins rounding" | only the KT trellis compiles them out (`kt-trellis.cu:18-22`); `dsv4-hc.cu`'s `__fmul_rn`/`__fadd_rn` compile under HIP as plain `*`/`+` unless `OCML_BASIC_ROUNDED_OPERATIONS` is defined, so they pin nothing there | clang `__clang_hip_math.h` lines 179-186 and 209-228 (fetched 2026-12-19); fork `kt-trellis.cu:18-22`, `dsv4-hc.cu:232,416-419` |
| 10 | §4.1 table | `GgmlCpuNeon` "8-lane reductions" | no source for the lane count; replaced with "NEON `vec_dot` association as fixed by the G2 fixtures" | `03:189`, `log:8,31` say gnu11 contraction and disassembly, nothing about lanes |
| 11 | §4.3 | "the plan's B4 check" for GB10 versus GH200 MUFU tables | B4 captures, B5 answers | plan `:183-184,326` |
| 12 | §2.5 intro | kube triple "to confirm on crates.io" | confirmed: kube 5.3.0 (2026-12-05), k8s-openapi 0.29.0, schemars 1.2.3; kube 5.2.0 declares `^0.29` and `^1.0` | crates.io API, 2026-12-19 |
| 13 | §2.5 intro, decision 9 | `xerootg/fwe-operator` named as if it existed | does not exist yet; O1 creates it | `gh repo view xerootg/fwe-operator`: not found |
| 14 | H1 gate | fallback image hedged | `rocm/dev-ubuntu-24.04:10.2.0-full` exists (2026-11-18); whether AMD's debs install on the GitHub runner is still unverified | Docker Hub tags API |
| 15 | H3, H13, I3 gates | mixed test and run claims in one cell | each cell now says which part is a cargo test, a CI check, or a logged digest or bench line | gate audit below |

### 8.2 CONFIRMED (re-read or re-fetched 2026-12-19)

- **Pins and merges:** fwe `origin/main` `dbb8dee` = #45 G3a; `6b2c0f9` = #44 G2; `97ebb90` = #43 ES2; `da59cc9` = #37; `crates/core/src/` has `expert_bank.rs`, `ggml_dot.rs`, `ggml_ops.rs`, `glm5.rs`; `tools/glm5-ref/{run_fork.sh,dump_ops.sh}` exist. Fork main `028082ef8`; kimi-k3-spark main `f1c047a`. fwe-engine is public, GPL-3.0; llm-router and dash-operator AGPL-3.0 (`gh repo view`).
- **M0 calibration:** plan rows G1 2.5, B1 0.75, B2 1.0, B3 0.75, SV01 0.75, SV02 2.5, ES1 1.0, ES2 1.0 = 10.25 h; log `:20-29` = 11.5 h; 1.15 factor holds.
- **ROCm:** Core SDK 10.2.0 dated 2026-11-18; gfx1151 "Gorgon Halo", Ryzen AI Max+ PRO 495 (Radeon 8065S) on the 10.2.0 matrix with Ubuntu 26.04.1 (GA kernel 7.0) and 24.04.5 (HWE 7.0), inbox driver; release notes name the APU AQL-ring fix, the staging-copy fallback for unified-memory GPUs and the removal of `HIPRTC_USE_RUNTIME_UNBUNDLER`. RDNA 3.5 page: VRAM reservation "for example, 0.5 GB", `ttm.pages_limit` in pages, "no performance distinction like that of discrete GPUs", 7.1.x and 6.4.x unsupported, kernel floors 6.17.0-19 (HWE) / 6.14.0-1018 (OEM) / 6.18.4. Radeon/Ryzen native-Linux matrix covers 7.2.1 and Ubuntu 24.04.4 only (so `02:229-231` was right about that page). The box's Ubuntu 26.04.1 / kernel 7.0.0-48 (`memory/project_evo_x5_pro.md:51`) satisfies both.
- **hipRTC:** separate library since ROCm 7.0, symbols also in `libamdhip64.so` on Linux; `--gpu-architecture` "compulsory if compilation is done on a system without AMD GPUs"; `AMD_COMGR_CACHE=0`. (HIP 7.17.0 docs.) Note: the page does not *require* `extern "C"`; it says names are mangled and name expressions recover them. The `.cu` rule is fwe's own.
- **gfx1151 in LLVM:** GFX11.5 (RDNA 3.5), APU, features cumode, wavefrontsize64, architected flat scratch, packed work-item IDs; no xnack, no sramecc; example product Radeon 8060S.
- **TTM default:** `ttm_device.c` "Limit the number of pages in the pool to about 50% of the total system memory", `num_pages /= 2` (lines 88-92 at `torvalds/linux` master).
- **273 GB/s:** 8533 MT/s x 256 bit / 8 = 273.06 GB/s (arithmetic); the board itself is unmeasured (E3).
- **Intel:** compute-runtime 26.44.40734.8 (26 Nov), bundles Level Zero loader v1.34.0 (spec 1.19.12) and IGC v2.43.9, Arrow Lake "Production", Level Zero 1.18 exposed (the release says OpenCL 3.0; `01:133` says 3.1, immaterial here). `ze_api.h` master is `v1.22-r1.22.20`, `ZE_API_VERSION_CURRENT = 1.22`, `ze_module_format_t` = `IL_SPIRV 0, NATIVE 1, PISA 2, OCLC 3` with `pBuildFlags` taking "OpenCL C build options (e.g. "-D", "-cl-std")" for OCLC. Whether the 26.44 driver *implements* format 3 is still N3's probe. Core Ultra 5 225H: Arc 130T, `8086:7d51`, 7 Xe cores, i915 (`kimi-k3-spark/docs/experiments.md:625-627`); 38 versus 37 GB/s host versus device USM on the single-channel box (`:1037`); CPU exact Q5_K 63.7 GB/s at 8 threads, 73.7 at 14, ceiling 81.8, theoretical 89.6 (`tools/exacttp/RESULT.md:1-10`).
- **4060 Ti:** pci-ids `10de:2803` = "AD106 [GeForce RTX 4060 Ti]", `2805` = "AD106 [GeForce RTX 4060 Ti 16GB]"; memory file line 12 says 8 GB, `2803`. The task text's 16 GB is wrong until `nvidia-smi` says otherwise.
- **Exactness claims:** CUDA `-use_fast_math` at `ggml-cuda/CMakeLists.txt:195`; no math flag in `ggml-hip/CMakeLists.txt` (`grep` empty); HIP DPP reduction `common.cuh:574-601` versus xor `:603-606`; `RDNA3_5` to the RDNA2 table (`mmvq.cu:115-116,142-143`) and `calc_nwarps` `return 1` (`:668`), generic 4 warps at `ncols_dst` 1-4 (`:519-536`); `hip.h:3` warp-sync builtins, `:14` 64-bit mask, `:233` `RDNA3_5`; `ggml_cuda_get_physical_warp_size` 64 only on GFX8/9 (`common.cuh:471-477`); `mmq.cuh:1120-1127` rows innermost on HIP; `vecdotq.cuh:246,509,628,930,1146,1235,1420` are the named dots; `top-k.cu:320` radix select, file is 577 lines; `kt-trellis.h:1-10` LCG `0xCBAC1FED`, 100 and 128-byte superblocks; `ggml-quants.c:2665,2673` KT dequant; `ggml-sycl.cpp:5766,5793` fused MMVQ MoE; `g53exact.h:57-66,137,144-145`, `mufu_emu.h:1-8` (rcp 32 MiB, tanh 480 MiB, ex2 992 + 1056 MiB), `sycl/README.md:1-6,21-33`, `k3x-serve.Dockerfile:3-6,16,46,54-55`, `f53place.py:196,328`, `flash/README.md:431-433` (8,912 / 421 / 204), `memory/project_inference_platform_core.md:112-115` (Arc 0.7 ms + 0.3 per pair versus CPU 0.29-0.40 ms; remote single-row path bit-exact, -10 %). OpenCL C 3.0: `x / y` and `1.0 / x` are "≤ 2.5 ulp", `+ - *` "correctly rounded"; clang `-ffp-contract` HIP default `fast-honor-pragmas` (alias of `fast`), CUDA `fast`.
- **fwe file:line in track P:** `cache.rs:243` `TrunkSnapshot`, `:544` `reset`; `qwen4_model.rs:51` `Qwen4Cache`, `:406` `restore_trunk`, `:1321` `Qwen4Runner`, `:3460` `Qwen4RunnerError`; `seq_state.rs:155` `SeqState<C>`; `model.rs:337` `Qwen35Runner`, `:1485` `argmax_token`; `engine.rs:23` `ActiveEngine`, `:152` `qwen4exp` ladder, `:206` `arch_label`; `tokenizer.rs:670` Qwen2 pre-tokenizer; `chat.rs:293` `render_qwen38_chat_prompt`, `:906` its test; `routes.rs:235` the dispatch; `gguf.rs:545-546` `architecture()`; `sys.rs:44` `CudaDriverApi`, `:240` the `libnvrtc` loader; `backend.rs:10` `DeviceCapabilities`; `tensor.rs:26` `WeightFormat`; `nvrtc.rs:66` `NvrtcOptions` doc; `qwen35_gemv.cu:112-777` the GEMV family, `:35-39` the PTX `cvt`.
- **Survey cross-references:** every `01:`, `02:`, `03:`, `04:`, `05:` line range cited in this addendum was opened and lands on the stated content (no line-number drift between the surveys and this file).
- **Privacy:** `grep` over the six files for IPv4 literals, the RFC 1918 and CGNAT prefixes, `.local`, `.lan`, Tailscale, and the cluster's hostnames finds nothing. Box names only (`seattle-4` is a box name used by the plan and brief). `01:133` quotes the owner's Unix username inside a quoted memory line; not an address, but the public distillation should drop it. The argo-things ConfigMap holds the NUCs' addresses; none were copied here.
- **Licence logic:** GPLv3 §13 permits combining GPL-3.0 code into an AGPL-3.0 program, so `fwe-operator` under AGPL-3.0 may link `fwe-core` and `fwe-formats`.

### 8.3 Gate audit (what kind of check each row's gate is)

- **Cargo tests on committed fixtures or CI jobs:** P1 to P8 (plus the Qwen md5 digest lines), H1 (CI compile job), H2a, H2b, H4, H5a, H5b, H6a, H6b, H7, H8, H9 (plus one bench line), I1 (CI `spirv-val`), I2a, I2b (plus one bench line each), I4a to I7, D1 to D3, O1 to O9 (golden files, mock client, `promtool`), O10 (CI render diff and kubeconform).
- **Digest lines from a run (not tests, but the plan's rule "a speed number without a digest line is not a result" makes them results):** H10 (`fwe verify-glm-decode`), H11, H12, I8, O11, O12, O13; H13's canary is the SV19 harness exit code.
- **Run claims that are neither (now labelled in the rows):** H3's "within five percent of E3's number", H13's "one hour of mixed clients", I3's "40 GB resident for an hour under pressure". They are evidence lines in the PR, not gates a reviewer can re-run.
- **Measurements E0 to E5, N1 to N3:** numbers written to the ops repo, no PR.

### 8.4 Hour audit against plan §1.2

- **Math port with a reference, 0.5 to 1.5 h:** P3, P4, P5, P6, D1, D2, D3, O2 fit. H2a and H2b have **no external reference** (they define `IeeeLane32`); priced at 1.5 h each, the top of the range, and flagged in the table.
- **Kernel or offload, 0.5 to 2.5 h plus a hardware run:** H3 to H9, I2a to I7 fit after the splits; H8 and I6 sit at the 2.5 h ceiling with three kernels each (MLA decode, indexer scorer, radix select), the same price as plan B9.
- **Bundling more than four math ports (fixed):** H2 (9 types), H5 (9), H6 (7 ops), I2 (9), I4 (7) in the first draft; now split.
- **No rule category:** P7 (six traits plus the `CudaBackend` adoption, 1.5 h) and P8 (bundle split, 1.0 h) are refactors; the nearest rule is "server feature: 1 h to write, two to three PRs". P7 should be expected to take a fix PR.
- **Fix-PR ratio** (one per two feature PRs) applied per track; the totals table carries it.

### 8.5 Still UNVERIFIABLE from the laptop

- Everything in `01` §8 and `03` §5.3 that needs a box: hipRTC on gfx1151 (E2), the four HIP allocators' bandwidth (E3), denormal and contraction as hipRTC builds them (E4), whether AMD's 10.2.0 userspace runs over the inbox `amdgpu` of kernel 7.0 (E1), GTT after the BIOS change (E0), which KMD drives the NUC iGPU today (N1), the dual-channel NUC iGPU bandwidth (N2), `ZE_MODULE_FORMAT_OCLC` support and sub-group sizes in 26.44 (N3), the 4060 Ti's `nvidia-smi` memory total.
- Not re-read, carried from the surveys with their marks: the Ubuntu 26.04 archive ROCm version 7.1.0 (`01:43`, Canonical blog); the 75 GB/s dual-channel laptop iGPU figure (`01:122`, `glm53-kernels.md:85`); clang's "IEEE denormals by default on gfx9+" (`03:79`, clang test file); `cl_intel_subgroup_matrix_multiply_accumulate` on ARL-H.
- Whether AMD's debs install on the `ubuntu-24.04` GitHub runner (H1); the `rocm/dev-ubuntu-24.04:10.2.0-full` image exists, so the fallback is real.
- The fwe-side format of the remote-tier box file (ER1 is unwritten), which O6 and O13 now depend on.
- Q28's wording (Haley's decisions) remains as relayed by the task text, not read from a record of hers.
