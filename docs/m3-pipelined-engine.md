# M3: pipelined engine, descriptor queue, MIG read fix

Written 2026-12-18. Two changes to get more out of the KU5P board:

1. **Bandwidth.** The weight stream ran at 7.66 GB/s (0.719 beats per cycle) against 10.66 GB/s peak. The cause
   is in the MIG's AXI shim, and the fix is a build-time change (`build_fwe.tcl`, `migfix`).
2. **Many small jobs.** MoE experts are small (Qwen4-35B-A3B: 512 x 2048 gate/up, 2048 x 512 down). One job per
   CSR start costs register writes, a start, status polling and a result read per job, and the engine sits idle
   between jobs. The engine now runs a batch of jobs from a descriptor queue, back to back, with the next job's
   reads issued while the current one drains.

Numbers below are measured unless marked otherwise.

## 1. Why the stream ran at 0.72 beats per cycle

The MIG (`ddr4_v2_2`, AXI mode inside the block design) puts an AXI shim in front of the controller. Its read path,
`ddr4_v2_2_axi_r_channel.sv`, keeps a transaction FIFO with `P_DEPTH = 30` entries (almost-full at 29) and a read
data FIFO of 32 entries. A new read command is only accepted while the FIFO has room, so at most about 29
commands are in flight between the shim and the controller.

Little's law then caps the stream: 29 commands in flight over a read loop of about 40 `ui_clk` cycles (command to
data back at the shim) is 29 / 40 = 0.72 commands per cycle, and each command returns one 256-bit beat. That
matches the measured 0.719 to the third digit, and it explains the two dead ends in
[hw-library/mig-ddr4.md](hw-library/mig-ddr4.md):

- BURST=128 changed nothing, because the cap counts controller commands, not AXI bursts.
- The engine's own 512-beat credit window was never the limit; it fills because the shim drains at 0.72.

With `Ordering = Normal` the controller's read buffer (`DATA_BUF_ADDR_WIDTH = 5`) caps reads at about 31 as well,
so deepening the shim alone would only move the cap from 29 to 31.

**Fix** (`build_fwe.tcl`, 6th argument `migfix`, default `on`):

- `CONFIG.C0.DDR4_Ordering Strict`: reads return in order and the read buffer is bypassed (no 31-read cap).
  `C0.DDR4_AxiSelection` is forced on inside the block design, so the native interface is not an option.
- After `generate_target`, the generated `ddr4_v2_2_axi_r_channel.sv` is patched: `P_DEPTH` 30 to 62,
  `P_AWIDTH` 5 to 6, `P_D_DEPTH` 32 to 64, `P_D_AWIDTH` 5 to 6. Each edit must match exactly once or the build
  stops; the IP cache is off so a cached netlist of the stock shim cannot be reused. After implementation the build checks that the
  patched file is still in place and that the MIG synthesis log read it, and fails otherwise.

Expected ceiling after the fix [assumption: from the DRAM timing table in mig-ddr4.md]: refresh, row changes and
DQS tracking leave about 0.90 to 0.93 beats per cycle.

**Measured (2026-12-18, `fwe_test bw 1024 20`, 1 GiB stream):** the fix moved the stream from 0.719 to
**0.731 beats per cycle (7.66 to 7.80 GB/s)**, on both the MIG-fix-only build (M2 RTL) and the M3 build, with
`stall_ddr` still 27% of cycles. So the shim FIFO was a small part of the loss, not the main cap, and the 29/40
model above is wrong or incomplete: with room for 62 reads, the stream should have gone well past 0.72. The
patch is real (the build checks the MIG synthesis read the patched file). The remaining loss is below the shim:
the controller's per-group command queues (`TXN_FIFO_DEPTH = 4` per group FSM) are the next suspect, then
command issue itself. An ILA on the MIG native `app_en`/`app_rdy`/`app_rd_data_valid` would settle it.
Target 9.5 GB/s not reached.

## 2. Pipelined engine and descriptor queue

`hw/rtl/fwe_axi_top.sv` now runs jobs through three in-order stages, so consecutive jobs overlap:

- **I (issue)** reads a descriptor from block RAM, runs the M2 checks (a bad job becomes an ERR_CFG record with no
  AXI traffic), tracks what each activation half holds (`NB` and `K` of its last load) and issues the job's read
  commands: activation copy first, then the weight stream. It runs ahead of the consumer, so the next job's reads
  go out as soon as the reader has issued every AR of the current one.
- **C (consume)** pops the read FIFO in command order: the activation copy into its half (it waits while the dot
  core runs a job that reads that half), then the weights into the dot core (a job's start waits until the core
  finished the previous job).
- **W (write)** starts the result writer for each started job in order, collects its error flags and writes its
  completion record once the dot job is done and every write response is back.

Small FIFOs (4 jobs deep) pass jobs between the stages.

**Queue protocol** (registers in the engine bank, BAR0 + 0x6000):

| Offset | Name | |
|---|---|---|
| 0x080 | `Q_BASE` | DDR4 address of the descriptor array (32-byte aligned) |
| 0x084 | `Q_COUNT` | jobs, 1..`QDEPTH` |
| 0x088 | `Q_CTRL` | bit 0 `START` |
| 0x08C | `Q_STATUS` | [31:16] records written, [3] `FETCH_ERR`, [2] `ERR` (a record has error bits, or a stray beat arrived during the batch), [1] `DONE`, [0] `BUSY` |
| 0x090 | `Q_PARAMS` | [23:16] descriptor version (1), [15:0] `QDEPTH` (512); reads 0 on older bitstreams |
| 0x094 | `Q_ERRS` | OR of all records' error bits, in `STATUS` [7:2] positions, plus [7] `STRAY` (a stray R or B beat arrived while the batch ran) |
| 0x1000 + 4i | record i | [31:16] job sequence, [6] cfg, [5] axi, [4] internal, [3] align, [2] special, [1] done; [7] is always 0 |

Descriptor (8 little-endian words): `W_BASE`, `W_LEN`, `ACT_BASE`, `RES_BASE`, then `NB` [7:0] | `ACT_NB` [15:8] |
`K` [23:16] | `ACT_SEL` [24] | `LOAD` [25] (bits 31:26 must be 0), then `GROUPS` [15:0] (bits 31:16 must be 0),
`JOB_SEQ` [15:0], reserved.

- `Q_CTRL.START` fetches all `Q_COUNT` descriptors with one read command into a 512-slot BRAM, then runs them.
  A bad `Q_BASE`/`Q_COUNT` or a failed fetch ends the batch at once with `FETCH_ERR` and no records.
- The host polls `Q_STATUS` once per batch, not once per job. Counters (`CYC_TOTAL`, `BEATS_W`, `ROWS_WR`, ...)
  cover the whole batch.
- The CSR path is unchanged for the host: `CTRL.START` turns the job registers into descriptor slot 0 and runs a
  batch of one. CSR start is ignored while a queue runs, and `Q_CTRL.START` while a CSR job runs.
- Host contract the engine does not check: no job may read a region an earlier job of the same batch writes.
- `Q_CTRL.START` and `CTRL.START` are ignored while a batch runs (nothing records the refused start). A new
  START clears `DONE`, the record count and the batch errors at once; it does not clear the records, so
  records at or past the count are stale and the host reads only the first `Q_STATUS` [31:16].
- `CTRL.CLEAR` is ignored while a batch runs, also when written together with `START` (0x5): records, the
  record count, the batch errors and `K` stay as they are.

**Errors.**

- Per record: the M2 bits of that job. `ERR_AXI` is an error response on the job's activation copy, weight
  reads or result writes; `ERR_INTERNAL` includes an RLAST mismatch on the job's reads.
- **Poisoned halves.** A LOAD whose activation copy sees an error response or an RLAST mismatch marks its
  half poisoned (the LOAD's own record has `ERR_AXI` or `ERR_INTERNAL`). Every later job that uses the half
  without loading it gets `ERR_AXI` in its record, in the same batch and in later ones, also on the CSR
  path, until a clean LOAD into the half, `CTRL.CLEAR` while idle, or reset. CLEAR clears the poison because
  the host that clears has read the errors and must reload a half whose load failed before reusing it
  (fwe-engine only trusts its activation cache after a clean job). A weight-read error does not poison.
- **Stray beats.** An R or B beat with nothing outstanding (left over from a DDR4 reset with traffic in flight)
  is dropped. It sets the sticky `STATUS` [7] `ERR_STRAY` as before (cleared only by an idle CLEAR), and if a
  batch runs, also `Q_ERRS` [7] and so `Q_STATUS.ERR`; the next START clears those two. Strays belong to no
  job, so no record shows them. A host that checks only `Q_STATUS` sees a stray during its batch.

## 3. Simulation

`hw/sim/tb_fwe_axi.sv` gained queue tests Q1 to Q7 (mixed shapes and K, refused and failing jobs mid-queue,
write backpressure, refused queue configurations and a failed descriptor fetch, CSR/queue exclusion, one at a
time versus queued, a full 512-job queue).

After the 2026-12-18 review, Q8 to Q15 cover: `Q_CTRL.START` during a running batch (the batch is intact, the
second never runs); back-to-back batches without CLEAR, a shorter after a longer one (DONE and the count clear
at START, stale records past the count stay); a stray R and a stray B mid-batch (clean records, `Q_STATUS.ERR`
and `Q_ERRS` [7], cleared by the next START, `STATUS` [7] until CLEAR); an activation SLVERR on a LOAD with
resident jobs after it (poisoned half, across batches, cleared by a clean LOAD or CLEAR); BRESP SLVERR and
flipped RLAST on chosen entries with per-record bits checked; descriptors with reserved bits set; CTRL.CLEAR
(0x4 and 0x5) during a batch; and the copy interlock (a long resident job stalled by a held write channel,
then a LOAD of another activation into the same half, for NB = 2, 128 and 1). A bench assertion fails any
activation write into the half the dot core reads while it is busy. The CSR tests now expect `ERR_AXI` on
a resident job after a failed load. The full bench (BURST=64, seed 12345) passes bit-exact against refgen:
686 jobs, 15,468 rows, 0 mismatches, 0 errors. Sixteen K = 16384 jobs take 47,731 cycles one at a time and
43,807 queued; 512 small jobs run at about 84 cycles of overhead each. `hw/sim/run_all.sh` (refgen vectors, FMA
and dot benches, three AXI timing profiles) is green.

`run_all.sh` AXI profiles (2026-12-18, each 686 jobs, 0 mismatches):

| Profile | 16 x K=16384, one at a time / queued (cycles) | 512 small jobs (cycles, beats/cycle) |
|---|---|---|
| BURST=64, default latency and stalls | 47,731 / 43,807 (91.8%) | 112,704, 0.618 |
| BURST=48, latency 100-400, read gaps | 65,148 / 58,569 (89.9%) | 117,739, 0.591 |
| BURST=64, latency 30-60, no stalls | 38,069 / 36,276 (95.3%) | 112,304, 0.620 |

The small-job rate (about 0.62 beats per cycle with no memory stalls) is the per-job floor of the dot core:
a job's start waits for the previous job's last result, so a 136-beat job costs about 220 cycles. Overlapping
the dot core across jobs is the next step if small jobs matter more than large ones.

## 4. Board

M3 build: timing met at 333 MHz (WNS +0.054 ns, WHS +0.010 ns). Whole design 105,398 CLB LUTs (48.6%), 138 BRAM
tiles; `fwe_0` 65,818 LUTs (M2: 62,495). MIG-fix-only build: WNS +0.009 ns.

On the board (2026-12-18, logs `~/fwe-run/migonly-h.log`, `~/fwe-run/m3-h.log`), all bit-exact:

| Test | Result |
|---|---|
| H0 id, H1 refgen (32 jobs), H2 stress (1,000 jobs) | PASS, 0 mismatches |
| H4 1 GiB stream | 7.80 GB/s, 0.731 beats/cycle (M2 bitstream: 7.66, 0.719) |
| H5a 200 random batches, 6,408 jobs, 12.9 GB of weights | PASS, 0 mismatches |

H5b, expert-shaped batches (median of 20; one at a time = the CSR path with per-job registers, start, polling and
result read):

| Batch | One at a time | Queued | Engine alone | Speedup |
|---|---|---|---|---|
| 16 x 512x8, shared activation | 10,508 jobs/s, 5.85 GB/s | 13,509 jobs/s, 7.53 GB/s | 7.79 GB/s | 1.29x |
| 64 x 512x8, shared | 10,542 jobs/s, 5.87 GB/s | 13,489 jobs/s, 7.51 GB/s | 7.79 GB/s | 1.28x |
| 16 x 512x8, own activations | 9,694 jobs/s, 5.40 GB/s | 13,351 jobs/s, 7.44 GB/s | 7.76 GB/s | 1.38x |
| 16 x 1024x8, shared | 5,936 jobs/s, 6.61 GB/s | 6,871 jobs/s, 7.66 GB/s | 7.79 GB/s | 1.16x |
| 16 x 2048x8, shared | 3,151 jobs/s, 7.02 GB/s | 3,411 jobs/s, 7.60 GB/s | 7.79 GB/s | 1.08x |
| 8 x 2048x8, own | 3,047 jobs/s, 6.79 GB/s | 3,426 jobs/s, 7.63 GB/s | 7.79 GB/s | 1.12x |

Queued batches run within 2-4% of the engine's own streaming rate; the gain is the per-job host round trip,
largest for small jobs. On the board the small-job floor seen in simulation does not show: memory, not the dot
core, sets the rate at 0.73 beats per cycle.

## 5. Host

`host/fwe-test` mode `queue [batches] [seed] [reps]` (H5): random batches of 1 to 64 jobs (rows 512 to 2048,
NB 8 to 20, K 1 to 4, shared or own activations, 1 in 16 descriptors refused on purpose), checked bit-exact,
then expert-shaped batches timed one at a time (the CSR path, per job its register writes, start, polling and
result read) against queued (one H2C, one start, one poll loop, one C2H).

The fwe-engine side (`backend-fpga` batch API and `fwe bench-fpga-queue`) is in its own PR.
