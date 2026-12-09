# Lab: doing less by skipping FFN weights (activation sparsity in a SwiGLU model)

Question: during real decoding of Qwen3.8-27B, how many FFN neurons can be skipped per token, which weight bytes
does that save, can the skipped set be known *before* the weights are read, and what does it cost in quality?

Short answer, measured below:

- **Input sparsity is the form that works: drop the smallest elements of each matmul's input vector and skip the
  matching weight columns.** No predictor is needed because the input is known when the matmul runs. Spread
  thinly over every input (40% of a, 20% of the FFN input x, 20% of the attention-block input dropped) it removes
  21% of per-token weight bytes for KLD 0.004 (code) / 0.014 (wikitext), less than the IQ4_XS-vs-Q6_K quant gap
  (0.019) and less than half of a quant step's cost per GB saved. 32% of bytes costs about what IQ4_XS to IQ3_XXS
  costs. In free generation on the owner's tool-call and file-edit prompts, spread-out skipping of up to 41% of the
  bytes kept the tool call and the edited code identical to the dense run; concentrating skipping on `ffn_down`
  alone (keep 25% or 15%) was the first thing to change an edit decision.
  **Corrected (round 1 review, no new runs):** at 41% (0.3 : 0.6 : 0.6) the tool turn is *not* identical: its
  preamble diverges at token 7 (99 tokens vs 90, `g10_tool_gen.csv` identical = 0); only the embedded JSON call
  matched. The 160-token edit check holds one edit decision (token 151), so "edited code identical" tests one
  decision. Only 0.4 : 0.7 : 0.7 (32%) kept both outputs whole. Two prompts cannot support a quality claim for
  either point; the 20+-turn exact-match / JSON-validity set and full-length B_edit at both points were not run
  in round 1.
- **Post-hoc skipping of `ffn_down` columns** (zero the smallest half of `a = silu(gate)*up`) costs KLD 0.004 to
  0.015; keeping 35% costs 0.015 to 0.047. Once x is sparsified, a-sparsity on top costs almost nothing extra.
- **Predicting the active set before reading the weights (Deja Vu style) does not work in this model.** Temporal
  reuse, a static hot-neuron set, k-NN and SimHash on the layer input, and low-rank predictors recall 53 to 57% of the
  top-half set against 50% for chance; end to end a rank-128 predictor at keep 0.5 costs KLD 0.27 (70x the oracle).
  A 23k-token calibration does not help: the FFN input is high-dimensional and its subspace moves with the content.
  The best weight-free predictor found (least-squares reuse of the context's own recent activations) reaches 0.70,
  the level of reading all of `ffn_gate`, but its cache costs about what it saves.
- **Why: SwiGLU.** Keeping only neurons with positive gate (what a ReLU model would give for free, 58 to 88% zeros)
  breaks the model (KLD 7.8): the negative SiLU lobe times an unbounded up-projection carries 41% of the energy.
  Of the two-phase schemes, up-first beats gate-first (CATS) by 3x in KLD.
- **Byte accounting is the catch:** all of this saves bytes only with weights stored input-channel-major (and
  `ffn_down` neuron-major). ggml blocks run the other way, and choosing whole 32- or 256-neuron blocks instead of
  neurons keeps only 75 to 86% of the energy even after permuting neurons. The CPU path cannot collect it; an FPGA
  that owns its DDR layout can.

Everything here is CPU-only teacher forcing on the IQ4_XS model with an eval callback that edits activations in
place, so "skipping" is simulated exactly (zeroing an input element is what skipping its weight column computes).
No speed was measured; byte savings are computed from the GGUF tensor sizes.

## Setup

- Model: `Qwen3.8-27B-UD-IQ4_XS.gguf` (64 decoder layers, d=5120, n_ff=17408, SwiGLU, hybrid Gated DeltaNet + full
  attention every 4th layer). Note the UD mix: `ffn_gate`/`ffn_up` are IQ2_XS..IQ4_XS, Q5_K in a few layers.
- Tool: `tools/ffn-sparsity/ffnsparse.cpp`, an out-of-tree llama.cpp program. Hooks per layer:
  `attn_norm` (attention-block input), `attn_post_norm` (FFN input x), `ffn_gate` (g), `ffn_up` (u),
  `ffn_swiglu` (a, the input of `ffn_down`). The callback zeroes elements in place before the consuming matmul
  reads them. Run CPU-only (`CUDA_VISIBLE_DEVICES=`, `-ngl 0`, `--no-op-offload`) so tensors are host memory.
- Texts (teacher forced, about 520 tokens each): the model's own greedy answer to a code prompt (thread-safe LRU
  cache + tests), to a prose prompt (how a fridge works), and a 667-token wikitext-2 test slice (human text, for
  comparison with the quant KLD table). A third generated text (bicycle history + C CSV parser) is the calibration
  set for predictors; it is never used for scoring.
- Metrics against the dense run of the same model: mean KLD over positions 16+, top-1 agreement, change in NLL of
  the actual next token. Per layer: kept fraction, recall of the oracle top-K set, energy kept
  (sum of kept a^2 / sum a^2), relative L2 error of a.
- Free generation check on the owner's agent prompts (tool-call turn, file edit): dense prompt processing, then
  greedy decode with the policy active, compared token by token with the dense continuation.

Quality reference points on this box (wikitext-2, 40x512 tokens, KLD vs Q6_K, from the earlier quant sweep):

| quant | file GB | mean KLD | same top-1 |
|---|---|---|---|
| Q5_K_M | 19.9 | 0.0034 | 97.3% |
| Q4_K_M | 16.6 | 0.0103 | 95.6% |
| IQ4_XS (UD) | 14.4 | 0.0193 | 93.9% |
| IQ3_XXS (UD) | 10.9 | 0.0553 | 89.9% |

So IQ4_XS to IQ3_XXS buys 3.4 GB for +0.036 KLD, about 0.011 KLD per GB. That is the bar any skipping scheme has
to beat per byte saved, because dropping a quant level is free to implement.

## Where the bytes are (per decoded token, IQ4_XS)

From `data/ffn-sparsity/bytes_iq4xs.csv` (64 layers, MTP layer excluded):

| tensor group | GB/token | what can skip it |
|---|---|---|
| ffn_gate + ffn_up | 5.68 | input sparsity on x (TEAL), or a predictor of the active set |
| ffn_down | 2.97 | sparsity of a (known after gate/up, before down) |
| attention/SSM projections fed by attn_norm (qkv, attn_gate, q, k, v, alpha, beta) | 2.8 | input sparsity on the attention-block input |
| ssm_out, attn_output | 1.1 | (not tested) |
| output head (Q5_K) | 0.87 | (other lab: lm_head pruning) |
| **total** | **about 13.4** | |

FFN is 69% of block bytes. Down alone is 22% of everything.

## 1. How sparse is a = silu(g) * u?

Per layer distribution on the code text (`a_code_dist.csv`, every 8th layer shown):

| layer | |a| < 1% of row max | |a| < 5% of max | energy in top 10% | top 25% | top 50% | g > 0 |
|---|---|---|---|---|---|---|
| 0 | 84% | 99% | 0.92 | 0.98 | 0.997 | 42% |
| 8 | 57% | 93% | 0.80 | 0.93 | 0.990 | 39% |
| 16 | 45% | 87% | 0.76 | 0.92 | 0.988 | 35% |
| 24 | 57% | 95% | 0.77 | 0.92 | 0.986 | 23% |
| 32 | 37% | 84% | 0.72 | 0.89 | 0.981 | 24% |
| 40 | 46% | 92% | 0.72 | 0.89 | 0.978 | 16% |
| 48 | 47% | 92% | 0.80 | 0.92 | 0.985 | 23% |
| 56 | 60% | 97% | 0.84 | 0.93 | 0.986 | 12% |

Heavy-tailed but not sparse: no exact zeros, the top half of neurons always holds 98 to 99.7% of the energy, the
top quarter 89 to 98%. The middle layers (24..47) are the flattest. Note the last column: in deep layers only 12 to
24% of gate pre-activations are positive. That looks like a ReLU model's sparsity, but it is not usable, see 3.

## 2. Oracle skipping (|a| known, skip ffn_down columns)

Keep the top-k of |a| per token and layer, zero the rest (`r_*_summary.csv`):

| keep | code KLD / top-1 | prose KLD / top-1 | wiki KLD / top-1 | down GB saved |
|---|---|---|---|---|
| 0.75 | 0.0027 / 99.2% | 0.0020 / 98.2% | 0.0046 / 97.6% | 0.74 |
| 0.50 | 0.0038 / 99.2% | 0.0110 / 96.0% | 0.0152 / 95.1% | 1.48 |
| 0.35 | 0.0148 / 98.6% | 0.0427 / 92.3% | 0.0474 / 91.8% | 1.93 |
| 0.25 | 0.0354 / 97.4% | 0.1176 / 88.3% | 0.1100 / 86.0% | 2.23 |
| 0.15 | 0.0906 / 96.0% | 0.3061 / 81.0% | | 2.52 |
| 0.10 | 0.1871 / 91.6% | | | 2.67 |

- Per GB saved: keep 0.5 costs 0.003 to 0.010 KLD/GB, at or below the quant-step bar (0.011). Keep 0.35 costs
  0.008 to 0.025 KLD/GB, at or above it. So down sparsity is about as efficient as dropping a quant level down to
  roughly 40% kept, and worse past that. The two stack: they cut different things.
- Code tolerates more than prose or wikitext. Code tokens are more predictable (base NLL 0.26 vs 0.53 vs 1.64), and
  a confident distribution moves less.
- Weighting by `||W_down[:, i]||` (oraclew) changes nothing (0.0137 vs 0.0148 at 0.35 on code): the down column
  norms are nearly uniform, |a| alone ranks well. Through W_down the error shrinks a little: relative output error
  is 50 to 85% of the relative error in a (`a_code_downerr.csv`).
- Thresholding relative to the row max is a poor rule: `thresh:0.01` keeps 45% on average but costs more than
  top-50% (0.013 vs 0.004 on code) because the kept count swings per layer and token; at 5% of max it keeps 8% and
  breaks (KLD 0.48). Fixed-fraction top-k per layer is the better rule, and a hardware-friendly one (fixed work).

### Which layers tolerate it

Keep 0.25 applied to one block of 8 layers at a time, the rest dense (code text):

| layers | 0-7 | 8-15 | 16-23 | 24-31 | 32-39 | 40-47 | 48-55 | 56-63 |
|---|---|---|---|---|---|---|---|---|
| KLD | 0.0014 | 0.0014 | 0.0029 | 0.0067 | 0.0071 | 0.0071 | 0.0029 | 0.0018 |

The per-block costs add up to roughly the all-layer cost (0.031 vs 0.035), so layers can be budgeted
independently. Middle layers are 5x more sensitive than the ends, matching their flatter distribution. A shaped
schedule with the same mean keep (0.15 at both ends, 0.35 in layers 16..47) cut KLD from 0.035 to 0.025 on code and
0.118 to 0.079 on prose, but not on wikitext (0.110 vs 0.110). Shaping helps some but is not a step change.

## 3. Skipping before the weights are read

For ffn_down the decision is free because a is known before down runs. To also skip `gate`/`up` rows, the set must be
known before those matmuls. Options tested, all scored on the code text with predictors fitted on the calibration
text (`a_code_pred.csv`, mean over 64 layers; recall = fraction of the true top-K set that the predicted top-K set
contains; energy = share of sum a^2 kept):

| predictor | what it reads | recall @50% | recall @25% | energy @50% | energy @25% |
|---|---|---|---|---|---|
| random | nothing | 0.500 | 0.250 | 0.50 | 0.25 |
| static hot set (mean |a| on calibration) | nothing | 0.538 | 0.326 | 0.69 | 0.47 |
| previous token, same layer | cached a | 0.572 | 0.391 | 0.73 | 0.56 |
| max of previous 4 tokens | cached a | 0.569 | 0.380 | 0.77 | 0.60 |
| 8 nearest calibration tokens by cosine of x | calibration table | 0.553 | 0.357 | 0.73 | 0.55 |
| SimHash 12-bit bucket of x | calibration table | 0.533 | 0.316 | 0.66 | 0.44 |
| rank-128 PCA projection of x through W | factors = 2% of FFN params | 0.556 | 0.363 | 0.67 | 0.48 |
| gate computed in full, |silu(g)| | ffn_gate | 0.696 | 0.505 | 0.93 | 0.79 |
| up computed in full, |u| | ffn_up | 0.787 | 0.657 | 0.95 | 0.81 |

Every predictor that does not read a full projection sits at the level of the static hot set: the predictable part
of the active set is a fixed per-neuron bias, and the token-specific part is not visible from cheap signals.
Temporal reuse in particular is weak: the top-half sets of consecutive tokens overlap 57%, barely above chance.

End to end (code text):

| policy | keep | KLD | top-1 | saves |
|---|---|---|---|---|
| prev token's set | 0.90 | 0.0148 | 98.8% | 10% of down (needs a anyway to refresh) |
| prev token's set | 0.75 | 0.047 | 97.0% | |
| prev token's set | 0.50 | 0.246 | 90.2% | |
| rank-128 PCA predictor, |silu(g^) u^| | 0.75 | 0.087 | 94.0% | 25% of FFN minus predictor |
| rank-128 PCA predictor | 0.50 | 0.271 | 87.7% | |
| up first, then top-k by |u| | 0.75 | 0.0019 | 99.4% | 25% of gate+down = 1.45 GB |
| up first | 0.50 | 0.0190 | 98.6% | 2.9 GB |
| up first | 0.35 | 0.050 | 97.8% | 3.8 GB |
| gate first, top-k by |silu(g)| (CATS style) | 0.75 | 0.0063 | 99.2% | 1.45 GB |
| gate first | 0.50 | 0.057 | 96.2% | 2.9 GB |

**Up-first beats gate-first by 3x in KLD** at keep 0.5 (code 0.019 vs 0.057; prose 0.058 vs 0.144; wiki 0.068 vs
0.201). CATS-style gate thresholding was designed for this family, but in this model |u| carries more of |a| than
|silu(g)|, and its advantage grows with depth (up recall 0.75 in layer 0 to 0.85 in layer 60, gate recall falls from
0.75 to 0.64). Up-first is a legitimate two-phase scheme: read all of `ffn_up`, rank, then read only the kept rows of
`ffn_gate` and kept columns of `ffn_down`. Per byte it is about as good as oracle down skipping at keep 0.75
(0.0019 KLD for 1.45 GB) and worse at 0.5 (0.019 for 2.9 GB, 0.0066 KLD/GB on code but 0.02 on prose/wiki).

### Why SwiGLU resists prediction

1. **The negative half of SiLU matters.** Keeping only neurons with g > 0 (what a ReLU model would compute, and the
   natural "free" sparsity: 58% of neurons in early layers, 88% in late ones) destroys the model: KLD 6.7 (code),
   7.8 (prose), 7.7 (wiki), top-1 agreement 6 to 14%. Replacing SiLU by ReLU outright is as bad (KLD 7.8). Lowering
   the threshold to g > -0.5 still gives KLD 2.2. The neurons with negative gate keep 41% of the energy of a,
   because silu(g) reaches -0.28 and is multiplied by an unbounded u. In a ReLU model those neurons would be exact
   zeros and the sign of g alone would be the active set.
2. **Magnitude comes from the product of two independent projections.** |a| = |silu(g)| |u|: a predictor must get
   both g and u, i.e. two full-rank projections of x. A predictor that sees only one (gate-first, up-first) already
   loses a lot; one that sees neither (static, temporal, hash) is near chance.
3. **x is high-dimensional across texts.** A rank-r linear predictor fitted on 1040 calibration tokens
   (`rank_code.csv`, layers 8/24/40/56) leaves 47 to 71% relative error in g even at rank 1024 and recalls 57 to 60%
   of the top half. Fitted on the test text itself it reaches 0.86 recall at rank 256: within one context, x lives
   in a low-dimensional subspace, but that subspace does not carry over from other text.
   A long calibration settles it (`rank2_code.csv`): x x^T accumulated over 23,204 wikitext tokens (layers
   8/24/40/56), predictor = W projected onto the top-r principal directions. On the code text's layer 8, the top 128
   directions of wikitext capture **9%** of the code tokens' x energy, the top 2048 only 49%. Recall at 50% keep goes
   0.52 (r=64), 0.52 (128), 0.54 (512), 0.56 (1024), 0.61 (2048). A rank-2048 predictor costs 40% of the gate/up
   bytes and still recalls less than reading `ffn_gate` alone. The FFN input is high-dimensional and its subspace
   moves with the content; more calibration data does not fix it. (The same sweep for layers 24/40/56 and the
   data-weighted SVD fit did not finish: the box's numpy uses reference BLAS and one layer of the SVD variant ran
   over two hours. Layer 8 is the only long-calibration data point.)

### The best weight-free predictor: reuse the context's own activations

Point 3 suggests a different predictor: since x_t mostly lies in the span of the same context's recent inputs, and
g = W_gate x is linear, write x_t as a ridge least-squares combination of the previous k inputs and apply the same
coefficients to their cached g and u. No weights are read; the cost is k cached activation pairs per layer
(`pastls.py`, `pastls_*.csv`, layers 8/24/40/56):

| k | x residual | recall @50% | energy @50% | recall @25% | cache per layer (fp16 g,u) |
|---|---|---|---|---|---|
| 16 | 0.60 to 0.81 | 0.58 to 0.64 | 0.76 to 0.83 | 0.40 to 0.51 | 1.1 MB |
| 64 | 0.53 to 0.72 | 0.61 to 0.67 | 0.81 to 0.87 | 0.46 to 0.56 | 4.5 MB |
| 256 | 0.47 to 0.57 | 0.68 to 0.70 | 0.87 to 0.90 | 0.57 to 0.61 | 17.8 MB |

(code text; prose at k=64 gives 0.61 to 0.70.) This is the only cheap predictor that clearly beats the static bias,
and it reaches the level of reading the whole gate matrix (0.70) at k=256. It is still not good enough: gate-first
at that recall cost KLD 0.057 at keep 0.5, and the k=256 cache is 13% of a layer's FFN bytes, which eats most of
what skipping at keep 0.75 would save. It improves with depth (layer 56 best) and with k, so it is a direction for a
model with longer contexts and more repetitive inputs (agent loops re-reading the same files), not a win here.

## 4. Input sparsity everywhere (TEAL style)

The one form of skipping that needs no predictor for every matmul: zero the smallest elements of each matmul's
*input* vector, and skip the matching input columns of the weight. Tested on the FFN input x (gate and up) and
combined with a-sparsity on down (`r_code6`, `r_prose6`):

| x keep | code KLD / top-1 | prose KLD / top-1 | gate+up GB saved | x energy kept |
|---|---|---|---|---|
| 0.75 | 0.0039 / 99.4% | 0.0073 / 97.4% | 1.42 | 99.4% |
| 0.50 | 0.032 / 97.6% | 0.092 / 88.9% | 2.84 | 94.7% |
| 0.35 | 0.113 / 93.0% | 0.418 / 76.8% | 3.69 | 87.0% |
| 0.25 | 0.442 / 84.1% | 1.174 / 63.2% | 4.26 | 78.4% |

x is less heavy-tailed than a (top half holds 94.7% of x energy vs 98.6% of a energy), so it tolerates less:
keep 0.75 is the sweet spot (0.003 to 0.005 KLD/GB).

The costs do **not** add up: x at 0.5 plus a at 0.5 costs the same as x at 0.5 alone (code 0.030 vs 0.032, prose
0.095 vs 0.092), and a at 0.35 on top changes nothing either (0.026 code, 0.114 prose). Once x is sparsified, the
small elements of a carry even less. Down skipping rides along almost for free.

### Spread thin over every matmul input

The attention block's input (`attn_norm` output) feeds `attn_qkv`, `attn_gate`, `attn_q/k/v` and the DeltaNet
alpha/beta projections, about 2.8 GB/token. Same treatment (`r_code8`, `r_wiki8`; keeps are a : x : attention input):

| keep a : x : attn | GB saved | share of 13.4 GB | code KLD / top-1 | wiki KLD / top-1 | KLD per GB (wiki) |
|---|---|---|---|---|---|
| 1 : 1 : 0.75 | 0.70 | 5% | 0.0040 / 99.2% | 0.0070 / 98.2% | 0.010 |
| 1 : 1 : 0.5 | 1.40 | 10% | 0.0174 / 98.2% | 0.0419 / 91.8% | 0.030 |
| 1 : 0.75 : 1 | 1.42 | 11% | 0.0039 / 99.4% | 0.0138 / 96.2% | 0.010 |
| 0.7 : 0.9 : 0.9 | 1.74 | 13% | 0.0017 / 99.2% | 0.0061 / 97.1% | 0.0035 |
| 0.6 : 0.8 : 0.8 | 2.88 | 21% | 0.0044 / 98.8% | 0.0137 / 96.1% | 0.0048 |
| 0.5 : 0.75 : 1 | 2.91 | 22% | 0.0056 / 98.6% | 0.0244 / 93.0% | 0.0084 |
| 0.5 : 0.75 : 0.75 | 3.61 | 27% | 0.0061 / 99.0% | 0.0265 / 93.8% | 0.0073 |
| 0.4 : 0.7 : 0.7 | 4.33 | 32% | 0.0117 / 99.4% | 0.0482 / 90.1% | 0.011 |

This is the main positive result of the lab. Mild sparsity spread over all inputs beats concentrated sparsity:
0.6 : 0.8 : 0.8 removes 21% of the per-token bytes for wiki KLD 0.014, less than the IQ4_XS-vs-Q6_K gap and at
less than half the quant step's cost per GB (0.0048 vs 0.011). 0.4 : 0.7 : 0.7 removes 32% for about the cost of
going from IQ4_XS to IQ3_XXS (+0.036 there for 3.4 GB; +0.048 here for 4.3 GB), so at that depth the two are even.
The reason is the shape of each curve: every input vector's small-magnitude tail is cheap to drop and the cost rises
steeply past about 25 to 30% dropped, so many shallow cuts cost less than a few deep ones.

If decode is 92% weight streaming, these byte cuts bound the speedup at 1.24x (21%) and 1.42x (32%), before any
kernel overheads. Nothing on the CPU or GPU path can collect it with ggml's layout (see blocks below); an engine that
stores weights input-channel-major can.

**Checked (round 2, `round2.md`):**
- *Byte savings do turn into time, for single-token steps, with the input-major layout.* A masked int8 GEMV on the
  real FFN shapes takes 78–82% of the dense time when 79% of the input blocks are kept, and 50–54% at 50%
  (`maskgemv`). In ggml's row layout the same skipping saves nothing (91–100% of the time). Every ggml weight kernel
  is memory-bound at K = 1 on this CPU (65–72 GB/s, round 2 P1), so the CPU side is not compute-bound for a plain
  step, as the lookup lab had suggested. The 1.24x / 1.42x figures stay byte-bound ceilings for K = 1 steps; still
  unmeasured: a real IQ4_XS input-major kernel and the quality of output-axis blocks.
- *They do not survive speculative verification.* A K-token verify pass must read the union of the K tokens'
  kept columns, and consecutive tokens' top sets are close to independent: for the 0.6 : 0.8 : 0.8 config the
  saving falls from 21% (K = 1) to ~7% (K = 2), ~1.3% (K = 4) and ~0% (K ≥ 8). Sharing one set across the K tokens
  at the same budget drops 6× more of a's energy at K = 4. Input sparsity and K-lane verification compete for the
  same passes; they do not stack. A sparse self-drafter is exact but loses to the model's MTP head.

## 5. Free generation on agent prompts

The owner's use is code and tool calls. Free greedy generation with the policy active during decode only (prompt
processed dense), compared with the dense continuation (`g_tool_gen*.csv`, `g_edit_gen*.csv`, scored by
`gen_score.py`):

Tool-call turn (`E_tool`, 2216-token prompt with tool schemas and two earlier tool results, 90-token dense answer):

| policy | first divergence (token) | text similarity | tool-call JSON valid | tool call identical |
|---|---|---|---|---|
| a top 0.75 | 10 | 0.953 | yes | yes |
| a top 0.5 | 10 | 0.953 | yes | yes |
| a top 0.35 | 10 | 0.953 | yes | yes |
| up first 0.75 | 10 | 0.952 | yes | yes |
| up first 0.5 | 7 | 0.931 | yes | yes |
| x 0.75 | 10 | 0.943 | yes | yes |
| a 0.5 : x 0.75 : attn 0.75 | none | 1.000 | yes | yes |

Every run kept the tool call byte-identical. The divergence at token 10 is a near-tie in the prose preamble
("SCHEMA, dataclass" vs "SCHEMA, the dataclass"); the sparsest run happened to land on the dense side of it. This is
one prompt, so it shows the JSON is not fragile, not that it never breaks.

File edit (`B_edit`, a 1.9k-token Python file plus an instruction to add a priority field; the answer re-emits the
updated file, 160 tokens generated): all seven policies above produced the dense run's 160 tokens exactly. The
first 160 tokens of that answer mostly copy the given file, which is the easiest case for a perturbed model (the
copy is strongly attended), so this shows code edits are robust, not that generation in general is.

Pushing further until something changes (`g10_*`):

| policy (a : x : attn keep) | GB saved | tool call | tool preamble | file edit (160 tokens) |
|---|---|---|---|---|
| 0.25 : 1 : 1 | 2.2 | identical | diverges at 7 | diverges at 151 |
| 0.15 : 1 : 1 | 2.5 | valid, different | diverges at 7 | diverges at 151 |
| 0.4 : 0.7 : 0.7 | 4.3 | identical | identical | identical |
| 0.3 : 0.6 : 0.6 | 5.5 (41%) | identical | diverges at 7 | identical |

- Concentrated down sparsity breaks first. At a 0.15 the tool call is still valid JSON and a correct edit, but it
  quotes a longer `old_string` (one more line of context), so it is no longer the dense call.
- The file edit diverges at token 151, exactly where the dense run inserts the requested `priority` column; the
  sparse run keeps copying the original file instead. Copying survives sparsity; the decision tokens are what move.
- Spreading the same or more skipping over all three inputs (0.4 : 0.7 : 0.7 and 0.3 : 0.6 : 0.6) kept both agent
  outputs identical at 32% and 41% of per-token bytes skipped. **Corrected (round 1):** at 41% the tool
  preamble diverges at token 7 (table above); the call itself matched. Identical outputs hold at 32% only. That matches the teacher-forced frontier: thin and
  wide beats deep and narrow. Two prompts are not a quality claim; the next check is a larger set of agent turns
  with exact-match and JSON-validity counts, and KLD for the 41% point.

## What it means for the FPGA engine

- **Make input top-k a standard stage of the engine.** The host already sends the input vector for every matmul it
  offloads. The FPGA keeps the top-k elements by magnitude (a partial sort over 5120 or 17408 values, or a threshold
  from a small histogram of the previous vector, both cheap in fabric and fixed-latency) and fetches only those
  weight columns. This needs weights stored input-channel-major: one input channel of `ffn_gate` is 17408 weights
  (about 9.2 KB at IQ4_XS), one neuron's column of `ffn_down` is 5120 weights (2.7 KB). Both are long DDR bursts, so
  skipping does not cost burst efficiency. Quant blocks must then run along the output dimension, which means
  re-quantizing; the quality of IQ4_XS-style blocks along that axis has to be measured before relying on it.
- **Top-k or a fixed threshold?** A per-layer absolute threshold calibrated offline (`thresh.py`,
  `thresh_code.csv`) avoids the sort but makes the work per token vary: for a target of 50% of a, the kept share
  ranges 34 to 58% between the 5th and 95th percentile token, and the per-layer means drift from 38 to 52% between
  texts; energy kept is a little lower than top-k at the same mean (0.977 at 46% vs 0.987 at 50%). For x at 75% the
  spread is narrower (66 to 80%). Top-k gives fixed work per vector, which is what a pipelined engine wants; a
  threshold taken from the previous token's k-th value would be a cheap middle ground (untested).
- **What it buys on this board.** At 0.6 : 0.8 : 0.8 the FPGA reads about 21% fewer bytes for the same work, so its
  9 GB/s acts like about 11.5 GB/s of dense weights; for an FPGA slice that is mostly `ffn_down` at keep 0.5, like
  18 GB/s. The README estimates a dense FPGA can take about 1.7 GB/token at balance (13 to 15% faster decode). With
  down at keep 0.5 the balance point is about 3 GB, all of `ffn_down`.
- **The next bottleneck is FPGA DDR capacity, not bandwidth.** The board has 2 GB. With sparse reads, 2 GB of slices
  need only about 1 to 1.6 GB of reads per token, so at 9 GB/s the FPGA finishes early and idles. From there the
  useful moves are: pick the tensors with the highest skippable fraction for the FPGA (down first, then gate/up),
  put more bytes per GB of DDR in it with a denser quant decoded in fabric (the README's trellis idea), or a board
  with more DDR. Sparsity and denser quants stack, so the FPGA's capacity, not its link, decides how much it helps.
- **The host side could use the same trick only with new kernels.** A CPU kernel over input-channel-major weights
  with a gathered index list is possible (it is a sparse-times-dense product), but its memory access becomes 5120 or
  17408 independent streams per matrix instead of one, which CPUs prefetch poorly. Untested; the block test shows
  the stock layout cannot be made to work by permuting neurons.
- **Up-first two-phase FFN** fits an engine that holds a whole layer's FFN: read `up` fully, rank |u|, then only kept
  rows of `gate` and kept columns of `down`. At keep 0.75 it matches oracle down skipping per byte. Input sparsity
  is simpler and does as well, so this is a second choice.
- **Do not build a Deja Vu predictor for this model.**

## What would change the picture (and what to try next)

- **A ReLU-fied model** (ProSparse / TurboSparse-style fine-tune with ReLU or dReLU). The sign test shows the
  potential: 58 to 88% of neurons per layer would be exact zeros and the active set would be the sign of g, which is
  much easier to predict than a magnitude ranking. This model breaks without fine-tuning (KLD 7.8), so it needs a
  training run, which is not for this box. If such a checkpoint of a model this size appears, rerun section 3: that
  is where predictors (and skipping gate/up rows, not just columns) would come back.
- **A cheaper in-context predictor.** The least-squares reuse of recent activations is the only weight-free signal
  that beat the static bias, and it improves with k and depth. It gets cheaper if the cache is compressed (the g, u
  of recent tokens are themselves low-rank within a context, see the in-sample rank result) or shared between
  layers. Worth revisiting for long agent sessions where the same files are re-read many times.
- **Requantization along the output axis.** The FPGA layout needs quant blocks along the other dimension. Measure
  KLD of IQ4_XS-style blocks along n_out vs n_in before building anything (it is a quantize-and-compare job, no
  hardware). If it costs, input-channel sparsity would need a format whose blocks can be skipped independently, for
  example blocks of 32 input channels spanning all outputs, which then reintroduces the block-granularity problem.
- **Measure the top-k unit's effect on the FPGA pipeline.** The current FPGA design streams rows; an input-skip
  design streams columns and accumulates into a 5120- or 17408-wide output buffer in BRAM/URAM (the full output
  vector must live on chip: 17408 fp32 = 68 KB, fine). This is a different dataflow from M1 and should be simulated.
- **Block-structured sparsity for the CPU path does not work by permutation alone.** ggml stores `ffn_down` rows
  along n_ff in quant blocks, so the CPU saves bytes only if whole blocks of consecutive neurons drop. Choosing whole
  blocks per token (`blocks.py`, `blocks_code.csv`, 6 layers) keeps far less energy than choosing neurons: at keep
  0.5, 0.989 for single neurons, 0.84 for blocks of 32 and 0.75 for blocks of 256 in stock order. Sorting neurons by
  calibration hotness (0.86 / 0.81) or by co-activation (0.85 / 0.79) recovers only 1 to 6 points. 0.85 energy is the
  level where KLD was 0.05 to 0.2 above, so block skipping is not viable; neuron granularity, and therefore a
  neuron-major layout, is required. That is an argument for doing this in the FPGA, where the layout is ours.
- **Per-layer and per-token budgets.** Middle layers are 5x more sensitive than the ends and code tolerates 2 to 3x
  more than prose. A shaped schedule helped on code and prose but not on wikitext; a budget driven by the model's
  own confidence (entropy of the previous token) is untested.
- **The remaining matmul inputs.** `ssm_out` and `attn_output` (1.1 GB/token) and the output head were not touched
  here; their inputs are known at matmul time too.

## Notes on method and caveats

- Teacher forcing on ~520-token texts; KLD differences under about 0.003 are noise between configs (for example
  the a 0.35 + x 0.5 run came out below a 0.5 + x 0.5).
- The quant KLD table is against Q6_K on 20k wikitext tokens; the sparsity KLDs are against dense IQ4_XS on 667
  wikitext tokens. Same scale, not the same experiment.
- Every policy here zeroes values; an engine that skips reads computes the same result up to summation order.
- No timing was taken. All speed numbers are byte-count bounds.
- The box's numpy uses reference BLAS (no OpenBLAS), which made the offline linear algebra slow; installing a
  faster numpy was not done.

## Reproduce

All under `~/lab/ffn-sparsity` on the box; scripts in `tools/ffn-sparsity/`:
`gentexts.sh` (texts), `build.sh` (tool), `run.sh` and `batch*.sh` (model runs, each inside the
`flock /tmp/llm.lock sudo systemd-run ... MemoryMax=22G` wrapper), `weights.py` (byte table, column norms, low-rank
factors), `analyze.py` (distributions, offline predictors), `ranksweep.py` / `ranksweep2.py` (rank and calibration
sweeps), `pastls.py` (in-context reuse predictor), `blocks.py` (block granularity), `gen_score.py` (generation
checks). `ffnsparse` modes: teacher-forced sweep (default), `FS_GEN=n` free generation, `FS_COV=dir` covariance
calibration, `FS_DUMP=dir` activation dumps. Raw CSVs in `data/ffn-sparsity/` (':' in config names replaced by
'_' in file names).
