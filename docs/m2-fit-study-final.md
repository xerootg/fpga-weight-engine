# M2 fit study: final report - keeping the full-rate array and fitting the bit-exact tail

Date: 2026-12-21. Owner direction: "See what we can do to retain full size and fit without
compromising" - keep the full-rate array (~1,024 packed DSPs, ~1 TFLOP/s) and bit-exactness, find
the area. Studies 1-5 are m2-study1..5 and m2-study3/4 in this directory; this note is the table.

## The configuration that fits

**It does not fit.** Independent review (2026-12-21) rejected this study's 0.61 OOC-to-in-design
packing factor: the 914-LUT fp32_fma instance behind it is `g_col[*].u_scale` in
hw/rtl/fwe_dot_top.sv:257, whose addend is the constant 32'h80000000 - constant propagation
shrunk that one instance. The general fp32_fma instances in the same M4 util_hier.rpt measure
1417 / 1540 / 1543 / 1555 / 1556 LUT, about 0.96x of the 1486 OOC figure. There is no packing
factor; OOC LUT is roughly in-design LUT.

**Measured basis** (no factor anywhere; every line either measured or marked estimate):

- M4 build today (measured, routed): **106,061 LUT** on 20,743 of 27,120 CLB sites = 75%
  (5.11 LUT per site).
- remove the K-column engine (study 1, in-design measured): **-50,360**
- = shell + engine infrastructure: **55,701**
- add option C tail, OOC basis (study 3): **+51.0k** (32 fma_fast + 4 mul_fast + 2 row_reduce16 +
  CDC; the in-context build below measures the real number)
- add non-tail core (1,024 packed DSPs + URAM act store + packer + control; study-1 estimate
  30-39k - **measured for the first time in this step**, see the go/no-go section)
- = option C whole core: **~137-146k LUT** -> at 5.11 LUT/site = **26.8-28.6k sites of 27,120 =
  99-105%**. **The full-rate option C does not fit.** Closing the gap needs the levers in the
  section below; the earlier 86% and 77% CLB figures in this note were artifacts of applying the
  false 0.61 factor to the tail (86%) and to the whole core (77%); both are withdrawn.

What changed with this correction: the recommended option C moves from "fits at 86% CLB" to
"does not fit at full pool"; option B moves from ~108% to ~129%; and the go/no-go in-context
build becomes the decisive measurement for whether the tail's OOC numbers hold in context.

## The options table

| option | tail pool | tail LUT (OOC) | tail DSP | whole-core LUT | CLB sites | full rate fits? |
|---|---|---|---|---|---|---|
| A. baseline (study-1 blocker): 75 fp32_fma @333 | 64 fma + 8 mul + 4 rr16, all fp32_fma | 126.1k | 150 | ~205k | 97-108% | **no** |
| B. restricted split @333 | 64 fma_fast + 8 mul_fast + 4 row_reduce16(add_fast) | 102.0k | 136 | ~188-197k (measured basis) | 130-137% | **no** |
| **C. restricted split, tail @666 MHz** | 32 fma_fast + 4 mul_fast + 2 row_reduce16, re-pipelined, + CDC | **51.1k** | **68** | **~137-146k (measured basis)** | **99-105%** | **no - see the levers below** |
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

## The go/no-go measurement (done, routed in design 2026-12-22)

**The option C tail does not close in context.** The in-context build (option C tail skeleton +
K=64 DSP array skeleton on the M4 shell, branch `m2/packed-dsp-core`, Vivado 2026.1,
xcku5p-ffvb676-2-i, route_design complete) measured:

| domain | constraint | WNS | failing endpoints | implied max clock |
|---|---|---|---|---|
| tail `clk0_unbuf` | 666.667 MHz (1.5 ns) | **-0.928** | 67,599 / 296,736 | ~410 MHz |
| DDR4 UI `mmcm_clkout0` | 333.333 MHz | **-0.370** | 2,595 / 173,550 | ~296 MHz |
| `s_axi_aclk` | 250 MHz | +0.166 | 0 | met |

Utilization (routed): **169,074 LUT (77.93% of 216,960), 27,047 of 27,120 CLB sites (99.73%),
1,222 DSP of 1,824 (67.0%), 138/480 BRAM tiles, 153,924 FF**. In-context tail skeleton
(fwe_tail_0, 32 fma_fast + 4 mul_fast + 2 row_reduce16 + CDC): **53,759 LUT + 80 DSP** (the OOC
estimate was 51.1k - close). K=64 array skeleton (fwe_k64_0): 9,107 LUT + 4,224 LUTRAM +
1,024 DSP. The two earlier "timing misses are OOC noise" claims are withdrawn: the misses were
real and in-context they are worse.

Measurement notes (all measured, no factors):
- The skeletons are structure-only and carry `DONT_TOUCH`; without it synthesis pruned them to
  nothing (the first in-context build routed a bare shell at 106,061 LUT and met timing
  vacuously). No fake XOR observable logic was added.
- The k64 act store inferred as LUTRAM (4,224 slices), not BRAM/URAM; the real design's store is
  URAM, so k64's 9.1k LUT excludes any real store cost.
- The build that produced these numbers: `hw/shell/gonogo_build.tcl` + `build_fwe.tcl validate`
  on seattle-4 (`~/fwe-run/gonogo-m2-build`), reports archived in `docs/m2-gonogo-reports/`
  (timing_summary + utilization + util_hier, gz).

## Verdict

Full-rate option C (tail at 666.5 MHz, 2,048 MAC/cycle array at 333) is **not viable on this
part**: at 99.73% CLB occupancy the tail misses 666 by 0.93 ns (needs ~410 MHz) and the array's
own 333 MHz domain misses by 0.37 ns. The months-long full build would close only at roughly
**array ~296 MHz / tail ~410 MHz** - about half the design's rate target - and leaves zero
routing slack for the real control, which is larger than both skeletons. A viable path needs the
levers the options table already lists (smaller tail pool, lower tail rate, or a bigger part);
that is a new study, not this one. Per the go/no-go rule (miss > 0.1 ns after reasonable
effort): **STOP and report; no further redesign on this configuration.**

## What was deliberately not done

- No CPU arithmetic-order change and no token-id change: nothing in the study needed or asked for
  one (the tail replays vec_dot order per column; study 5's decode path uses the same order).
- No build: this is a study; the RTL build starts on the owner's go.

Study notes: m2-study1-area-breakdown.md, m2-study2-tail-ops.md, m2-study3-restricted-units.md,
m2-study4-tail-sharing.md, m2-study5-prefill-bitstream.md.
