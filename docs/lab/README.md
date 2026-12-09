# Lab notebooks: index and synthesis

This folder is the lab notebook for the FPGA weight engine. Each notebook is one line of questioning, run on the
test box (i7-12700, RTX 3050 6 GB, Qwen3.8-27B in the UD-IQ4_XS quant mix, the fork's llama.cpp). Raw data is under
`data/<lab>/`, tools under `tools/` and `hashing/`. Read `OWNER-NOTES.md` before benchmarking: the model is for code
authoring and tool calls, and quality comes before speed.

## Notebooks

| Notebook | Question |
|---|---|
| [lookup.md](lookup.md) | Can the model do less by copying text that is already in the context (n-gram drafting), alone and chained with MTP? What would a weight engine that verifies K tokens per pass be worth? |
| [ffn-sparsity.md](ffn-sparsity.md) | Can whole weight columns be skipped because their activation is tiny, and at what quality cost? |
| [hashing.md](hashing.md) | Can hashing, lookup tables or associative tricks make the system read less, and is any of it FPGA work? |
| [round2.md](round2.md) | Cross-lab checks of the first claims, and what sets the cost of verifying K tokens on this CPU. |

Each notebook opens with a short answer. Corrections from later rounds are marked in place and point to where the
new measurement lives. Numbers on this box carry roughly a one-in-six run-to-run spread between sessions, so
differences of about ten percent or less are noise unless they come from one paired run.

## What we learned

1. **The idea the whole project rests on holds: decode is reading weights.** A plain token reads all the weights
   once. Every trick that pays does one of two things: it reads fewer bytes, or it gets more tokens out of one read.

2. **"More tokens per read" (speculative decoding) is the bigger lever, and the box was blocking it in software.**
   Drafts are good: MTP's guesses are right most of the time on code, and copying from the context is nearly free.
   What was missing was cheap *checking*. Checking three tokens at once cost more than two plain steps, because the
   CPU's matmul kernel decodes every compressed weight block again for every extra token. So MTP was a wash.
   - A "decode once, multiply many" CPU kernel (written in the lookup lab, bit-identical output) made checking
     three tokens cost about one and a half plain steps, and MTP became **about twice as fast as plain** on code
     and tool calls. In a cached multi-turn agent session, end to end with prefill, the gain measured was smaller:
     about one fifth faster.
   - The worst offenders were the low-bit tensors the "UD" quant mix puts in (IQ3 and IQ2 types). They are slow
     even for a single token and very slow per extra token.
   - The weight *format* matters as much as hardware. Plain K-quants (Q4_K, Q6_K) check extra tokens much more
     cheaply than IQ types on this CPU. A pure Q4_K file was faster for plain decode too, at a modest quality cost.

3. **Copying from the context is a huge win for exactly one job: printing back a file that is already in the
   context** (edit-and-reprint). Run over a whole file, the best chain (n-gram drafting first, MTP for the gaps)
   was about four and a half times faster than plain, with identical output on the edit prompt. For new code,
   tests, prose and tool calls the next tokens are simply not in the context, and even a perfect copier gains
   little. A drafting corpus built from outside text added almost nothing.

4. **Skipping weights by activation size works, but only in one form, and it fights with speculation.**
   - The working form is *input sparsity*: drop the smallest entries of each matmul's input and skip those weight
     columns. No predictor is needed. Spread thinly, it saves about a fifth of the bytes for a quality cost of about
     half the gap between IQ4_XS and Q6_K, which is cheaper per byte than dropping a quant step.
   - Predicting which neurons will be active before reading the weights (Deja Vu style) does not work on this
     SwiGLU model: the predictors were barely better than chance. A model fine-tuned to ReLU would change that.
   - The savings exist only if weights are stored column-major. ggml's layout cannot collect them on the CPU; an
     FPGA that owns its DDR layout could.
   - When several tokens are checked in one pass, each token wants different columns. At two tokens the saving
     shrinks to about a third of itself, and at four it is gone. **Sparsity helps plain steps only.**

5. **Hashing is not where the FPGA helps.** Every lookup-style idea tested was either already free on the CPU
   (n-gram lookup takes microseconds against hundreds of milliseconds per token), not accurate enough (sign hashing
   of keys, hashed FFN signatures, exact output-head pruning), or found nothing to deduplicate (weights). The one
   index that works, a small low-rank projection of the attention keys, has to run on the current token's query,
   so it sits on the critical path, and the FPGA's memory is the slowest in the box. The selector RTL itself was
   easy: it passed simulation and closed timing at 333 MHz in under a thousand LUTs. Fabric area never limited
   lookup work; memory bandwidth and latency did.

6. **At long context the bottleneck moves to attention, but that is a placement and kernel problem.** With
   attention on the CPU, decode at 32k context fell to well under half its short-context speed, because ggml's CPU
   attention walks every key six times (once per query head in a group). With attention, DeltaNet and the KV cache
   on the GPU and the FFN on the CPU, decode stays flat out to 8k. That placement is the recommended common
   baseline.

7. **Bottlenecks did chain, as expected.** Slow checking hid good drafts; fixing the kernel exposed the IQ3/IQ2
   tensors; fixing those exposes per-token attention and the remaining plain steps. Long context hid a kernel
   problem behind a "bytes" story. Results that looked negative earlier (MTP, short n-gram keys, sparsity in verify
   passes) each have a named condition under which they flip.

## What pays now (software only, no FPGA)

- **n-gram drafting chained with MTP** for agent edit turns that reprint a file: about four times faster over a
  whole file, output identical on the edit prompt. Settings and measurements: `lookup.md`, "Recommended config".
- **Decode-once CPU kernels** for the K-token check (`GGML_KCOL`, IQ4_XS, IQ3_XXS, IQ3_S): MTP about twice as
  fast on code and tool calls, bit-identical output. Not yet upstreamed into the fork.
- **Placement:** attention, DeltaNet state and KV on the GPU, FFN on the CPU. The fastest plain decode measured
  (5.03 tok/s at short context with the output head also on the GPU, which runs out of GPU memory at 8k).
- **Small fixes:** lower `GGML_OP_OFFLOAD_MIN_BATCH` from 32 (big verify batches stream weights over PCIe at a
  flat cost); split the single-threaded recurrent-state copy (`GET_ROWS`, a few percent); fix `ngram-cache`, which
  keeps stale state across requests and is slower than plain because of it.

## What does not pay yet, and what would have to change

| Idea | Why not now | What would flip it |
|---|---|---|
| Short n-gram keys (2-4 tokens) | Fire on accidental matches, mostly wrong | A verifier whose cost barely grows with K |
| MTP on the stock fork | Checking 3 tokens costs over 2 plain steps | Done in the lab with decode-once kernels; needs to land in the fork |
| Recurrent snapshots for long rejected drafts | About 7 GB of snapshots, does not fit in VRAM | A recurrence-only replay that keeps per-token DeltaNet inputs |
| Neuron prediction (Deja Vu) | SwiGLU spreads energy; predictors near chance | A ReLU-fied fine-tune of the model |
| Input sparsity in verify passes | Each token keeps different columns | Only for plain (single-token) steps; choose per step |
| Sparsity on the CPU | Row layout cannot skip columns | Column-major weights (FPGA DDR, or a relaid CPU copy) |
| KV index on the FPGA | Must use the current query; FPGA DDR is slowest | Batch serving, where one sequence's scan overlaps another's compute |
| Output-head pruning | Misses the true top token a few percent of the time | Only on the MTP draft side, where checking stays exact (untested) |
| Corpus-prior drafting | Next tokens are not in a generic corpus | A large user-specific corpus plus a flat verifier, and it still competes with MTP |
| Prefix / KV hashing | Saves prefill seconds, not decode bytes | Belongs in host RAM or NVMe, not the FPGA's 2 GB |

## Ranked next bottlenecks

1. **The remaining per-column cost on the CPU.** The decode-once kernels cover three quant types. The rest of the
   mix (Q4_K, Q5_K, Q3_K, IQ2 types) still re-decodes per column, and ggml's tiled kernel switches in at 8 columns
   with a high fixed cost. Finish the kernels, move the switch point, re-run the simulator with the new costs.
2. **Plain steps that remain.** Once checking is cheap, the tokens nobody guessed set the speed. On edits a small
   share of the tokens took over a third of the time. That needs a confidence gate between n-gram and MTP, and
   possibly checking both drafts in one pass.
3. **Per-token work that is not weights**: attention over the KV cache for each checked token, the DeltaNet
   recurrence across the K tokens, and the output head with its argmax over the whole vocabulary. At 32k context
   with CPU attention, each extra checked token costs more than a whole plain step at short context.
4. **Long-context CPU attention**, if the KV cache stays on the CPU: a GQA-grouped kernel (each key read once for
   its six query heads) is an exact gain of more than two times; quantized KV should be allowed on that path.
5. **The FPGA's own memory.** Its DDR4 delivers about a seventh of host bandwidth and holds 2 GB. With sparse
   reads it would idle, so capacity, not bandwidth, limits what it can contribute.

## Proposals for the FPGA engine design

1. **K-vector verification lanes.** Accept 8 to 16 activation vectors per weight pass, so one read of the FPGA's
   rows serves every token being checked. This is the structure that made the CPU win in software, and it fits the
   XCKU5P's DSP budget. It only pays if the CPU side is equally flat (proposal 1 of the bottleneck list) and if
   attention is shared across the K queries or lives on the GPU.
2. **Grow the FPGA's share during verify passes.** At K above 1 the CPU, not the FPGA, sets the pass time, so the
   row split between CPU and FPGA should depend on K.
3. **Column-major weight layout with an on-chip accumulator,** so the FPGA can skip input columns on plain steps.
   Put the most skippable tensors (`ffn_down` first) on the FPGA. Needs a fixed-latency top-k unit (preferred over
   a fixed threshold, which swings too much per token) and an output vector held on chip. Before building: measure
   the quality of requantizing with blocks along the output axis.
4. **Do not put a sparsity predictor on the FPGA** for this model. Use input sparsity, which needs no predictor,
   and switch it off in multi-token passes.
5. **Do not put LSH or a KV index on the FPGA** for single-sequence decode. The selector is cheap in fabric but
   sits on the critical path behind the slowest memory. Revisit for batched serving, or as a split-K share of
   attention once the CPU attention kernel is bandwidth-bound rather than compute-bound.
6. **Pick the weight format with the engine in mind.** The FPGA's dequantizer and the CPU's per-column cost both
   favour simple block formats (Q4_K-like) over the IQ3/IQ2 types; a format both sides decode cheaply is worth
   a small quality cost, measured as KLD against the same Q6_K reference.

## Before any of this is pushed

Several earlier commits on this branch still contain home-directory paths in CSV files (HEAD is clean), and
commit 854e870 (masked GEMV) also picked up the lookup lab's data files under its message. History was not
rewritten. The owner decides whether to squash or rewrite before a push.
