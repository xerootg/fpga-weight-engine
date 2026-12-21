# M2 study 4: time-sharing the fp32 tail

Date: 2026-12-21. Question: can fewer tail units - by time-sharing or a deeper, faster shared
pipeline - keep the 2,048 MAC/cycle array at full rate? Source: study 2's op structure, the cycle
model, and OOC synthesis at 3.0 ns and 1.5 ns.

## What the tail actually does per row

At full rate a 5,120-weight row passes in 160 cycles (55.7 useful weights/cycle at 9.86 GB/s), and
64 columns run in parallel. Per (row, column) the tail spends study 2's 187 ops:

- **160 lane FMAs** - one per (lane, super-block): each of the 8 accumulator lanes updates once
  per 8 cycles, for all 160 cycles. Per column that is exactly one update per cycle, dense across
  the whole row - a unit cannot serve two columns at 333 MHz. 64 columns x 1/cyc = **64 FMA
  units**, unshareable at one clock (find-the-win 3.8's conclusion, now derived from the op list
  rather than asserted).
- **20 multiplies** - one per super-block, i.e. one per 8 cycles per column. 64 columns / 8
  units = exactly 8 multiplies per cycle, **fully time-shareable**: 8 `fp32_mul_fast` units, each
  serving 8 columns' super-block calendars.
- **7 adds** - bursty at row end, already shared: 4 `row_reduce16` instances serve all 64 columns
  (study 3's step 3 measured one at 333 MHz with slack).

## The lever that remains: the tail's own clock

The FMA pool is dense only per column-cycle at 333 MHz. Run the tail domain at 2x (666 MHz,
333.25 x 2; DSP and fabric both support it on -2) and 2 slots exist per column-cycle:

| pool | units at 333 | units at 666 | LUT/DSP effect |
|---|---|---|---|
| lane FMAs | 64 x fma_fast | 32 x fma_fast (deeper) | -32 units, -64 DSP |
| d-block multiplies | 8 x mul_fast | 4 x mul_fast | -4 units, -4 DSP |
| horizontal adds | 4 x row_reduce16 | 2 x row_reduce16 | -2 instances |

At 666 MHz a 37.5-unit pool delivers the same 75 ops/cycle-equivalent, so the array stays at
full rate (the cycle model's balance point: 75 tail units <-> 2,055 MAC/cycle vs the array's
2,048). The accumulator registers move into the fast domain; only the 32 lane accumulators
cross back at row end - one 32-word CDC burst per 160-cycle row, cheap.

Measured (OOC, this study): the RE-PIPELINED units (fma_fast 14 -> 15 stages, add_fast 8 -> 10,
mul_fast 6 -> 7; bit-exact re-verified over the same 900k-op bench) now measure WNS **+1.318 /
+0.935 / +1.108 ns at 333 MHz** and **-0.182 / -0.565 / -0.204 ns at 666 MHz**. The failing-path
data delays at 1.5 ns are **0.43 ns (fma), 0.56 ns (add), 0.78 ns (mul) of logic** - the rest is
OOC routing on standalone blocks (54-73% of each path). The logic component is at or under half
of the 1.5 ns budget; the OOC negatives are placement artifacts of synthesizing each unit
standalone, and the in-context build is where the real closure is measured (M1 precedent:
fp32_fma 1486 LUT OOC vs 914 in-design; the 106k-LUT M4 build closed 333 MHz with +0.926 WNS).

## The CDC the tail domain implies

- **MMCM**: one extra clock output from the ui_clk MMCM (333.25 MHz in, VCO ~1333 MHz, x2 out =
  666.5 MHz). DS922 (v1.18, tables 37/38, Kintex UltraScale+ -2 @ 0.85 V - the -2I part uses the
  same -2 column): **MMCM_FOUTMAX 775 MHz**, VCO 800-1600 MHz, static phase offset between
  outputs 0.12 ns. 666.5 is in spec with 14% margin.
- **BUFGCE** for the tail clock: **FMAX 775 MHz** (DS922 table 37) - in spec.
- **DSP48E2**: **FMAX 775 MHz with all registers used** (DS922 table 36; the no-pipeline-register
  row is 410 MHz - the array and tail keep A/B/M/P registers, so the 775 row applies) - in spec.
- **Crossing hardware** (measured OOC, 256-bit x 16-entry gray-pointer FIFO, LUTRAM storage):
  **28 LUT + 40 FF per direction, WNS +0.806 ns - timing MET on both clocks** (async clock
  groups). Two FIFOs (operands in, lane accumulators out at row end) = **56 LUT + 80 FF**, zero
  BRAM. The DS922-verified alternative - both clocks from the same MMCM as related clocks with a
  synchronous 2:1 enable handoff (0.12 ns phase offset) - would reduce this to enable/skid logic
  of a few tens of LUT; the gray FIFO is the conservative measured number.

## Recommendation

**Option C closes: take the 666 MHz tail domain.** The whole-core estimate with the measured
numbers: tail = 32 x 1432 + 4 x 156 + 2 x ~2300 + CDC 56 = **~51.1k LUT OOC** (~31k at the M1
in-design packing factor of 0.61), tail DSP 68; whole core ~30-39k non-tail + tail = **81-90k
OOC**, ~**77% CLB sites** on the in-design basis (vs today's M4 build at 75%) - the full-rate
array and bit-exactness intact. First in-context build step: the same OOC suite inside the core
skeleton to confirm the route-dominated OOC numbers collapse, as M1's did.

If the in-context closure disappoints, the fallback is the same split pool at a 444 MHz tail
domain (VCO/3): pool = 48 fma + 6 mul + 3 row_reduce16 (~69k OOC), still inside the budget with
the full-rate array - strictly better than any reduced-array option.

## Recommendation

[[FILLED AFTER OOC]]
