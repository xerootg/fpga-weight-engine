# Lab: hashing, lookup and associative tricks — can the FPGA make the system read less?

Question from the owner: is there hashing-like work the FPGA can do? This lab looked for anything that removes
memory reads per decoded token (hashing, LSH, n-gram lookup, Bloom filters, dedup), measured each idea on this
model and box, then asked whether the FPGA is the right place to run it.

Code: `docs/lab/hashing/` (dump tool, analysis scripts, RTL sketch). Data: `docs/lab/data/hashing/`.
Everything below is measured unless marked *estimate*.

## Short answer

1. **The best lookup idea is sparse attention over the KV cache, and it is a software win on the CPU, not an FPGA
   job.** A key index that is a 32-dimension low-rank projection of each key (34 bytes per key-head, 3% of the f16 KV
   bytes) finds the keys that matter almost as well as exact scores. Rows read plus index come to about 15% of the
   f16 KV bytes (28% of q8_0) at about 4% error in each attention head's output. Random-hyperplane hashing
   (SimHash) is much worse at every size tried.
2. **It only pays at long context.** At 8k tokens the KV cache is 2% (q8_0) to 4% (f16) of the bytes read per token;
   at 32k it is 8–14%; at 128k it is 25–39%. Sparse KV with the low-rank index would make decode about 5% faster
   at 32k and about 18% faster at 128k, against a q8_0 cache (*estimate* from the byte budget).
3. **The FPGA cannot take the index scan off the CPU.** Selection must use the current token's query: a selection
   made with the previous token's query loses a lot (head-output error 4.3% → 10.7%), so the scan sits on the serial
   critical path of every full-attention layer. A serial scan on the FPGA's DDR4 (~9 GB/s) is about 7× slower
   than the same scan on host memory, and the index is so small that the CPU does it in tens of microseconds
   per layer.
4. **The other hashing ideas don't remove enough bytes to matter:**
   - n-gram lookup costs 0.6 ms at 2M tokens of context with a linear scan, and 30–70 ns with a hash table,
     against ~220 ms per token.
   - The FFN input carries no reusable signature: a token's nearest neighbour in the context has a mean cosine of
     only 0.27–0.50, and hash-based predictors do worse than a fixed hot set.
   - The weights have no duplicate blocks to dedup.
   - Prefix dedup saves prefill time, not decode bytes, and host RAM holds those caches better than the FPGA.
5. **lm_head pruning:** see the lm_head section below.
6. **The pattern behind all of this:** the FPGA helps only with work that can run *alongside* the CPU inside one
   operation (row split of weights, or a split-K share of attention). Anything that is a serial lookup in
   front of the next operation must be fast, and the FPGA's memory is the slowest memory in the box.

## Setup

- Model: Qwen3.8-27B UD-IQ4_XS (`qwen35` arch). It has 64 blocks plus one MTP block. Every 4th block (3, 7, …, 63)
  is full attention with 24 query heads and 4 KV heads of dimension 256 (GQA, 6 query heads per KV head). The other
  48 blocks are Gated DeltaNet (48 heads, 128×128 f32 state). The FFN is SwiGLU (5,120 → 17,408). The vocabulary
  has 248,320 tokens.
- Bytes read per decode token by the main path (blocks 0–63 plus output.weight, from the GGUF): **13.44 GB**. 62 GB/s
  ÷ 13.44 GB = 4.6 tok/s, which matches the measured ~4.7 tok/s baseline, so decode really is a byte stream.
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

Measured decode at depth: see the "Decode vs depth" section (added when the run finishes).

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

At ~220 ms per token, even the naive scan at 2M tokens is 0.26% of a token. A hash table makes it free. **The FPGA
has nothing to accelerate here.** The value of n-gram drafting lies in how many drafts get accepted, not in how
fast the lookup runs. Teacher-forced redundancy of this code prompt (`ngram_redundancy.csv`): the previous 4 tokens
occurred before at 45% of positions, and the token that followed them last time is right 68% of the time
(31% of all positions). That is promising for code editing. The `lookup` lab measures real speedups.

What would make an FPGA matcher worthwhile: a datastore far larger than RAM (retrieval drafting over many GB of
code), and even then a sorted suffix array on NVMe costs ~log2(n) ≈ 30 random reads, which the CPU handles.
*Negative result*, with no change in sight that would flip it.

## Idea 3: hashed activation signatures to predict FFN rows (`hashing/ffn_sig.py`, `data/hashing/ffn_sig.csv`)

Layers 11/31/51, last 256 tokens (192 to train, 64 to test), energy proxy h_i² of the SwiGLU output.

| layer | budget | oracle (own top-k) | static hot set | nearest train token (exact cos) | SimHash-256 nearest |
|---|---|---|---|---|---|
| 11 | 30% | 0.95 | 0.42 | 0.38 | 0.36 |
| 31 | 30% | 0.93 | 0.41 | 0.36 | 0.34 |
| 51 | 30% | 0.96 | 0.68 | 0.57 | 0.55 |

- A token's FFN input is unlike every other token's: mean nearest-neighbour cosine 0.27 (layer 11), 0.50
  (layer 31), 0.38 (layer 51). So any memo keyed on a hash of the input (reuse the active set of a similar earlier
  token) is *worse than a fixed hot set*. **Negative.**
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
- **Activation memoization across tokens:** ruled out by the cosine numbers in idea 3.
- **lm_head pruning** (output.weight, 874 MB, 6.5% of all bytes per token): an IVF index (k-means clusters of
  vocabulary rows) reads only the clusters whose centroid scores high; a provable variant uses Cauchy–Schwarz cluster
  bounds. Results: see the lm_head section below.
- **DeltaNet state** (302 MB/token read and written, 2.2%): fixed size; the CPU's cache hierarchy holds a 3 MB
  per-layer state poorly while weights stream past. Not a hashing problem; noted for the profile lab.

## Ranking: bytes saved per token × feasibility on the XCKU5P

| rank | idea | bytes saved per token | where it should run | FPGA feasibility | what it exposes next |
|---|---|---|---|---|---|
| 1 | low-rank KV index plus sparse KV fetch | 0.8 GB at 32k, 3.3 GB at 128k (vs q8_0) | CPU | fabric trivial, but the serial scan is 7× slower on FPGA DDR | GQA union (×2.7), per-layer latency of the scan, end-to-end quality (KLD, JSON) not yet measured |
| 2 | FPGA as split-K KV partner (not hashing) | ~13% of KV bytes moved off the host bus | FPGA + CPU in parallel | needs an exp/softmax unit and per-token KV writes; DDR shared with the weight slice | competes with the M1 weight slice for 2 GB and 9 GB/s |
| 3 | exact ffn_down column skip after SwiGLU | up to ~1.5 GB (half of ffn_down) *estimate* | CPU, or FPGA with a transposed layout | layout is free on the FPGA | quality vs threshold; the ffn-sparsity lab |
| 4 | lm_head pruning | ≤0.87 GB | CPU | – | see the lm_head section |
| 5 | prefix and KV dedup | 0 decode bytes; saves prefill seconds | host RAM, NVMe | none | checkpoint size of the hybrid state |
| 6 | n-gram lookup | 0 bytes; the lookup is already µs | CPU | pointless | acceptance rate, not lookup speed |
| – | FFN signature hashing, Bloom filters, weight dedup | ~0 | – | – | – |

## What the chain of bottlenecks says

The chain runs like this:
- Hashing removes bytes. Once the KV bytes are cut, long-context decode is weight-bound again.
- Weight-bound decode is exactly what the milestone 1 row split addresses.
- Each of those is bounded by the FPGA's 9 GB/s against the host's 62 GB/s.

Through the whole chain, the FPGA's role stays "a second memory bus that works in parallel". It never becomes a
"smart lookup engine", because every lookup worth doing is small, serial and latency-critical, and the FPGA's
DDR4 is the slowest memory in the system. What would change that: a board with HBM or much wider DDR (then the
FPGA becomes the *fastest* memory, and serial scans and attention belong there), or a workload with many
independent sequences, so the scan for one sequence overlaps the compute of another (batch serving, not one agent).

## Next steps

1. Put low-rank sparse attention in llama.cpp, CPU only, behind a flag. Measure decode tok/s at 32k/64k, KLD against
   full attention, and top-1 and tool-call JSON agreement at temperature 0.
2. Test whether the GQA union can be shrunk with a shared selection for all 6 heads (rank by the max or the sum of
   the per-head low-rank scores).
3. Fit the PCA basis out of sample (on the prefill, or on another document) and check the drop.
4. Repeat on a prompt with tool-call transcripts (repeated JSON schemas) and at 64k.
