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
load average before it started (`data/round2/*load*`; the logged load includes the run's own threads).

## Short answer

1. **The model's T(K) is the IQ4_XS `vec_dot` kernel decoding every weight block again for every column.** One
   IQ4_XS FFN matrix reproduces the model-level T(2..4)/T(1) curve (1.41 / 1.92 / 2.46 against 1.44 / 1.96 /
   2.48). At K = 1 every ggml format is memory-bound (65–72 GB/s); round 1's "compute-bound at K = 1" was wrong
   for the kernel. The multiply itself is cheap: the fork's tiled kernel adds ~0.017 ms per column per 47 MB
   matrix (3–4 ms per extra token for the CPU side), against ~110–195 ms per extra token today.
2. **The weight format, not only the FPGA, decides whether speculation pays.** K-quants have much flatter curves
   (Q4_K T(3)/T(1) 1.21–1.42, Q6_K 1.17–1.28, repacked Q4_0/Q4_K/IQ4_NL at exactly 4 columns 1.07–1.26). A pure
   Q4_K requant decodes 10% faster than the UD-IQ4_XS file and an extra token costs 41 ms instead of 112
   (T(3)/T(1) 1.40), for KLD 0.030 vs 0.019 against Q6_K (made without an imatrix, so an upper bound on its cost).
3. **The UD file's IQ3_S / IQ3_XXS / IQ2_S tensors are compute-bound even at K = 1** (32–45 GB/s): 15% of the
   bytes, ~10% of plain decode time, and a full T(1) per extra column.
4. **Input sparsity and K-token verification compete.** Consecutive tokens' kept sets are nearly independent, so
   the 21% byte saving of 0.6 : 0.8 : 0.8 falls to ~7% at K = 2 and ~1% at K = 4. With an input-major layout the
   saving turns into time one for one at K = 1 (masked GEMV: 79% kept → 78–82% of the time); in ggml's row layout
   it saves nothing.
5. **Sparsity quality against the same Q6_K reference:** 0.6 : 0.8 : 0.8 adds KLD 0.009 (wiki) / 0.007 (human
   code) to IQ4_XS's 0.019 / 0.017; 0.4 : 0.7 : 0.7 adds 0.042 / 0.030. Still cheaper per GB than IQ4_XS → IQ3_XXS
   at 21%, about even at 32%. The self-generated code text had understated the code cost 1.7–2.6×.
6. **Two free few-percent items found:** the recurrent-state `GET_ROWS` copies ~3 MB per DeltaNet layer on one
   thread (splitting it: +2.6% decode at `-ngl 18`), and the slow IQ3/IQ2 kernels above.
7. **Placement:** attention + DeltaNet + KV on the GPU, FFN on the CPU, keeps decode at 4.4–4.6 tok/s at 8k, so
   the hashing lab's CPU attention bottleneck is a property of `-ngl 12`, not of the box. Use this layout as the
   common baseline.

What this means for the FPGA (next bottleneck): with a decode-once CPU kernel (lookup's `kcol`, now in ggml there),
the CPU side's T(K) becomes nearly flat for K ≤ ~8, which is what Result 4 of `lookup.md` asked the FPGA for. The
FPGA's contribution then is added bandwidth for the FFN rows (9 GB/s next to the CPU's ~70), at K = 1 and in
verify passes alike, and input sparsity only for K = 1 steps. The open question moves from "can the system verify
K tokens cheaply" to "how many plain steps remain once MTP and n-gram drafting run on a flat CPU curve".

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

### P1 at model level: T(K) by thread count (`data/round2/tk_iq4xs.csv`, `tk_q4km.csv`)

`llama-bench -ngl 0 -fa 1 -p K -n 0 -r 3` (all layers on the CPU, depth 0, PCIe offload not triggered below
K = 32), stock build, under the lock. T(K) = K / tokens per second, in ms; ratio to T(1) in brackets:

| file, path | threads | T(1) | T(2) | T(3) | T(4) | T(8) | T(16) |
|---|---|---|---|---|---|---|---|
| UD-IQ4_XS | 8 | 277 | 472 (1.70) | 652 (2.35) | 860 (3.10) | 1261 (4.55) | 1314 (4.74) |
| UD-IQ4_XS | 12 | 291 | 435 (1.50) | 600 (2.06) | 767 (2.64) | 1235 (4.25) | 1313 (4.52) |
| UD-IQ4_XS | 16 | 292 | 427 (1.46) | 594 (2.03) | 752 (2.57) | 1243 (4.25) | 1308 (4.48) |
| UD-IQ4_XS | 20 | 293 | 420 (1.43) | 584 (1.99) | 749 (2.56) | 1218 (4.16) | 1268 (4.33) |
| UD-Q4_K_M, repack on | 8 | 266 | 331 (1.24) | 423 (1.59) | 522 (1.96) | 1201 (4.51) | 1284 (4.83) |
| UD-Q4_K_M, repack on | 16 | 283 | 358 (1.26) | 478 (1.69) | 598 (2.11) | 1189 (4.20) | 1293 (4.57) |
| UD-Q4_K_M, repack off | 8 | 271 | 386 (1.42) | 527 (1.94) | 669 (2.47) | 1218 (4.50) | 1289 (4.84) |
| UD-Q4_K_M, repack off | 16 | 284 | 360 (1.27) | 482 (1.70) | 600 (2.11) | 1192 (4.20) | 1290 (4.64) |

- **More threads flatten the IQ4_XS file only a little at model level** (T(3)/T(1) 2.35 → 1.99) and make T(1)
  5% slower. Far from the 1.3 at which MTP pays at once.
- **The UD-Q4_K_M file is faster than the UD-IQ4_XS file at K = 1 (266 vs 277 ms) although it reads 15% more
  bytes,** and much flatter for K = 2–4 (T(3)/T(1) 1.59 vs 2.35 on 8 threads). The IQ4_XS file's cost is not its
  byte count; its IQ kernels (IQ4_XS, IQ3_S, IQ3_XXS) are the slow part.
- Repack helps the Q4_K_M file on 8 threads (T(2) 331 vs 386 ms) but not on 16 (358 vs 360). This does not match
  the single-matrix table, where repacked Q4_K at n = 2 is slower than plain; only 16% of that file is Q4_K.
  *Unexplained.*
- K = 8–16 is flat at ~1.2–1.3 s on every file and thread count: the fork's tiled path. Its T(8) is about 4.5
  plain steps, so an 8-token pass pays only if more than ~4.5 of the 8 tokens are accepted.
- The depth-0 `-ngl 0 -t 8` decode here (277 ms, 3.61 tok/s; 3.63 in the GET_ROWS A/B below) is 38% faster than
  round 1's hashing-lab number for the same flags (2.61 tok/s, `-n 16 -r 1`, other labs' jobs running).
  *Correction to `hashing.md`: that row was taken under load.*

## GET_ROWS: the recurrent-state gather runs on one thread (`tools/round2/getrows_patch.py`, `data/round2/getrows_ab.*`)

Round 1 profiles showed `GET_ROWS` at 12.5 ms per token (`-ngl 12`) and 7.6–8.9 ms (`-ngl 18`, any K), unexplained.
Reading the graph code: for every Gated DeltaNet layer, `build_rs` gathers the layer's recurrent state with
`ggml_get_rows(states, state_copy)` before the layer runs. With one sequence that is **one row of 3.1 MB** per layer
(48 value heads × 128 × 128 f32). ggml's CPU `get_rows` splits work by rows, so a single row is copied by **one
thread**. On the CPU there are 36–39 such layers, 110–123 MB per token, at one core's copy bandwidth (~10–15 GB/s):
8–12 ms, which matches the profile. The token-embedding lookup is a few kB and is not the cost.

Test: a copy of the fork's `ggml-cpu` with an env-gated change (`GGML_GETROWS_SPLIT=1`: if there are fewer rows
than threads, split each row's columns across threads), loaded through `LD_LIBRARY_PATH` into the stock binaries,
`llama-bench -p 0 -n 32 -r 2 -t 8`, q8_0 KV, three alternating repeats:

| `-ngl` | split off (tok/s) | split on (tok/s) | change |
|---|---|---|---|
| 18 | 4.294, 4.273, 4.249 (4.272 ± 0.023) | 4.409, 4.376, 4.364 (4.383 ± 0.023) | **+2.6%** |
| 0 | 3.857, 3.492, 3.542 (3.630 ± 0.198) | 3.639, 3.619, 3.635 (3.631 ± 0.011) | none visible |

At `-ngl 18` the gain is the predicted size (~7 of ~235 ms) and outside the run-to-run spread. At `-ngl 0` the first
split-off sample is an outlier and the other two are lower than split-on by 2–4%, so the effect is probably there
but this run cannot show it. A free ~2–3% for a ten-line change; a cleaner fix is to skip the gather entirely when
`state_copy` is the identity (single sequence, no rollback), which also saves the second pass over the state. The
copy also sits in the speculative rollback path (the 150 MiB checkpoint per partial accept that `lookup.md`
describes is the same state).

### P1 second pass: the UD-mix types and the fork's tiled path (`data/round2/tk2.csv`)

Same tool, 8 threads, the types that make up the UD files, with the fork's tiled kernel in three modes: default
(tiled for n ≥ 8), forced for every n (`GGML_CPU_TILED_MM_FORCE=1`) and off (`GGML_CPU_TILED_MM=0`). Gate/up
shape; T(1) in ms with its DRAM rate, then T(n)/T(1):

| type | path | T(1) ms | GB/s | n=2 | 3 | 4 | 6 | 8 | 16 |
|---|---|---|---|---|---|---|---|---|---|
| IQ4_XS | vec_dot (tiled off) | 0.656 | 72 | 1.42 | 1.95 | 3.00 | 4.89 | 6.46 | 12.78 |
| IQ4_XS | tiled forced | 3.756 | 13 | 1.19 | 1.17 | 1.18 | 1.19 | 1.19 | 1.22 |
| Q4_K | vec_dot | 0.738 | 68 | 1.13 | 1.55 | 2.04 | 3.10 | 4.11 | 7.98 |
| Q5_K | vec_dot | 0.853 | 72 | 1.26 | 1.86 | 2.53 | 3.86 | 5.08 | 10.09 |
| Q6_K | vec_dot | 1.101 | 66 | 1.09 | 1.35 | 1.72 | 2.57 | 3.24 | 6.40 |
| Q3_K | vec_dot | 0.586 | 65 | 1.70 | 2.74 | 3.80 | 5.53 | 7.06 | 13.98 |
| **IQ3_S** | vec_dot | 1.203 | **32** | 2.00 | 3.79 | 5.02 | 7.57 | 9.98 | 19.97 |
| **IQ3_XXS** | vec_dot | 0.813 | **42** | 1.94 | 3.41 | 5.24 | 7.80 | 10.34 | 20.84 |
| **IQ2_S** | vec_dot | 0.638 | **45** | 2.19 | 3.88 | 5.30 | 7.86 | 10.51 | 20.99 |
| IQ3_S | tiled forced | 4.865 | 8 | 1.18 | 1.17 | 1.17 | 1.15 | 1.15 | 1.18 |

(`tiled forced` rows for the other types: T(1) = 3.0–5.1 ms, T(16)/T(1) = 1.0–1.35.)

Findings:

1. **The grid-based IQ types are compute-bound already at K = 1.** IQ3_S runs at 32 GB/s, IQ3_XXS at 42, IQ2_S at
   45: an IQ3_S matrix takes longer than an IQ4_XS matrix with 1.3× its bytes. Every extra column costs a full
   T(1). In the UD-IQ4_XS file they are 15% of the bytes. Predicting the model's matmul time from these per-type
   rates (bytes × 1/rate, all 13.44 GB on the CPU): 222 ms at K = 1, of which IQ3_S + IQ3_XXS + IQ2_S take 58 ms for
   2.06 GB; at 70 GB/s they would take 29 ms. **About 10% of plain decode time on this CPU goes to the slow IQ3/IQ2
   kernels**, which explains most of round 1's "245 ms against a 180 ms floor". The same model predicts an extra
   column at 122 ms of matmul (IQ4_XS 52 ms, IQ3_S 40, IQ3_XXS 14); the measured model-level step is 195 ms
   (`-ngl 0 -t 8`), so the per-matrix numbers explain about two thirds of it. *Partly unexplained.*
2. **The fork's tiled kernel is flat, but at 5–6 plain steps.** Forced on, every type costs 3.0–5.1 ms per matrix
   for any n from 1 to 16 (IQ4_XS 3.76 ms = 5.7× its `vec_dot` T(1)). Its slope from n = 8 to 16 is 0.01–0.02 ms
   per column per matrix. That slope is the marginal multiply cost once the weights are decoded and in cache:
   **~0.017 ms per extra column per 47 MB matrix, ~3–4 ms per extra column for the CPU-side layers**, a floor
   below round 1's estimate of ~9 ms and today's ~105–195 ms. The lookup lab's round-2 `kcol` microbenchmark
   (`lookup.md`, a real decode-once IQ4_XS kernel in registers) reaches 0.07–0.18 ms per extra column, i.e.
   ~20–35 ms for the CPU side: 4–10× above this floor, so its inner loop has room. *Replaces the round-1
   estimate in `lookup.md`, together with `kcol`.*
3. **So the per-column cost is not the multiply; it is decoding the weights again for every column.**
   `vec_dot` re-decodes per column: IQ4_XS decode ≈ 0.30 ms per matrix (extra-column cost minus the MAC slope),
   IQ3_S ≈ 1.6 ms. The tiled kernel decodes once but has a large fixed cost (it unpacks into 256-wide tiles and is
   tuned for prompt batches). The kernel that would make T(K) flat on this CPU decodes each block once into
   registers and applies it to K columns, with a decode cost under the DRAM time (IQ4_XS: 0.30 ms decode against
   0.66 ms of DRAM time, so it fits; IQ3_S: 1.6 ms against 0.6, it does not). Predicted T(K) ≈
   max(DRAM time, decode + K × 0.017 ms): flat up to K ≈ 20 for IQ4_XS, Q4_K, Q5_K, Q6_K.
4. **This also moves the FPGA question.** The FPGA's selling point in `lookup.md` (Result 4) was a flat T(K). A
   decode-once CPU kernel would give the CPU side the same flat curve up to K ≈ 16–20 for the 4–6-bit types. The
   FPGA's remaining edge is then bandwidth it adds (9 GB/s of DDR4 next to 70 GB/s), not the flatness.

### A pure-K-quant model: does the flatter kernel show up end to end? (`tools/round2/q4k.sh`, `data/round2/q4k_tk.csv`)

To test finding 4 of the first P1 table at model level, the Q6_K file was requantized to pure Q4_K
(`llama-quantize --allow-requantize --pure ... Q4_K`, 15.4 GB, every matmul weight Q4_K so the AVX2 repack can
take all of it). `llama-bench -ngl 0 -p K -n 0`, two sessions × `-r 2` each, alternating with the UD-IQ4_XS file
in the same lock hold (mean ± half-range over the four samples; T in ms, ratio to T(1)):

| file | threads | repack | T(1) | T(2) | T(3) | T(4) | T(6) | T(8) |
|---|---|---|---|---|---|---|---|---|
| pure Q4_K | 8 | on | 245 ± 1 | 286 (1.17) | 342 (1.40) | 428 (1.74) | 644 (2.62) | 1164 (4.75) |
| pure Q4_K | 8 | off | 246 ± 1 | 320 (1.30) | 408 (1.66) | 505 (2.05) | 705 (2.87) | 1169 (4.75) |
| pure Q4_K | 16 | on | 266 ± 0 | 304 (1.14) | 379 (1.43) | 466 (1.75) | 653 (2.46) | 1168 (4.39) |
| UD-IQ4_XS | 8 | n/a | 270 ± 2 | 382 (1.41) | 518 (1.92) | 674 (2.49) | 1221 (4.51) | 1273 (4.71) |
| UD-IQ4_XS | 16 | n/a | 290 ± 0 | 429 (1.48) | 588 (2.03) | 758 (2.61) | 1082 (3.73) | 1247 (4.30) |

- **The pure-Q4_K file decodes 10% faster at K = 1 than the UD-IQ4_XS file (245 vs 270 ms) while reading 7% more
  bytes,** and an extra token costs 41 ms instead of 112: T(2)/T(1) = 1.17, T(3)/T(1) = 1.40. That is close to
  the "MTP pays at once" line (T(3)/T(1) ≤ 1.3) but not under it.
- The repacked 4-column GEMM did not show up at K = 4 (1.74, against 1.21 for one repacked matrix). Either most
  tensors did not go to the repack buffer in this run (stderr was not kept, so the repack log lines were not
  checked) or the non-matmul per-token work grows faster than assumed. *Open.*
- **Session-to-session spread is larger than the within-run spread.** The UD-IQ4_XS `-t 8` curve here
  (T(2)/T(1) 1.41) and in the `tk_threads` run 12 minutes earlier (1.70, same flags, same lock) differ by 20% in
  T(2), while each run's own repeats agree within 1%. Single-session ratios on this box need a ±15–20% band.
  This run agrees with round 1 (1.44) and with the single-matrix ratio (1.41); the earlier one is the outlier.
- Quality of the pure-Q4_K requant against Q6_K (same 16 wiki chunks as the sparsity check below): see the KLD
  table further down.

## ffn-sparsity quality against the same Q6_K reference (`tools/round2/sparse_cb.h`, `kldjob.sh`, `data/round2/kld/`)

Round 1 compared sparsity KLD (against dense IQ4_XS, 667 wiki tokens, and the model's own greedy code output) with
the quant table (against Q6_K, 20k wiki tokens). Here everything is against Q6_K logits on the same tokens:

- `ppl_sparse` is `llama-perplexity` plus an eval callback that zeroes all but the top-keep fraction (by |value|)
  of each token's `ffn_down` input a, FFN input x and attention-block input, before the matmuls read them (the
  ffn-sparsity lab's TEAL-style policy). CPU-only (`-ngl 0`, 16 threads), so the dense row is the CPU path too.
- Texts: the first 16 × 512 tokens of wikitext-2 test, and 16 × 512 tokens of human-written code (llama.cpp's
  `gguf_reader.py`, `simple.cpp`, the start of `perplexity.cpp` and `quants.py`). Q6_K reference logits for both
  were written for this run. Public code may be in the training data; the model's PPL on it is 2.20.
- KLD over the second half of each 512-token window (llama-perplexity's convention), mean ± its standard error.

| model / policy (keep a : x : attn) | bytes saved | wiki KLD | wiki top-1 | code KLD | code top-1 |
|---|---|---|---|---|---|
| UD-IQ4_XS dense, GPU path | 0 | 0.0193 ± 0.0009 | 93.5% | 0.0162 ± 0.0007 | 96.3% |
| UD-IQ4_XS dense, CPU path | 0 | 0.0197 ± 0.0009 | 93.4% | 0.0170 ± 0.0008 | 96.3% |
| UD-IQ4_XS, 0.6 : 0.8 : 0.8 | 2.88 GB (21%) | 0.0289 ± 0.0011 | 91.7% | 0.0244 ± 0.0011 | 95.7% |
| UD-IQ4_XS, 0.4 : 0.7 : 0.7 | 4.33 GB (32%) | 0.0621 ± 0.0027 | 89.4% | 0.0474 ± 0.0020 | 93.8% |
| pure Q4_K requant (from Q6_K, no imatrix) | −1.0 GB | 0.0299 ± 0.0011 | 90.8% | 0.0234 ± 0.0009 | 95.3% |

Round 1's quant table for reference (wiki, 40 × 512, against Q6_K): Q4_K_M 0.0103 (16.6 GB), IQ4_XS 0.0193
(14.4 GB), IQ3_XXS ~0.055 (11.0 GB). The 16-chunk dense IQ4_XS number (0.0193) matches the 40-chunk one.

Findings:

1. **0.6 : 0.8 : 0.8 adds KLD 0.009 (wiki) and 0.007 (human code) on top of IQ4_XS's own 0.019 / 0.017**, about
   half the IQ4_XS-vs-Q6_K gap, not "below the gap" in the sense of round 1's headline (which compared a
   sparsity-only KLD of 0.014 with the gap). Per GB saved: 0.0032 (wiki) against 0.0041 for the
   Q4_K_M → IQ4_XS step and 0.0106 for IQ4_XS → IQ3_XXS. **So the ranking stands: mild input sparsity is still
   cheaper per GB than the next quant step**, but the margin over Q4_K_M → IQ4_XS is small.
2. **The self-generated code text understated the cost.** On human code the 0.6 : 0.8 : 0.8 increment is 0.0073
   (round 1: 0.0044 on the model's own greedy output), and 0.4 : 0.7 : 0.7 costs 0.030 (round 1: 0.0117), 2.6×
   more. Wiki agrees in direction: 0.4 : 0.7 : 0.7 adds 0.042 here against round 1's 0.048 on a different slice.
   **At 32% skipped, the cost (0.0097 per GB on wiki, 0.0070 on code) is about that of IQ4_XS → IQ3_XXS
   (0.0106).** Round 1 said "even" there; that holds.
3. **The pure-Q4_K requant costs as much quality as 0.6 : 0.8 : 0.8 sparsity** (wiki 0.030 vs 0.029) while
   reading 1 GB more, but it is 10% faster at K = 1 and its extra token costs 41 ms instead of 112 (P1 above). It
   was made from Q6_K without an imatrix, so a proper Q4_K mix from the original weights would do better; the
   UD-Q4_K_M file (0.0103) shows the range.
4. Still not done: the requantization with blocks along the output axis that the input-major layout needs. See
   "Not done".

## Placement: attention on the GPU, FFN on the CPU (`data/round2/place8k.csv`, lookup's `pp_p2.csv`, `tg_base.csv`)

The hashing lab's "CPU decode past a few thousand tokens is held back by attention compute" was measured at
`-ngl 12`, with 13 full-attention layers and their KV on the CPU. The usual small-VRAM layout instead keeps every
attention and DeltaNet layer (3.9 GB) and its KV on the GPU and sends only the FFN weights (8.9 GB) to the CPU:
`-ngl 99 -ot 'blk\.[0-9]+\.ffn_(gate|up|down)\.weight=CPU'`.

- **It fits, barely.** With the output head (0.87 GB) also on the GPU, decode at depth 0 ran at **5.03 tok/s**
  (f16 KV, 8 threads, `-n 32 -r 3`), but the 8k-depth context then failed to allocate its 525 MB prompt compute
  buffer, so the rest of that sweep did not run. The lookup lab ran the same layout with the output head on the
  CPU (`-ot "ffn_=CPU;output\.weight=CPU"`): 4.53 tok/s at depth 0 and 4.52 at 2k (`tg_base.csv`), and K = 1 passes
  of 217–242 ms at 1k and 8k depth with q8_0 or f16 KV (`pp_p2.csv`).
- **The depth penalty largely disappears.** At 8k the plain step is 4.4–4.6 tok/s in that layout against
  2.70–2.77 at `-ngl 12` (hashing lab) and 3.75 at `-ngl 18` (lookup's depth sweep). With attention on the GPU,
  the CPU's split-KV kernel is no longer on the decode path, so the GQA-grouped CPU kernel (hashing's ~2.1 tok/s at
  32k *estimate*) and the CPU-side sparse KV index only matter for layouts that keep attention on the CPU.
  *Correction to `hashing.md`: the bottleneck is real for `-ngl 12`, but placement removes it without kernel work
  up to at least 8k; 32k in this layout was not measured (the 32k runs here and in the lookup lab did not
  complete before the box was reclaimed).*
- This layout (FFN on the CPU, attention + DeltaNet + KV on the GPU, output head on the CPU) is the one to use as
  the common baseline for all labs from now on. It also matches the FPGA plan: the FPGA would take FFN rows, the
  part that stays on the CPU here.

## Not done in round 2, and why

The box was reclaimed for an FPGA build (all waiting lab jobs were stopped) before these ran:

- **Hashing settle on an idle box:** `llama-bench -ngl 12 -fa 1 -d 8192 -n 32 -r 3 -t 8,16 -ctk/-ctv f16,q8_0`
  and the `-d 32768` pair (`tools/tk/macro.sh` steps `hash8k`, `hash32k`). The placement result makes this less
  urgent, but the round-1 thread and KV-type claims stay unconfirmed.
- **Placement at 8k with the output head on the GPU** (small ubatch so the compute buffer fits; `place8kb`) and
  at 32k; and the T(K) curve in that layout with thread counts other than 8.
- **The UD-mix requant pair** (`tools/round2/mix.sh`): the UD-IQ4_XS type layout requantized from Q6_K with and
  without its IQ3/IQ2 tensors mapped to Q3_K, to measure the ~10% the slow kernels cost and what dropping them costs
  in KLD. Type lists: `types_same.txt` / `types_mapped.txt` are generated by the script's comment recipe from the
  GGUF header.
- **Output-axis requantization** for the input-major layout (ffn_gate/up/down at ~4.25 bpw with blocks along the
  output axis, then the 0.6 : 0.8 : 0.8 sweep on it). Needs a quantize-dequantize pass in a tool that can write
  the transposed block layout (or quantize Wᵀ, dequantize, transpose back and store as Q8_0 for the KLD run). No
  ggml format holds it, so it is an offline numeric test.
- **Repack evidence at model level:** the pure-Q4_K file did not show the repacked 4-column GEMM's flat K = 4
  (1.74 vs 1.21 for one matrix). Rerun with stderr kept and check the `repack: repack tensor` lines.
- **Lookup items** (held-out edit files, ABAB repeats, MTP per-step logging, ngram-cache fix on the box, MTP
  lm_head restriction, agent session) were taken by the lookup lab's own round; see `lookup.md`.

## Reproduce

On the box, under the lock wrapper (`flock /tmp/llm.lock sudo systemd-run ... -p MemoryMax=22G`):

- `tools/tk/tk_bench.cpp`: build with `g++ -O2 -std=c++17 tk_bench.cpp -I ~/llama.cpp/ggml/include
  -L ~/llama.cpp/build/bin -lggml -lggml-base -lggml-cpu -Wl,-rpath,...`; `run_tk.sh` (types × shapes × threads ×
  repack), `run_tk2.sh` (UD-mix types × tiled mode); summarise with `tksum.py`.
- `tools/tk/macro.sh`: the llama-bench steps (`tk_threads`, `place8k`, `place8kb`, `hash8k`, `hash32k`, ...).
- `tools/round2/union.py DUMPDIR OUT.csv`: P3 on the ffn-sparsity lab's `FS_DUMP` activation dumps.
- `tools/round2/maskgemv.c`: `gcc -O3 -march=native -fopenmp`; `maskgemv q4|q8 K_IN M THREADS 1,0.79,0.68,0.5,0.25`.
- `tools/round2/getrows_patch.py`: patch a copy of the fork's `ggml/src/ggml-cpu/ops.cpp`, build only the
  `ggml-cpu` target in a CPU-only configuration, run the stock binaries with `LD_LIBRARY_PATH` pointing at it and
  `GGML_GETROWS_SPLIT=0/1`.
- `tools/round2/sparse_cb.h` + `kldjob.sh`: copy `tools/perplexity/perplexity.cpp`, add `#include "sparse_cb.h"` at
  the top and set `params.cb_eval = fs_cb` before `common_init_from_params` when `FS_A`/`FS_X`/`FS_ATTN` are set;
  link with `tools/perplexity/main.cpp`, `-lllama-common -lllama -lggml -lggml-base`. Q6_K reference logits with
  `llama-perplexity --kl-divergence-base ... --chunks 16 -ngl 12`.
- `tools/round2/q4k.sh`: pure Q4_K requant (`llama-quantize --allow-requantize --pure`, built from the same tree)
  and its T(K) runs.
