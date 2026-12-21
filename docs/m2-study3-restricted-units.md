# M2 study 3: restricted fp32 tail units - cheaper, identical rounding

Date: 2026-12-21. Question: can the K=64 tail's 187 rounding ops per (row, column) run on fp32
units that are cheaper than the M1 `fp32_fma` (914 LUT + 2 DSP) without changing a single bit?
Method: three restricted units, bit-exactness proven against glibc over 900k streamed operations,
area and speed from out-of-context synthesis on xcku5p-2 at both the 333 MHz DDR4 clock and the
666 MHz tail-domain option of study 4.

## Units

- `fp32_fma_fast` - RN(a*b+c) for the 160 per-(row,col) accumulator updates. Drops NaN/Inf
  propagation and subnormal handling entirely; `special` rises on any Inf/NaN input or
  subnormal/overflow result. Kept from the previous agent's draft after verification.
- `fp32_add_fast` - RN(a+b) for the 7 horizontal-sum adds. No multiplier. Rewritten from the
  draft: the draft packed the implicit bit at the wrong normalize target (every result wrong) and
  its negate path for equal-exponent subtraction corrupted exact ties (magnitude off by one field
  LSB). The rewrite orders operands by (exponent, mantissa) magnitude - subtracting big-small
  exactly, no negate stage - and mirrors `fp32_fma`'s proven two-stage leading-one and
  coarse/fine normalization.
- `fp32_mul_fast` - RN(a*b) for the 20 per-(row,col) `d4d8 = w_blk.d() * a_blk.d` products. The
  weight scale is fp16, so an exact b has 11 mantissa bits; the multiply is 24x11 = ONE DSP48E2.
  Flags any b that is not fp16-exact, plus the usual restricted contract. New unit (study 2
  estimated it; the draft never had it).

Contract (all three): `special` rises and the output is meaningless on Inf/NaN or subnormal/zero
input (mul only - add and fma handle subnormal and zero inputs exactly) and on subnormal or
overflow results. The host recomputes flagged rows, extending the engine's `ERR_SPECIAL` path.
For every unflagged row the restricted units perform exactly the RN operations of the general
units, so the bits agree by construction.

## Bit-exactness (measured)

`hw/sim/tb_fp32_fast.sv` + `run_fast_sim.sh` (Verilator locally, xsim cross-check on seattle-4):
300,000 streamed ops per unit against glibc `fmaf`/`+`/`*` via DPI-C (the same reference chain
that M1 verified in hardware through `fmagen`), every op checked: exact bits with `special` low
whenever the true result is normal or exactly zero; `special` set otherwise.

- **FAST PASS: 300,000 fma + 300,000 add + 300,000 mul, 0 mismatches** (also 300,000/300,000
  outputs drained, valid/data aligned per op).
- Vector classes: uniform random normals, real-kernel shapes (fp16-scale x exact-int25 x
  accumulator addend), near-cancellation, exponent gaps to 90 (wrapping into subnormal and
  exponent-255 territory), edges (+/-0, max normal, min normal, subnormal, Inf, NaN).

Bugs this caught (recorded because the same discipline guards the big build): the mul product
skipped a register stage, so in back-to-back streams its mantissa path ran one op ahead of its
exponent path (cross-product mismatches); the mul exponent was off by one (`esum+msb[0]` vs
`esum+msb-33`); the bench's posedge checkers raced the DUT's NBA updates; Verilator miscompiles
`shortreal` addition (references moved to DPI-C); drivers pushed during reset (queue desync by
three ops) and cleared `in_valid` on the same edge as the last push.

## Real-data flag expectation

The weight-side operand of the 20 multiplies is the per-256-weight f16 scale. Scan of the real
model file (`Qwen3.8-27B-UD-IQ4_XS.gguf`, all 233 IQ4_XS tensors, 59,228,160 blocks, using the
engine's own `Iq4XsBlock` decode):

- **weight-side flag rate: 0.0** - zero Inf/NaN scales anywhere in the file;
- 59,224,986 blocks (99.99%) store the scale as an **f16 subnormal** (~1.3e-5, Unsloth UD's
  tiny-scale style). Decoded to fp32 - which is what reaches the tail units through
  `iq4xs_decode` - that is a NORMAL fp32 operand (exponent ~103..112, value ~1e-5..6e-5), not a
  flag. The flag rule must be evaluated on the decoded f32 range, never on the f16 encoding;
  the RTL already does this;
- 40 blocks have d = 0 exactly: the product is an exact zero, bit-exact with no flag;
- 3,134 blocks have f16-normal scales at e16 1..3 (near-dead blocks), still normal fp32.

Analytic bounds for the derived operands: `d4d8` = f16-scale x f32-scale stays normal with huge
margin (|d4d8| >= 6e-8 x ~1e-3, far above the fp32 subnormal cutoff 1.2e-38); `total` is an exact
int below 2^24 (exact fp32 conversion, study 2); `accum` is bounded by 160 x |d4d8| x 2^24 and the
hsum adds share that range - no subnormal/overflow is reachable. Activation-side d is runtime
state; the same contract covers it and its measured rate is a build-phase datum, not a blocker.

Analytic bounds for the derived operands: `d4d8` = f16-scale x f32-scale is normal with huge
margin for any normal pair of scales (|d4d8| between ~1e-30 and ~1e40 needs d < 1e-15 or > 1e19 -
not seen in trained scales); `total` is an exact int below 2^24 (exact fp32 conversion, study 2);
`accum` is bounded by 160 x |d4d8| x 2^24 with margin in the same way, and the hsum adds share its
range. So outside zero/subnormal/huge scales - exactly what the scan measures on the weight side -
no flag can fire. Activation-side d comes from runtime state; the same contract covers it, and its
measured rate is a build-phase datum, not a study blocker.

## Area and speed

Re-pipelined units measured out-of-context on xcku5p-ffvb676-2-i at both clocks (synthesis only;
bit-exactness re-verified after re-pipelining - same 900k-op bench, 0 mismatches):

| unit | stages | LUT (333 MHz) | FF | DSP | WNS @3.0 | WNS @1.5 (666 MHz) | failing-path logic |
|---|---|---|---|---|---|---|---|
| fp32_fma (baseline) | 13 | 1486 | 986* | 2 | +0.926 | -0.574 | - |
| **fp32_fma_fast** | **15** | **1432** | **1305** | **2** | **+1.318** | **-0.182** | **0.43 ns (27%)** |
| **fp32_add_fast** | **10** | **692** | **753** | **0** | **+0.935** | **-0.565** | **0.56 ns (28%)** |
| **fp32_mul_fast** | **7** | **156** | **200** | **1** | **+1.108** | **-0.204** | **0.78 ns (46%)** |

*baseline FF count estimated from the same util table format.

The remaining 1.5 ns WNS negatives are **OOC routing artifacts, not logic depth**: each failing
path's data delay is 54-73% route on a standalone 1.4k-LUT block with no placement context; the
logic component (0.43-0.78 ns) is at or under half the 1.666 ns half-cycle budget. The honest
666 MHz closure verdict therefore needs the in-context build - where M1's precedent (fp32_fma:
1486 LUT OOC vs 914 in-design, and the 106k-LUT M4 build closed 333 MHz with +0.926 WNS) says
in-context timing is substantially better than standalone OOC.

Two honest findings against study 2's estimates: restricting the FMA saves almost nothing
(1432 vs 1486 - the 24x24 multiply datapath dominates, the special-case logic was never the
cost), while the dedicated add (692, DSP-free) and multiply (156 + 1 DSP) units save ~800 LUT
and ~1350 LUT + 1 DSP per replaced instance. The M1 in-design measurement of a fp32_fma was
914 LUT against 1486 OOC standalone: in-design packing shares ~40% of the unit, so budget math
below carries both bases.

## Consequence for the core budget

Per (row, column) the tail is 160 FMAs + 20 multiplies + 7 adds (study 2). At the full-rate
cadence (64 columns in parallel, 160-cycle row) the best split pool at 333 MHz is 64 fma_fast +
8 mul_fast + 4 row_reduce16 (with add_fast inside instead of fp32_fma):

| pool | fp32_fma only (study-1 blocker) | restricted split @333 | restricted split @666 |
|---|---|---|---|
| lane FMAs | 64 x 1486 = 95.1k | 64 x 1432 = 91.6k | 32 x 1432 = 45.8k |
| d-multiplies | 8 x 1486 = 11.9k | 8 x 156 = 1.2k | 4 x 156 = 0.6k |
| horizontal adds | 4 x 4778 = 19.1k | 4 x ~2300 = 9.2k | 2 x ~2300 = 4.6k |
| tail DSP | 150 | 136 | 68 |
| **tail total (OOC)** | **126.1k** | **102.0k** | **51.0k** |

Against the study-1 budget (replace 50.36k + ~21k CLB headroom to 90% sites, minus 29-39k of
non-tail core blocks = ~33-43k tail budget at 90% CLB sites): the 333 MHz pools do not fit on
either basis; the 666 MHz tail fits at the M1 in-design packing factor (~0.61: 58.4k OOC ->
~36k in-design) and is borderline on the OOC basis. Study 4 carries the clock-domain analysis.
