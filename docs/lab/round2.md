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
