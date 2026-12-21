# M2 fit study: final report - keeping the full-rate array and fitting the bit-exact tail

Date: 2026-12-21. Owner direction: "See what we can do to retain full size and fit without
compromising" - keep the full-rate array (~1,024 packed DSPs, ~1 TFLOP/s) and bit-exactness, find
the area. Studies 1-5 are m2-study1..5 and m2-study3/4 in this directory; this note is the table.

## The configuration that fits

**The full-rate 2,048 MAC/cycle array + a restricted split-pool fp32 tail in a 666 MHz tail
domain** (option C):

- 64 `fp32_fma_fast` at 333 -> 32 at 666 MHz (2 slots per column-cycle), ~52.8k LUT OOC
- 8 `fp32_mul_fast` -> 4 at 666 MHz, 0.6k LUT + 4 DSP
- 4 `row_reduce16` (with `fp32_add_fast` inside) -> 2 at 666 MHz, 5.0k LUT
- tail totals: **~58.4k LUT OOC (~36k at M1's in-design packing factor), 68 DSP**
- whole core: ~30-39k non-tail + tail -> **~121.5k LUT total, ~86% CLB sites** (today's M4 build:
  106,061 LUT, 75% sites), DSP 1,210/1,824 (66%)
- bit-exactness: unchanged order (study 2), units verified (study 3), real-data flag rate 0
  (study 3's scan), decode served by the same core at full stream rate (study 5)

## The options table

| option | tail pool | tail LUT (OOC) | tail DSP | whole-core LUT | CLB sites | full rate fits? |
|---|---|---|---|---|---|---|
| A. baseline (study-1 blocker): 75 fp32_fma @333 | 64 fma + 8 mul + 4 rr16, all fp32_fma | 126.1k | 150 | ~205k | 97-108% | **no** |
| B. restricted split @333 | 64 fma_fast + 8 mul_fast + 4 row_reduce16(add_fast) | 102.9k | 136 | ~183k | ~108% | **no** |
| **C. restricted split, tail @666 MHz** | 32 fma_fast + 4 mul_fast + 2 row_reduce16, re-pipelined | **58.4k** | **68** | **~121.5k** | **~86%** | **yes** |
| D. reduced array (16-unit tail) | owner-rejected | ~33k | ~40 | - | ~90% | yes, but 0.3 TFLOP/s |

Basis notes: LUT columns are out-of-context standalone costs (synthesis, xcku5p-ffvb676-2-i);
the one in-design datapoint (fp32_fma 914 LUT inside the M4 build vs 1486 OOC) says in-design
packing runs ~0.61x of OOC, which moves option C to ~36k tail LUT - the margin between borderline
and comfortable. CLB sites estimated as total LUT / 141.4k (study 1's 75% sites at 106,061 LUT).

## What the study measured (sources)

1. Study 1: M4 hierarchical breakdown - 50.36k LUT replaceable, unit costs, tail is the blocker.
2. Study 2: the exact tail op list from the kernel source - 187 rounding ops per (row, column)
   = 160 lane FMAs + 20 d-multiplies + 7 adds; everything else is exact integer math that stays
   in DSPs/LUTs.
3. Study 3: three restricted units (fma_fast kept, add_fast rewritten, mul_fast new) bit-exact
   against glibc over 900k streamed ops - **0 mismatches, confirmed by Verilator AND Vivado xsim**
   - plus OOC area/speed at both clocks, plus the real-data scale scan of
   `Qwen3.8-27B-UD-IQ4_XS.gguf`: **weight-side flag rate 0.0** (zero Inf/NaN; 99.99% of scales are
   f16-subnormal *encodings* that decode to normal fp32 operands; 40 zero scales are exact).
4. Study 4: the op cadence (per column, 1 FMA update per cycle is dense and unshareable at one
   clock; multiplies share 8:64; adds share 16:64) - the remaining lever is the tail clock, and
   the OOC says the units are at 482/538/529 MHz today, needing re-pipelining for 666.
5. Study 5: the K=64 core serves decode too (stream-bound at every K 2..7, 91.9-cycle row time,
   same stream rate as the M4 engine) - **no prefill-only bitstream exists or is needed**;
   reprogramming costs ~15-20 s measured.

## The one open measurement (go/no-go for option C)

Re-pipeline `fp32_fma_fast` to the 1.5 ns constraint and run the same OOC. Today's 13-stage depth
tops at 482 MHz; the -28% needs ~17-18 stages. The cost is registers and a few percent of LUT
(the 1.5 ns runs of unchanged netlists already measured +119 LUT each). If it misses, report
before building - the fallbacks (333 MHz split pool, reduced array, two-pass 32-column sub-tiles)
are all strictly worse and none fit with the full-rate array.

## What was deliberately not done

- No CPU arithmetic-order change and no token-id change: nothing in the study needed or asked for
  one (the tail replays vec_dot order per column; study 5's decode path uses the same order).
- No build: this is a study; the RTL build starts on the owner's go.

Study notes: m2-study1-area-breakdown.md, m2-study2-tail-ops.md, m2-study3-restricted-units.md,
m2-study4-tail-sharing.md, m2-study5-prefill-bitstream.md.
