# Milestone 2 step 2.1: K-column engine mode

Design for the K-column engine mode sketched in `fwe-notes/docs/dayrun/2026-12-11.md` Task 3. Written 2026-12-15
before the RTL. M1 is on the board (`docs/m1-hw-integration.md`): one activation vector per weight stream,
bit-exact, 7.66 GB/s. This step feeds K activation vectors from the same weight stream so the engine joins the
multi-column (MTP / n-gram) passes that carry most production decode. The first consumer is the fwe-engine
`backend-fpga` (which today only offloads K = 1 passes, `--fpga-max-k 1`); the llama.cpp hook follows the same
protocol.

## Goal

One job computes `groups * 4` rows for K activation columns (K = 1..K_MAX, runtime register). K independent
copies of the M1 float pipeline keep, per column, the integer arithmetic and float summation order of the
single-column AVX2 `ggml_vec_dot_iq4_xs_q8_K`, so every (row, column) result is bit-identical to the CPU's
per-column result.

## Decisions

1. **K_MAX = 4 build-time, K runtime 1..4.** The pre-build estimate of ~8.8 k LUTs + 16 RAMB36 per column
   (dot64 0.8 k, lane_accum 0.5 k, five fp32_fma ~7.5 k, act_buf 16 RAMB36) was well off: the routed
   2026-12-15 build measures `fwe_0` at 62,495 LUTs against M1's 19,144 — about 14.4 k LUTs per added
   column (the estimate missed decode/tag fanout and per-column control). Whole-design: 102,226 CLB LUTs
   (47.12%), 137.5 BRAM tiles, 118 DSPs; see Build below. DSP48E2 packing (two MACs per DSP, shared weight
   operand) is a later pass; it only pays from K = 4 and is pure area, not protocol.
2. **Row-major result stream, `fwe_axi_wr` unchanged.** All K columns share the weight path and therefore
   produce each row's K floats in the same cycle (identical pipeline latencies, same tags). The dot top pushes
   them row-major (row 0 columns 0..K-1, row 1 columns 0..K-1, ...) into the existing result FIFO at one fp32
   per cycle. A row group of R rows costs K*R FIFO entries instead of R, so the credit math scales by K. The
   writer still packs 8 fp32 per 256-bit beat; the result region is `groups * 4 * K * 4` bytes. A row arrives
   every >= 4 cycles and K <= 4 floats are pushed per row, so one push port is enough.
3. **K act_buf instances, not wider addresses.** Every column's dot64 reads the same (j, cidx) address each
   cycle, so each column needs its own read port: K instances, each written with its own column's blob and read
   at the shared address. The activation write port is demuxed by column in the copy state machine.
4. **Activation layout: K blobs back to back.** Column c's blob (same layout as M1: `256*nb` qs bytes then the
   padded fp32 scales) sits at `ACT_BASE + c * blob_bytes`, `blob_bytes = act_beats * 32`. `LOAD_ACT` copies all
   K blobs. The resident-half check tracks the K of the last load per half: a job without `LOAD_ACT` may only
   use `j_k <= h_k[half]` (columns beyond the last load would read stale data).
5. **New register `K` at byte offset 0x038** (word index 0x00E; RW, 1..K_MAX; 0 or above K_MAX reads back 0
   and fails the configuration check like `NB`). K_MAX is exposed in the new read-only `PARAMS2` at byte
   offset 0x03C, bits [7:0]. `PARAMS` keeps its M1 layout: [15:8] is LAT, not K_MAX. `W_LEN`, `NB`,
   `GROUPS` are per-column and unchanged.
6. **Bit-exactness scope.** K = 1 must reproduce M1 bit for bit (the K = 1 build is the regression gate). For
   K = 2..4 every (row, column) is exact against the per-column AVX2 `vec_dot` order. ggml's tiled kernel for
   ne11 >= 8 has a different float order; K_MAX = 4 stays inside the `vec_dot` regime.
7. **Shared decode fanout.** `iq4xs_decode` outputs (`dec_w` 512 bits, `dec_ls0/ls1`, `dec_cidx`, `dec_d32`) fan
   out to K pipelines. At K = 4 the 512-bit `dec_w` fanout is 4 loads per bit; no replication needed. The scale
   FMA inputs `act_d` differ per column, so each column keeps its own `D = d * d8` FMA (M1 shares one; here
   `dec_d32` is shared, `act_d[c]` is not).
8. **Tag widths unchanged.** The tag pipeline (TW, TW2) is shared: all columns run the same (slot, j, cidx)
   sequence, so one tag serves K pipelines and the K result packer.

## Register and layout changes (BAR0 + 0x6000 segment)

| Offset | Name | Change |
|---|---|---|
| 0x038 | `K` | new RW, columns per job, 1..K_MAX; 0 or above K_MAX reads back 0 and fails the check. Sticky across jobs: `CTRL.CLEAR` (while idle) or reset returns it to 1, so M1-protocol hosts that never write `K` recover |
| 0x03C | `PARAMS2` | new RO, [7:0] K_MAX (PARAMS keeps its M1 layout) |
| 0x024 | `ACT_BASE` | column c blob at `ACT_BASE + c * act_beats * 32`; host slots widened to 256 KiB each (0x7FF0_0000 and 0x7FF4_0000, adjacent below the result slots; a K = 4, NB = 128 region is 133,120 bytes) |
| 0x02C | `RES_BASE` | result region is `groups * 4 * K * 4` bytes (rows * K floats) |
| 0x060 | `ROWS_WR` | unchanged address; now counts fp32 results written, i.e. rows × K per job (M1 counted rows) |

Checks added to `CHK3`: `1 <= j_k <= K_MAX`; without `LOAD_ACT`, `j_k <= h_k[j_sel]`; activation region end
covers K blobs; result region end uses the K-scaled size (overlap rules unchanged).

## Work order

| Step | What | Where | Status |
|---|---|---|---|
| KC1 | `fwe_dot_top`: K pipelines (act_buf x K, scale FMA x K, dot64 x K, lane_accum x K, conv x K, lane_fma x K, row_reduce x K), row-major packer, credit scaling | RTL | done |
| KC2 | `fwe_axi_top`: `K` register, K-blob activation copy (column demux), resident `h_k` tracking, K-scaled checks, `PARAMS2` | RTL | done |
| KC3 | `tb_fwe_axi` + refgen: K = 1 regression (M1 bit-exact), K = 2 and K = 4 jobs against per-column AVX2 | sim | done |
| KC4 | `run_all.sh` green on the box (XSIM, 4 GiB cap): all 5 benches PASS, k256x4/k4096x2/k5120x4 bad=0 in every AXI profile | box | done 2026-12-15 |
| KC4a | Audit fixes: `rr_special_c` driven (row-reduce overflow raised no `ERR_SPECIAL`), K = 3 and NB = 128 K-column shapes, K-column dot bench at FDEPTH = 16, K-scaled bound/overlap refusals, per-column `ERR_SPECIAL`, K read-back and `CLEAR` | RTL, sim | done 2026-12-16 |
| KC5 | Board build + `fwe-test` K modes (H1K/H2K/H4K) | box, board | done 2026-12-15 |
| KC6 | fwe-engine `backend-fpga` K-column jobs, `--fpga-max-k` above 1, live A/B | fwe-engine | done 2026-12-17 ([fwe-engine #28](https://github.com/xerootg/fwe-engine/pull/28)) |

**Hosts must write `K` before every job.** `K` is sticky: it keeps its value across jobs and processes, and
only an idle `CTRL.CLEAR` or a reset returns it to 1. The engine latches `K` at `START`, so a host may write it
at any time. Current state of each host:

- The llama.cpp hook writes `K = 1` before every `START`, outside its register shadow cache. On an M1
  bitstream 0x038 is unmapped and the write is ignored.
- `fwe-test` writes each job's `K`, and puts `K` back to 1 on a normal return, on `exit()` after an error,
  and on SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE, SIGABRT, SIGSEGV and SIGBUS. Checked on the board on 2026-12-17: `K` read 1..4 during
  `stress`, and 1 after a SIGINT mid-run. SIGKILL cannot be caught, which is why every host must write `K`.
- `fwe-engine` `backend-fpga` (KC6, [fwe-engine #28](https://github.com/xerootg/fwe-engine/pull/28)) reads
  `K_MAX` from `PARAMS2[7:0]` at open (0, an M1 bitstream, means one column) and writes the job's `K` before
  every `START`, outside its register shadow cache, so a `K` left by a killed process never reaches a job.
  A batch wider than `K_MAX` is split into jobs of at most `K_MAX` columns. On `Drop` it writes `K = 1` back
  when the engine is idle, for hosts that never write `K`.

## Measurements

### KC6 host integration (2026-12-17, logs in `~/fwe-run/logs/2026-12-17/kc6/` on the board host)

`fwe verify-fpga` (fwe-engine #28 build, engine `K_MAX` = 4): bit-exact against the CPU reference for K = 1..8
at 128x5120, 2264x5120 and 1912x17408 (K = 5..8 run as two jobs), plus the live CPU + FPGA split at K = 3.
A repeated batch reuses the resident activations (0 loads) for K <= 4 and reloads once per job above that.
Engine time at 2264x5120: 805.8 us at K = 1, 810.5 us at K = 4, so four columns cost about 0.6% more than one.

Live A/B, Qwen3.8-27B, CPU + FPGA with no GPU, `--use-mtp --fpga-share 0.11 --fpga-max-k 4`, 64 tokens
greedy, two runs each, origin/main (one job per column) against the K-column build:

| | main | K-column |
|---|---|---|
| decode | 1.51 / 1.49 tok/s | 1.66 / 1.56 tok/s |
| FPGA wait | 64.7 / 66.2 ms/step | 4.4 / 3.4 ms/step |
| FPGA jobs | 11,440 | 5,808 |
| token ids | identical | identical |

These runs shared CPU cores with a production service and had no GPU, so the absolute tok/s is not
representative; the FPGA wait and job count are the result.

### Build (2026-12-16, audit fixes)

Same flow (`hw/shell/build_fwe.tcl`, 1 job) at commit f8c0af5's RTL: timing met at 333 MHz, WNS +0.018 ns,
WHS +0.010 ns. 102,328 CLB LUTs (47.16%), 137.5 BRAM tiles, 118 DSPs; `fwe_0` 62,620 LUTs (+125 for the
driven `rr_special` paths). The `fwe_0` synthesis log no longer reports `Synth 8-3848 Net rr_special_c ... does
not have driver` (the 2026-12-15 build did). Bitstream sha256 `e30714f7448d88e7...`; the 2026-12-15 bitstream
and project are archived in `~/fpga-build/fwe/adbea34/` on the board host.

### Hardware tests (2026-12-16, xdma `poll_mode=1`, logs in `~/fwe-run/logs/2026-12-16/` on the board host)

| test | result |
|---|---|
| H0 | ID `FWE1`, PARAMS R=4, LAT=13, log2 FDEPTH=9, NB_MAX=128, PARAMS2 K_MAX=4; K read-back 0..6 and `CLEAR` -> K = 1; PASS (`h0.log`) |
| H1 refgen jobs | 32 jobs (16 shapes incl. k1024x3, k32768x4, ovfk1/ovfk2, load + resident), 488 rows / 808 results, 0 mismatches; the ovf jobs raise `ERR_SPECIAL` as expected; PASS (`h1.log`) |
| H2 random stress, seed 777 | 1,000 jobs, random K 1..4, 1e-3 activations in a quarter of the loads, result slot poisoned before every job: 33,296 rows / 75,872 results, 299.5 MB of weights, 0 mismatches, PASS (`h2.log`) |
| H4 1 GiB stream | 7.66 GB/s, 0.719 beats/cycle, 0 mismatches, PASS (`h4.log`) |

H4 per-call (100 calls, activation H2C + `LOAD_ACT` every call; the result poisoning runs outside the timed
call):

| shape | engine median | call median | host overhead |
|---|---|---|---|
| ffn_up K=1 | 805.5 us | 842.9 us | 37.4 us |
| ffn_up K=2 | 807.2 us | 847.9 us | 40.8 us |
| ffn_up K=4 | 810.4 us | 859.6 us | 49.2 us |
| ffn_down K=1 | 809.1 us | 848.3 us | 39.2 us |

Engine medians match 2026-12-15 to 0.1 us. The host overhead differs from the 2026-12-15 run (38.1 / 55.2 /
55.2 us): here it grows with K, there it was a flat step, so the host-side split is run-to-run noise at this
size and needs more calls before it is quoted. A first pass of this run (`run1-poison-in-timed-call/`) had the
result poisoning inside the timed call and is not used for timings; its H0/H1/H2/H4 also passed.

### Build (2026-12-15, commit adbea34)

Vivado 2026.1, `hw/shell/build_fwe.tcl`, 1 job: timing met at 333 MHz on the first try, WNS +0.056 ns
(M1 build: +0.191), WHS +0.010 ns (unchanged from M1). Utilization (utilization_placed.rpt /
util_hier.rpt): 102,226 CLB LUTs (47.12%), 137.5 BRAM tiles, 118 DSPs; `fwe_0` 62,495 LUTs (M1: 19,144).
MIG calibrated at DDR4-2666, DQS gate tracking running.

### Hardware tests (2026-12-15, xdma `poll_mode=1`; H1/H2/H4 logs in `~/fwe-run/logs/2026-12-15/` on the board host)

| test | result |
|---|---|
| H0 | ID/PARAMS/PARAMS2 read back (R=4, LAT=13, log2 FDEPTH=9, NB_MAX=128, K_MAX=4), PASS — output not saved; re-run and logged on 2026-12-16 below |
| H1 refgen jobs | 24 jobs (12 shapes, load + resident), 416 rows / 584 results (rows x K), 0 mismatches, PASS |
| H2 random stress, seed 777 | 1,000 jobs with random K 1..4, NB, groups, bases and resident reuse, 80,912 results (rows x K), 303.7 MB of weights, 0 mismatches, PASS |
| H4 1 GiB stream | 7.66 GB/s, 0.719 beats/cycle, 0 mismatches, PASS (same as M1: the weight path is unchanged) |

K-column per-call timings (H4, 100 calls each, `ffn_up` 2,264 rows x K = 5,120; the activation is
re-uploaded — H2C plus `LOAD_ACT` — on every call, so the engine medians include the K-times-larger
activation copy and its first-read latency, not just the per-column pipelines):

| shape | engine median | call median | host overhead |
|---|---|---|---|
| ffn_up K=1 | 805.5 us | 843.7 us | 38.1 us |
| ffn_up K=2 | 807.1 us | 862.4 us | 55.2 us |
| ffn_up K=4 | 810.4 us | 865.6 us | 55.2 us |

One weight stream serves K columns at the same 7.6 GB/s, so the engine's effective weight rate scales
with K: K=4 delivers about 30.5 GB/s of weight bytes per token against 7.6 GB/s at K=1. The extra
engine time for K=4 is ~5 us (~0.6%), most of it the larger activation copy and read latency (the
per-column pipelines add no stall on the board, matching the simulation). In this run the host overhead was a
flat step from K=1 to K>1 (38.1 -> 55.2 us, identical at K=2 and K=4); the 2026-12-16 run above measured
37.4 / 40.8 / 49.2 us instead, so neither shape is established.

Results go back into this document as they are measured.
