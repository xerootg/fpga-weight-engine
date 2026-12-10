# Weight formats: IQ4_XS and candidates

What each format costs to decode in hardware and whether it can be bit-exact against a CPU reference. Source tags as
in [README.md](README.md); `[code: …]` cites source code we read (version in [references.md](references.md)).

**Status:** IQ4_XS and IQ*_KT layouts are recorded below. The trellis costing (CPTC first, then QTIP, XOR-Trellis and
IQ*_KT) is in progress.

## IQ4_XS (the M1 format)

| Item | Value | Source |
|---|---|---|
| Block | 256 weights: fp16 `d`, 16-bit `scales_h`, 4 B `scales_l`, 128 B of 4-bit indices = 136 B | [code: ggml `block_iq4_xs`] |
| Bits per weight | 4.25 | 136 × 8 / 256 |
| Decode | index → one of 16 int8 values (`kvalues_iq4nl`); 6-bit sub-block scale per 32 weights | [code: ggml] |
| Engine hot path | 64 weights per 32-byte beat; `dot64` does 64 int8 × int8 products in fabric, 0 DSPs | [measured: `util_hier.rpt`, 2026-12-09] |
| Bit-exact reference | ggml AVX2 `vec_dot_iq4_xs_q8_K`; M1 matches it on 24/24 Verilator runs and 103M random fp32_fma vectors | [measured: M1 verification, HANDOFF-2026-12-09] |

### Dead end: compressing IQ4_XS further

[measured: `docs/lab/tools/weight-corr/weight_corr.py` on `Qwen3.8-27B-UD-IQ4_XS.gguf`, 2026-12-10]

- Codes are close to uncorrelated: about 0 between neighbours along rows and down columns.
- Raw code entropy is 3.91 bits of the 4 stored. Delta coding raises it to 4.50 bits, and conditioning on the
  previous code gives back the raw entropy.
- Conclusion: simple delta or context coding of the indices gains nothing. Dropped.

## ik_llama.cpp IQ*_KT (trellis, CPU path exists)

Layouts, with QK_K = 256 and one fp32 row scale before the blocks [code: ik_llama `ggml-common.h`]:

| Type | Fields per 256 weights | Bytes | Bits per weight |
|---|---|---|---|
| IQ1_KT | `sh[8]`, `ql[32]`, `qh[16]` | 56 | 1.75 |
| IQ2_KT | `scales[4]`, `ql[64]` | 68 | 2.125 |
| IQ3_KT | `scales[4]`, `ql[64]`, `qh[32]` (sign bits) | 100 | 3.125 |
| IQ4_KT | `qs[32]` as uint32 (shifts, scales and indices packed) | 128 | 4.0 |

Integer decode, per group of 8 weights [code: ik_llama `convert.cu`, `trellis_next_int`, `dequantize_block_iq2_kt`,
`dequantize_block_iq3_kt`]:

- Seed: `idx = ql16[group] + 4096` for IQ2_KT and IQ3_KT. IQ1_KT builds a 13-bit index from `ql`, `qh` and `sh`.
- Each weight: `val = 0xCBAC1FED * val` (mod 2^32), then output `dp4a(val & 0x3f3f3f3f, 0x01010101, -126)`. That is
  the sum of four 6-bit fields minus 126, an integer in −126..126.
- IQ3_KT takes the absolute value and applies a sign bit from `qh`. The value is multiplied by a 4-bit block scale
  (per 32 weights; IQ1_KT looks it up through `iq4k_values`) and the row scale.

Hardware view (our analysis):

- Weight *j* of a group equals `seed * 0xCBAC1FED^j mod 2^32`: one multiply by a per-position constant, so all 8
  weights of a group decode in parallel with no serial chain.
- Only the low 32 bits of the product are needed.
- [assumption: about 2 DSP48E2 per weight (a 17 × 26 partial product plus a 15 × 26 one, low bits only), plus
  roughly 50 LUTs of adders. A constant-coefficient shift-add in LUTs, with no DSP, is the alternative. Not
  synthesised yet.]
- The output is a small integer, like IQ4_XS's codebook value, so the existing int8 × q8 dot path and scale handling
  carry over.
