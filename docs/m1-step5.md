# M1 step 5: llama.cpp row split, CPU + FPGA

Status, 2026-12-10: **done.** The FPGA computes a slice of rows of every IQ4_XS FFN matmul in llama.cpp decode.
Outputs are bit-identical to the CPU-only build, and decode is **+1.2 to +1.9 % faster** on seattle-4, in two
independent measurements.

| t/s | depth 0 | depth 8192 |
|---|---|---|
| **measure1** (11:52 UTC): B / H / **F** | 4.698 / 4.713 / **4.787** | 4.623 / 4.639 / **4.704** |
| F vs B, F vs H | **+1.91 %** (Welch t 11.8), +1.59 % (t 7.2) | **+1.75 %** (t 9.6), +1.40 % (t 7.6) |
| **measure3** (12:32 UTC, replicate): B / H / **F** | 4.723 / 4.718 / **4.804** | 4.630 / 4.624 / **4.686** |
| F vs B, F vs H | **+1.71 %** (t 7.8), +1.82 % (t 8.3) | **+1.21 %** (t 3.6), +1.33 % (t 3.6) |

- B is CPU-only (stock fork main 2f7ea8b0b), H is the hook build with the hook off, F is the hook build with the
  FPGA on.
- Every run is llama-bench, place8k, q8_0 KV, 8 threads, 64-token runs, interleaved in rotated order (section 5),
  with xdma `poll_mode=1`.
- The table is without the first sample of each invocation (measure1 also without invocation B1).
- **F is ahead of both B and H in every round of both measurements at both depths.**

Correctness was checked on five lab prompts × 128 greedy tokens. Tokens, the hash of every step's full logits and
the final logits are **identical** to the CPU-only baseline. A second check recomputed **87.2 M** FPGA rows with
ggml's CPU kernel (`FWE_VERIFY=1`) and found **0 mismatches**. No engine error flag was raised in any job of the
night.

Code:
- fpga-weight-engine `host/llama-hook` holds the hook. `host/llama-ref` holds the reference tool.
  `host/m1-step5` holds the scripts and every measurement window.
- llama.cpp fork branch `m1/llama-hook` (7151db6de) adds 40 lines in ggml-cpu, behind `-DGGML_CPU_FWE_HOOK`.

Raw data: `docs/data/m1-step5`.

## 1. Setup

- **Box:** seattle-4 has an i7-12700 (8P + 4E), DDR5 dual channel, an RTX 3050 6 GB on the CPU's x16 lanes, and
  the XCKU5P card behind the chipset (root port 00:1c.0, Gen3 x4 slot).
  - The package power limit is **PL1 65 W** (tau 80 s, PL2 202 W). This matters throughout (section 6).
  - The box also runs rke2/k8s services: load average about 8 before a window, a few percent of one core while
    measuring.
- **Model:** Qwen3.8-27B-UD-IQ4_XS, with the lab's place8k placement: every layer on the GPU, ffn_gate/up/down
  weights on the CPU (`-ot 'blk\.[0-9]+\.ffn_(gate|up|down)\.weight=CPU'`), `-fa 1`, q8_0 KV.
  - 118 of the 192 FFN matrices are IQ4_XS: 36 gate, 40 up, 42 down, 5.59 GB in total.
  - The others (IQ2_*, IQ3_*, Q3_K–Q6_K) stay on the CPU.
- **Engine:** the bitstream from the 2026-12-09 hardware session (`m1/hw-integration`;
  docs/m1-hw-integration.md section 11). It reads PARAMS 0x80090d04: R = 4, LAT = 13, FDEPTH 512, NB_MAX = 128. It is
  bit-exact against ggml's AVX2 `ggml_vec_dot_iq4_xs_q8_K`. H0/H1 passed before, during (after each driver reload)
  and after the night.
- **Production:** `llama-fpga` holds the GPU. Every run that needs the GPU went through `host/m1-step5/window.sh`.
  It takes `/tmp/llm.lock`, stops the service, runs in a 22 GB scope, restarts the service and logs the box state
  plus the health check. The window logs are in `docs/data/m1-step5/logs/*.window.log`.

## 2. Design

**What the FPGA takes.** For every IQ4_XS `blk.N.ffn_{gate,up,down}.weight` that the CPU backend computes, the
FPGA owns the last rows `[cpu_rows, ne01)`. The row count is a multiple of 4. The shares are 8.5 % (gate, down) and
9.5 % (up), set per type with `FWE_SHARE_GATE/UP/DOWN`. The CPU computes `[0, cpu_rows)`.

The first time a CPU graph uses a weight, its FPGA rows are repacked into the engine's R = 4 interleaved stream and
written to DDR4, one 4 KiB-aligned region per matrix. 118 slices take 470 MiB and upload in 0.2 s. The activation
slot is at 0x7FF0_0000 and the result slot at 0x7FF8_0000 (docs/m1-hw-integration.md 3.3).

**Per call** (single-column mul_mat, that is decode; prefill batches are untouched). All of it runs on ggml's
thread 0, with no extra thread:

1. After ggml's Q8_K quantization barrier, thread 0 builds the activation blob from `wdata`: int8 values, then
   the fp32 scales. The H2C upload happens only if the bytes differ from what the engine holds. gate and up share
   their input, so up reuses gate's activation in about 78 % of calls.
2. Thread 0 writes the config registers that changed, then START.
3. All threads, thread 0 included, compute CPU chunks.
4. After each of its chunks, thread 0 checks the clock. Once 95 % of the job's expected engine time has passed, it
   reads STATUS. On DONE it checks the error bits, ROWS_WR and BEATS_W, then reads the rows back (C2H) into
   `dst + cpu_rows` while the other threads keep taking chunks. In 87–99 % of calls this happens inside the loop.
5. Whatever is left (polling, C2H) is done after thread 0's chunks. On average this costs 4–5 µs of waiting per call.

Any error bit, row/beat count mismatch or 2 s timeout aborts the process with a message (fail fast).

**ggml patch** (`ggml/src/ggml-cpu/ggml-cpu.c`, `CMakeLists.txt`):
- `fwe_hook_graph_begin(cgraph)` in `ggml_graph_compute`;
- in `ggml_compute_forward_mul_mat`: `fwe_hook_find` / `fwe_hook_start` before the chunk loop (the CPU's row count
  becomes `cpu_rows`), `fwe_hook_poll` after each chunk, `fwe_hook_finish` after the loop.

Without `-DGGML_CPU_FWE_HOOK` the tree is unchanged. Without `FWE_ENABLE=1` the hook returns at once.

Environment variables are listed in `host/llama-hook/fwe_hook.h`:
- `FWE_ENABLE`, `FWE_SHARE*`, `FWE_DEV` and `FWE_ENGINE_GBPS` control the hook.
- `FWE_VERIFY` turns on per-row bit checks against the CPU kernel.
- `FWE_TRACE` writes a per-call CSV.
- A summary is printed at exit unless `FWE_QUIET` is set.

**xdma `poll_mode=1` is required.** In interrupt mode (the default) every H2C/C2H costs about 60 µs and has
millisecond tails under load (section 6), and the gain disappears (section 5). The hook warns at start-up if
`/sys/module/xdma/parameters/poll_mode` is not 1.
With fwe-engine's CPU pool on CPUs 0-15, also move the poll threads off those CPUs: see
[xdma-poll-cpus.md](xdma-poll-cpus.md) (`host/scripts/xdma/load-xdma.sh`).

## 3. Correctness

Method:
- `host/llama-ref/fwe_ref` runs greedy decode with the place8k placement.
- For every step it records the token id, a 64-bit hash over the bits of every logit, and the top-20 logits as
  hex floats. It also writes the final step's logits to a file.
- `compare.py` compares two runs bit for bit.

The runs were five prompts from the lab set (`~/lab/lookup/prompts`): code writing, code editing, tests, prose,
and a tool call with schemas. Each run is 128 tokens, `-c 4096 -ctk q8_0`, one fresh process per prompt.

| run | vs `base_a` |
|---|---|
| `base_b`: stock, second run | identical (5/5 prompts, 128/128 steps) |
| `hook_off`: hook build, `FWE_ENABLE` unset | identical |
| `hook_on`: hook build, FPGA at the shares above | identical |
| `hook_verify`: as `hook_on`, plus `FWE_VERIFY=1` | identical; 87,223,600 FPGA rows compared, 0 mismatches |

The final-logit files of all five runs have the same SHA-256 per prompt (`logs/last_logits.sha256`). The
`*.tsv`, `*.txt` and run logs are in `docs/data/m1-step5/out/{base_a,base_b,hook_off,hook_on,hook_verify}`.

A unit test, `host/llama-hook/test_hook.cpp` (`build_test.sh`), checks the hook's weight repack and activation blob
byte for byte against refgen. refgen is the code behind every hardware bit-exact test. The test covers all refgen
shapes, including K = 17408, and a tail slice of a larger matrix. It needs no device.

## 4. Where the time goes, per call

Times in µs per call at the chosen shares, from the hook's summary in measurement F1 (`logs/m_F_1.bench.err`):

| | gate | up | down |
|---|---|---|---|
| rows on the FPGA | 1,476 of 17,408 | 1,652 of 17,408 | 432 of 5,120 |
| CPU-only op time (sweep 7 dry runs, median) | 685 | 675 | 672 |
| start: blob + H2C + registers | 27 (H2C 26) | 7 (H2C 6) | 31 (H2C 29) |
| engine (CYC_TOTAL) | 526 | 588 | 524 |
| DONE seen / rows in dst (time since start) | 571 / 626 | 613 / 633 | 590 / 629 |
| C2H readback and checks | 54 | 20 | 39 |
| thread 0's chunk loop ends | 645 | 632 | 643 |
| thread 0 waits after its loop | 4 | 4.5 | 4 |
| op time with the FPGA (sweep 7 F, median) | 643 | 628 | 643 |

Each call saves about 29–47 µs, about 4.7 ms of the ~205 ms token on the 118 hooked matmuls. The net measured
gain is about 2.6–3.7 ms (1.2–1.9 %).

## 5. Measurements

**Baseline** (`logs/baseline.bench.json`, single block, stock build): 4.773 ± 0.123 t/s (depth 0), 4.667 ± 0.112
(depth 8192). The first repetition of a block is always about 5 % faster (see PL2 below). Blocks of one
configuration are therefore not comparable with each other.

**Method for the comparison** (`host/m1-step5/windows/measure1.sh`):
- one warm-up invocation;
- three rounds over B, F and H (definitions in the table at the top), in rotated order: BFH, FHB, HBF;
- each invocation runs llama-bench `-d 0,8192 -n 64 -r 5`.

Analysis: `host/m1-step5/analyze_bench.py`, with all variants in `docs/data/m1-step5/analysis_measure1.txt`.
- The table at the top drops the first invocation (B1, which was still inside the PL2 window at depth 0) and the
  first sample of every invocation.
- With all samples: F vs H +1.67 % (depth 0) and +1.50 % (depth 8192); F vs B +1.71 % (depth 8192).
- The paired per-round differences are positive in every round.

**Replicate** (`windows/measure3.sh`, 12:32 UTC, 40 minutes after measure1, with a fresh driver reload):
- the same three configurations;
- a 5-repetition warm-up instead of 1, so no invocation had to be dropped;
- the other rotation: HFB, BHF, FBH.

Results (`analysis_measure3.txt`):
- All samples: F vs B **+1.61 %** (depth 0, t 8.1) and **+1.25 %** (depth 8192).
- Without first samples: +1.71 % and +1.21 % (t 3.6).
- F vs H: +1.82 % / +1.33 %.
- Every round is positive.
- Depth 8192 came out smaller than in measure1 (+1.2 % against +1.75 %). B and H agree with each other within
  0.1 %, so the spread between the two measurements is the honest uncertainty: **+1.2 to +1.9 %**.
- **Significance (added 2026-12-11):** measure3 at depth 8192 is not significant on its own: Welch t = 1.2 with
  all samples (t = 3.6 without first samples, n = 12 vs 8). The +1.2 to +1.9 % claim rests on depth 0 (t = 8.1 to
  11.8) and on measure1 at depth 8192 (t = 9.6). Every paired round is positive in both measurements, which is
  the stronger evidence for a small, consistent gain.

**Honest alternatives for the same tokens per second (not measured here):** the CPU side runs at about 70 GB/s on
DDR5-4800; DDR5-6400 modules would add 17-33 % of CPU bandwidth (the memory controller tops out around DDR5-5600
to 6400 on this board, and the firmware exposes no voltage control: see the owner's BIOS notes), and raising PL1
from 65 W removes the clock drop that costs every extra host thread 4-5 ms per token. Either is a bigger decode
gain than the M1 row split as measured.

**Interrupt mode** (`windows/measure2.sh`, xdma `poll_mode=0`, depth 0, H F H F): H 4.736 / 4.708 against
F 4.699 / 4.734 t/s, so no gain. Gate/down calls spend 83–93 µs on the activation H2C, and thread 0 waits 18–26 µs
for the rows.

**Sweeps on the way** (`fwe_ref`, one prompt, 127 decodes per run; `windows/sweep*.sh`, `out/sweep*`;
`host/m1-step5/split.py` gives the per-token split):

| window | design | result |
|---|---|---|
| probe1, sweep1 | thread 0 starts, collects after its loop; interrupt mode | slower than CPU-only at 6–11 %: H2C ~95 µs and C2H 54 µs on the critical path |
| sweep2, sweep3 | helper thread does start/poll/C2H; interrupt mode | still slower; H2C p50 58 µs but p99 0.7 ms, max 3.9 ms; ~3.6 calls per token stall > 100 µs |
| P0 probe | `fwe_test probe`, idle, both modes | interrupt: H2C 60 µs, C2H 55 µs; poll: H2C 15–31 µs, C2H 8 µs |
| sweep4, sweep5 | helper thread, poll mode | hooked ops faster, but the rest of the token slower by 4–5 ms, even at a 0.4 % share and with the helper pinned to an E-core |
| sweep6 | helper with timing diagnostics (`FWE_DIAG`, since removed) | dry runs drift 191 → 206 ms per token within a window: the PL2 → PL1 step |
| sweep7 | thread 0 drives the card (this design), poll mode | 8.5 %: −0.4 to −1.7 ms per token vs neighbouring dry runs; 10 %: FPGA too slow, waits |
| measure1, measure3 | as sweep7, llama-bench, interleaved | +1.2 to +1.9 % (above) |

The helper-thread version is in commit acc07b6 for reference.

## 6. Why +1.2 to +1.9 % and not the README's 13–15 %

1. **Fair share.** One IQ4_XS FFN matrix (47.4 MB) takes the 8 CPU threads about 675 µs, which is about 70 GB/s.
   The engine streams at 7.66 GB/s. So even with zero overhead the FPGA can only take 7.66 / (70 + 7.66) = 9.9 % of
   the rows before it becomes the slower side. 8.5–9.5 % is close to that.
2. **Busy time.** A per-matmul row split keeps the FPGA busy only while the CPU is in an eligible matmul: 118 × about
   0.55 ms ≈ 65 ms of a 205 ms token, about 0.5 GB per token. During the GPU phases (attention, about 75 ms) and the
   74 non-IQ4_XS FFN matmuls (about 49 ms) the FPGA is idle. The README estimate assumed the FPGA streams for the
   whole token (about 1.6 GB); single-stream decode does not allow that, because each matmul needs the previous
   layer's activation.
3. **Per-call cost.** H2C 6–29 µs and C2H 20–54 µs under load in poll mode, plus a few STATUS reads. Dynamic chunking
   spreads most of it over the 8 threads, but not all of it.
4. **Power cap.** At PL1 = 65 W, anything extra the host does lowers the clock for the whole token. A ninth busy
   thread cost 4–5 ms per token. Even this design leaves about 1 ms per token of "rest" slow-down (measured with
   `split.py`; partly thread-0 bookkeeping, see section 5).

**Estimates** (from the numbers above; not measured). Each is a saving per 205 ms token, and the t/s speed-up
T / (T − s) − 1 it would give. The measured +1.2 to +1.9 % corresponds to about 2.5–3.8 ms.
- Zero per-call overhead, for example a descriptor queue: the share rises to the 9.9 % fair share, about 67 µs per
  call, 7.9 ms per token, **+4.0 %**.
- Every CPU FFN matmul eligible (129 ms per token of CPU FFN at about 70 GB/s), zero overhead: 12.8 ms, **+6.7 %**.
- Twice the engine's effective rate (wider memory, or a compressed format with fewer bytes per weight): fair share
  18 %. That gives 14.4 ms (+7.6 %) on the IQ4_XS matrices alone, 23 ms (+12.8 %) on all CPU FFN.

The README's range needs both broader format coverage and a faster effective engine. Per-call overhead is now the
smallest of the three levers.

## 7. Reproduce

On seattle-4, with the lab llama.cpp clone in `~/llama.cpp` (remote `xerootg/llama.cpp`) and fpga-weight-engine
checked out at this branch in `~/m1s5/fwe`:

```bash
# trees: stock and hook
git -C ~/llama.cpp worktree add --detach ~/m1s5/llama-base 2f7ea8b0b
git -C ~/llama.cpp fetch origin m1/llama-hook && git -C ~/llama.cpp worktree add ~/m1s5/llama-hook FETCH_HEAD
COMMON="-DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=86 \
        -DCMAKE_CUDA_COMPILER=/usr/local/cuda-13.0/bin/nvcc -DLLAMA_BUILD_UI=OFF"
(cd ~/m1s5/llama-base && cmake -B build $COMMON && cmake --build build -j 10 --target llama-bench)
(cd ~/m1s5/llama-hook && cmake -B build $COMMON -DGGML_CPU_FWE_HOOK=$HOME/m1s5/fwe/host/llama-hook \
    && cmake --build build -j 10 --target llama-bench)
bash ~/m1s5/fwe/host/llama-ref/build.sh ~/m1s5/llama-hook ~/m1s5/bin-hook   # fwe_ref against the hook tree
bash ~/m1s5/fwe/host/llama-hook/build_test.sh ~/m1s5/llama-hook ~/m1s5/bin  # host-only format test: PASS

# driver in poll mode (the FPGA is not reprogrammed; check H0/H1 after)
sudo rmmod xdma && sudo insmod ~/dma_ip_drivers/XDMA/linux-kernel/xdma/xdma.ko poll_mode=1
sudo ~/fwe-hw/host/fwe-test/build/fwe_test id && sudo ~/fwe-hw/host/fwe-test/build/fwe_test refgen

# windows (each stops and restarts llama-fpga); scripts use /home/xero/m1s5 paths
F=~/m1s5/fwe/host/m1-step5
bash $F/window.sh correct1 bash $F/windows/correct1.sh   # needs out/base_a: refs.sh with a stock fwe_ref first
bash $F/window.sh measure1 bash $F/windows/measure1.sh       # or measure3.sh (replicate; longer warm-up)
python3 $F/analyze_bench.py ~/m1s5/logs --skip B1 --drop-first
python3 $F/analyze_bench.py ~/m1s5/logs --prefix r --drop-first
```

The baseline references `base_a`/`base_b` came from an `fwe_ref` built against `~/llama-ab`, the production tree at
the same commit 2f7ea8b0b (`host/llama-ref/build.sh ~/llama-ab ~/m1s5/bin`; `window.sh baseline bash refs.sh ...`).

During the night, `~/m1s5/fwe` on seattle-4 was a copy of the working tree, synced with tar. Before the correctness
and measurement windows, its `host/llama-hook` sources were checked by SHA-256 against what was committed
(873d46a): identical.

## 8. Next

- **Formats:** the 74 non-IQ4_XS FFN matrices (IQ3_S, IQ3_XXS, IQ2_*, Q3_K–Q6_K) are 38 % of the CPU FFN bytes.
  Either more engine formats, or a model whose CPU FFN tensors are all IQ4_XS (a different model; outputs change).
- **Effective engine rate:** a denser format decoded in fabric (the CPTC work on `fmt/cptc-ref`) moves the fair
  share up directly.
- **Per-call overhead:** a job list in DDR4 (one START, several jobs) and result write-back without C2H would take
  H2C/C2H off thread 0. This is worth about +2 % more at most (+4.0 % in total; section 6).
- **Production:** the hook is opt-in at build and run time; nothing changes for `llama-fpga` unless it is rebuilt
  with `-DGGML_CPU_FWE_HOOK` and run with `FWE_ENABLE=1` on a poll-mode driver.
