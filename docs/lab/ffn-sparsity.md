# Lab: doing less by skipping FFN weights (activation sparsity in a SwiGLU model)

Question: during real decoding of Qwen3.8-27B, how many FFN neurons can be skipped per token, which weight bytes
does that save, can the skipped set be known *before* the weights are read, and what does it cost in quality?

Short answer, measured below:

- **Post-hoc skipping is real and cheap.** Zeroing the smallest half of the SwiGLU output `a = silu(gate)*up` in
  every layer (so half of `ffn_down`'s input columns are never read) costs KLD 0.004 to 0.015 depending on the text,
  less than the IQ4_XS-vs-Q6_K quant gap (0.019 on wikitext). Keeping 35% costs 0.015 to 0.047.
- **The same trick on the FFN input** (TEAL style: drop the smallest `|x|` before `gate`/`up`) works at mild levels:
  keeping 75% of `x` costs KLD 0.004 to 0.007 and saves a quarter of `gate`+`up` bytes.
- **Predicting the active set without reading the weights does not work in this model.** Temporal reuse (token t-1's
  set), a static "hot neuron" set, k-NN and SimHash lookups on the layer input, and rank-128 low-rank predictors all
  recall 53 to 57% of the top-half set, against 50% for a random guess. End to end, a rank-128 predictor keeping half
  the neurons costs KLD 0.27 (70x the oracle). The reasons are structural to SwiGLU, see "Why SwiGLU resists
  prediction".
- **Byte accounting is the catch for this project:** skipping a neuron saves bytes only if the weights are stored
  neuron-major (for `ffn_down`) or input-channel-major (for `gate`/`up` input sparsity). ggml's layout is the
  opposite in both cases. An FPGA that owns its DDR layout can choose; the host CPU path cannot without new
  kernels and re-quantization along the other axis.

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
   [LONG CALIBRATION RESULT GOES HERE]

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

## 5. Free generation on agent prompts

[BATCH 9 TABLE]

## What it means for the FPGA engine

- **Down sparsity is a natural FPGA feature.** The host already sends the activation vector; for `ffn_down` that
  vector is a. The FPGA can take the top-k (a bitonic partial sort or a threshold from a running histogram is cheap
  in fabric) and fetch only those columns. This needs `ffn_down` stored neuron-major: one neuron's column is
  5120 weights, 2720 bytes at IQ4_XS, a good DDR burst. Re-quantizing with blocks along the output dimension is
  required (ggml blocks run along the input dimension) and its quality cost must be measured.
- **What it buys:** at keep 0.5 the FPGA's effective bandwidth on down doubles. With 9 GB/s of FPGA DDR that turns
  into 18 GB/s of dense-equivalent weights. The balance point of a split moves: with the host at about 63 GB/s
  effective, a dense FPGA can take about 1.7 GB/token (the README's 13 to 15%); a 50%-sparse down slice could take
  about 3 GB, i.e. all of `ffn_down`. **The next bottleneck is then FPGA DDR capacity (2 GB on this board), not its
  bandwidth**: 2 GB of down slices at keep 0.5 need only 1 GB/token of reads, so the link and fabric idle half the
  time. Options that follow: put denser-but-smaller tensors next to it (gate/up slices with x-sparsity at 0.75),
  or a board with more DDR.
- **Input-channel layout for gate/up** makes TEAL-style x sparsity work in the same engine: send x, the FPGA skips
  the columns for the smallest |x|. At keep 0.75 that is 25% fewer bytes for 0.004 to 0.007 KLD.
- **Up-first two-phase FFN** is the most bytes for the quality if a slice holds a whole layer's FFN: read `up`
  fully, rank |u|, read only kept rows of `gate` and kept columns of `down`. Needs the whole layer on one device
  (the ranking spans all 17408 neurons) and a round trip inside the FPGA only.
- **Do not build a Deja Vu predictor for this model.** Every cheap predictor sits at the static-bias level.

## What would change the picture

- **A ReLU-fied model** (ProSparse/TurboSparse-style fine-tune with ReLU or dReLU): the sign test above shows the
  potential, 58 to 88% of neurons per layer would be exact zeros, and the active set becomes the sign of g, which a
  low-rank predictor can learn far better than magnitudes. This model breaks without fine-tuning (KLD 7.8), so it
  needs a training run, which is outside this box.
- **More calibration data for linear predictors**: section 3 shows the in-context subspace is small; whether a
  population subspace exists is the open question tested by the long calibration run.
- **Block-structured sparsity for the CPU path does not work by permutation alone.** ggml stores `ffn_down` rows
  along n_ff in quant blocks, so the CPU saves bytes only if whole blocks of consecutive neurons drop. Choosing whole
  blocks per token (`blocks.py`, `blocks_code.csv`, 6 layers) keeps far less energy than choosing neurons: at keep
  0.5, 0.989 for single neurons, 0.84 for blocks of 32 and 0.75 for blocks of 256 in stock order. Sorting neurons by
  calibration hotness (0.86 / 0.81) or by co-activation (0.85 / 0.79) recovers only 1 to 6 points. 0.85 energy is the
  level where KLD was 0.05 to 0.2 above, so block skipping is not viable; neuron granularity, and therefore a
  neuron-major layout, is required. That is an argument for doing this in the FPGA, where the layout is ours.
- **Quality bar per use**: code tolerates 2 to 3x more sparsity than prose for the same KLD; an adaptive keep driven
  by the model's own confidence (entropy of the previous token) could spend density where it matters.

## Reproduce

All under `~/lab/ffn-sparsity` on the box; scripts in `tools/ffn-sparsity/`:
`gentexts.sh` (texts), `build.sh` (tool), `run.sh` and `batch*.sh` (model runs, each inside the
`flock /tmp/llm.lock sudo systemd-run ... MemoryMax=22G` wrapper), `weights.py` (byte table, column norms, low-rank
factors), `analyze.py` (distributions, offline predictors), `ranksweep*.py`, `pastls.py`. Raw CSVs in
`data/ffn-sparsity/`.
