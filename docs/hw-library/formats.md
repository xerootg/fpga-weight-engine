# Weight formats: IQ4_XS and trellis candidates

What each format costs to decode on the KU5P, and whether a CPU reference exists for bit-exact refgen. Source tags
as in [README.md](README.md): `[datasheet: …]` is vendor documents only; `[paper: …]` cites the arXiv papers listed in
[references.md](references.md) (CPTC = arXiv:2611.22019, QTIP = arXiv:2406.11235, XOR-Trellis = arXiv:2610.00432);
`[code: …]` cites ggml, ik_llama.cpp or the papers' reference code. Retagged 2026-12-30; the citations themselves are
unchanged and the numbers inside them were not re-checked.

**Research direction.** A related-work survey (owner, 2026-12-10) found no FPGA implementation of trellis-quantized
LLM weight decoding; all published results target GPUs or, for CPTC, a custom accelerator (Trainium 4). This is the
project's main research direction. **M1 is not changed by anything here; this file is notes and costing only.**

## IQ4_XS (the M1 format)

| Item | Value | Source |
|---|---|---|
| Block | 256 weights: fp16 `d`, 16-bit `scales_h`, 4 B `scales_l`, 128 B of 4-bit indices = 136 B | [code: ggml `block_iq4_xs`] |
| Bits per weight | 4.25 | 136 × 8 / 256 |
| Decode | index → one of 16 int8 values (`kvalues_iq4nl`); 6-bit sub-block scale per 32 weights | [code: ggml `kvalues_iq4nl`] |
| Engine hot path | 64 weights per 32-byte beat; `dot64` does 64 int8 × int8 products in fabric, 0 DSPs | [measured: `util_hier.rpt`, 2026-12-09] |
| Bit-exact reference | ggml AVX2 `vec_dot_iq4_xs_q8_K`; M1 matches it on 24/24 Verilator runs and 103M random fp32_fma vectors | [measured: M1 verification, HANDOFF-2026-12-09] |

### Dead end: compressing IQ4_XS further

[measured: `docs/lab/tools/weight-corr/weight_corr.py` on `Qwen3.8-27B-UD-IQ4_XS.gguf`, 2026-12-10]

- Codes are close to uncorrelated: about 0 between neighbours along rows and down columns.
- Raw code entropy is 3.91 bits of the 4 stored. Delta coding raises it to 4.50 bits, and conditioning on the
  previous code gives back the raw entropy.
- Simple delta or context coding of the indices therefore gains nothing. Dropped.

## Trellis decoders

### What makes them parallel on an FPGA

- **Bitshift trellises (CPTC, QTIP, XOR-Trellis):** a trellis with L-bit state, K bits per weight and V weights per
  step advances K·V bits per step. The state for step *m* is the L-bit (here 16-bit) window of the code bitstream at
  bit *m·K·V*, and each step emits V weights [paper: QTIP arXiv:2406.11235 §3.1; CPTC arXiv:2611.22019 §3.2].
  - **Scalar decoders (V = 1):** CPTC, QTIP 1MAD and 3INST, XOR-Trellis. One weight per step; windows every K bits.
  - **Vector decoder (V = 2):** QTIP HYB. Two weights per step; windows every 2K bits, so a beat holds half as many
    decoder steps as weights [paper: QTIP §3.1.2] [code: QTIP reference, `K * V` transitions].
  - Every step of a 256-bit beat can be decoded at once, each decoder taking a fixed slice of the beat plus L − K·V
    bits carried over from the previous beat. Tail-biting blocks also need the block's first L − K·V bits at the
    block's end.
- **IQ*_KT:** each group of weights has its own seed, and weight *j* of the group is `seed · A^j mod 2^32` with
  A = 0xCBAC1FED [code: ik_llama `convert.cu` `trellis_next_int`].
  - Group sizes in the current code: **IQ2_KT and IQ3_KT, 8 weights per seed** (one 16-bit `ql` seed plus 4096,
    loop `j < 8`). **IQ4_KT, 4 weights per seed**, two seeds per 8 weights (15-bit index plus an offset of 4096 or
    36,864, loop `j < 4`) [code: ik_llama `dequantize_group_iq2t`, `dequantize_block_iq3_kt`, `dequantize_block_iq4_kt`].
    PR #113's "IQ3_KT: groups of 4, L=12" describes the earlier version.
  - The serial chain in the code becomes one multiply by a per-position constant, so all weights of a group decode in
    parallel without restarting the recurrence mid-group.

### Decode primitives

| Format | Per decoded value | Output | Stated in |
|---|---|---|---|
| **CPTC** (Q=6, L=16) | `x0 = top6(a0·q mod 2^16)`, `x1 = top6(a1·q mod 2^16)`, `i = x0 + x1` (7 bits), `T[i]` through a mirror fold into a 64-entry, 64-byte half table | 1 byte: E2M5, or INT8 at no cost up to K=4 (0.03 bits at K=6) | [paper: CPTC Alg. 1, Fig. 2, §3.3] |
| **QTIP 1MAD** | 32-bit LCG `a·x + b` on the 16-bit state; sum of the 4 bytes; scale `(x − 510)/147.8` | 11-bit signed integer before scaling | [paper: QTIP Alg. 1] |
| **QTIP 3INST** | 32-bit LCG; XOR each 16-bit half with an FP16 magic constant; FP16 add of the halves | FP16 | [paper: QTIP Alg. 2] |
| **QTIP HYB** (Q=9, V=2) | `X² + X`; 9 bits index a 512 × 2 FP16 table (2 KiB); sign flip from bit 15; **2 weights per decode** | 2 × FP16 (table fine-tunable) | [paper: QTIP Alg. 3, §3.1.2] |
| **XOR-Trellis** (K=2) | 4 masked parities of the 14-bit history (masks 0x1089, 0x2112, 0x0A24, 0x2441) choose one of 4 fixed FP4 palettes and permute the 2-bit branch; palette lookup | FP4; every palette value is a multiple of 0.5, so ×2 gives a 5-bit integer, −12..12 | [paper: XOR-Trellis arXiv:2610.00432 §3.3, Eq. 2] |
| **IQ*_KT** | `val = seed · A^j mod 2^32` (seed ≤ 17 bits); sum of the four 6-bit fields of `val & 0x3f3f3f3f`, minus 126; IQ3_KT takes the absolute value and a sign bit | int8, −126..126 | [code: ik_llama `convert.cu`; PR #505] |

### Cost per decode lane on the KU5P

[assumption: estimates from the primitives above, not synthesised; treat LUT counts as ±50%. DSP48E2 multiplies
27 × 18 signed; LUTRAM is 64 × 1 per LUT6.]

| Format | DSPs per lane | LUTs per lane | On-chip memory per lane | Output into the dot path |
|---|---|---|---|---|
| **CPTC** | 2 (one per product; coefficients from registers, so one bitstream serves K = 1..6) | about 30: 7-bit add, fold, sign; +about 32 for a runtime K window mux | 64 B table, as 8 LUTs of LUTRAM (loadable at runtime) | int8: the existing int8 × q8 path as is |
| CPTC, K fixed per bitstream | 0 (constant-coefficient shift-add, low 16 bits only) | about 130 | 64 B | int8 |
| **QTIP 1MAD** | 1 (16 × 26 part of the 16 × 32 LCG, b on the C port) | about 50: high-part partial product, byte sum | none | int11: needs 11 × 8 products, wider than M1's |
| **QTIP 3INST** | 1 (LCG) | about 170: mask/XOR, an FP16 adder | none | FP16: needs an FP product path; bit-exactness means replicating FP16 rounding |
| **QTIP HYB** | 0.5 (one 16 × 16 square per 2 weights) | about 10 | 0.5 RAMB18 per weight: one RAMB18 per 2-weight decoder, because a RAMB18 at 512 × 36 (simple dual-port) has only one read port; or one RAMB36 at 1K × 36 (true dual-port, two read ports) shared by 2 decoders [datasheet: UG573, block RAM port widths] | FP16 pairs, or an int8 table in our own variant [assumption: unknown quality effect] |
| **XOR-Trellis** | 0 | about 9 (4 four-input parities plus a 6-input palette function per output bit; the paper counts about 14 XOR2 gates before the lookup) | none (fixed palette in logic) | int5: products narrower than int8 |
| **IQ*_KT** | about 1 (17 × 26 part of the seed × constant product) | about 45: 17 × 6 high part, 6-bit field sum; +10 for the IQ3_KT sign | none | int8: the existing path as is |

### Lanes for one 32-byte beat per clock

A beat is 256 bits; lanes = weights per beat = 256 / bits per weight.

| Format and rate | Bits per weight | Lanes (weights per beat) | DSPs per beat | Memory per beat | LUTs per beat [assumption] |
|---|---|---|---|---|---|
| CPTC K=2 | 2 [assumption: per-row scale only, as in YAQA] | 128 | 256 (14% of 1,824) | 8 KiB LUTRAM | about 4–8k |
| CPTC K=3 | 3 | 85.3 (needs a beat gearbox) | about 171 (9%) | about 5.5 KiB | about 3–5.5k |
| CPTC K=4 | 4 | 64 | 128 (7%) | 4 KiB | about 2–4k |
| QTIP 1MAD K=2 / 4 | 2 / 4 | 128 / 64 | 128 / 64 | 0 | about 6.4k / 3.2k, plus wider products |
| QTIP 3INST K=2 / 4 | 2 / 4 | 128 / 64 | 128 / 64, plus FP products | 0 | about 22k / 11k, plus FP products |
| QTIP HYB K=2 / 4 | 2 / 4 | 128 / 64 (64 / 32 decoders) | 64 / 32 | 64 / 32 RAMB18, or 32 / 16 RAMB36 (6.7% / 3.3% of 480 RAMB36) | about 1.3k / 0.6k, plus FP or int conversion |
| XOR-Trellis | 2.25 (one E5M3 scale per 32 weights) | 113.8 | 0 | 0 | about 1k |
| IQ2_KT | 2.125 | 120.5 | about 121 | 0 | about 5.4k |
| IQ3_KT | 3.125 | 81.9 | about 82 | 0 | about 4.5k |
| IQ4_KT | 4.0 | 64 | 64 | 0 | about 2.9k |
| IQ4_XS (M1, for scale) | 4.25 | 60.2 (64 per beat in the M1 layout) | 0 | 16-entry table | `dot64` about 0.8k for products |

At 2 bits every format doubles the weights per beat, so the dot path must take 128 int8 products per clock instead of
64: the cost of `dot64` roughly doubles whatever the decoder. M1 uses 27% of LUTs and 2% of DSPs
[measured: `util.rpt`, 2026-12-09], so all rows fit with room to spare; the decoders are not the binding cost.

### CPU reference decoder (needed for bit-exact refgen)

| Format | CPU reference | Notes |
|---|---|---|
| CPTC | **No public code.** The paper describes GPU and CPU kernels (§5.2, App. D) and a formally verified Trainium RTL, but gives no repository link. | Algorithm 1 and the coefficient pairs (Table 6) fully specify the decoder, so we would write the CPU decoder (about 50 lines) and the encoder (tail-biting Viterbi plus Lloyd table generation, §3.2–3.3). [assumption: our generated tables would differ slightly from the paper's; quality must be re-measured.] |
| QTIP | Yes: [Cornell-RelaxML/qtip](https://github.com/Cornell-RelaxML/qtip), CUDA kernels plus PyTorch codebook code. | [assumption: the PyTorch decode runs on CPU; not checked.] Encoder released. |
| XOR-Trellis | **No public code.** | Eq. 2, the masks and the palettes specify the decoder [assumption: bit order within the state and stream must be taken from App. C; not fully checked]. |
| IQ*_KT | **Yes**: ik_llama.cpp CPU kernels (AVX2, Zen4, NEON) and the encoder (`QuantizerIQKT`). | Not in mainline llama.cpp, so our fork would need the types ported. [assumption: the CPU dot is integer against q8 activations, as PR #505 describes for IQ4_KT (`_mm256_dpbusd_epi32`); check `iqk_mul_mat` for IQ2/IQ3_KT.] |

### Stated quality at about 2, 3 and 4 bits

Each paper's own numbers; models, contexts and pipelines differ, so **compare across rows with care**. The
same-protocol comparisons are CPTC's Tables 4 and 22 (against QTIP HYB/1MAD) and XOR-Trellis's Table 1 (against
QTIP-3INST).

| Format | ~2 bits | ~3 bits | ~4 bits | Setting |
|---|---|---|---|---|
| CPTC | KL 0.2202; W2 ppl 8.238 | KL 0.0387; 6.797 | KL 0.0095; 6.566 | Llama-3.1-8B-Instruct, YAQA pipeline (RHT), no fine-tuning; BF16 W2 6.502 [paper: CPTC Table 4] |
| CPTC, **Qwen3.8-27B (our model)** | KL 0.2630; C4 7.192 | KL 0.1060; C4 6.870 | KL 0.0563; C4 6.817 | single preliminary run, YAQA pipeline, no fine-tuning; BF16 C4 6.800; HYB at the same rates: KL 0.3063 / 0.1175 / 0.0719 [paper: CPTC Table 22, App. C.5] |
| QTIP 1MAD / 3INST | W2 7.05 / 6.82 | 5.38 / 5.40 | 5.17 / 5.17 | Llama-2-7B, context 4096, no fine-tuning; FP16 5.12 [paper: QTIP Table 3] |
| QTIP HYB | W2 7.33 | 6.01 | 5.67 | Llama-3-8B, context 8192; BF16 5.54 [paper: QTIP Table 7] [assumption: with QuIP#-style fine-tuning, which QTIP's main results use; Table 3 is explicitly without] |
| XOR-Trellis | W2 8.00; C4 11.34 (at 2.25 bpw) | not stated | not stated | Llama-3.1-8B, context 4096, no RHT, no fine-tuning; BF16 5.84 / 8.43; QTIP-3INST under the same setting 8.48 / 11.93 [paper: XOR-Trellis Table 1] |
| IQ*_KT | IQ2_KT (2.125 bpw): ppl 6.36 against f16 4.94 (28.7% error) | not stated numerically (figure only) | not stated numerically ("on par" with the earlier IQ4_KT) | Llama-2-7B, llama.cpp perplexity, measured with the earlier 3INST-style decoder [code: ik_llama PRs #113 and #505] |

### System costs beyond the decoder

- **Hadamard rotations.** CPTC's and QTIP's reported results use random Hadamard transforms (RHT, incoherence
  processing), so activations must be rotated on the way in and outputs on the way out. For Qwen3.8-27B the
  17,408-wide MLP dimension has no power-of-two Hadamard; CPTC uses an order-68 Paley construction
  [paper: CPTC App. C.5]. [assumption: this can stay on the CPU, which produces and consumes the activation
  vectors, at O(n log n) adds per vector.] XOR-Trellis's headline results are rotation-free, and IQ*_KT uses
  per-block scales with no rotation.
- **Encoders.** All of these need a Viterbi search to quantize (CPTC under two minutes for an 8B model on one GPU
  [paper: CPTC §5.3]; IQ*_KT 2.5–4.5 minutes for Llama-3.1-8B on a 32-core CPU [code: ik_llama PR #113]).
  Offline, once per model.

### First reading

[assumption: judgement from the tables above, nothing built]

- **CPTC is the strongest candidate:**
  - It has the best published quality at every rate, including on our own model.
  - It needs one decoder for all rates, with int8 output that drops into the M1 dot path.
  - Its fixed cost is 2 DSPs plus a 64-byte LUTRAM per lane, about 7–14% of DSPs at one beat per clock.
  - Costs: no public code, so we write the reference decoder and encoder ourselves; and the RHT rotations.
- **XOR-Trellis is the cheapest decoder by far:** 0 DSPs, about 9 LUTs per weight, no rotations. But it has results
  only at 2.25 bpw and no public code.
- **IQ*_KT is the only one with a CPU path we could port today:** about 1 DSP per weight, int8 output. Its quality
  gain over IQ4_XS-class formats is small by its author's own account.
- **QTIP 3INST is the poorest FPGA fit** because of its FP16 adder.
