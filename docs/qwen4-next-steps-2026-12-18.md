# Qwen4-35B-A3B on seattle-4: next steps (2026-12-18)

Source: the time profile of PR #34 head (`~/fwe-q4fpga-r3/target/release/fwe`, cuda, `taskset -c 0-15`, no FPGA flags) and four proposal sets, each checked by a skeptic. Raw files are on seattle-4 in `/home/xero/fwe-run/logs/2026-12-18/q4-profile/`.

**Status of every gain below:** estimated from the profile and from reading the code. None has been measured. Each item names the short experiment that confirms or kills it.

**One correction to the brief.** The long-prompt baseline was given as prefill about 11 tok/s (about 45 minutes). `bench/results.md` line 38 (q4-hw, long, 30,497 tokens, 2026-12-17, three reps) records prefill 16.82 tok/s (about 30 minutes) and decode 11.01 tok/s (90.8 ms/step). This plan uses the table.

## 1. Profile

Three facts set the plan:

- **Chat decode is a relay.** The main thread waits inside `cuStreamSynchronize` for 54% of each step with no worker running, and the GPU is idle during the CPU stages. 131 sync round trips and 484 kernel launches per step.
- **Long context is one GPU kernel.** QSA goes from 11.6 to 39.5 ms/step between 293 and 3,424 tokens of context. Almost all of the growth is the per-column attention kernel `fwe_gqa_decode_q8_0`.
- **Memory bandwidth is not the limit.** DRAM reads average 8.8 GB/s in chat decode. Only the routed-MoE window runs near 36 GB/s.

Decode is ms per step (one step is one generated token), prefill is ms per token.

| stage | chat decode | % | 3.4k decode | % | chat prefill | % | 3.4k prefill | % | runs on |
|---|---|---|---|---|---|---|---|---|---|
| moe_routed | 12.98 | 23.2 | 13.30 | 15.4 | 10.27 | 32.1 | 10.29 | 20.8 | CPU, 16 threads, AVX2 |
| qsa | 11.58 | 20.7 | 39.47 | 45.6 | 5.37 | 16.8 | 23.34 | 47.1 | GPU, plus scalar CPU for the BF16 Indexer |
| gdn | 11.34 | 20.3 | 11.35 | 13.1 | 6.85 | 21.4 | 6.72 | 13.6 | GPU, one round trip per layer |
| hc | 6.43 | 11.5 | 6.51 | 7.5 | 3.77 | 11.8 | 3.70 | 7.5 | GPU, norm on main thread |
| lm_head | 3.79 | 6.8 | 3.82 | 4.4 | 0.01 | 0 | 0.00 | 0 | GPU |
| mtp | 2.82 | 5.0 | 4.90 | 5.7 | 0.90 | 2.8 | 0.90 | 1.8 | GPU plus CPU |
| moe_shared | 1.81 | 3.2 | 1.81 | 2.1 | 0.86 | 2.7 | 0.82 | 1.7 | GPU, after the routed experts |
| ple | 1.03 | 1.8 | 1.43 | 1.7 | 1.18 | 3.7 | 0.95 | 1.9 | NVMe, GPU, main thread |
| moe_router | 0.62 | 1.1 | 0.66 | 0.8 | 0.27 | 0.8 | 0.27 | 0.5 | GPU (not separately verified) |
| unaccounted | 3.28 | 5.9 | 3.30 | 3.8 | 2.55 | 8.0 | 2.57 | 5.2 | |
| **total** | **55.92** | | **86.56** | | **32.0** | | **49.56** | | |

| run | prompt tokens | prefill | decode | MTP accept | n-gram accept |
|---|---|---|---|---|---|
| chat (median of three) | 293 | 31.2 tok/s | 17.88 tok/s, 55.92 ms/step | 73/88 | 44/50 |
| medium | 3,424 | 20.18 tok/s | 11.55 tok/s, 86.56 ms/step | 56/63 | 2/5 |
| long (`bench/results.md`, 2026-12-17) | 30,497 | 16.82 tok/s | 11.01 tok/s, 90.8 ms/step | 51/66 | 4/5 |

Chat ids hash: `7f01275c3c17` on all reps. Trunk calls per token: 0.54, almost all at K=2.

## 2. Surviving proposals, ranked by corrected gain per unit of effort

Gains are the skeptic-corrected figures. "Chat" means chat decode, out of 55.9 ms/step.

### Software

| # | change | corrected gain | effort | bit-exact |
|---|---|---|---|---|
| S1 | Inline FMA in the scalar paths | chat 3 to 3.8 ms/step; same at 3.4k | half a day | yes |
| S2 | QSA attention kernel: parallel scoring, sync-free recurrence, K columns per launch | 3.4k decode 27 to 30 ms/step; 3.4k prefill 15 to 16 ms/token; chat 3.5 to 4.5 ms/step; 30k about 27 ms/token | 4 to 5 days | yes by design |
| S3 | Engram row prefetch (`posix_fadvise`) | chat 0.4 to 0.8 ms/step; 3.4k 0.6 to 1.0; prefill 0.5 to 1.0 ms/token | half a day | yes |
| S4 | Worker pool: prewake, join only active workers | chat 1.5 to 3.5 ms/step | 1 to 2 days | yes |
| S5 | One K=2 lm_head launch per verify | chat 0.5 to 1.2 ms/step | 1 to 2 days | yes |
| S6 | Q8_0 GEMV kernel: four weights per thread, repacked layout | chat 3 to 6 ms/step; prefill likely 2 to 4 ms/token | 3 to 4 days | yes by design |
| S7 | Prefill chunks of 64, then 128 columns | prefill only: K=64 1.5 to 2.3 ms/token, K=128 2 to 4 | under a day for 64; 2 to 4 days for 128 | yes |
| S8 | Chain GPU stages: router and shared expert overlap the CPU experts, hc-attn feeds GDN on device | chat about 2 to 2.3 ms/step (less after S6) | 4 to 6 days | yes |
| S9 | Serve: checkpointed longest-common-prefix prompt cache | no bench number moves. Turn two onward at 3.4k: about 170 s becomes about 27 s. At 30k: 30 to 60 s | 1 to 2 weeks | yes |
| S10 | Argmax on the GPU, return four bytes | chat at most 0.3 ms/step | 1 day | yes |
| S11 | Shortlist head for MTP drafts | chat 0.3 to 0.9 ms/step | 2 to 3 days, plus a token-frequency table | yes (drafts never change ids) |
| S12 | N-gram depth 2 without replay | chat 0 to 1.0 ms/step; about zero on prose | about a week | yes |

Details and first experiments:

**S1. Inline FMA.**
- What: `dot_row_k_columns` (`crates/core/src/ggml_quant.rs:127`, the BF16 Indexer path) and `hc_combine_in_place` (`crates/core/src/qwen4.rs:841`) are built without the `fma` feature, so every `mul_add` is a call into libm `fmaf` (6.8% of all samples).
- How: per-function `#[target_feature(enable = "avx2,fma")]`, the pattern already in `simd_mixed_x86.rs:99`. Do not use a global `-C target-cpu`; it changes codegen for every crate. Interleave several rows per thread to hide the FMA latency.
- Why exact: `fmaf` is already correctly rounded and the summation order does not change.
- First experiment: one ten-minute chat bench before and after. Check qsa ms/step, total ms/step and the ids hash.

**S2. QSA attention kernel.**
- What: `fwe_gqa_decode_q8_0` (`crates/backend-cuda/kernels/qwen35_state.cu:392`) walks positions in a serial loop with a block-wide reduction and three `__syncthreads` per position, and is called once per column with its own sync.
- How: a scoring kernel with one warp per (head, position) that keeps the same reduction order `((s0+s4)+(s2+s6))+((s1+s5)+(s3+s7))`, then a recurrence kernel that reads the scores and has no shuffles. `alpha` and `p` can also be computed in parallel, because the running max is exact. Batching columns needs score-all, host top-k, then attend-all, and the MTP `sync_mtp_kv` path.
- First experiment: a micro-bench with one Q8_0 KV layer of 3,424 positions. Time the current kernel (expect about 3 ms per call), then a stub with the reduction removed. If the stub is under 0.3 ms, build it.
- Proof: kernel-versus-kernel equality tests, plus the ids hash on chat and on the 3.4k prompt.

**S3. Engram prefetch.**
- What: `ple_lookup_concat` (`crates/cli/src/qwen4_model.rs:2306`) does sixteen blocking reads per token on a table that is not in page cache.
- How: compute all row indices for the pass, issue `posix_fadvise(WILLNEED)` for each, then run the existing read loop. Measured on seattle-4: 111 us per row serial, 16 to 20 us with the hint.
- First experiment: the ten-line pre-pass, then the chat bench with `--profile`. Compare the ple figure and the ids hash.

**S4. Worker pool wake-up.**
- What: workers spin about 0.15 ms and then park, so all fifteen are asleep when each MoE call starts (470 context switches per step). `dispatch_task` (`crates/backend-cpu/src/pool.rs:1317`) then waits for every worker, including those with no rows.
- First experiment: raise `WORKER_SPIN_ITERS` (`pool.rs:28`) from 4096 to about 200000 and run the chat bench with `perf stat`. If moe_routed drops by 2 ms or more, implement prewake and the active-only join.
- Left out: the atomic chunk cursor. The batched MoE tasks partition grouped expert rows, not a flat range, so it is a separate and riskier change.

**S5. One lm_head launch per verify.**
- What: `run_verify_batch` (`crates/cli/src/engine.rs:455-481`) projects column by column: 255 full passes over the 417 MB Q6_K matrix for 138 trunk calls.
- How: collapse both columns, then one K=2 `fwe_gemv_q6_k_k_col` call.
- First experiment: make the change, run the chat bench, and time the Q6_K GEMV at K=1 and K=2. The gain depends on that ratio (1.3x gives about 1.1 ms, 1.6x gives 0.5).

**S6. Q8_0 GEMV kernel.**
- What: `gemv_q8_0_impl` (`crates/backend-cuda/kernels/qwen35_gemv.cu:128`) handles one weight per thread per pass and runs at about 51 to 55 GB/s, against about 111 GB/s for the Q6_K kernel in the same file. Nearly all of the gain is in the GDN matrices.
- First experiment: the existing GEMV bench in `crates/cli/src/main.rs` on one `attn_qkv_gate` (Q8_0) and on `output.weight` (Q6_K) at K=1, 2 and 8, 1000 iterations each. Under ten minutes. If the two rates are within about 1.3x of each other, drop this.
- Cost the proposal missed: `enqueue_gemv_on_stream` (`lib.rs:612`) uses one launch geometry for every quant type and has 25 callers.

**S7. Wider prefill chunks.**
- What: `MAX_BATCH_COLUMNS` 32 to 64 is one constant (`crates/core/src/tensor.rs:14`). 128 also needs `MAX_MOE_BATCH_SLOTS` 512 to 1024 (`pool.rs:2048`).
- Limit: the grouped MoE path evaluates every slot at K=1, so sharing an expert saves only the DRAM fetch. The larger gain claimed in the proposal needs a decode-once multi-column kernel that does not exist.
- First experiment: print `moe_counters.unique_experts / grouped_calls` for the prefill phase and keep a per-layer bitset across two and four chunks. Build K=64 only if the unique-expert count per token falls by half.

**S8. Chain GPU stages.**
- What: `run_moe_ffn` (`crates/runtime/src/qwen4_model.rs:2923`) runs router, routed experts and shared expert in strict sequence, though all three need only `mixed_x`.
- Why it ranks low: the shared expert needs its own device buffers and a deferred sync, and fault ordering has to be re-proven. The lm_head part of the original proposal is S5.

**S9. Prompt cache in `fwe serve`.**
- What: reuse is all-or-nothing (`crates/cli/src/server.rs:1320-1332`). Any client that does not send `reasoning_content` back misses on every turn.
- How: persistent GDN and PLE checkpoint slots (65.9 MiB each), longest-common-prefix match, restore the newest checkpoint at or below it, prefill only the tail.
- First experiment, no code: ten two-turn conversations at temperature 0 against the server, reading `timings.cache_n` on turn two, once with the reasoning sent back and once without. This needs the API key, so the owner has to run it or approve it.
- Part (a) of the proposal (the wipe on a stop inside an accepted draft) is about a day and probably worth little alone. Fold it into the same PR.

**S10 to S12.** Small or workload-bound. S12 pays only on code-heavy text. Revisit after S2, S6 and S8, because they change the fixed and per-column costs these depend on.

### FPGA

No FPGA proposal survived as a gain worth building. The best case on paper:

| # | change | corrected gain | effort | bit-exact |
|---|---|---|---|---|
| F1 | Card I/O package for the routed-MoE share (cheaper batch round trip, DDR4 read fix) | 0.1 to 0.4 ms/step in total (0.2 to 0.7% of chat decode), which is 0 to 0.2 more than today's build and inside bench noise | about a week of RTL, plus 2 to 4 days on the MIG | yes |

- First experiment for F1, no bitstream: `fwe bench-fpga-moe` with the probe marks already in `run_queue_batch` (`crates/backend-fpga/src/xdma.rs:954`), printing how the 104 us fixed cost splits into H2C, start, poll and C2H. It is cheap, but its outcome cannot change the decision.

## 3. Refuted or dominated

**FPGA**
- QSA attention on the card: about 3.7 ms per column per layer against the GPU's 3.0 today and about 0.3 after S2, and CUDA `expf` cannot be matched bit for bit.
- Indexer projection on the card (proposed twice): the matrices must stream from card DDR4 at 0.44 ms per call; S1 removes the same cost in half a day and stays exact.
- Register-latency micro-roles (router, argmax, n-gram lookup): the three stages total about 0.9 ms/step and each call is shorter than one transfer to the card.
- On-chip state (hot-expert cache, GDN state, HC streams, IQ4_XS decode): free BRAM and URAM hold two of 10,240 experts, and every other state is larger than on-chip memory.
- Host RAM as a weight source over PCIe: the link trains at Gen3 x4 (about 3.5 GB/s of payload), less than half the card's own DDR4, and the feeder thread competes with the MoE threads.
- MTP draft co-processor: a free second draft still gives about 56.8 ms/token against 56.26 at depth 1; deeper drafts lose on trunk time, not draft time.
- BAR-mapped activation write (part of F1): at least 4,096 MMIO writes per batch, about 0.4 to 1.2 ms, against the 104 us it would replace.

**Software**
- Parallel softmax in the attention kernel (the profile's own suggestion): changes rounding; S2 gets the same speed and stays exact.
- Widening the Indexer matrices to F32 for the GPU: changes summation order and can change top-k picks; S1 does not.
- Global `-C target-cpu=x86-64-v3`: same result as S1 with a wider blast radius.
- Fully device-resident HC streams: the RMS norm is a sequential f64 sum and cannot move to the GPU bit-exactly at speed.
- Deeper MTP chains: second-draft acceptance is 55%, below the 64% break-even.
- Atomic chunk cursor for the pool: does not fit the grouped expert-row partition; unproven.

## 4. Recommended sequence: three PRs

**PR 1. CPU quick wins and the two deciding measurements (1 to 2 days).**
- Contents: S1 and S3.
- In the same bench session, with no code to merge: the `WORKER_SPIN_ITERS` run (decides S4) and the Q8_0 against Q6_K GEMV bench (decides S6).
- Expected: chat 55.9 to about 51.5 to 52.5 ms/step, about 19.0 to 19.4 tok/s.
- Gate: ids hash `7f01275c3c17` unchanged.

**PR 2. QSA attention kernel, S2 (4 to 5 days).**
- Start with the stub micro-bench.
- Expected at 3.4k: decode from 11.6 to about 16.8 to 17.7 tok/s, prefill from 20.2 to about 29 to 30 tok/s.
- Expected at 30k (extrapolated): prefill from 16.8 to about 30 tok/s, about 30 minutes down to about 17.
- Expected in chat: a further 3.5 to 4.5 ms/step.
- Gate: kernel equality tests, plus ids hashes on chat, 3.4k and long.

**PR 3. Whichever of S6 and S4 measured larger in PR 1 (3 to 4 days, or 1 to 2).**
- Default is S6, the Q8_0 GEMV kernel (3 to 6 ms/step), if its bench confirms the roughly 2x gap to the Q6_K kernel.
- Otherwise S4 with S5 folded in (2 to 4.7 ms/step together).

**Plausible combined decode after all three, with S6 as PR 3:**

| workload | today | after three PRs |
|---|---|---|
| chat | 55.9 ms/step, 17.9 tok/s | about 41 to 46 ms/step, about 21.5 to 24.5 tok/s |
| 3.4k context | 86.6 ms/step, 11.6 tok/s | about 46 to 53 ms/step, about 19 to 22 tok/s |
| 30k context (extrapolated) | 90.8 ms/step, 11.0 tok/s | about 50 to 57 ms/step, about 17.5 to 20 tok/s |

- These ranges are sums of unmeasured estimates. Plan on the low end: about 21 to 22 tok/s in chat and about 19 at long context.
- The larger change is that long context stops being much slower than chat.
- Later, S4, S5 and S8 together could take a further 4 to 7 ms/step in chat (roughly 24 to 28 tok/s). That stacks more uncertainty and should be re-profiled first, not assumed.
- After PR 2, the next thing users will feel is S9 (the prompt cache), not decode speed.

## 5. What the FPGA can and cannot contribute here

On this machine the card cannot speed up Qwen4 serving in any way that would show above bench noise, and no proposed design changes that. The reasons are physical. Its DDR4 streams 7.8 GB/s against about 48 GB/s for the CPU kernels on host RAM. The PCIe link trains at x4, not x8, because the x16 slot holds the GPU. A batch costs about 100 to 120 us of fixed time, which is longer than most of the GPU calls it would replace. Free on-chip memory is under 4 MB, while every hot state in this model is tens of megabytes. Decode is also a serial relay, so a third device helps only if it runs alongside something on the critical path. The one such window is routed MoE, where the modelled ceiling is about 1 ms/step with a perfect link and the measured result is no gain. What the card does have is exactness: its FMA cores are verified bit-exact and the ids hash is unchanged at every share. That makes it sound as an engineering platform and as a correctness reference, but not as a throughput device for this model beside this CPU and GPU. The position could be reopened in two cases. The first is a workload whose weights fit in about 2 GiB and whose host is memory-bound across the whole step. Qwen4 is not that workload: DRAM reads average 8.8 GB/s. The second is a re-profile after PR 2 and PR 3 that shows a new stage where the CPU and GPU are both busy while the card's stream sits idle. Until then, RTL time is better spent elsewhere, and the 54% of each step where the CPU waits on the GPU is the resource to use first.
