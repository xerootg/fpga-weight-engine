# Lab round 2: checking the round-1 claims, and what sets T(K)

Round 1 left several claims resting on single samples, estimates or models built on models. This notebook holds
the cross-lab checks from round 2: the per-column cost of the CPU matmul by quant type and kernel path (P1), tensor
placement as a common baseline, repeated thread and KV-type runs for the hashing lab, whether input sparsity
survives a K-token verify pass (P3), whether skipped input columns turn into time on this CPU, and the
ffn-sparsity KLD measured against the same Q6_K reference as the quant table.

Corrections to round-1 claims are also marked in the lab notebooks themselves (`lookup.md`, `hashing.md`,
`ffn-sparsity.md`), each pointing here. Measured unless marked *estimate*. Raw data: `data/round2/`; tools:
`tools/tk/` and `tools/round2/`.

Box conditions: the box was shared with another lab's agent the whole time. Every model or CPU-heavy run here held
the shared lock (`flock /tmp/llm.lock`), so no other lab's model ran during a measurement, and each run logged the
load average before it started (`data/round2/*load*`).

## Weight mix: what "IQ4_XS" and "Q4_K_M" mean for these files

Both model files are Unsloth "UD" mixes, so the CPU runs several kernels per token. Bytes of matmul weights read
per token (token embedding and MTP layer excluded), from the GGUF headers:

| file | GB/token | by type |
|---|---|---|
| UD-IQ4_XS | 13.44 | IQ4_XS 60%, Q5_K 15%, IQ3_S 10%, Q4_K 7%, IQ3_XXS 5%, IQ2_S 1%, others 2% |
| UD-Q4_K_M | 15.48 | IQ4_XS 37%, Q5_K 34%, Q4_K 16%, Q6_K 10%, IQ4_NL 3%, others 1% |

Consequence for the "repack" question: on x86 the CPU repack buffer only handles Q4_0, Q4_K and IQ4_NL (AVX2);
Q5_K and Q6_K repack only exist for ARM. So repacking can touch at most 7% (IQ4_XS file) or 19% (Q4_K_M file) of
the bytes. A repacked GEMM path cannot by itself flatten T(K) for either file; the per-column cost of the IQ4_XS,
Q5_K and IQ3 kernels decides it.

## P3: does input sparsity survive a K-token verify pass? (`tools/round2/union.py`, `data/round2/union_*.csv`)

A verify pass of K tokens reads each weight column once for all K tokens, so a column can be skipped only if *all
K* tokens skip it. TEAL-style input sparsity chooses columns per token. From the ffn-sparsity lab's dense
activation dumps (518 teacher-forced tokens, code and prose, every third layer), for windows of K consecutive
tokens:

- `union`: fraction of columns that at least one of the K tokens keeps (what the pass must read);
- `e_tok`: energy each token keeps with its own top set (the K = 1 quality proxy);
- `e_shared`: energy each token keeps if the K tokens must share one set of the *same* budget (columns chosen by
  summed normalised energy over the window).

Code text, mean over layers (prose is within 0.01 everywhere):

| input, keep | K=1 | K=2 | K=4 | K=8 | K=16 |
|---|---|---|---|---|---|
| a (ffn_down input), 0.6: union | 0.60 | 0.81 | 0.95 | 0.99 | 1.00 |
| a, 0.4: union | 0.40 | 0.60 | 0.80 | 0.94 | 0.99 |
| a, 0.25: union | 0.25 | 0.40 | 0.60 | 0.79 | 0.93 |
| x (FFN input), 0.8: union | 0.80 | 0.95 | 1.00 | 1.00 | 1.00 |
| x, 0.6: union | 0.60 | 0.82 | 0.96 | 1.00 | 1.00 |
| a 0.6, shared set: energy kept (own set 0.995) | 0.995 | 0.984 | 0.967 | 0.948 | 0.929 |
| x 0.8, shared set: energy kept (own set 0.997) | 0.997 | 0.987 | 0.972 | 0.956 | 0.941 |

Findings:

1. **The per-token sets are almost independent between neighbouring tokens.** If each token's set were an
   independent random draw, the union of K sets at keep f would be 1 − (1 − f)^K: 0.84 for f = 0.6, K = 2
   (measured 0.81), 0.96 for f = 0.8, K = 2 (measured 0.95). This is the same fact that made prediction fail in
   round 1 (a predictor reaches 53–57% recall against 50% for chance): the active set moves with every token.
2. **Byte saving of the 0.6 : 0.8 : 0.8 config (21% at K = 1) by K** (*arithmetic* on the table above, byte shares
   from `ffn-sparsity.md`: ffn_down 2.95 GB, gate+up 5.91 GB, attention-input projections 2.8 GB, of 13.4 GB; the
   attention input is assumed to behave like x): K = 2 → 7%, K = 4 → 1.3%, K = 8 → 0.2%.
3. **Sharing one set at a fixed budget costs quality fast.** At K = 4, keep 0.6 of a with a shared set drops 3.3%
   of a's energy against 0.5% with per-token sets: about what a per-token keep of 0.4 drops (2.6%), which cost
   KLD 3× more in round 1.
4. **So sparse-column skipping and K-lane verification compete; they do not stack.** Speculation pays at exactly
   the K (≥ 3–4) where the union is the whole matrix. The FPGA plan has to pick one per pass: sparse columns for
   K = 1 steps, dense reads with K lanes for verify passes.
5. **Self-speculation (sparse drafter, dense verifier) is exact but loses to MTP here.** *Estimate*: a drafter
   that skips 41% of bytes costs ~0.6 of a dense step per draft token. Drafting 2 tokens and verifying 3 at the
   measured T(3)/T(1) = 1.96 costs 1.2 + 1.96 = 3.2 steps for at most 2.7 accepted tokens at 90% acceptance: slower
   than plain. With a flat T(K) it would be 2.2 steps per 2.7 tokens (1.2×). The MTP head reads 0.13 GB per draft
   token (1% of a step) at similar acceptance, so MTP wins in both cases. Sparse drafting only makes sense for a
   model with no MTP head.

What would change this: a model whose active set is stable across tokens (ReLU-fied and fine-tuned models report
more reuse), or verify passes with K ≤ 2, where the union still saves a third of the down-projection bytes.

## P1: what one more verified token costs, per quant type and kernel path (`tools/tk/tk_bench.cpp`, `data/round2/tk*.csv`)

Round 1 measured T(K) only for the IQ4_XS file on 8 threads and concluded that "the CPU per-column cost is the
bottleneck". `tk_bench` times one ggml CPU `MUL_MAT` on the real FFN shapes (5120→17408 for gate/up, 17408→5120
for down) for n = 1..16 activation columns, through ggml's own CPU backend, with the weight either in the plain CPU
buffer or in the CPU "repack" buffer. Each pass runs enough copies of the matrix to exceed 400 MB, so every pass
streams from DRAM like real decode; median of 7. Whole box under the lock, load average 2.3–2.6 (system daemons).

T(n)/T(1) for the gate/up shape (the down shape agrees within ±0.1 except where noted); T(1) in ms and the DRAM
rate it implies:

| type, path | threads | T(1) ms | GB/s | n=2 | 3 | 4 | 5 | 6 | 8 | 16 |
|---|---|---|---|---|---|---|---|---|---|---|
| IQ4_XS | 8 | 0.665 | 71 | 1.41 | 1.92 | 2.46 | 3.02 | 3.56 | 5.67 | 5.58 |
| IQ4_XS | 16 | 0.680 | 70 | 1.14 | 1.58 | 1.96 | 2.41 | 2.84 | 4.71 | 5.84 |
| IQ4_XS | 20 | 0.679 | 70 | 1.10 | 1.48 | 1.95 | 2.33 | 2.85 | 4.16 | 4.09 |
| Q4_K | 8 | 0.740 | 68 | 1.20 | 1.42 | 1.70 | 2.00 | 2.33 | 4.05 | 4.68 |
| Q4_K | 20 | 0.718 | 70 | 1.05 | 1.21 | 1.41 | 1.65 | 1.92 | 3.43 | 3.57 |
| Q4_K, repack | 8 | 0.826 | 61 | 1.52 | 1.86 | **1.21** | 1.73 | 2.07 | 2.21 | 2.69 |
| Q4_K, repack | 20 | 0.742 | 68 | 1.30 | 1.63 | **1.26** | 1.69 | 1.96 | 2.06 | 3.33 |
| Q6_K | 8 | 1.121 | 65 | 1.08 | 1.28 | 1.48 | 1.71 | 1.96 | 3.56 | 3.94 |
| Q6_K | 20 | 1.063 | 69 | 1.04 | 1.17 | 1.31 | 1.46 | 1.71 | 3.16 | 3.20 |
| Q4_0 | 8 | 0.706 | 71 | **1.09** | 2.24 | 1.58 | 2.68 | 2.27 | 2.98 | 6.31 |
| Q4_0, repack | 8 | 0.707 | 71 | 1.55 | 1.94 | **1.17** | 1.69 | 2.07 | 2.34 | 3.44 |
| Q4_0, repack | 20 | 0.727 | 69 | 1.34 | 1.67 | **1.07** | 1.45 | 1.78 | 1.93 | 3.20 |
| IQ4_NL, repack | 20 | 0.721 | 70 | 1.35 | 1.68 | **1.12** | 1.46 | 1.79 | 1.97 | 3.24 |
| Q8_0 | 8 | 1.338 | 71 | **0.98** | 2.00 | **1.19** | 2.06 | **1.24** | 1.42 | 2.86 |

Findings:

1. **At K = 1 every format is memory-bound, at 65–72 GB/s.** Q8_0 takes twice as long as the 4-bit types because
   it has twice the bytes. Round 1's "the K = 1 dot is already close to compute-bound (245 ms against a ~180 ms
   floor)" does not hold for the IQ4_XS kernel itself: one IQ4_XS gate matrix streams at 71 GB/s on 8 threads.
   The model-level gap has other causes (the slower UD-mix kernels, see the tk2 table below, plus everything
   that is not a weight matmul). *Correction to `lookup.md`.*
2. **IQ4_XS is the steepest format for extra columns.** Each extra column costs 0.32 ms on 8 threads (49% of
   T(1)), because the `vec_dot` path re-decodes every block (a 16-entry non-linear table lookup per weight) for
   every column. This one matrix reproduces the model-level round-1 curve almost exactly (T(2)/T(1) 1.41 vs 1.44,
   T(3) 1.92 vs 1.96, T(4) 2.46 vs 2.48): **the model's T(K) is the IQ4_XS `vec_dot` per-column cost.**
3. **More threads help K > 1, not K = 1.** On 16 or 20 threads (hyperthreads and E-cores), IQ4_XS extra columns
   cost 0.22 ms (32%): T(3)/T(1) falls from 1.92 to 1.48–1.58. Extra columns are compute-bound; the first is not.
   That is exactly the regime where SMT and E-cores add throughput.
4. **K-quants are much flatter even without repacking:** Q4_K T(3)/T(1) = 1.42 (8 threads) and 1.21 (20 threads);
   Q6_K 1.28 and 1.17. Their decode (shift and mask with 6-bit scales) is cheaper than IQ4_XS's table lookup.
5. **The repack GEMM is nearly flat at n = 4 (1.07–1.26), but worse than plain at n = 2–3.** It processes 4
   activation columns per weight load, so odd counts and n < 4 fall back to a slower path. A verify pass of
   exactly 4 tokens (MTP with 3 drafts, or a padded pass) on repacked Q4_0/Q4_K/IQ4_NL costs ~1.1–1.25 plain
   steps.
6. **Q4_0, IQ4_NL and Q8_0 without repacking have an even/odd pattern** (llamafile sgemm takes even column
   counts): n = 2 costs 0.98–1.14× T(1), n = 3 costs ~2×. Padding a 3-token pass to 4 would be free.
7. **The fork's tiled path (n ≥ 8, IQ4_XS and k-quants) is flat from 8 to 16 but starts high:** IQ4_XS
   T(8) = 4.1–5.7× T(1), about what `vec_dot` would cost at n = 8. It amortises decoding only beyond ~12 columns.

So the answer to P1: **yes, a different weight format makes T(3)/T(1) ≤ 1.3 on this CPU today**, with no FPGA and
no new kernel: pure K-quants on 16–20 threads (Q4_K 1.21, Q6_K 1.17), or a repacked Q4_K/Q4_0 pass of exactly 4
tokens (1.07–1.26). Not for the UD-IQ4_XS file the labs used: 60% of its bytes are IQ4_XS (steep) and only 7% are
repackable. The pure-Q4_K requant test below checks this at model level, including quality.

## Does skipping input columns turn into time on this CPU? (`tools/round2/maskgemv.c`, `data/round2/maskgemv.csv`)

Round 1 (ffn-sparsity) gave byte-bound ceilings of 1.24× (21% of bytes skipped) and 1.42× (32%) and noted that the
savings need input-channel-major weights. Round 1 (lookup) had suggested the CPU side is compute-bound, which would
make byte savings worthless. `maskgemv` is a small AVX2 int8 GEMV (Q4_0-like 4-bit blocks with an fp32 scale, 5
bits per weight, and Q8_0-like 8-bit blocks) in two layouts, on the real FFN shapes, with a random mask that keeps
a fraction of the 32-wide input blocks (same mask for every output row, as input sparsity gives):

- `row`: ggml's layout, each output row holds all its input blocks; skipping = jumping over blocks inside each row.
- `col`: input-block-major, block j of every row stored together; skipping = not reading whole chunks.

Median ms per matrix (400 MB working set, so DRAM-bound), gate/up shape (5120→17408); the down shape agrees:

| format, layout | threads | keep 1.0 | 0.79 | 0.68 | 0.50 | 0.25 |
|---|---|---|---|---|---|---|
| 4-bit, col | 8 | 0.85 | 0.66 (78%) | 0.60 (71%) | 0.46 (54%) | 0.39 (46%) |
| 4-bit, col | 16 | 0.91 | 0.75 (82%) | 0.64 (71%) | 0.48 (53%) | 0.24 (26%) |
| 4-bit, row | 16 | 0.89 | 0.84 (94%) | 0.81 (91%) | 0.81 (91%) | 0.81 (92%) |
| 8-bit, col | 16 | 1.46 | 1.15 (79%) | 0.99 (68%) | 0.73 (50%) | 0.33 (23%) |
| 8-bit, row | 16 | 1.46 | 1.43 (98%) | 1.45 (99%) | 1.46 (100%) | 1.36 (93%) |

Findings:

1. **With the input-major layout, the byte saving turns into time almost one for one** (8-bit: exactly; 4-bit:
   within a few percent, the simple 4-bit kernel runs at ~60 GB/s instead of ~70). Keeping 79% of the blocks takes
   78–82% of the time. Together with P1 (every ggml format is memory-bound at K = 1), the ffn-sparsity ceilings
   of 1.24× and 1.42× for the FFN-and-attention matmuls stand as K = 1 ceilings on this CPU, if the weights are
   stored input-major. *Correction to `lookup.md`'s "compute-bound at K = 1" reasoning, which `ffn-sparsity.md`
   was asked to check.*
2. **In ggml's row layout, skipping blocks saves nothing** (91–100% of the time at any keep). A 20- or 36-byte
   block is smaller than a 64-byte cache line, and the hardware prefetcher streams whole rows anyway. This
   confirms round 1's layout caveat with a measurement: the stock CPU path cannot collect input sparsity at all.
3. Not measured here: the cost of choosing the kept set (a top-k over 5120 or 17408 values per token and layer,
   microseconds), a real IQ4_XS kernel in input-major layout (P1 says IQ4_XS is memory-bound at K = 1, so it
   should behave like the 4-bit row above), and the quality of IQ4_XS blocks laid along the output axis (see the
   requantization item under "Not done").
4. Together with P3: these savings exist for K = 1 passes only. In a K ≥ 4 verify pass the union is the whole
   matrix, so the input-major layout then reads everything, and the speed it then needs is P1's per-column cost.
