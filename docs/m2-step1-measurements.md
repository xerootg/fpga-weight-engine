# M2 step 1: the measurements milestone one left open

Date: 2026-12-20. Plan: `docs/fpga-find-the-win-2026-12-18.md` section 5, "Milestone 2".
Milestone one (fpga-weight-engine #17, fwe-engine #46) already ran both measurements;
this note records the numbers so the M2 cycle model has anchors. All runs on seattle-4,
logs under `~/fwe-run/logs/2026-12-19/m1/`.

## 1. CPU kernel at K = 64 and K = 128 (`bench-cpu --k`)

`bench-cpu-k128.log`, engine built with a local K-cap bump (main still caps `--k` at 32;
lifting that cap is part of the M2 host PR). 17408x5120 IQ4_XS, 16 threads, AVX2+FMA,
seattle-4 P-cores:

| K    | ms/matmul | TFLOP/s |
|------|-----------|---------|
| 8    | 1.54      | 0.927   |
| 32   | 6.21      | 0.919   |
| 64   | 12.37     | 0.923   |
| 128  | 24.82     | 0.921   |

**Verdict: the 0.92 TFLOP/s plateau holds at K 64 and K 128.** Raising
`MAX_BATCH_COLUMNS` to 64 costs the CPU kernel nothing.

## 2. Queued-job tile rate at share 0.12 in prefill

Two views, both measured:

Per call (`calls/bench-calls-share-0.12.csv`, 7.8 GB/s bitstream). `ffn_gate`/`ffn_up`
on-card K-of-four tile: 2,088 rows x 5120 in, `engine_ns` 731.9 us / 729.2 us;
`ffn_down` 612 rows x 17408 in, 735.4 us. Each tile moves 5.41 MB of weights in ~732 us
= **7.39 GB/s effective weight read**, **117 GFLOP/s** (K=4, 3.765 FLOP/byte/column).
The system-level view agrees: at share 0.12 the card's slice finishes 0.22 ms after the
CPU's 88% slice per prefill token (below), i.e. the card runs at ~13% of the CPU's
per-row rate = 117/919.

System prefill (`s5_m4fix/summary.txt`, M4 bitstream, 9.86 GB/s stream, share 0.12,
`prefill_tiles` on):

| config | prefill tok/s (chat, 293 tok) | fpga_split ms/tok (wait) | baseline cpu_iq4xs |
|---|---|---|---|
| q38-gpu            | 11.14 | 0.00            | 44.01 |
| q38-gpu-fpga12     | 11.93 | 38.91 (wait 0.22)| 0.00 (all FFN in split path) |
| medium 1768 tok    | 11.44 vs 10.76 | 39.93 (wait 0.19) | 44.51 |

**Verdict: the card keeps up with a saturated CPU at share 0.12 with 0.19-0.22 ms/token
of wait.** The card is DDR4-bound at K=4 tiles (117 GFLOP/s), exactly the regime M2
leaves.

## 3. Anchors the M2 cycle model must reproduce

- Current engine, K=4 tiles, pre-M4 bitstream: 117 GFLOP/s (0.686 effective beats/cycle,
  7.39 GB/s effective weight read; `calls/bench-calls-share-0.12.csv`). On the M4
  bitstream the same FFN-shaped K=4 call runs at 0.907 beats/cycle (9.67 GB/s,
  `m4-mig-efficiency.md` H4) = 145.6 GFLOP/s at K=4 — the old gap was the 250 MHz
  SmartConnect clock, not the dot path. The system-level share-0.12 rate (13% of the
  CPU's per-row rate) sits below the pure-engine number because of per-tile DMA and job
  overhead; the cycle model must account for that difference.
- Current engine, K=1..4: stream-bound (0.907-0.925 beats/cycle); the 256 MAC/cycle dot
  path exactly covers 64 weights x 4 columns per beat. K > 4 is impossible on it — the
  reason M2 exists.
- CPU kernel: 0.92 TFLOP/s flat for K >= 8.
- M4 stream: 9.86 GB/s = 92.5% of the 10.66 GB/s DDR4 peak; the 7.5% residual is the
  measured physical DRAM floor (5.43% refresh, 0.28% DQS tracking, ~1.8% other).

## 4. First check of the M2 target against these numbers

At K=64, IQ4_XS carries 241 FLOP/byte, so the 9.86 GB/s stream feeds 2.38 TFLOP/s —
comfortably above a 1,024-DSP packed array's 1.36 TFLOP/s peak (1,024 x 2 x 2 x 333 MHz).
Compute-bound, as the plan assumes. Residency: 2.13 GB weight region / 8.7 GB Qwen3.8
FFN IQ4_XS = share 0.25. Wall model on today's engine: CPU keeps 75% of rows
(0.75 x 44.0 = 33.0 ms/token of FFN) while the card does its 25% in ~6.3 ms/token
(compute) with activations (94 MB per 64-token chunk) and results (~164 MB/chunk) well
inside the overlap budget. FFN/token 38.9 -> ~33.0 ms, prefill 11.93 -> ~12.8 tok/s
(13.5-13.7 against the doc's 12.2 baseline). **Target reachable on paper; the cycle
model (step 2) and the OOC synthesis (step 3) decide for real.**
