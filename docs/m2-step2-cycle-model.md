# M2 step 2: cycle model of the K=64 packed-DSP core

Date: 2026-12-20. Model: `hw/model/m2_cycle_model.py` (Python 3, stdlib only,
`python3 hw/model/m2_cycle_model.py`). It validates against milestone-one measurements
and then predicts milestone two. Plan: `docs/fpga-find-the-win-2026-12-18.md` §5 M2;
step-1 anchors in `docs/m2-step1-measurements.md`.

## 1. What it models

Per 64-token chunk, per layer: the card's resident slice (share of rows) runs as K=64
jobs — one per matrix, weights streamed once per pass, activations stationary on chip.
Card time = max(DSP array, DDR4 feed) + activation H2C + result C2H + job overhead;
per-layer sync means wall = max(CPU slice, card slice) per token. CPU slice =
(1 - share) x the measured 44.01 ms/tok FFN baseline; non-FFN prefill time from the
measured 11.14 / 10.76 tok/s GPU-only runs. Key constants: 333.25 MHz, 9.86 GB/s
stream (0.925 beats/cycle), 60.24 useful weights per 32 B beat, 3.765 FLOP/byte/column,
Q8_K activations 1.0156 B/weight, H2C 2.3 GB/s, C2H 2.5 GB/s, join 0.2 ms/tok.

## 2. Validation against milestone one

| anchor | model | measured |
|---|---|---|
| M4 pure stream beats/cycle (refresh + DQS + misc floor) | 0.925 | 0.925 |
| pre-M4 K=4 tile rate, engine only (117 GFLOP/s claim) | 116.9 | 117.0 |
| M1 share-0.12 system wall, chat prefill | 38.93 ms/tok | 38.91 |

The wall reproduces because the CPU sets it (model card slice 33.4 ms/tok vs CPU
38.7). Honest residual: the measured 0.22 ms/tok wait says the card finished just
late; the model has it 5 ms/tok early — per-tile overheads at this granularity are
underestimated. The M2 verdict below does not depend on that residual (the M2 card
slice is far below the CPU slice).

## 3. M2 prediction

Residency caps the share: 2.13 GB weight region / 9.09 GB Qwen3.8 FFN IQ4_XS = **share
0.234** (the doc's 0.25 used an 8.3 GB figure; 9.09 GB is from the tensor geometry).

| config (share 0.234) | card ms/tok | wall ms/tok | chat prefill | medium prefill |
|---|---|---|---|---|
| N=1024 DSP, eta 0.83, 1 pass | 8.82 | 33.90 | **12.55 tok/s** | **12.15 tok/s** |
| N=1024, eta 0.60 | 11.54 | 33.90 | 12.55 | 12.15 |
| N=1408, eta 0.83 | 6.89 | 33.90 | 12.55 | 12.15 |
| N=512, eta 0.60 | 21.33 | 33.90 | 12.55 | 12.15 |

Baselines: GPU-only 11.14 / 10.76; M1 fpga12 11.93 / 11.44 measured. So M2 = **+12.6%
system over GPU-only, +5-6% over M1** — chat 12.55 tok/s against the doc's claimed
12.2 -> 13.7 (its baseline predates M1's +7%). The wall is CPU-bound in every swept
configuration: at N=1024 the array delivers ~1.13 TFLOP/s (eta 0.83) and still finishes
its 25% slice in a quarter of the CPU's time. **"About 1 TFLOP/s, DSP-bound" is the
card-side headline; the system gain needs far less**: the system stays CPU-bound down
to eta ~ 0.18 at N=1024 (eta ~ 0.37 at N=512). If the array cannot close timing, the
gain survives; if it can, the headline holds.

At eta >= ~0.9 with 32-column sub-tiles (2 weight passes) the down-matrix re-read
makes the card feed-bound at 8.50 ms/tok — still a quarter of the CPU slice, so the
sub-tile choice is free in system terms.

## 4. On-chip feasibility (input to steps 3 and 4)

- **DSP**: 1,024 array + 118 existing + ~60 tail = 1,202 of 1,824 (66%). N=1,408 is
  87% — possible but tight; N=1,024 is the plan's number and suffices.
- **Activation read port**: the array consumes 32 weights/cycle against 64 columns =
  2,048 activation bytes/cycle. 64 URAM288 dual-port give 1,152 B/cycle — **not
  enough for 64-column tiles**. Two ways out, both free in system time: 32-column
  sub-tiles (1,024 B/cycle, weights re-read twice), or BRAM assist (480 RAMB36 give
  ~3.8 KB/cycle).
- **URAM**: gate/up tile 325 KiB double-buffered ~18 URAM; down tile 1,105 KiB needs
  K=32 sub-tiles (~32 URAM) or BRAM. Total ~50 of 64 with sub-tiles.
- **fp32 tail**: a row takes ~187 cycles (N=1024, eta 0.83) and needs 1,280 tail FMAs
  + 7 reduce = ~8.5 FMA/cycle — the planned 8-10-unit pool with a shared row_reduce
  matches (find-the-win §3.8).
- **LUT/CLB is the open risk**: M4 sits at 106,061 CLB LUTs (48.9%) but CLB sites ~75%
  full; the core adds an estimated 15-25k LUT. Step 3 (OOC synthesis of row_reduce +
  16-way arbiter) and the step-4 pipelining pass measure this for real.

## 5. Verdict

No de-risk blocker: the model reproduces all three milestone-one anchors, predicts
+12-13% chat/medium prefill for M2, and shows the system gain is robust to array
efficiency while the 1 TFLOP/s headline needs a competent but not heroic array. Next:
step 3, out-of-context synthesis of one shared `row_reduce` fed by a 16-way arbiter at
333 MHz.
