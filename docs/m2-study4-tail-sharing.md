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

Measured (OOC, this study): at today's pipeline depths the units reach **482 MHz (fma_fast),
538 MHz (add_fast), 529 MHz (mul_fast)** - all clear 333 MHz with 0.9-1.1 ns of slack, none
reaches 666 MHz yet. The shortfall at 1.5 ns is -0.574 ns on the FMA (-28%): the depth that
closes 333 MHz in 13 stages needs roughly 17-18 stages for 666 MHz, which costs pipeline
registers and a few percent of LUT, not LUT copies (the 1.5 ns runs measured +119 LUT on the
unchanged netlists). mul_fast and add_fast are within 20-27% of 666 MHz at their current depths.

## Recommendation

**Take the 666 MHz tail domain (option C), pending one confirming OOC.** It is the only full-rate
configuration that fits the die: the tail pool drops from 102.9k LUT (restricted split at 333,
still over budget) to ~58.4k OOC (~36k at the M1 in-design packing factor), tail DSP from 136 to
68, and the whole-core estimate lands at ~86% CLB sites vs today's 75% - inside the envelope the
row_reduce16 step already demonstrated. The preconditions for the build, in order:

1. Re-pipeline fp32_fma_fast (and trim mul_fast/add_fast) to the 1.5 ns constraint; first OOC of
   the re-pipelined units is the go/no-go measurement for this option.
2. The accumulator file lives in the tail domain; 32 lane accumulators cross back per row
   (one 32-word CDC burst per 160-cycle row).
3. The multiplies and adds share the domain - no extra CDC on their operand paths.

If the re-pipelined FMA misses 666 MHz, the fallback is the same split pool at 333 MHz with a
reduced array (owner-rejected) or the two-pass 32-column sub-tile scheme from the cycle model's
activation-port note - both are strictly worse; report before building.

## Recommendation

[[FILLED AFTER OOC]]
