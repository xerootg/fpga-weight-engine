# IQ4_XS x Q8_K dot product: exact reference

This note pins down, byte by byte and operation by operation, what ggml computes for one IQ4_XS weight row times
one Q8_K activation row. The RTL pipeline (milestone 1, step 3) is checked against it.

Source: the llama.cpp fork used for this project, commit `74dba4ded`. Paths below are relative to the llama.cpp
root. Line numbers are for that commit and will drift upstream.

## Summary

- One super-block covers 256 weights. IQ4_XS is 136 bytes per super-block; Q8_K is 292 bytes.
- All products and sums inside a super-block are exact integers. Floating point only enters when the integer sums
  are scaled by `d(weights) * d(activations)`.
- The generic C kernel and the AVX2 kernel use **different float orders**, so they give different results in the
  last bits. The AVX2 order is the one the x86 host actually runs, and it is also the cheaper one for fabric. A
  bit-exact match against the CPU is achievable if the FPGA copies the AVX2 order exactly (section 6).
- The FPGA never quantizes activations. The host does that once with `quantize_row_q8_K` and sends the Q8_K
  blocks. The quantizer is described here only so reference vectors can be generated correctly.

## 1. Constants

`ggml/src/ggml-common.h:89`

```c
#define QK_K 256
```

`ggml/src/ggml-common.h:1120-1122`

```c
GGML_TABLE_BEGIN(int8_t, kvalues_iq4nl, 16)
    -127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113,
GGML_TABLE_END()
```

| index | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| value | -127 | -104 | -83 | -65 | -49 | -35 | -22 | -10 | 1 | 13 | 25 | 38 | 53 | 69 | 89 | 113 |

No entry is zero, and the largest magnitude is 127. Every value fits int8.

## 2. block_iq4_xs (weights)

`ggml/src/ggml-common.h:454-460`

```c
typedef struct {
    ggml_half d;
    uint16_t scales_h;
    uint8_t  scales_l[QK_K/64];
    uint8_t  qs[QK_K/2];
} block_iq4_xs;
static_assert(sizeof(block_iq4_xs) == sizeof(ggml_half) + sizeof(uint16_t) + QK_K/64 + QK_K/2, ...);
```

Byte layout (little-endian, no padding, 2-byte alignment, 136 bytes):

| bytes | field | meaning |
|---|---|---|
| 0-1 | `d` | IEEE fp16 super-block scale |
| 2-3 | `scales_h` | uint16, high 2 bits of the eight 6-bit sub-block scales |
| 4-7 | `scales_l[4]` | low 4 bits of the eight sub-block scales, two per byte |
| 8-135 | `qs[128]` | 256 four-bit indices into `kvalues_iq4nl` |

The 256 weights form 8 sub-blocks of 32 (`ib` = 0..7).

### Sub-block scale

`ggml/src/ggml-quants.c:2755` (dequantize_row_iq4_xs, the clearest form):

```c
const int ls = ((x[i].scales_l[ib/2] >> 4*(ib%2)) & 0xf) | (((x[i].scales_h >> 2*ib) & 3) << 4);
const float dl = d * (ls - 32);
```

- Low nibble of `scales_l[ib/2]` for even `ib`, high nibble for odd `ib`.
- Bits `2*ib` and `2*ib+1` of `scales_h` become bits 4 and 5 of `ls`.
- `ls` is 0..63; the signed scale is `ls - 32`, range -32..31.

### Nibble order

For weight index `w` in 0..255 inside a super-block:

- sub-block `ib = w / 32`, position `r = w % 32`
- byte `qs[16*ib + (r % 16)]` (file offset `8 + 16*ib + (r % 16)`)
- low nibble (`& 0xf`) if `r < 16`, high nibble (`>> 4`) if `r >= 16`

So byte `qs[16*ib + j]` holds weight `32*ib + j` in its low nibble and weight `32*ib + j + 16` in its high nibble.
This is not the "two neighbours per byte" order. Source: `ggml/src/ggml-quants.c:2758-2759`:

```c
y[j+ 0] = dl * kvalues_iq4nl[qs[j] & 0xf];
y[j+16] = dl * kvalues_iq4nl[qs[j] >>  4];
```

Dequantized weight: `fp32(d) * (ls - 32) * kvalues_iq4nl[nibble]`. The dot product never forms this value; it is
only here for orientation.

## 3. block_q8_K (activations)

`ggml/src/ggml-common.h:371-376`

```c
typedef struct {
    float   d;              // delta
    int8_t  qs[QK_K];       // quants
    int16_t bsums[QK_K/16]; // sum of quants in groups of 16
} block_q8_K;
```

Byte layout (little-endian, 4-byte alignment, 292 bytes):

| bytes | field | meaning |
|---|---|---|
| 0-3 | `d` | IEEE fp32 scale |
| 4-259 | `qs[256]` | int8 activations, in natural order (`qs[w]` pairs with weight `w`) |
| 260-291 | `bsums[16]` | int16 sums of `qs` in groups of 16 |

`bsums` is **not used** by the IQ4_XS dot product (it is used by the K-quants with a min term). The FPGA does not
need it, and the host can skip sending it.

## 4. quantize_row_q8_K

On x86 `quantize_row_q8_K` is just the reference function (`ggml/src/ggml-cpu/arch/x86/quants.c:505-507`). The CPU
type traits route IQ4_XS activations through it: `vec_dot_type = GGML_TYPE_Q8_K` at
`ggml/src/ggml-cpu/ggml-cpu.c:387-392`, `from_float = quantize_row_q8_K` at `ggml/src/ggml-cpu/ggml-cpu.c:393-395`.

`ggml/src/ggml-quants.c:2775-2804`, per 256 floats:

```c
float max = 0;
float amax = 0;
for (int j = 0; j < QK_K; ++j) {
    float ax = fabsf(x[j]);
    if (ax > amax) {
        amax = ax; max = x[j];
    }
}
if (!amax) {
    y[i].d = 0;
    memset(y[i].qs, 0, QK_K);
    x += QK_K;
    continue;
}
const float iscale = -127.f/max;
for (int j = 0; j < QK_K; ++j) {
    int v = nearest_int(iscale*x[j]);
    y[i].qs[j] = MIN(127, v);
}
for (int j = 0; j < QK_K/16; ++j) {
    int sum = 0;
    for (int ii = 0; ii < 16; ++ii) {
        sum += y[i].qs[j*16 + ii];
    }
    y[i].bsums[j] = sum;
}
y[i].d = 1/iscale;
```

Details that matter for reference vectors:

- `max` keeps its **sign**: it is the first element with the largest magnitude (strict `>`, so on a tie the
  earlier element wins). `iscale = -127/max` is negative when that element is positive, so the largest-magnitude
  element always quantizes to -127.
- `iscale*x[j]` is one fp32 multiply rounded to nearest-even. Its magnitude is at most about 127, so `v` is in
  -127..127. **Q8_K never contains -128.** The AVX2 kernel relies on this (section 6).
- `d = 1/iscale` is a separate fp32 division, not `max/-127`. Take `d` from the block; do not recompute it.
- An all-zero input block gives `d = 0` and `qs = 0`. That branch does not write `bsums`, which keep whatever
  the buffer held (harmless here, since IQ4_XS ignores `bsums`).

`nearest_int`, `ggml/src/ggml-quants.c:621-626`:

```c
static inline int nearest_int(float fval) {
    assert(fabsf(fval) <= 4194303.f);
    float val = fval + 12582912.f;
    int i; memcpy(&i, &val, sizeof(int));
    return (i & 0x007fffff) - 0x00400000;
}
```

Adding 1.5 * 2^23 makes the fp32 adder round to an integer with the current rounding mode (round to nearest, ties
to even). So `nearest_int` is round-half-to-even, not `roundf` (half away from zero). 2.5 becomes 2, -0.5 becomes 0.

## 5. Generic kernel: ggml_vec_dot_iq4_xs_q8_K_generic

`ggml/src/ggml-cpu/quants.c:1283-1327`. One call computes one output element: one weight row times one
activation row, `n` a multiple of 256, `nb = n/256` super-blocks.

```c
1296:    float sumf = 0;
1297:    for (int ibl = 0; ibl < nb; ++ibl) {
1298:        const float d4d8 = GGML_CPU_FP16_TO_FP32(x[ibl].d) * y[ibl].d;
1299:        uint16_t h = x[ibl].scales_h;
1300:        const uint8_t * qs = x[ibl].qs;
1301:        const int8_t  * q8 = y[ibl].qs;
1302:        for (int ib = 0; ib < QK_K/32; ib += 2) {
1303:            const uint8_t ls1 = (x[ibl].scales_l[ib/2] & 0xf) | ((h << 4) & 0x30);
1304:            const uint8_t ls2 = (x[ibl].scales_l[ib/2] >>  4) | ((h << 2) & 0x30);
1305:            h >>= 4;
1306:            const float d1 = d4d8*(ls1 - 32);
1307:            const float d2 = d4d8*(ls2 - 32);
1308:            int sumi1 = 0, sumi2 = 0;
1309:            for (int j = 0; j < 16; ++j) {
1310:                sumi1 += q8[j+ 0] * kvalues_iq4nl[qs[j] & 0xf];
1311:                sumi2 += q8[j+16] * kvalues_iq4nl[qs[j] >>  4];
1312:            }
1313:            sumf += d1 * (sumi1 + sumi2);
1314:            qs += 16;
1315:            q8 += 32;
1316:            sumi1 = sumi2 = 0;
1317:            for (int j = 0; j < 16; ++j) {
1318:                sumi1 += q8[j+ 0] * kvalues_iq4nl[qs[j] & 0xf];
1319:                sumi2 += q8[j+16] * kvalues_iq4nl[qs[j] >>  4];
1320:            }
1321:            sumf += d2 * (sumi1 + sumi2);
1322:            qs += 16;
1323:            q8 += 32;
1324:        }
1325:    }
1326:    *s = sumf;
```

Operation by operation, for each super-block `ibl` in order, then each sub-block `ib` = 0..7 in order:

1. `d4d8 = fp32(d_fp16) * d8` — one fp32 multiply, rounded (fp16 to fp32 is exact, subnormals included). Once per
   super-block.
2. `ls` from the scale bits as in section 2 (`h` is shifted by 4 per pair, so sub-block `ib` reads bits
   `2*ib..2*ib+1`).
3. `t = d4d8 * float(ls - 32)` — one fp32 multiply, rounded. (`ls - 32` is an int, converted exactly.)
4. `isum = sum over 32 weights of int(q8) * int(kvalue)`, accumulated in `int`. Exact: at most
   32 * 127 * 127 = 516,128 in magnitude. The order inside does not matter.
5. `u = t * float(isum)` — `isum` converts to fp32 exactly (below 2^24); one fp32 multiply, rounded.
6. `sumf = sumf + u` — one fp32 add, rounded. `sumf` starts at +0 and is a single scalar over the whole row.

So the generic kernel performs, per 32 weights, two rounded multiplies and one rounded add, in strict sequential
order over `8 * nb` sub-blocks. There is no fused multiply-add: the compiled code in this build (GCC, `-O3`,
`-march=native`) was disassembled and shows `vcvtsi2ss`, `vmulss`, `vmulss`, `vaddss` per sub-block and no
`vfmadd`. ggml does not build with `-ffast-math`, so the compiler does not reorder the float adds.

The generic kernel is **not** what runs on the x86 host: it is only compiled in as a fallback (section 6).

## 6. x86 AVX2 kernel (what the host runs)

The build uses `GGML_NATIVE=ON`, so on the x86 host (AVX2, FMA, F16C, AVX-VNNI, no AVX-512) the `__AVX2__` branch
of `ggml_vec_dot_iq4_xs_q8_K` is compiled. No other CPU path handles IQ4_XS here: `repack.cpp` has no IQ4_XS
repack and the llamafile sgemm only handles IQ4_NL. The CPU matmul calls this kernel once per output element
(`nrows = 1`, `ggml/src/ggml-cpu/ggml-cpu.c:387-392`).

`ggml/src/ggml-cpu/arch/x86/quants.c:4086-4116`:

```c
4086:    __m256 accum = _mm256_setzero_ps();
4087:    for (int ibl = 0; ibl < nb; ++ibl) {
4088:        const uint8_t * qs = x[ibl].qs;
4089:        const int8_t  * q8 = y[ibl].qs;
4090:        uint16_t sh = x[ibl].scales_h;
4091:        __m256i sumi1 = _mm256_setzero_si256();
4092:        __m256i sumi2 = _mm256_setzero_si256();
4093:        for (int ib = 0; ib < QK_K/32; ib += 2) {
4094:            const __m128i q4bits_1 = _mm_loadu_si128((const __m128i*)qs);  qs += 16;
4095:            const __m128i q4bits_2 = _mm_loadu_si128((const __m128i*)qs);  qs += 16;
4096:            const __m256i q8b_1 = _mm256_loadu_si256((const __m256i *)q8); q8 += 32;
4097:            const __m256i q8b_2 = _mm256_loadu_si256((const __m256i *)q8); q8 += 32;
4098:            const __m256i q4b_1 = MM256_SET_M128I(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(q4bits_1, 4), m4b)),
4099:                                                  _mm_shuffle_epi8(values128, _mm_and_si128(q4bits_1, m4b)));
4100:            const __m256i q4b_2 = MM256_SET_M128I(_mm_shuffle_epi8(values128, _mm_and_si128(_mm_srli_epi16(q4bits_2, 4), m4b)),
4101:                                                  _mm_shuffle_epi8(values128, _mm_and_si128(q4bits_2, m4b)));
4102:            const __m256i p16_1 = mul_add_epi8(q4b_1, q8b_1);
4103:            const __m256i p16_2 = mul_add_epi8(q4b_2, q8b_2);
4104:            const int16_t ls1 = ((x[ibl].scales_l[ib/2] & 0xf) | ((sh << 4) & 0x30)) - 32;
4105:            const int16_t ls2 = ((x[ibl].scales_l[ib/2] >>  4) | ((sh << 2) & 0x30)) - 32;
4106:            sh >>= 4;
4107:            const __m256i p_1 = _mm256_madd_epi16(p16_1, _mm256_set1_epi16(ls1));
4108:            const __m256i p_2 = _mm256_madd_epi16(p16_2, _mm256_set1_epi16(ls2));
4109:            sumi1 = _mm256_add_epi32(p_1, sumi1);
4110:            sumi2 = _mm256_add_epi32(p_2, sumi2);
4111:        }
4112:        accum = _mm256_fmadd_ps(_mm256_set1_ps(GGML_CPU_FP16_TO_FP32(x[ibl].d)*y[ibl].d),
4113:                _mm256_cvtepi32_ps(_mm256_add_epi32(sumi1, sumi2)), accum);
4114:    }
4115:
4116:    *s = hsum_float_8(accum);
```

Helpers, `ggml/src/ggml-cpu/arch/x86/quants.c:69-73` and `:43-49`:

```c
static inline __m256i mul_add_epi8(const __m256i x, const __m256i y) {
    const __m256i ax = _mm256_sign_epi8(x, x);
    const __m256i sy = _mm256_sign_epi8(y, x);
    return _mm256_maddubs_epi16(ax, sy);
}

static inline float hsum_float_8(const __m256 x) {
    __m128 res = _mm256_extractf128_ps(x, 1);
    res = _mm_add_ps(res, _mm256_castps256_ps128(x));
    res = _mm_add_ps(res, _mm_movehl_ps(res, res));
    res = _mm_add_ss(res, _mm_movehdup_ps(res));
    return _mm_cvtss_f32(res);
}
```

### Integer part (exact, but lane-partitioned)

- Byte `k` (0..31) of `q4b_1` is the kvalue of weight `32*ib + k`: bytes 0..15 come from the low nibbles, bytes
  16..31 from the high nibbles (`MM256_SET_M128I(hi, lo)`, line 26). `q8b_1` is `q8[32*ib .. 32*ib+31]`. So the
  byte lanes line up with natural weight order.
- `mul_add_epi8` computes `|w| * (sign(w) * q8)` = `w * q8` per byte (kvalues are never 0, and q8 is never -128,
  so the sign trick is exact) and `maddubs` adds byte pairs into int16. Each pair is at most 2 * 127 * 127 =
  32,258, so the int16 saturation never triggers.
- `madd_epi16` with the broadcast scale `ls - 32` adds int16 pairs into int32. Net result: **int32 lane `m`
  (0..7) holds `(ls - 32) * sum of w*q8 over weights 32*ib + 4m .. 32*ib + 4m + 3`.**
- `sumi1` collects even sub-blocks, `sumi2` odd ones; they are added at line 4113. Integer addition is exact and
  order-free, so after a super-block:

  `L[m] = sum over ib = 0..7 of (ls_ib - 32) * sum over k = 0..3 of kvalue(w) * q8[w]`, with `w = 32*ib + 4*m + k`.

  Bound: 8 sub-blocks * 4 products * 127 * 127 * 32 = 16,516,096 < 2^24 = 16,777,216. So
  `_mm256_cvtepi32_ps` converts each lane to fp32 **exactly**.

### Float part

Per super-block, in order:

1. `D = fp32(d_fp16) * d8` — one fp32 multiply, rounded (`vmulss` in the disassembly).
2. For each lane `m` = 0..7: `A[m] = fma(D, float(L[m]), A[m])` — fused multiply-add, **one rounding**
   (`vfmadd231ps`). `A[m]` starts at +0.

After the last super-block, the horizontal sum is a fixed tree:

```
r[i] = A[i] + A[i+4]           for i = 0..3      (4 rounded adds)
s0 = r[0] + r[2];  s1 = r[1] + r[3]               (2 rounded adds)
result = s0 + s1                                   (1 rounded add)
```

i.e. `((A0 + A4) + (A2 + A6)) + ((A1 + A5) + (A3 + A7))`. Addition is commutative in IEEE, so operand order inside
each add does not matter; grouping does.

AVX-VNNI is present on the host but this kernel does not use it (no `vpdpbusd` in the disassembly). It would not
change the result anyway: the integer part is exact either way.

### Differences from the generic kernel

| | generic | AVX2 |
|---|---|---|
| integer sum span | one 32-weight sub-block | whole super-block, split into 8 lanes of 4-weight groups |
| scale applied | in float, per sub-block | in integer (`madd_epi16`), exact |
| float ops per 256 weights | 8 x (2 mul + 1 add), plus 1 mul | 1 mul + 8 FMA (one per lane) |
| accumulators | 1 scalar | 8 lanes, reduced by a fixed tree at the end |
| rounding | 25 roundings per super-block | 9 per super-block, plus 7 in the final tree |

The two give different low-order bits for almost every real row. **Bit-exact vs CPU means bit-exact vs the AVX2
order**, and that order is the cheaper one for the FPGA.

### Other CPU paths (for completeness)

- The AVX (no AVX2) branch at `arch/x86/quants.c:4118-4164` uses the same lane layout but `mul` then `add`
  (two roundings) instead of FMA.
- The ARM NEON path (`ggml/src/ggml-cpu/arch/arm/quants.c:4256-4316`, relevant to an arm64 host) sums the whole
  super-block into one scalar `int` and then does `sumf += fp32(d) * d8 * (sumi1 + sumi2)`. That `int` can exceed
  2^24, so its fp32 conversion can round, and whether the compiler contracts the add into an FMA was not checked.
  A third, different order.

## 7. What the FPGA must do to match the x86 CPU bit for bit

Per row, per super-block:

1. Look up `kvalues_iq4nl` for 256 nibbles in the order of section 2; multiply by int8 `q8[w]` (int8 x int8, exact).
2. Sum products into 8 lane accumulators by `(w % 32) / 4` (lane `m` takes weights with `w % 32` in
   `4m..4m+3`), each sub-block's group sum multiplied by its signed scale `ls - 32` in integer. Any internal
   order works; 25 signed bits suffice per lane (bound above).
3. Convert each of the 8 lane integers to fp32 (exact).
4. `D = fp32(d) * d8`, fp32 round-to-nearest-even.
5. Eight fp32 **fused** multiply-adds `A[m] = fma(D, L[m], A[m])`, single rounding, round-to-nearest-even.
6. After the last super-block, the 7-add tree of section 6.

Hardware notes:

- Only 8 FMAs per 256 weights. One pipelined FMA unit shared round-robin across the 8 lane accumulators keeps up
  at about 60 weights per cycle (about 4 cycles per super-block), and with 8 independent accumulators an FMA
  latency up to 8 cycles needs no stalls if rows are interleaved.
- To verify before relying on it: whether the Vivado Floating-Point Operator IP offers a true fused multiply-add
  (single rounding) for this part, and how it handles subnormals. If it flushes subnormals to zero, results can
  differ from the CPU when a partial sum is below about 1.2e-38. Real `D * L` values are far above that, so this
  should only show up in synthetic edge cases (all-zero blocks, `d = 0`). The sign of a zero result
  (`+0` vs `-0`) is another edge case to check.
- If the FP IP has no fused FMA, a custom fp32 FMA is small: `L[m]` is a 25-bit integer, so `D * L` is an exact
  48-bit product before the single rounding.

## 8. Reference vector generation

Implemented in `host/refgen/` (see `docs/m1-rtl-architecture.md` section 10). The original plan:

- Generate random IQ4_XS rows (random bytes are valid IQ4_XS: every nibble and every 6-bit scale is legal; pick
  `d` from a realistic fp16 range) and random float activations, quantized with ggml's `quantize_row_q8_K`.
- Compute expected outputs with the AVX2 kernel (the target) and with `ggml_vec_dot_iq4_xs_q8_K_generic` (as a
  second, informative column). Both are in the CPU backend library; a small C harness built against the fork's
  headers and library on the x86 build box can call them.
- Include edge cases: all scales 0 and 63, all nibbles 0 (kvalue -127) with q8 = +/-127 (the lane bound), `d = 0`,
  all-zero activations, rows of 1 and of 20+ super-blocks.
- Write vectors as raw little-endian blocks exactly as in sections 2 and 3, plus expected fp32 bit patterns, so
  the testbench compares integers, not printed floats.
