# CPTC reference decoder and encoder

A portable C11 reference for Computed Permutation Trellis Coding (CPTC, Balın, arXiv:2611.22019). It is meant as
the bit-exact golden model for a future fabric decoder, so the bit order is fixed here and checked by tests. Host
software only: nothing here touches the board. Source tags as in `docs/hw-library/README.md`.

| File | What |
|---|---|
| `cptc.h`, `cptc.c` | Decoder: Algorithm 1 with the mirror-folded 64-entry table, Table 6 coefficient pairs, Algorithm 2 block decode, a streaming lane fed 32-byte beats, E2M5 table entries. libc and libm only. |
| `cptc_enc.h`, `cptc_enc.c` | Minimal encoder, used to validate the decoder: tail-biting Viterbi, the Equation (2) starting table, Lloyd table generation. |
| `test_cptc.c` | Unit tests. |
| `selfcheck.c` | Gaussian self-check: trains a table, reports MSE and effective bits against the paper. |

```
make test        # unit tests, then a quick self-check at K = 2, 3, 4 (about a minute)
make selfcheck   # the run behind the table below (about 45 CPU-minutes per K)
```

## Decoder

Per value (Algorithm 1, Lmax = 16, Q = 6) [datasheet: arXiv:2611.22019 Alg. 1, §3.1, §3.3]:

```
x0 = ((a0 * q) mod 2^16) >> (10 + s)
x1 = ((a1 * q) mod 2^16) >> (10 + s)
i  = x0 + x1                                  # 0 .. 126
w  = i < 64 ? T[i] : -T[126 - i]              # 64-entry stored half table
```

- `q` is the 16-bit window of the code stream; only its low L bits matter, because the coefficients of depth L end in
  16 − L zero bits [datasheet: §3.2]. L = 16 − ctz(a0 | a1) [datasheet: §3.4].
- The coefficient pairs are Table 6 for L = 1..16, the per-K columns and the unified column (`cptc_coeffs`)
  [datasheet: Table 6]. The test checks every pair's depth and that every L ≥ 7 pair has a mirror-symmetric index
  histogram, which App. A.2 says the search required; all 70 do [measured: `test_cptc`]. As a check on the check:
  of 8,400 single-nibble corruptions of those pairs, 6,211 (74%) fail one of the two tests [measured: scratch
  mutation program, 2026-12-10].
- Table entries are `float`. `cptc_e2m5_to_float` / `cptc_float_to_e2m5` convert the paper's 8-bit E2M5 entries:
  sign, 2 exponent bits (bias 1), 5 mantissa bits, subnormals, no infinities, magnitude 0x7F = NaN, 253 values in
  ±7.75 [datasheet: §5.1]. The Gaussian tables are stored at scale 2, i.e. entry = E2M5 value / 2
  [datasheet: App. C.3].

### Bit order

Within a block the paper fixes the order: value t's K-bit code is block bits tK .. tK+K−1, and value t decodes the
16-bit window that starts at block bit tK, read LSB first; the first 16 − K block bits are appended after the block's
end, so the last windows wrap (tail-biting) [datasheet: App. A.1, Algorithm 2, Figure 6]. In state-register form the
register shifts right by K and takes the next K stream bits at the top [datasheet: §3.2, Figure 2].

What the paper leaves open is how stream bits map to memory. Here:

- Stream bit n is bit n % 8 of byte n / 8. A 32-byte beat read as a little-endian 256-bit word therefore holds stream
  bit n at bit n % 256, and a 32-bit word holds eight 4-bit codes with value 0 in bits 3..0, as in the paper's
  Figure 6. [assumption: byte order; the paper only shows 32-bit words]
- Blocks are contiguous: block b starts at stream bit b·T·K. With T = 256 a block is exactly K beats, so every
  block starts on a beat boundary. [assumption: T = 256, the paper's i.i.d. block size [datasheet: §4]]

```
K = 4, one beat = 64 codes:
beat byte:   0         1         2              31
bits:      7..4 3..0 7..4 3..0 7..4 3..0  ...  7..4 3..0
code:       v1   v0   v3   v2   v5   v4  ...   v63  v62
window t = stream bits [4t, 4t+16): v_t in its low 4 bits, v_{t+3} in its high 4 bits
```

### Beat lanes and carried-over state

`cptc_lane` is the state-register form: it takes stream bits at the top of a shift register and emits value t as
soon as it holds window t, i.e. when block bit tK + 15 arrives. A lane fed one beat per call emits the values whose
window ends in that beat. To start a lane at block bit p (a beat boundary, p = 256·j) it needs as carried-over state
the c bits of the block just before p, where

```
t0 = p >= 16 ? (p - 16) / K + 1 : 0      # first value the lane emits
c  = p - t0 * K                          # 16 - K <= c <= 15 for p >= 16
```

For K dividing 256 this is c = 16 − K bits; for K = 3, 5, 6 it varies with the beat (13..15, 11..15, 10..15 bits).
At the block's end the lane needs the block's first 16 − K bits again (`cptc_lane_finish_block`), so a fabric lane
must keep a copy of them from the block's first beat. [assumption: this emission rule and carry definition are this
implementation's; the paper describes only the sequential register, and Trainium 4 reads 32-bit words
[datasheet: §5.1]]

## Encoder

- Viterbi over the 2^L-state bitshift trellis, minimising squared error, run backward in time so both inner loops
  are contiguous; float32 path metrics; ties go to the lowest index.
- Tail-biting as in QTIP's Algorithm 4, which CPTC uses unchanged [datasheet: arXiv:2611.22019 App. A.1;
  arXiv:2406.11235 §3.2, Alg. 4]: a free pass on the block rotated by ⌊T/2⌋, whose path fixes the seam bits (the
  block's first L − K bits), then a pass on the block with its first state's low L − K bits and its last state's high
  L − K bits pinned to them. `cptc_viterbi_exact_tb` tries every seam, for tests.
- Starting table: Equation (2), the conditional means of N(0,1) over the index law's cells, rescaled by
  sqrt((1 + 2/n)(1 − 4^−K)), n = L − K + 1 [datasheet: §3.3 Eq. 2, App. A.2].
- Lloyd's iteration on the trellis: encode, replace each entry by the mean of its samples with mirrored cells pooled
  [datasheet: §3.3, App. A.2], then damped rounds, then rounds with every entry snapped to E2M5.

## Self-check

Unit-variance Gaussian source, L = 16, T = 256, the per-K pair of Table 6. Effective bits are the paper's
Keff = −log4(MSE) = −½·log2(MSE), Equation (1), which is exact for the Gaussian [datasheet: §2 Eq. 1]. MSE is
against the generated samples themselves, not normalised by their sample variance. Tables are trained on one seed
(2^19 samples per round) and evaluated on three other seeds of 2^22 samples each, the paper's evaluation size
[datasheet: §4.1].

[measured: `make selfcheck`, i.e. `selfcheck -K k -t 2048 -r 20 -d 10 -n 10 -e 16384 -s 3`, 2026-12-10, mean of
3 seeds; seed-to-seed spread ≤ 0.0008 bits in every cell]

| K | Pair (a0, a1) | Eq. (2) start table | After Lloyd, float table | After Lloyd, E2M5 table | Paper, E2M5 table | Ours (E2M5) − paper |
|---|---|---|---|---|---|---|
| 2 | 7AE6, C8B3 | 1.9459 | 1.9470 (MSE 0.067267) | 1.9470 (MSE 0.067269) | 1.948 | −0.001 |
| 3 | 7474, AB1D | 2.9413 | 2.9420 (MSE 0.016934) | 2.9418 (MSE 0.016937) | 2.943 | −0.001 |
| 4 | 6A78, 85CF | 3.9338 | 3.9339 (MSE 0.004281) | 3.9324 (MSE 0.004290) | 3.934 | −0.002 |

Paper column: Table 2, CPTC row (L = 16, T = 256, E2M5, 2^22 samples, 3 seeds) [datasheet: arXiv:2611.22019
Table 2]. Other paper figures for the same setting: 1.95 / 2.94 / 3.93 in FP16 and in E2M5 (Table 17), 1.947 /
2.942 / 3.933 with INT8 tables (Table 16), and 3.9334 ± 0.0005 at K = 4 over ten seeds (§4.1)
[datasheet: arXiv:2611.22019 Tables 16, 17, §4.1].

Reading:

- Every cell is within 0.002 bits of the paper. The paper's seed spread is about 0.0005 bits [datasheet: §4.1] and
  its figures are rounded to 0.001, so the remaining 0.001 at K = 2 and 3 is probably real but small, and it is
  not explained. One candidate is ruled out: the K = 2 Lloyd run was still gaining training score when it stopped,
  but 40 more rounds (30 plain, 10 damped, then 10 snapped) raised the training score from 1.9462 to 1.9470 and left
  the held-out score unchanged, 1.9472 before and after on seed 1 [measured: `selfcheck -K 2 -i <E2M5 table above>
  -t 2048 -r 30 -d 10 -n 10 -e 16384 -s 1`]. [assumption: untested candidates are the paper's 8× larger training
  set with held-out selection and its Philox samples]
- Snapping to E2M5 costs 0.0015 bits at K = 4 and nothing measurable at K = 2 [measured: table above]. For
  comparison, the paper's own E2M5 and FP16 tables differ by 0.001 bits at K = 4 in the Q = 7 rows of Table 2
  (3.934 against 3.935) [datasheet: Table 2]. Three attempts to recover it here gave nothing
  [measured: `selfcheck` runs on the K = 4 table above, 2026-12-10]:
  - Snapped Lloyd rounds: each update is smaller than half a grid step and snaps back, so all 10 rounds scored the
    same training MSE.
  - The paper's final pass, moving single entries to a neighbouring grid value while the training error falls
    [datasheet: App. A.2]: one pass on the 2^19 training samples made 7 moves and raised the training score by
    0.0003 bits, but the held-out score went from 3.9324 to 3.9323 (3 seeds × 2^22). It was removed again.
  - Scale 1.875 instead of 2, i.e. range ±4.13 instead of ±3.875: a float table re-trained from the snapped one
    wants its outermost entry at −4.09, which scale 2 clips. Held-out score 3.9322 against 3.9324 at scale 2
    (3 seeds × 2^22), so clipping is not the cost either.
- The Equation (2) table alone already gets within 0.002 bits of the paper's generated tables at L = 16, consistent
  with the paper's remark that Lloyd matters most at small depth [datasheet: §3.3].

**Depth sweep at K = 4.** This exercises the Table 6 pairs of the other depths and the decoder's L < 16 path
(coefficients with 16 − L trailing zeros). [measured: `selfcheck -K 4 -L l -t 1024 -r 15 -d 5 -n 0 -e 4096 -s 1`,
float tables, one seed of 2^20 samples, 2026-12-10; L = 16 from the table above]

| L | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16 |
|---|---|---|---|---|---|---|---|---|---|
| Ours, Eq. (2) start table | 3.7452 | 3.7870 | 3.8383 | 3.8651 | 3.8874 | 3.9046 | 3.9163 | 3.9266 | 3.9338 |
| Ours, after Lloyd | 3.7674 | 3.8046 | 3.8377 | 3.8650 | 3.8872 | 3.9042 | 3.9162 | 3.9262 | 3.9339 |
| Paper, Table 11 | 3.77 | 3.81 | 3.84 | 3.86 (3.865 in App. D.3) | 3.89 | 3.90 | 3.92 | 3.93 | 3.93 |

[datasheet: arXiv:2611.22019 Table 11, App. D.3] Every depth matches the paper's two-decimal figure except L = 9,
which is 0.005 short. Lloyd helps only at L ≤ 9 with this budget, as the paper's §3.3 leads one to expect; at
L ≥ 10 its eval score equals the start table's within noise (about ±0.001 at 2^20 samples).

`make test` runs the same self-check on far fewer samples (2^14 training, 2^17 evaluation, one seed). Its Keff
carries about ±0.003 bits of sampling noise (one standard deviation, sqrt(2/n)/(2 ln 2) for n = 2^17 roughly
Gaussian errors), and its 2^14 training samples overfit (training score up to 0.02 bits above held-out), so it is a
smoke test: `selfcheck` exits non-zero if any L = 16 score is more than 0.02 bits below the paper's. It also
refuses (exit 2) zero training blocks, evaluation blocks, seeds or block size (`-t 0`, `-e 0`, `-s 0`, `-T 0`):
those would divide by zero and produce a NaN score that the comparison cannot fail; `make test` checks the refusal.

**Generated tables** (E2M5 codes, stored value = 2 × entry, T↓[0..63]) from the self-check run above
[measured: `make selfcheck`, 2026-12-10]:

```
K=2: FC F2 EB F1 EB EE E7 E6 E7 E4 E3 E2 E3 DD DB DD DB DB D6 D5 D3 D2 D2 D0 CE CC CC CD CB C6 C7 C5
     C3 C2 C2 C0 BE BA BA BB B6 B3 B4 B0 AA AD A6 A4 A2 A0 9E 9B 9B 98 98 95 91 90 8B 89 89 86 82 00
K=3: FE F9 F4 F2 ED ED EA E8 E8 E6 E4 E3 E3 E0 E1 DE DC DB D9 D8 D5 D4 D4 D1 D0 CE CD CC CB C9 C8 C6
     C5 C4 C3 C1 C1 BD BC B8 B7 B5 B3 B2 AD AC A9 A6 A3 A4 9F 9D 9B 99 97 95 91 8F 8C 8B 88 85 82 00
K=4: FE FA F6 F2 EF ED EB E9 E8 E6 E5 E4 E3 E1 E1 E0 DD DC DA D9 D7 D6 D4 D2 D1 D0 CE CD CC CA C9 C7
     C6 C5 C4 C2 C1 C0 BD BB B9 B6 B4 B1 AF AD AB A7 A5 A3 A0 9F 9C 99 97 95 92 8F 8E 8A 88 85 83 00
```

Entries are not monotone in the rarely visited outer cells (e.g. K = 2, T↓[2..3]); Lloyd puts each entry at the
mean of the samples the Viterbi assigns to its cell, and the decoder does not need an ordered table.

## Tests

`test_cptc` [measured: `make test`, 2026-12-10: 976 checks, 0 failures, about 2 s; also clean under
`-fsanitize=address,undefined`]:

- **Table 6.** Each pair has the depth of its row (L = 16 − ctz(a0 | a1)); every L ≥ 7 pair has a mirror-symmetric
  index histogram that covers all 2^L states.
- **Algorithm 1** against an independent formulation (64-bit products, division instead of shifts, an explicit
  127-entry table) for all 65,536 windows at K = 1..6; bits above L are ignored (L = 10).
- **Scalar embedding** (Proposition 1, App. A.3): a0 = 0, a1 = 2^(16−K), s = 6 − K reproduces a K-bit integer
  ramp for K = 1..6, which exercises the shift s.
- **Bits and E2M5:** LSB-first packing; E2M5 has 253 finite values, maximum 7.75, steps 1/32, 1/16 and 1/8, and
  every code round-trips.
- **Tail-biting windows:** every window of a T = 256 block equals a literal read of b ∥ b[0..15−K], the last
  window is the block's last K bits under its first 16 − K bits, and exactly ⌈(16 − K)/K⌉ windows wrap (K = 1..6).
- **Beat lanes:** for K = 1..6 over a 3-block stream: a lane fed whole beats, and one fed 7-bit chunks, equals
  Algorithm 2; a lane started at every beat of every block with the carried-over bits decodes the rest of the
  block bit-identically to the full sequential decode; its carry equals the sequential lane's register at that beat
  boundary, and is 16 − K bits whenever K divides 256.
- **Viterbi against brute force** (L = 8, K = 2, T = 8): the free pass equals the best of all 2^22 paths, the
  exhaustive tail-biting search equals the best of all 2^16 cyclic streams, and the two-pass encoder is never better
  than that optimum.
- **Two-pass against exact tail-biting** at L = 12, K = 4, T = 256: MSE 0.004462 against 0.004458 over 4 blocks,
  in line with QTIP's report that its Algorithm 4 is close to optimal [measured: `make test`; datasheet:
  arXiv:2406.11235 Table 2].
- **Round trips** at L = 16, K = 2, 3, 4: Algorithm 2 and beat lanes decode the encoder's bitstream to exactly the
  encoder's reconstruction, the decoded squared error equals the encoder's, the seam closes (the first state's low
  L − K bits equal the last state's high L − K bits), and re-encoding the reconstruction through its seam costs 0.

**Independent cross-check.** A second agent given the same brief wrote a separate implementation from the paper
and compared the two: 9,166,891 comparisons (Algorithm 1 on all windows of every Table 6 pair, Algorithm 2, beat
lanes from every beat, E2M5, the Equation (2) tables, and each side's bitstreams through the other's decoder), 0
differences, and the two encoders produced identical bitstreams on all 48 test blocks [measured: worker B's
`xcheck`, 2026-12-10 10:52 and 12:15 UTC, and re-linked against the sources of commit 9a73367 at 13:17 UTC with the
same result]. The one difference it found is in Equation (2) entries of cells no state reaches, which are never
decoded. Worker B also evaluated the generated tables above with its own encoder and decoder: 1.9477 / 2.9421 /
3.9328 at K = 2 / 3 / 4 on 2^20 samples of its own seed [measured: worker B's `evalA`, 2026-12-10].

## Assumptions and deviations

Every `ASSUMPTION:` in the code is listed here, together with the protocol deviations of the self-check.

1. **Memory bit order.** Stream bit n is bit n % 8 of byte n / 8 (a beat is a little-endian 256-bit word). The order
   within a block is the paper's [datasheet: App. A.1, Figure 6]; the byte order is not stated there.
2. **Block placement.** Blocks of T values are contiguous at bit b·T·K; T = 256 makes each block exactly K beats.
   The lane API needs T·K to be a multiple of 256 to keep blocks beat-aligned; Algorithm 2 (`cptc_decode_block`)
   does not.
3. **Lane emission and carry.** Value t is emitted when block bit tK + 15 arrives; a lane started at block bit p
   carries c = p − t0·K bits (formula above) and needs the block's first 16 − K bits at the block's end. The
   paper describes only the sequential register.
4. **Centre table entry.** The full table is mirror-symmetric, T[i] = −T[126 − i] [datasheet: §3.1], which forces
   T[63] = 0. The decoder reads T↓[63] directly as Algorithm 1 says; Lloyd training pools cell 63 with itself,
   so it trains to 0.
5. **Seam.** The tail-biting seam is the block's first L − K bits, read from the rotated pass at the position of
   value 0, and the second pass pins both the first state's low and the last state's high L − K bits. The paper says
   the start state is pinned to "the state at the wrap seam" [datasheet: App. A.1]; QTIP takes the L − kV-bit
   overlap [datasheet: arXiv:2406.11235 Alg. 4].
6. **Starting-table scale.** The text extraction of App. A.2 shows "p (1 + 2/n)(1 − 4^−K)"; read as
   sqrt((1 + 2/n)(1 − 4^−K)).
7. **E2M5 encoding.** Field order [sign][exp:2][mantissa:5]; round to nearest, ties to the smaller magnitude,
   saturating at ±7.75 (magnitudes above 7.75, including infinities, are clamped before the nearest search, so
   they give 0x7E / 0xFE; NaN gives the format's NaN code 0x7F). Table scale 2 [datasheet: App. C.3].
8. **Viterbi.** float32 path metrics, ties to the lowest index; rotation by ⌊T/2⌋.
9. **Table generation (deviation).** 20 plain + 10 damped Lloyd rounds (damping ½, not given in the paper) on 2^19
   samples, then 10 E2M5-snapped rounds, keeping the round with the lowest *training* MSE; the paper uses 30 + 20
   rounds on 2^22 samples, selects on a held-out set, runs 16 snapped rounds and a final neighbour search
   [datasheet: App. A.2].
10. **Samples (deviation).** xoshiro256** + Box–Muller instead of Philox [datasheet: App. A.2], so the samples
    differ from the paper's. Training seed 1000 + K, evaluation seeds 1, 2, 3.
11. **Scope.** Q = 6 and Lmax = 16 only; the shift s is implemented, but tables are trained only for L ≥ 7
    (mirror-symmetric pairs). No real-model quantization, no RHT.
