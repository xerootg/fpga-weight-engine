# M2 study 2: the exact tail op list, and which ops actually round

Date: 2026-12-20. Source: `fwe-engine` `crates/core/src/quant.rs::vec_dot_iq4_xs_q8_k` (the bit-exact
reference; `backend-cpu`'s AVX2 kernels match it bit for bit, and the FPGA matches this order). Per row and
column, over `nb` super-blocks (20 for in_dim 5,120):

## Exact integer ops — no fp32 unit needed (already DSP/LUT integer math)

- `p1 += w * a` over each quad of 4: int8 x int8 products and their 4-term sums, |p| <= 64,516.
- `sumi1[lane] = sumi1[lane].wrapping_add(p1.wrapping_mul(ls1))` (and sumi2): 8 sub-block terms per lane,
  |L| <= 16,516,096 < 2^24.
- `total = sumi1 + sumi2`; `total as f32` — **exact** conversion (|total| < 2^24 fits the fp32 mantissa).

## Rounding fp32 ops — the tail

| op | count per (row, col) | form | exploitable structure |
|---|---|---|---|
| `d4d8 = w_blk.d() * a_blk.d` | 20 (1 per sb) | fp32 multiply, one rounding | `w_blk.d()` is an exact fp16→fp32 conversion: an **11-bit mantissa** operand. A multiply-only unit (no addend, 11x24 mantissa product) is far smaller than a general FMA |
| `accum[lane] = d4d8.mul_add(total as f32, accum[lane])` | 8 per sb = 160 | fused multiply-add, single rounding | the multiplier operand is the **exact int25 `total`** — M1's `fp32_fma` already feeds it straight into the mantissa multiplier (no conversion stage). The remaining generality is only the subnormal/NaN/Inf paths |
| `hsum_float_8` tree | 7 | fp32 adds, rounded one level at a time | **adds only** — the FMA's 24x24 multiplier is dead hardware in these 7 ops; a dedicated fp32 add unit is smaller and DSP-free |

**Total: 187 rounding ops per (row, column)** — 20 multiplies + 160 FMAs + 7 adds — confirming the step-3
count from the source, not memory. One fp32 op per 27.4 MACs; at the full-rate array (2,048 MAC/cycle) the
tail must sustain ~75 ops/cycle, of which ~8/cycle are the multiplies and ~4/cycle (4 shared row_reduce16
instances) the adds.

## Restricted-unit proof strategy (study 3)

The engine already has the hook: `err_special` flags NaN/Inf and the host recomputes those rows on the CPU.
Extend the same mechanism to subnormals, and a restricted unit stays bit-exact by construction:

- **Flag condition (conservative):** any input exponent == 0 (subnormal/zero — zero is exact and can stay
  unflagged for add, but flag for multiply to keep the argument simple) or exponent == 255 (Inf/NaN) on
  input; or the unit's own exponent calculation producing e < 1 (subnormal result) or e > 254 (overflow)
  before packing. The unit then raises `special`; the host recomputes the row.
- **Why this is bit-exact:** for every unflagged row all operands are finite normals and the result is a
  normal — there the restricted unit performs exactly the same RN operations as the general one, so the bits
  agree. Flagged rows never reach the output stream. The flag logic itself (exponent comparisons) is exact.
- **Real-data expectation:** scales are O(0.001..100) and |L| < 2^24, so real activations should never flag;
  this is checked empirically over the packed model bundle before the design is trusted (study 3/4).

## What the restricted units should cost (to measure in study 3)

- `fp32_fma_fast` (finite-normal only, flag on the rest): drop NaN/Inf payload propagation, drop subnormal
  input alignment and subnormal output normalization — estimated 650-700 LUT + 2 DSP vs the measured
  914 + 2.
- `fp32_mul_fast` for `d4d8` (11-bit x 24-bit mantissa, multiply only): estimated ~450-550 LUT + 1-2 DSP.
- `fp32_add_fast` for the hsum tree (no multiplier at all): estimated ~500-550 LUT + 0 DSP, replacing
  fp32_fma-in-add-mode inside the 4 row_reduce16 instances (~1,100 LUT and 6 DSP saved per instance).
