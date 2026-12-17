# Lab: hashing, lookup and associative tricks — can the FPGA make the system read less?

Question from the owner: is there hashing-like work the FPGA can do? This lab looked for anything that removes
memory reads per decoded token (hashing, LSH, n-gram lookup, Bloom filters, dedup), measured each idea on this
model and box, then asked whether the FPGA is the right place to run it.

Code: `docs/lab/hashing/` (dump tool, analysis scripts, RTL sketch). Data: `docs/lab/data/hashing/`.
Everything below is measured unless marked *estimate*.

## Short answer

1. **Biggest finding (not hashing):** past a few thousand tokens of context, CPU decode is held back by the
   *attention kernel's compute*, not by KV bytes.
   - Measured on IQ4_XS, `-ngl 12`, 8 threads, f16 KV: 3.32–3.48 tok/s at depth 0, 2.70–2.77 at 8k and 1.43 at
     32k.
   - The node profile at 8k: `FLASH_ATTN_EXT` takes 68.5 ms per token (5.3 ms in each of the 13 CPU
     full-attention layers). Reading those KV bytes would take 7 ms at 62 GB/s, so the kernel runs at about a
     tenth of its byte bound.
   - Consistent with that: 16 threads beat 8 at 8k (3.07 vs 2.70 tok/s), and a q8_0 KV cache is *slower* than f16
     (2.57 tok/s), because the CPU split-KV decode path only takes f16/f32.
2. **The best lookup idea is a low-rank key index that picks which keys to attend to.** It attacks that
   bottleneck: it cuts key visits 4–7×, as well as bytes.
   - The index is a 32-dimension int8 projection of each key (34 B per key-head, 3% of the f16 KV bytes). It finds
     the keys that matter nearly as well as exact scores: union rows read 21.5%, softmax mass 0.95, about 4%
     error in each head's output.
   - Random-hyperplane hashing (SimHash) and sign codes are much worse at every size tried.
   - Measured on real tensors with a C++ kernel model: one layer at 30k keys takes 31.7 ms with the ggml-shaped
     dense kernel, 13.8 ms with a GQA-grouped dense kernel (exact) and 6.2 ms sparse (5.1× faster; 5.8% head error
     on layer 31). *Estimate* for decode at 32k: 1.43 → ~2.1 tok/s grouped, ~2.6 tok/s sparse.
3. **The FPGA cannot run the index.**
   - Selection must use the current token's query: choosing with the previous token's query raises the
     head-output error from 4.3% to 10.7%. So the scan sits on the serial critical path of every full-attention
     layer.
   - A serial scan on the FPGA's DDR4 (~9 GB/s) is about 7× slower than on host memory, and the CPU does the scan
     in about a millisecond per token at 32k.
   - The fabric itself is no problem: a 4-key-per-clock Hamming selector closes timing at 333 MHz in 763 LUTs.
4. **The other hashing and lookup ideas measured near zero:**
   - n-gram lookup: 0.6 ms at 2M tokens with a linear scan, 30–70 ns with a hash table, against ~300 ms per
     token.
   - FFN input signatures: nearest-neighbour cosine is only 0.27–0.50, and hash predictors lose to a fixed hot
     set.
   - Weight dedup: no duplicate blocks.
   - Prefix dedup: saves prefill time, not decode bytes, and belongs in host RAM.
   - Bloom filters: nothing to gate.
5. **lm_head pruning is lossy** (top-1 hit 97–99% at 13–17% of the rows), so it is unusable for exact output. It
   is usable on the *draft* side of MTP, where verification stays exact:
   - Restricting the draft's lm_head to tokens seen in the context plus the first 32k ids reads 13% of the rows
     and keeps top-1 97% of the time, with no index at all.
   - With 2 MTP drafts per step that saves ~1.5 GB of the ~15.6 GB read per step (*estimate*).
   - **Caveats (round 1 review, not re-measured):** the 97% was measured on the target's final hidden states at
     256 teacher-forced prompt positions, not on MTP-head outputs or generated text, and special tokens were
     excluded although agent turns emit them (`<tool_call>`, `<|im_end|>`). On this box the draft step is not
     what limits MTP: the lookup lab's round 1 shows a 3-token MTP step is bound by the CPU's per-column matmul
     work, and with decode-once kernels MTP reaches 1.75–2.1x without touching the draft head. The restriction
     was not implemented; its speed gain here is unproven.
6. **The pattern behind all of this:** the FPGA helps only with work that can run *alongside* the CPU inside one
   operation (row split of weights, or a split-K share of attention). A serial lookup in front of the next
   operation must be fast, and the FPGA's memory is the slowest in the box.

## Setup

- Model: Qwen3.8-27B UD-IQ4_XS (`qwen35` arch). It has 64 blocks plus one MTP block. Every 4th block (3, 7, …, 63)
  is full attention with 24 query heads and 4 KV heads of dimension 256 (GQA, 6 query heads per KV head). The other
  48 blocks are Gated DeltaNet (48 heads, 128×128 f32 state). The FFN is SwiGLU (5,120 → 17,408). The vocabulary
  has 248,320 tokens.
- Bytes read per decode token by the main path (blocks 0–63 plus output.weight, from the GGUF): **13.44 GB**. 62 GB/s
  ÷ 13.44 GB = 4.6 tok/s, which matches the measured ~4.7 tok/s baseline, so decode really is a byte stream. **Corrected (round 1, lookup.md):** 4.7 is not reproduced by any config tried; llama-bench tg64 gives 4.45 at depth 0 and 4.1–4.3 at depth 2k, server runs ~4.0. The byte-stream conclusion stands (4.6 predicted vs 4.45 measured).
- Real tensors: `dumpqk` (in `hashing/dumpqk.cpp`) hooks the ggml eval callback. It prefills a 30,488-token code prompt
  made of four llama.cpp source files plus a question about them (an agent-style "here is the repo, answer"
  prompt; see `OWNER-NOTES.md`). It dumps post-RoPE K and V of all 16 full-attention layers for every token, Q
  for the last 256 tokens, FFN input and SwiGLU output for layers 11/31/51, and the final hidden state. The
  prefill ran at 173–195 tok/s (IQ4_XS, `-ngl 12`, f16 KV).
- Analysis ran in numpy off the box. **Gotcha:** the distro numpy on the analysis machine is linked to the reference
  CBLAS (1 GFLOPS); a venv with the wheel's OpenBLAS was 75× faster. Check `np.show_config()` before blaming the
  algorithm.

## Byte budget per decoded token (`data/hashing/budget.csv`)

KV per token over the 16 full-attention layers: f16 64 KiB, q8_0 34 KiB, q4_0 18 KiB. The DeltaNet state is
151 MB, read and written every token (302 MB, about 2% of traffic, independent of context).

| context | KV f16 | KV q8_0 | KV share of bytes (f16 / q8_0) | tok/s at 62 GB/s (f16 / q8_0) |
|---|---|---|---|---|
| 8k | 0.54 GB | 0.29 GB | 3.8% / 2.0% | 4.34 / 4.42 |
| 32k | 2.15 GB | 1.14 GB | 13.5% / 7.7% | 3.90 / 4.16 |
| 128k | 8.59 GB | 4.56 GB | 38.5% / 24.9% | 2.78 / 3.39 |
| 256k | 17.2 GB | 9.1 GB | 55.6% / 39.9% | (f16 does not fit in 32 GB with the model) |

### Measured: decode vs depth (`data/hashing/tg_depth.csv`, `decode_depth_variants.csv`, `decode_profile_depth.txt`)

| config (IQ4_XS, fa on, f16 KV unless noted) | depth 0 | 8k | 32k |
|---|---|---|---|
| `-ngl 12 -t 8`, llama-bench `-n 32 -r 2` | 3.48 | 2.77 | 1.43 |
| `-ngl 12 -t 8`, `-n 16 -r 1` (profiled run) | 3.32 | 2.70 | |
| `-ngl 12 -t 16` | | 3.07 | |
| `-ngl 12 -t 8`, q8_0 KV | | 2.57 | |
| `-ngl 0 -t 8` | 2.61 | 2.21 | |

**Round 2 (`round2.md`):** the thread and KV-type rows above are single samples (`-r 1`) taken while other labs'
CPU jobs ran, and the planned idle-box repeat (`-d 8192 -n 32 -r 3 -t 8,16 -ctk/-ctv f16,q8_0`, plus 32k) did not
run before the box was reclaimed, so "16 threads beat 8" and "q8_0 is slower than f16" remain unconfirmed. Two
things were measured: the `-ngl 0 -t 8` depth-0 row was taken under load (idle box, same flags, q8_0 KV:
3.61–3.63 tok/s, not 2.61); and keeping every attention/DeltaNet layer and its KV on the GPU with only the FFN on
the CPU gives 4.4–4.6 tok/s at 8k (lookup's `pp_p2.csv`), so in that layout CPU attention is off the decode path
and the depth penalty in this table largely disappears up to 8k (32k not measured).

The byte model predicts 3.48 → 3.40 (8k) → 3.17 (32k) for this split; the measured drop is about 10× larger.
- Per-node CPU profile (`GGML_CPU_NODE_PROFILE`, thread-0 wall time, averaged over 16 decode steps): at depth 0
  `MUL_MAT` is 245 of 276 ms. At 8k, `FLASH_ATTN_EXT` adds 68.5 ms (5.1–5.4 ms per layer, all 13 CPU
  full-attention layers alike) and nothing else changes.
- The CPU decode path (ggml `ops.cpp`, split-KV) splits the keys across threads and runs each of the 24 query heads
  over its thread's key chunk on its own. Every K/V row is therefore visited 6 times (once per query head of its
  GQA group), each visit doing an f16 dot, an `expf` and a 256-wide f16→f32 axpy. That is about 200 ns per
  key-visit per thread: per-key work, not bandwidth.
- **Consequence:** at depth, the levers are fewer key visits (sparse selection) and cheaper visits (GQA-grouped
  kernel, which lets K/V rows be read once per group). Both come before any FPGA question. Also: `GET_ROWS` costs
  12.5 ms per token even at depth 0, which is worth a look by the profile lab.

**So:** below ~16k context, KV tricks cannot gain more than a few percent; weights dominate. Agent sessions with
long tool transcripts reach 32k–128k, and there KV becomes the second-largest consumer.

## Idea 1: sparse KV reads for the 16 full-attention layers (LSH and friends)

Script: `hashing/kv_lsh.py`, `kv_stale.py` and `kv_lowrank.py`. Results: `data/hashing/kv_select_summary.csv`,
`kv_stale_summary.csv`, `kv_lowrank_summary.csv` and `kv_select_per_layer.txt`, plus the raw rows in
`kv_select_raw.csv.gz`.

Method: 16 layers × 4 KV heads × 32 query positions from the end of the 30k-token prompt; exact causal attention as
reference. Each strategy picks a fraction of keys *per query head*. Memory has to fetch the **union over the 6
query heads that share a KV head**, so "rows read" below is that union. Mass is the true softmax mass the selection
covers. Error is ‖o_sel − o‖/‖o‖ of the head output, where o_sel uses only the selected keys, renormalised (error is
computed per query head on its own selection, so it is slightly pessimistic for a union read). Every non-oracle
strategy also keeps the 4 sink tokens and the 64 most recent keys.

### How sparse is attention here at all (oracle)

| per-head budget | rows read (union of 6 heads) | mass | head-output error |
|---|---|---|---|
| 1% | 3.0% | 0.84 | 10.8% |
| 2% | 5.8% | 0.88 | 7.5% |
| 5% | 13.5% | 0.93 | 4.2% |
| 10% | 24.5% | 0.96 | 2.4% |
| 20% | 42.2% | 0.98 | 1.1% |

- **GQA costs a factor of about 2.7.** The 6 query heads of one KV head look at different keys, so the union is
  ~2.7× each head's own set. Any sparse-KV scheme for this model pays that, hashing or not.
- **Attention is not local.** Sink plus recent window ("StreamingLLM") reading 10% of keys keeps only 0.66 of the
  mass (28% error). In code, attention jumps back to definitions.
- Per layer (`kv_select_per_layer.txt`): the middle layers (19–51) are the sparsest (1% per head covers 0.87–0.89
  mass); the first two and last three full-attention layers are the most diffuse. Layer 55 is the hardest (18.6%
  error at 1%).

### Which index finds those keys (bytes = index + rows, as a fraction of reading all f16 K+V)

| index (bytes per key-head) | per-head budget | rows read | mass | error | total bytes vs f16 KV |
|---|---|---|---|---|---|
| none, read all f16 | – | 100% | 1 | 0 | 1.00 |
| none, read all **q8_0** | – | 100% | 1 | 0.6% | 0.53 |
| none, read all **q4_0** | – | 100% | 1 | 9.7% | 0.28 |
| SimHash 64 bit (8 B) | 5% | 19.6% | 0.61 | 26.7% | 0.20 |
| SimHash 256 bit (32 B) | 10% | 30.9% | 0.88 | 7.5% | 0.34 |
| PCA-sign 64 bit (8 B) | 10% | 33.0% | 0.81 | 11.8% | 0.34 |
| SparQ, 32 largest-q dims (64 B) | 5% | 15.4% | 0.90 | 6.6% | 0.22 |
| 2-bit K copy (66 B) | 10% | 26.7% | 0.95 | 3.9% | 0.33 |
| 4-bit K copy (130 B) | 5% | 13.4% | 0.93 | 4.4% | 0.26 |
| **low-rank r=32, int8 (34 B)** | 10% | 21.5% | 0.95 | **4.0%** | **0.25** (0.15 with q8_0 rows) |
| low-rank r=64, int8 (66 B) | 5% | 12.3% | 0.93 | 5.2% | 0.19 (0.13 with q8_0 rows) |
| low-rank r=16, int8 (18 B) | 10% | 20.5% | 0.93 | 5.5% | 0.22 (0.13 with q8_0 rows) |

What this shows and why:
- **Sign hashing fails here.** At equal bytes, SimHash or PCA-sign codes keep 0.6–0.8 of the mass where the oracle
  keeps 0.93–0.96. Sign bits approximate the *angle* between q and k, but attention ranks by the *inner product*,
  and after the q/k RMS norms and RoPE the useful signal sits in a few high-variance directions. A random-hyperplane
  bit spends most of its resolution on directions that carry little score. Centring the keys made no measurable
  difference (`simhash_c` vs `simhash_raw`), as expected: the shared offset changes no ranking.
- **Low-rank projection works because the keys are low-rank.** The top 16/32/64 principal directions of the
  centred keys explain 45/61/77% of key variance, and the query mostly reads along the same directions. That is
  the Loki observation, and it holds on this model.
- **4-bit K as a scorer is as good as the oracle** (0.929 vs 0.932 mass at the same rows), but its index alone is
  13% of the f16 KV, so it costs more bytes than low-rank r=32.
- Against just quantizing the KV cache: reading all of q4_0 costs 0.28 of f16 at 9.7% error. A low-rank index plus
  sparse q8_0 rows costs 0.15 at 4%: **about 2× fewer bytes than q4_0 at less than half the error**, and 3.6× fewer
  than q8_0. q8_0 itself is nearly free in error (0.6%).
- Caveat: the PCA basis was fitted on the same keys it ranks (in-sample). A deployment would fit it on the prefill or
  on calibration text and refresh it now and then. Head-output error is a proxy; what matters is end-to-end
  KLD and agreement on top-1 and tool-call JSON, which needs an implementation in llama.cpp (next step).

### Can the 6 heads of a GQA group share one selection? (`hashing/kv_shared.py`, `kv_shared_summary.csv`)

Ranking keys by the max over the 6 heads of each head's log-softmax score, at the same number of rows as the
per-head union, gives the same quality (low-rank index: 12.0% rows → mass 0.928 / 4.8% error, against 0.927 /
4.8% for the union; 21.8% → 0.959 / 2.7% for both). The heads really do want different keys, so the ×2.7 GQA factor
stays. This run also scores the error *on the union that is actually read* rather than on each head's own top-k,
which gives lower errors than the per-head tables above: 2.7% instead of 4.0% at 21.8% rows. The tables above are
therefore pessimistic.

### Can the selection be made a token late? (`kv_stale_summary.csv`)

If the key set could be chosen with the previous token's query, the scan could run in the background (for example
on the FPGA) while the CPU runs other layers. It cannot:

| oracle selection made with the query from d tokens earlier, 5% per head | mass | error |
|---|---|---|
| d = 0 (current query) | 0.94 | 4.3% |
| d = 1 | 0.86 | 10.7% |
| d = 4 | 0.83 | 14.8% |
| d = 16 | 0.77 | 21.5% |

Even with the 64 newest keys always included, the previous token's best keys are a poor guess for the current
token's. In code, consecutive tokens look at different definitions. **The scan therefore sits on the critical
path:** layer L's query → scan → fetch → attention → layer L+1.

### Sparse attention on the CPU, measured (`hashing/sparse_attn_bench.cpp`, `data/hashing/sparse_attn_bench.txt`)

This is a C++ model of one full-attention layer's decode step on the real dumped K/V/Q of the last query
(AVX2/F16C, OpenMP split-K with log-sum-exp merge, 8 threads; run under the model lock on a quiet box). Three
kernels:
- **A, per-head dense:** the shape of ggml's CPU decode path.
- **B, GQA-grouped dense:** each K/V row is loaded once and used for its 6 query heads.
- **C, sparse:** an int8 r=32 low-rank index scan, a per-head top-k by `nth_element`, the union, then
  grouped exact attention over the union.

Keys beyond the 30,488 dumped are tiled copies (timing only).

| keys | A per-head dense | B grouped dense | C sparse, 5%/head (union 11%) | C split: scan / select / attend | head-output error of C |
|---|---|---|---|---|---|
| 8,192 | 4.8 ms | 3.7 ms | 1.7 ms | 0.9 / 0.5 / 0.4 | – (tiled) |
| 30,488 | 31.7 ms | 13.8 ms | 6.2 ms | 3.1 / 1.4 / 1.9 | 5.8% (layer 31) |
| 131,072 | 140.6 ms | 55.5 ms | 25.8 ms | 13.8 / 5.9 / 7.1 | – (tiled) |

- **A reproduces ggml:** 4.8 ms per layer at 8k against 5.1–5.4 ms in the real profile. At 30k, 13 CPU layers ×
  31.7 ms = 412 ms, which is the whole 410 ms gap between 3.48 and 1.43 tok/s. The benchmark is a faithful model of
  the bottleneck.
- More threads help A (16 threads: 23 ms vs 31.7 ms at 30k): compute-bound, as the profile said.
- **B alone (no approximation, plain kernel restructuring) is 2.3–2.5× faster.** Per-key overhead is shared six ways
  and each row is read once.
- **C is 5.1–5.5× faster than A** and 2.2× faster than B. Per layer at 30k: 5% per head → 5.8% error (layer 31),
  7.4% (layer 3), 2.5% (layer 55), 1.7% (layer 63). At 2% per head the time drops to 5.7 ms (8.5% error); at 10%
  it is 8.8 ms (3.8% error).
- **Next bottleneck inside C: the scan and the select, not the attention.** The scan is scalar int8→float
  (~7 GMAC/s on 8 threads), and `nth_element` over 6 × N scores takes 1.4 ms at 30k. A VNNI int8 scan (the
  i7-12700 has AVX-VNNI) should be ~5–10× faster. Replacing `nth_element` with a score histogram and threshold
  (exactly what the RTL sketch below does) makes selection a single linear pass. *Estimate:* with both, C gets to
  ~3 ms per layer at 30k and ~12 ms at 128k.

What this means per token at 32k (13 CPU full-attention layers, measured 697 ms/token = 1.43 tok/s):
- A → B: ~484 ms → **~2.1 tok/s** (*estimate*, exact math).
- A → C as benchmarked: ~387 ms → **~2.6 tok/s** (*estimate*, ~4–6% head-output error).
- A → C with the faster scan and select: ~350 ms → **~2.9 tok/s** (*estimate*).

At 128k, attention alone would be ~1.8 s per token with A, ~0.34 s with C as benchmarked.

### Where the scan should run: numbers

Per full-attention layer, per decoded token, low-rank r=32 index, 4 KV heads: 34 B × 4 × context.

| context | index per layer | 16 layers | CPU (62 GB/s) per token | FPGA DDR4 (9 GB/s) per token, serial |
|---|---|---|---|---|
| 32k | 4.5 MB | 71 MB | 1.1 ms | 7.9 ms |
| 128k | 17.8 MB | 285 MB | 4.6 ms | 32 ms |

The FPGA cannot overlap it (no stale selection), so its 7× slower memory adds directly to every token. On the CPU
the scan is a small, cache-friendly int8 GEMV: the same kind of kernel that ggml already runs fast.

**The FPGA would help here only by holding a *share* of the KV positions** and computing partial attention for
them (flash-decoding split-K: local max, sum and weighted V, merged on the host) in parallel with the CPU's share.
That is the same "add bandwidth in parallel" idea as the milestone 1 weight row split, applied to the KV cache.
The gain per FPGA byte is the same as for weights. Weights are simpler (static, no per-token writes, no
exp/softmax unit in fabric), so weights stay first. The KV split becomes interesting only once context is long
enough that KV bytes rival the FPGA's weight slice.

### RTL sketch: SimHash Hamming selector (`hashing/rtl/`)

Before the numbers above ruled out sign hashing, a streaming selector was sketched to learn what the fabric costs.
It is kept because the same shape (stream the index, score against q, histogram, threshold, emit indices) fits the
low-rank int8 index by swapping the XOR/popcount for an int8 dot product, which is close to the milestone 1 IQ4_XS
pipeline.
- 4 × 64-bit signatures per 256-bit MIG beat, pass 1 builds a 65-bin Hamming histogram, pass 2 emits indices under a
  threshold the host picks from the histogram (two passes avoid a hardware top-k sort).
- XSIM: 16,384 keys, histogram and hit list match the behavioural model, 0 errors.
- Out-of-context place and route on xcku5p-ffvb676-2-e at 3.0 ns (MIG user clock 333 MHz): **763 LUTs, 2,162
  registers, WNS +0.124 ns**. It keeps up with the DDR4 (1.33 G keys/s = 10.7 GB/s of signatures) at 0.35% of the
  device. **Fabric area is never the constraint for lookup work on this board; memory bandwidth and latency are.**

## Idea 2: n-gram / suffix matching for drafts (`hashing/ngrambench.cpp`, `data/hashing/ngrambench.csv`)

Draft lookup cost on one CPU core, real token ids of the code prompt tiled up to the target length:

| context | linear scan (llama.cpp `ngram-simple` style), miss | rolling-hash table lookup | insert per token |
|---|---|---|---|
| 8k | 4.5 µs | 33 ns | 33 ns |
| 128k | 84 µs | 22 ns | 22 ns |
| 2M | 569 µs | 68 ns | 38 ns |

At ~300 ms per token, even the naive scan at 2M tokens is 0.26% of a token. A hash table makes it free. **The FPGA
has nothing to accelerate here.** The value of n-gram drafting lies in how many drafts get accepted, not in how
fast the lookup runs. Teacher-forced redundancy of this code prompt (`ngram_redundancy.csv`): the previous 4 tokens
occurred before at 45% of positions, and the token that followed them last time is right 68% of the time
(31% of all positions). That is promising for code editing. The `lookup` lab measures real speedups.

What would make an FPGA matcher worthwhile: a datastore far larger than RAM (retrieval drafting over many GB of
code), and even then a sorted suffix array on NVMe costs ~log2(n) ≈ 30 random reads, which the CPU handles.
*Negative result*, with no change in sight that would flip it.

## Idea 3: hashed activation signatures to predict FFN rows (`hashing/ffn_sig.py`, `data/hashing/ffn_sig.csv`)

Layers 11/31/51, last 256 tokens (192 to train, 64 to test), energy proxy h_i² of the SwiGLU output.

| layer | budget | oracle (own top-k) | static hot set | nearest train token (exact cos) | SimHash-256 nearest | best train token (hindsight) |
|---|---|---|---|---|---|---|
| 11 | 30% | 0.95 | 0.42 | 0.38 | 0.36 | 0.45 |
| 31 | 30% | 0.93 | 0.41 | 0.36 | 0.34 | 0.42 |
| 51 | 30% | 0.96 | 0.68 | 0.57 | 0.55 | 0.64 |

- A token's FFN input is unlike every other token's: mean nearest-neighbour cosine 0.27 (layer 11), 0.50
  (layer 31), 0.38 (layer 51). Reusing the active set of the most similar earlier token loses to a fixed hot set:
  with SimHash at every point, with exact cosine at 14 of the 15 (layer 31 at 5%: 0.106 against 0.105).
- The last column is the ceiling for any memo that reuses one earlier token's active set, whatever its key: per
  test token, the train token whose set captures the most energy, picked with hindsight. Across the 15 budget and
  layer points (5–50%, `ffn_sig.csv`), it ranges from 0.044 below the hot set to 0.049 above it, and it stays far
  below the oracle. A perfect key would buy a few points at small budgets; a real hash of the input does worse
  than the hot set. **Negative.**
- The oracle column is the interesting part: once h is computed, the top 30% of neurons carry 93–96% of the energy
  and the top 50% carry 98–99%. That supports *exact* down-projection column skipping (compute gate and up, then read
  only the ffn_down columns with large |h|). That needs no prediction and no hashing. It needs ffn_down stored
  column-contiguous, which the FPGA can do freely in its own DDR4 layout. The `ffn-sparsity` lab owns this.
- Small sample (256 tokens); the conclusion about hashing is robust (it loses to the trivial baseline at every
  budget), the exact percentages less so.

## Idea 4: content hashing for prefix and KV dedup across agent requests

- Hashing cost: zero in practice (token ids, a few MB/s of input at most).
- What it saves is **prefill time**, not decode bytes. Measured prefill here is ~180 tok/s, so a shared 30k-token
  agent prefix costs ~170 s to recompute and ~2.1 GB (f16 KV) plus a 151 MB DeltaNet state to keep.
- The hybrid model complicates this: recurrent state cannot be rolled back, so a reusable prefix needs a state
  checkpoint at each reuse boundary (151 MB each, f32).
- Where to keep the caches: host RAM (memcpy ~0.05 s for 2.3 GB) or NVMe. The FPGA's 2 GB DDR4 over PCIe Gen3 x8
  (~6–7 GB/s *estimate*) is smaller than one 30k checkpoint and slower than host RAM, and its space is wanted for the
  weight slice. **No FPGA role.** The system win is real and belongs in llama-server slot caching and checkpointing.

## Idea 5: Bloom and cuckoo filters

No decode-path read could be gated by a membership test that the other ideas don't already cover. Candidates
considered:
- "Has this n-gram occurred in a big corpus" gates retrieval drafting, and costs one ~100 ns DRAM probe per token
  on the CPU.
- "Does this KV page hold a heavy key": the low-rank index answers that better, with scores.
- "Is this weight block all-zero" (below).

The 2 GB of FPGA DDR could hold a ~1.7 G-entry filter at 1% false positives, but nothing needs one. **Negative.**

## Idea 6: other ways to read less

- **Weight dedup** (`data/hashing/weight_dedup.txt`): lm_head Q5_K has 4,966,400 blocks and all of them are unique;
  of 19.9 M 32-byte chunks of the 4-bit plane, only one repeats. Quantized weights are noise-like, as the README says.
  **Negative, permanently.**
- **Activation memoization across tokens:** ruled out in idea 3; even the best earlier token, picked with
  hindsight, is within 0.05 of a fixed hot set.
- **lm_head pruning** (output.weight, 874 MB as Q5_K, 6.5% of all bytes per token). The test used real final
  hidden states (256 positions) against the dequantized matrix. The targets exclude the 276 special tokens
  (ids ≥ 248,044), which are always read: on this prompt `<|im_end|>` is the raw argmax at every position, a quirk
  that would otherwise make top-1 trivial; the candidate budgets below count non-special rows, and the byte totals
  include the special rows. Results are in `lmhead_lowrank_summary.txt`,
  `lmhead_static_subsets.txt` and `lmhead_ivf_rows.csv`.
  - *k-means IVF* degenerates: the vocabulary rows share a large common component, so clustering collapses (median
    cluster size 2, one cluster of 64,890 rows).
  - *Exact pruning* with Cauchy–Schwarz cluster bounds has to read 99.6% of the rows, because the bounds are too
    loose in 5,120 dimensions (cluster radius is 0.57 of the row norm). **Negative.**
  - *Two-stage low-rank* (int8 projection on the top-r directions of WᵀW, then exact rows for the top candidates):
    reading 9% of the bytes keeps top-1 95.3% of the time (r=256, 2% candidates); reading 17% keeps it 98.8%
    (r=512). A basis taken from the hidden states, fitted on half the positions and tested on the other half, is
    no better at the same bytes.
  - *Static subsets, no index at all:* restricting to the 1,956 distinct tokens of the context (0.8% of rows) keeps
    top-1 86.7% of the time. Context tokens plus the first 32k ids (13% of rows) keep it 97.3%.
  - Verdict: every variant misses the true argmax 1–3% of the time, which is fatal for exact temperature-0 output.
    **But the MTP draft head uses the same 874 MB lm_head for every drafted token**, and draft errors only lower
    acceptance; they never change the output. With `--spec-draft-n-max 2` a step reads ~13.4 GB to verify plus
    ~2 × (0.87 + ~0.25) GB to draft. Restricting the *draft* lm_head to context ∪ first-32k tokens would save ~1.5 GB
    per step (~10% of step bytes) for a ~3% drop in per-token draft agreement (*estimate*, worth a direct test by the
    lookup/MTP lab). This is FR-Spec's frequency-ranked draft vocabulary plus a context-token set: a lookup idea, but
    a CPU one.
- **DeltaNet state** (302 MB/token read and written, 2.2%): fixed size; the CPU's cache hierarchy holds a 3 MB
  per-layer state poorly while weights stream past. Not a hashing problem; noted for the profile lab.

## Ranking: bytes saved per token × feasibility on the XCKU5P

| rank | idea | bytes saved per token | where it should run | FPGA feasibility | what it exposes next |
|---|---|---|---|---|---|
| 1 | low-rank KV index plus sparse attention (CPU) | KV bytes ×0.15–0.25 *and* attention time ÷5 (measured kernel: 31.7 → 6.2 ms per layer at 30k); ~1.43 → ~2.6 tok/s at 32k *estimate* | CPU | fabric trivial, but the serial scan is 7× slower on FPGA DDR and cannot be overlapped | GQA union (×2.7), end-to-end quality (KLD, JSON) not yet measured, then weights again |
| 2 | draft-only lm_head restriction (context ∪ frequent ids) | ~1.5 GB per MTP step of ~15.6 GB | CPU | – | draft acceptance; needs a test in the MTP path |
| 3 | exact ffn_down column skip after SwiGLU | up to ~1.5 GB (half of ffn_down) *estimate* | CPU, or FPGA with a transposed layout | layout is free on the FPGA | quality vs threshold; the ffn-sparsity lab |
| 4 | FPGA as split-K KV partner (not hashing) | ~13% of KV bytes moved off the host bus | FPGA + CPU in parallel | needs an exp/softmax unit and per-token KV writes; DDR shared with the weight slice | competes with the M1 weight slice; pointless while the CPU attention kernel is compute-bound |
| 5 | prefix and KV dedup | 0 decode bytes; saves prefill seconds | host RAM, NVMe | none | checkpoint size of the hybrid state |
| 6 | n-gram lookup | 0 bytes; the lookup is already µs | CPU | pointless | acceptance rate, not lookup speed |
| – | exact lm_head pruning, FFN signature hashing, Bloom filters, weight dedup | ~0 | – | – | – |

## What the chain of bottlenecks says

1. The lab set out to remove *bytes*. At long context it found that bytes are not the limit: the CPU attention
   kernel runs at about a tenth of its byte bound.
2. So the first win is cutting *key visits*: sparse selection (this lab) and a GQA-grouped kernel (a plain kernel
   fix; 2.3–2.5× in the attention benchmark).
3. Once those land, long-context decode is weight-bound again, and the milestone 1 row split is the lever.
4. The row split is capped by the FPGA's 9 GB/s against the host's 62 GB/s.

Through the whole chain the FPGA stays "a second memory bus that works in parallel". It never becomes a "smart
lookup engine": every lookup worth doing is small, serial and latency-critical, and the FPGA's DDR4 is the slowest
memory in the system. Two things would change that:
- A board with HBM or much wider DDR: then the FPGA has the *fastest* memory, and serial scans and attention
  belong there.
- A workload with many independent sequences, so that the scan for one sequence overlaps the compute of another
  (batch serving, not one agent).

## Next steps

1. Fix the CPU decode attention first: GQA-grouped split-KV (read each K/V row once for its 6 query heads), and
   allow quantized KV on the split-KV path. This is not hashing, but it is the measured bottleneck at depth.
2. Put low-rank sparse attention in llama.cpp, CPU only, behind a flag. Measure decode tok/s at 32k/64k, KLD against
   full attention, and top-1 and tool-call JSON agreement at temperature 0.
3. Pick the per-head budget per layer (layers 19–51 are sparser than 3–15 and 55–63).
4. Fit the PCA basis out of sample (on the prefill, or on another document) and check the drop.
5. Repeat on a prompt with tool-call transcripts (repeated JSON schemas) and at 64k.
