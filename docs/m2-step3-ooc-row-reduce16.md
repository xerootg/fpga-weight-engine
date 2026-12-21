# M2 step 3: one shared `row_reduce` behind a 16-way arbiter, out of context at 333 MHz

Date: 2026-12-20. RTL: `hw/rtl/row_reduce16.sv`; smoke bench: `hw/sim/tb_row_reduce16.sv`; run on seattle-4
under `fwe-box` (script `~/fwe-run/m2_step3.sh`, sources in `~/fwe-run/m2-step3/`). Plan: section 5,
"Milestone 2" of `docs/fpga-find-the-win-2026-12-18.md`; de-risk item 2.

## 1. What was built

`row_reduce16` = one M1 `row_reduce` instance (three `fp32_fma` levels) fed by a FIFO arbiter that drains the
oldest of up to 16 pending columns as four back-to-back pairs (one column per 5 cycles; `row_reduce`'s issue
counter needs a burst's pair 3 at least 4 cycles after the previous one — 5 holds with one cycle of margin).
Results leave in service order, tagged, with the data and tag registered together one cycle after the shared
instance's valid so a consumer samples both at the valid edge. Flow control is by contract, not backpressure:
the upstream FMA pool delivers at most 16 columns per ~187-cycle row window and the arbiter drains one column
per 5 cycles, so the 16 pending entries never overflow; a sticky `col_ovr` flag catches contract violations in
the style of the engine's `ERR_SPECIAL`.

Two bugs found and fixed on the way, both worth recording:

1. **Handshake race (first bench).** The first cut had a `col_ready` backpressure port; the bench presented a
   column and read `col_ready` after the clock edge, so the DUT accepted the same column on every cycle the
   TB kept it presented while the bench thought it was still waiting — columns were multi-accepted and the
   tag FIFO desynchronised (48 results, all values shifted, tags one behind). Fixed by removing backpressure
   entirely: delivery-by-contract plus the overflow flag, which is also how the real FMA pool will deliver.
2. **Same-edge tag read (second bench).** Values then all matched but every tag lagged one slot. The DUT was
   right and the bench was wrong: `res_tag` was an NBA register updated on the same edge the bench sampled
   it, so the read always saw the previous value. Fixed on the DUT side anyway — the result and its tag are
   now registered together one cycle after the shared instance's valid, which is the better output contract
   for the real result packer.

## 2. Measured results

Smoke bench: 48 columns of exact dyadic lane values (powers of two, e = k % 7), three delivery patterns
(wide gaps, two 8-column bursts, mixed gaps with the FIFO wrapping past 16 slots) — **48 results, 0
mismatches, tags in order, `col_ovr` never raised** (`RR16 PASS`).

Out-of-context synthesis, `xcku5p-ffvb676-2-i`, 3.000 ns clock, no retiming (`hw/syn/ooc_synth.tcl`):

| metric | value |
|---|---|
| **WNS (setup)** | **+0.927 ns** — met, with the same slack class as M1's `row_reduce` alone (+0.93) |
| WHS (hold) | −0.135 ns, 279 endpoints — expected in post-synthesis OOC (no clock-skew routing yet); resolved in implementation |
| CLB LUTs | 4,778 (2.20% of 216,960) — 3,964 logic + 814 memory (172 dist RAM, 642 shift reg) |
| CLB registers | 3,313 |
| DSP | 6 (2 per `fp32_fma` — the 24×24 mantissa multiply split) |
| URAM / BRAM | 0 / 0 |

**Per-unit cost confirmed: one `fp32_fma` ≈ 830 LUT + 2 DSP** (3 units + the 16-way arbiter, tag FIFO and
drain FSM = 4,778 LUT / 6 DSP total). This is the number the tail sizing needed.

## 3. What it means for the M2 core: the tail, not the DSP array, sizes the fabric

The AVX2 bit-exact tail costs, per (row, column): 20 `D` multiplies + 160 lane FMAs + 7 reduce adds = 187
fp32 ops, against 5,120 MACs — one fp32 op per 27.4 MACs. At the array's full rate (64 columns per
160-cycle row) that is ~75 fp32 ops/cycle ≈ **62k LUT + 150 DSP of tail alone** — the M4 build already sits
at 106,061 LUT with CLB sites ~75% full, so the die cannot hold a full-rate tail. The cycle model's
"1,024-DSP array at 1.36 TFLOP/s" assumed the tail was free; it is not.

The design point that fits: **n_tail = 16–24 shared FMA/D units** (plus 4 `row_reduce16` instances for the
reduces, 19.1k LUT / 24 DSP):

| n_tail | card rate | tail fabric | system wall | chat prefill |
|---|---|---|---|---|
| 16 | 0.29 TFLOP/s | ~32k LUT + 56 DSP | 33.9 ms/tok (CPU-bound) | 12.55 tok/s (+12.6%) |
| 24 | 0.44 TFLOP/s | ~39k LUT + 72 DSP | 33.9 ms/tok (CPU-bound) | 12.55 tok/s (+12.6%) |
| 55  | 1.0 TFLOP/s  | ~65k LUT + 134 DSP | 33.9 ms/tok (CPU-bound) | 12.55 tok/s (+12.6%) |

The system gain is identical from n_tail = 16 upward — the CPU's 75% slice sets the wall — so the honest
headline replaces "about 1 TFLOP/s, DSP-bound": **the card runs tail-limited at 0.29–0.44 TFLOP/s on its
slice, and the system gain is the same because the CPU slice sets the wall.** The 1 TFLOP/s figure of the
plan is not reachable on this die; the system target (bit-exact, +12–13% prefill) is. This goes to the owner
in the step report.

## 4. Next

Step 4a, the pipelining pass on the existing build (WNS +0.051, CLB sites ~75%) to recover timing slack and
whatever CLB sites it can; then step 4b, the K=64 core sized to n_tail = 16–24 with the measured tail costs.
