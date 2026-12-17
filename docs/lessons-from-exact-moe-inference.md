# Lessons from two months of exact MoE inference, for the weight engine

From October to early December 2026 the same owner ran an exact, tiered mixture-of-experts (MoE) inference stack
on four unlike machines: a DGX Spark (GB10, 128 GB of unified LPDDR5X), two Intel NUCs (x86 Core Ultra with
AVX-VNNI, DDR5-5600) and node-B (a GH200: 96 GB of HBM3 next to a large LPDDR5X pool over NVLink-C2C). Models: Kimi
K3 (896 experts per layer, 16 used), GLM-5.3, and GLM-5.3-Flash (288 experts per layer, 8 used, 43 MoE layers),
at 2-bit-class and 4-bit-class quants. The rule all along was **bit-identical output at temperature 0**: no
change to which experts run or to their weights, and every speed-up checked by an md5 of the answer.

This page collects what that work taught about architecture, weight layout in memory, streaming reads, passive
stages in the data path and instruction-level arithmetic, and states what each lesson means for this repo's
design: milestone 1 (one FFN weight slice in the board's DDR4, the host sends a Q8_K activation, the fabric streams
IQ4_XS blocks through dequantize and dot, and returns fp32 rows that match the x86 AVX2 reference bit for bit) and
the planned trellis and entropy decoders as passive stages.

Every number below comes from the record of that work, the public repo xerootg/kimi-k3-spark. Each lesson cites
its sources by the labels in the table at the end ([S1] ... [S27]); those name a ledger entry by its heading and
date, or a design document by its path. Where a figure here is arithmetic on measured numbers rather than a
measurement, it says so.

## The eight lessons in one table

| # | lesson | what it means for the fabric |
|---|---|---|
| 1 | Decode is bytes per token divided by bus bandwidth; everything else is the tail | Measure the engine in GB/s of weights and in fixed cost per call; arithmetic is never the limit |
| 2 | One contiguous record per unit of work, laid out for the medium that reads it, placed by measured routing | Repack offline into exactly the order the pipeline consumes; no padding the bus must carry; place by trace |
| 3 | Streaming at 70-95 % of the bus is normal and hard to beat; codebook formats are compute-bound on SIMD | Sustained beats per cycle is the figure of merit; table decode is where fabric beats CPU and GPU |
| 4 | Float order is part of the answer; integer order is not | Do integers in any shape, fix every rounding point, and name the order the engine implements |
| 5 | Work in the data path pays only if it hides under the stream; prediction pays only if the bus is idle | Dequant, scales, SwiGLU and zero-skip as stages; no prefetch heuristics inside a saturated stream |
| 6 | Round trip is fixed cost, the window is set by the host, and a late reply must not be waited for | Per-layer doorbell, progressive replies, deadline with local fallback, no buffer reused on timeout |
| 7 | The exact arithmetic is a short, written list of rounding steps; the expensive part is lane emulation | Fixed-order accumulation and custom widths are free in fabric; FTZ, half rounding and MUFU tables are not |
| 8 | Many plausible ideas measured flat or negative, for reasons that repeat | Check bus saturation, window timing and capacity before building any overlap, cache or offload |

## Terms used below

- **Decode**: generating one token; every weight the token touches is read once. **Prefill**: reading a prompt,
  many tokens per weight read.
- **Spine**: the dense, non-expert matrices (attention projections, shared expert, output head). Read every token.
- **Record**: one expert's gate, up and down matrices stored back to back. **Bank**: the host-memory cache of
  records the GPU reads from. **Miss**: a selected expert whose record is not in the bank.
- **Early lookup / real lookup**: the engine looks a layer's experts up twice. The early lookup returns the
  resident experts so their matmuls start; the real lookup waits for the misses. The time between them is the
  **window** a remote box or a prefetch has to land in.
- **GEMV**: matrix times one vector, the decode kernel. **MMQ**: the GPU's tiled quantized matmul for prompt
  batches.

## 1. The regime: decode is bytes per token over bus bandwidth

### What was measured

GLM-5.3-Flash at 2-bit-class weights on the Spark reads about 9.5 GB per token: 6.7 GB of dense spine and 2.82 GB
of routed experts (8 of 288 per layer) [S13]. The deployed server does 17.49 tok/s [S20, S11]. That is about
166 GB/s of weights on average (arithmetic: 9.5 GB x 17.49), against a measured practical read ceiling of 245 GB/s
from a plain streaming kernel and 227 GB/s for the GEMV bench on device memory [S9, S11]: the token spends about
73 % of the device-memory ceiling on weights (arithmetic: 166 / 227). The rest is per-kernel efficiency and a
small tail, not idle time.

Where one token goes on the Spark, from an nsys trace of 64 decode tokens (trace A2, 53.8 ms per token under the
profiler) [S11, S20]:

| category | ms per token | read rate where measured [S13] |
|---|---|---|
| dense GEMVs Q5_K + Q6_K + Q8_0 | 29.3 | Q5_K 209 GB/s, Q6_K 213, Q8_0 171 |
| routed experts IQ2_XS, IQ3_XXS, IQ4_XS | 17.1 | IQ2_XS 181 GB/s, IQ3_XXS 162, IQ4_XS 162 |
| output head Q4_K | 1.6 | 234 GB/s |
| router (f32 GEMV) | 1.0 | |
| activation quantize (532 launches) | 1.7 | |
| small kernels (norms, broadcasts, state ops, about 2,500 launches) | 5.1 | |
| GPU idle (kernel union covers 52.7 of 53.8 ms) | about 1.1 | half of it the wait for the expert lookup |

A first roofline put the gap between the 40 ms "read 9.7 GB at 245 GB/s" floor and the measured ~60 ms token at
"about 20 ms to find" [S9]. The traces later showed that gap was not idle GPU: idle was 1.1-1.2 ms per token
[S11, S13]. It was GEMV kernels running at 71-94 % of the ceiling (the big spine GEMVs at 92-94 %, the expert and
small Q8_0 GEMVs at 71-80 %), plus about 2,500 tiny launches [S13]. Removing launches did not help either: taking
about 370 quantize launches out of every token changed the speed by nothing [S15], and running every small kernel
twice cost only 0.9-1.05 us per extra launch, far less than nsys shows per kernel [S9].

node-B runs the 4-bit-class Flash at 61.7-62.6 tok/s through the service after its HBM tier grew from 40,960 to
48,000 MiB (+4.1 % for the tier alone) [S12]. Its spine Q6_K GEMV ran at 2.2 TB/s, about 60 % of HBM bandwidth, and
registered host memory read over the C2C link at 345 GB/s [S5]. The same model, on its larger 4-bit-class
weights, at about 3.5 times the Spark's 2-bit-class speed: the difference is the bus.

At 4-bit-class weights the Spark's records no longer fit its bank: decode fell to 6.98-7.16 tok/s with 80.1 % of
expert lookups served from the bank, and the drive became the wall [S16]. With the split-GEMV late budget tuned
for the 2-bit model, missed records were read synchronously at the early lookup: about 80 ms of a 147 ms token
[S19].

Prefill is a different regime. A 2048-token prompt batch at 4-bit-class weights takes about 8.3 s on the Spark:
about 4.1 s of reading 52 GB of missed records at 12.7 GB/s, and about 4.2 s of GPU work [S17]. The prompt reads at
190-196 tok/s against 330-350 at 2-bit-class weights [S16]. On a CPU, decoding a weight block once and reusing it
for many tokens turns the same work compute-bound (lesson 3).

The K3 era on the Spark was the extreme case: experts streamed from NVMe, kernels busy only 47 % of the token, the
drive at its ceiling inside every layer's idle window [S1].

### What it taught

- Speed is set by bytes per token and the read rate the kernels reach, and the read rate is set by memory type and
  access shape, not by arithmetic. The wider bus (node-B) won by the ratio of buses, not by kernel cleverness.
- The non-GEMV "tail" is real but small once fused (about 7 ms of 54), and launch count is a weak proxy for it.
- A per-token budget must be measured, then re-measured: two "obvious" budgets (20 ms of gap, 2-3 ms of launch
  diet) were withdrawn after a closer look [S9, S15].

### For the fabric

- Report every engine change as sustained GB/s of weight bytes and fixed cost per call, the two numbers decode
  speed depends on. Milestone 1 already does (7.66 GB/s, 0.72 beats per cycle, about 117 us of host overhead per
  call, in `docs/m1-hw-integration.md` section 11).
- The fabric's value is extra bus, not extra arithmetic. The step 5 result (+1.2 to +1.9 %, `docs/m1-step5.md`)
  is this lesson exactly: the engine's 7.66 GB/s is about a tenth of the CPU's 70 GB/s, so its fair share of each
  matrix is under 10 %.
- Prefill wants a different datapath: many activation vectors against one weight stream. The same weight read
  should feed T dot units (lesson 3), and the activation buffer, not DDR, becomes the limit.

## 2. Memory layout: records, strides, banks and tiers

### What was measured

**The record.** The expert store (format `K3XS`, `tools/repack-experts.py`) holds one record per (layer, expert):
gate, up and down back to back, 4 KiB aligned, with a 64-byte header and a 64-byte index entry per layer giving
the three ggml types, sizes, record size, base offset and (in version 2) a file stride [S24]. One selected expert
is one contiguous read instead of three. Flash records are 8,060,928 bytes at 2-bit-class weights and 15.2-18.4 MB
at 4-bit-class [S21].

**Alignment has to match the medium.**

| change | measured | verdict |
|---|---|---|
| Reads starting on 512 KiB boundaries (store v2 stride), K3 store, microbenchmark | 11.07 -> 12.9-13.0 GB/s | kept for K3 |
| Store v2 on GLM-5.3, whose records were already 4 KiB aligned | -1.7 % decode: the stride padded each record 4 % and cost cache slots | Spark stays on v1 |
| Byte-stride cache slots (GEMV reads the slot stride in bytes, no rounding to block size) | 12,091,392-byte records had sat in 14,852,096-byte slots; +10.3 % decode from the freed capacity | kept |

Sources: [S4] roadmap evidence, [S7].

**The bank and its eviction.** An LFU bank with second-chance eviction (+1.8 %) and use-count decay every 512
tokens (node-B HBM tier, 9.19 / 9.49 / 9.58 tok/s for decay every 32 / 128 / 512 tokens) [S5]. At 2-bit-class
weights the 78 GB bank answered 97.5 % of decode lookups [S18].

**Routing skew, from three days of production routing traces** (about 3 million decode selections) [S18]:

| hottest experts per layer (of 288) | share of decode selections, per layer |
|---|---|
| 64 | 35-72 % (early layers flat, layers 17-27 peaked) |
| 128 | 60-90 % |
| 192 | 79-98 % |
| 256 | 95-99.9 % |

No expert of the 12,096 was never selected: nothing can be deleted, the skew only orders the tiers. At 4-bit-class
weights the Spark's bank holds about 115 experts per layer and serves 76.7 % of decode selections; the experts
ranked 115-178 on one NUC served 14.2 %, ranks 179-230 on the other 6.4 %, and the drive 2.7 % [S19]. The first
NUC set had been "experts 0-63", which the trace showed to be the wrong band: the warm tier should hold the ranks
just below what the hot tier keeps [S18].

**The storage path.**

| measurement | result | source |
|---|---|---|
| Spark NVMe, random reads over the store's real blocks | 10.5-11.0 GB/s by any path; 14.9 only over never-written blocks | [S4] |
| 7-record fill, pread pool 1 MiB vs io_uring at queue depth 32+ | 4.52 ms vs 3.86-3.95 ms; io_uring kept (+7 % decode) | [S4] |
| Hugepage vs 4 KiB destination pages | 3.9 vs 4.5 ms per fill | [S4] |
| node-B virtio NVMe, one 6.6 MB O_DIRECT read | 2.9 ms (latency-bound, 2.3 GB/s); as 1 MiB pieces on 8 threads, 1.2 ms | [S23] |
| Spark prefill landing reads | 52 GB per 2048-token batch at 12.7 GB/s | [S17] |
| Lossless compression of the records | zstd 0 %; field split 1.6 %; order-0 entropy bound 3.4 % | [S4] |

**Device memory against registered host memory on the GB10.** A Q6_K GEMV reads 227 GB/s from device memory and
165 GB/s from the registered host bank (the production bank) [S11]. Moving the expert bank into device memory made
the expert kernels look faster in a trace, but the bench said -1.6 %; the loss was whole-record DMA copies on the
critical path after each miss, and pipelining the copies per 1 MiB piece cut it to -0.5 % with no gain left
underneath [S15]. On the GB10 the CPU cannot write device memory, so every record of the device bank goes through
pinned staging and a copy [S11].

### What it taught

- One record per unit of work, contiguous, aligned to what the reader needs and no more. Padding costs capacity
  in a cache and bandwidth in a stream, and both showed up as whole-percent effects.
- A faster memory for the hot set does not help unless the path that fills it is pipelined, and the capacity it
  loses can cost more than its speed gains.
- Weights look random to a compressor. Density comes from the quant format, not from lossless coding.
- Place by measured routing, per layer, and give each slower tier the band the faster tier just misses.

### For the fabric

- Keep the milestone 1 approach: an offline repack into exactly the order the pipeline consumes (group, then
  super-block, then row, `docs/m1-design.md`), so the read is one sequential stream. For MoE, a record per expert
  is the natural job unit: one descriptor, one burst sequence.
- Pad only what the pipeline needs (the R = 4 row groups) and keep it in the job, not in every slot. On a 2 GB
  board every padded byte is capacity.
- If the board holds experts, choose them from a routing trace, as the warm band beside the host's cache. As
  arithmetic, 2 GiB holds about 260 records at 2-bit-class Flash sizes or about 130 at 4-bit-class: a band like
  "ranks 115-178" across a few layers, not a whole model.
- Loading weights over PCIe is a fill path like the device bank's: pipeline it per piece, never one blocking copy
  per record on a critical path.

## 3. Streaming reads and parallel dots

### What was measured

**GPU kernels.** The GB10 GEMV family (MMVQ) has a four-warp form (128 virtual threads per row, used for dense
widths 1-4) and a one-warp-per-token form for expert matmuls (MUL_MAT_ID) [S23]. Measured read rates:

| kernel and type | GB/s | source |
|---|---|---|
| plain streaming read kernel | 245 (data sheet 273) | [S9] |
| Q8_0 1536x16384, isolated bench | 247 (at the ceiling) | [S9] |
| Q5_K / Q6_K 4096x8192, isolated bench | 224 | [S9] |
| spine GEMVs in production trace | 209-213 | [S13] |
| expert GEMVs from the host bank: IQ2_XS / IQ3_XXS / IQ4_XS | 181 / 162 / 162 | [S13] |
| small-N Q8_0 spine GEMVs | 171 | [S13] |
| tiny Q8_0 projections (16384x24, 4096x128) | 94-121: 4.4-4.6 us each whatever the size | [S9] |
| expert GEMVs from device memory (parked device bank) | IQ2_XS 209, IQ3_XXS 206 | [S11] |

Bringing the expert and small-N GEMVs up to the ceiling was estimated at about 3 ms per token [S13]. Efforts that
reorganized the reads without reducing bytes (host-bank scheduling, a DMA ring, allocation types) lost or were
neutral: scheduling -60 %, the copy-engine ring three times slower than direct bank reads [S26].

**CPU kernels on the NUCs** (AVX2 + AVX-VNNI, two channels of DDR5-5600, about 82 GB/s measured streaming read,
89.6 GB/s peak) [S20, S16]:

| kernel | read rate | bound by |
|---|---|---|
| exact Q5_K GEMV, 14 threads | 73.7 GB/s (81-90 % of streaming) | memory |
| exact 4-bit-class expert rows (Q4_K/Q5_K/Q6_K), 1 to 8 pairs per request | 80 -> 63 GB/s | memory |
| exact 2-bit-class expert rows (IQ2_XS/IQ3_XXS), best kernel | about 28 GB/s (0.29 ms per 8 MB pair) | compute |
| Arc iGPU, IQ1_S grid decode (K3) | about 23 GB/s, a third of the DDR5 | compute |

Sources: [S20], [S16], [S14], [S6].

The 2-bit-class codebook formats are compute-bound on both the CPU and the iGPU: each 8 weights are an index into
a grid table plus sign bits, and SIMD pays for the gather and sign work per weight. The best CPU row kernel
(`fast_row3`) put the signs on the activations, made the sign masks with one GFNI affine instruction per 32 values
and transposed chunks to cut horizontal sums; it went from 34.0 M to 27.8 M instructions per pair, and AVX2
gathers lost (about one element per cycle) [S21].

**Decode the block once, dot it against many tokens.** For prompt batches the NUC server decodes each weight block
once per 16 tokens, four rows at a time, then runs every token's integer dot and float steps against it [S21]:

| types | T = 1 | T = 8 | T = 32 | T = 64 |
|---|---|---|---|---|
| Q4_K/Q4_K/Q5_K, speed-up over one token at a time | 0.85x | 2.20x | 2.71x | 2.95x |

At T = 64 the records are read at only 3 GB/s: the path is compute-bound at about 30 cycles, about 34
multiply-port operations, per (token, block, row) [S21]. Reproducing the GPU's prompt (MMQ) order was 1.43x faster
again at T = 64, because in that order each output element is one chain, so SIMD lanes can be 8 tokens of one
record with one `vpdpbusd` per 4-byte weight group and no cross-lane reduction [S21, S17].

### What it taught

- 70-95 % of the bus is what good streaming kernels reach on every device here. The last 5-20 % is shape and
  context, and kernel rewrites bought less than predicted.
- Small matrices are latency-bound (a fixed few microseconds), so the fixed cost of a job matters as much as its
  rate.
- Codebook and grid formats move the bottleneck from memory to instruction issue on SIMD hardware. That is a
  format choice a fabric does not pay for: a table lookup is a LUT read per cycle.
- Reusing one weight read for many activation vectors is the only way past the bus in prefill, and once done, the
  per-token float work becomes the wall.

### For the fabric

- The milestone 1 result (7.66 GB/s of a 10.7 GB/s peak, 0.72 beats per cycle, 28 % of cycles waiting on DDR4) is
  in the same band as the GPU and CPU kernels. Where the remaining loss sits is not yet localized:
  `docs/hw-library/mig-ddr4.md` leaves open whether the engine's credit return and FIFO drain or the memory
  controller is the limit, and longer bursts gave nothing. Settle that first (an average-occupancy counter or an
  `RDEPTH` sweep) before changing the controller's access pattern; the dot pipeline itself is not the limit.
- Trellis and codebook decoding should be priced by LUTs per weight per cycle, not by the operation count a CPU
  needs. This is the strongest argument for the planned trellis stage: the format that is compute-bound on the
  NUCs and on the Arc is a passive table stage in fabric.
- Make the activation side T vectors wide for prefill, with lanes that are tokens (as in the MMQ order), so one
  weight beat feeds T multiply-accumulate units and no cross-lane reduction is needed.
- Keep a per-job fixed cost budget in cycles and measure small jobs separately (milestone 1 already sees small
  jobs at 4-5 GB/s).

## 4. Exactness as a design constraint

### What was measured

Integer dot products are exact and order-free; every float step after them has a fixed order that is part of the
answer. The stack reproduced three different GPU summation orders on x86, bit for bit:

| order | where the GPU uses it | how it sums one output element | reproduced |
|---|---|---|---|
| four-warp GEMV | dense widths 1-4 | 128 virtual threads per row, thread t starts at block t/8, sub-block t%8, steps 16 blocks; each thread an fp32 FMA chain from +0; warps summed ((w0+w1)+w2)+w3, then a 32-lane xor butterfly | 0 of 376,832 floats differ (Q5_K), 32,768 served expert rows differ in 0 |
| one-warp-per-token MoE | every expert matmul under batch-invariant decode | one warp per row and token, its own chain and butterfly | 0 of 320 rows per type mix against GB10 dumps; multi-token rows equal single-token rows in all 34,725 |
| MMQ tiles | prompt batches over 8 tokens | tile width J from the launch's token count; stream-k splits K over 48 SMs when one block per tile fills under 90 % of the last wave; pieces summed from +0 and combined nearest first | 0 differing bytes in 18 dumps, 6,354 rows |

Sources: [S20], [S10], [S21], [S23].

The orders are load-bearing: checking the four-warp dump against the eight-warp order differs in 4,924 of 8,192
rows by 1-2 ulp [S20]. Which order runs depends on the launch, not the data: the stock multi-token MoE kernel
differed in every row from the one-token rows until a batch-invariant mode pinned the kernel choice [S10, S23].
The MMQ split depends on the token count, the number of expert channels in the launch, the expert's channel and
the token's rank; with 17 or more channels every launch is tiled and K is never split [S21].

The arithmetic specification also covers what happens around the dot [S22]:

- GB10 code is built with fast math: fp32 flushes subnormals to zero (FTZ) on inputs and results.
- Activations are quantized per 32 values on the GPU with a reciprocal from the special-function unit (MUFU), and
  the quantizer differs by mode. For the decode GEMVs [S22]: `d = amax * RN(1/127)`, `r = MUFU_RCP(d)`,
  `q = trunc(r*x + copysign(0.5))` with a round-toward-zero add, and the scale and sum are stored as half and read
  back. For the prompt (MMQ) path [S21]: `d_inv = 127 * rcp(amax)`, `q = roundf(x * d_inv)`, `d = rcp(d_inv)`; the
  Q4_K/Q5_K layout stores `half(d)` and a half sum built in a fixed butterfly, while the Q6_K layout keeps `d` in
  fp32. Each mode's quantizer is part of that mode's spec; one does not reproduce another's bits.
- IQ2_XS sub-block scales use two truncating integer divisions, `I = (A*l0 + B*l1 + (A+B)/2) / 4`; the float
  formula `0.25*((l0+0.5)*A + (l1+0.5)*B)` is not equivalent.
- MUFU `ex2` and `rcp` (and `tanh` for K3's SiTU activation) are deterministic single-float functions; they were
  tabulated and verified over all 2^32 inputs [S6], and the CPU servers look them up.

The same method worked twice for other devices: an Arc iGPU (SYCL) server for K3 was certified the same way [S20].
The tensor-parallel plan turned it into a rule: **a written arithmetic spec per op, implemented on each box,
verified by digest; CUDA is one implementation of the spec, not the reference** [S20]. Splitting matrices by
output row (never by reduction dimension) keeps every element's order on one box, so nothing is ever added across
boxes [S20].

### What it taught

- Bit-exactness across devices is achievable and cheap to check (dump, replay, compare bytes), once the order is
  written down from the kernel actually dispatched, not from the source's intent.
- The order is a property of the launch shape and kernel choice. A protocol that carries rows between devices must
  carry the order's identity: the wire magic names the mode (four-warp, one-warp MoE, MMQ with its launch shape),
  and a box refuses a mode it does not implement [S20, S21].
- A digest gate catches what tests miss: two engine bugs (a fallback plan evicting a slot a pending matmul was
  about to read) were found only because the answer's md5 changed [S10, S19].

### For the fabric

- Milestone 1 already picks a reference (x86 AVX2) and matches it bit for bit, with integer work in any adder
  shape and fixed float steps. Keep that structure, and write each new format's order the same way before its RTL.
- Matching a GPU reference instead would mean FTZ, the half-rounded scales, the GPU's activation quantizer with
  MUFU rcp, and one of the three orders above. Matching a CPU reference means subnormals kept. The choice of
  reference decides the datapath; write it in the job's mode register, as the wire magics do.
- Splitting K across the FPGA and the host would add partial sums in a new order. Split by output rows only (as
  milestone 1 does), or make the partial sums integer.
- Any multi-token mode must give each token the same bits as single-token mode (batch invariance), or say which
  order it implements.

## 5. Passive stages in the data path

### What was measured

**Dequantization inside the dot.** On every device the scales are applied per sub-block inside the stream, never
as a separate pass: IQ4_XS as a table lookup and an integer scale `(ls - 32)` [S22]; K-quants on the GPU's tile
load as two half-rounded products per sub-block, `dmx = half(d * sc)` and `dmy = half(-dmin * m)`, then two FMAs per
sub-block per element [S21].

**SwiGLU between gate/up and down** is a unary step, `g = min(g, 10)`, `u = clamp(u, -10, 10)`,
`h = (g * rcp(1 + ex2(g * -log2 e))) * u`, with MUFU tables on the CPU; on the NUC its table lookups had been a
fifth of a task as serial DRAM misses until they were prefetched per group [S21].

**Overlap that paid** (all bit-identical):

| overlap | measured | source |
|---|---|---|
| Post the layer's real expert ids right after the router, run the shared expert and the latent projection while the reads land | +7.7 % (K3, Spark) | [S4] |
| Split GEMV: resident experts' matmuls under the miss wait, misses in a short late matmul merged by row | +3.4 % (K3, Spark) | [S27] |
| Late matmul cut to one row on Flash (98.7 % hits) | +7.0 % | [S8] |
| Skip zero-record (dummy) rows inside the GEMV: each dummy cost about 28 us over three matmuls | +4.8 % (GLM-5.3); +1.0-1.7 % on Flash once the clamped SwiGLU variant was allowed | [S27], [S11] |

**The next-layer router predictor.** A cheap prediction of the next layer's experts drives speculative reads:

| box and model | precision | result | why |
|---|---|---|---|
| Spark, K3, NVMe-bound | 0.95 at rank 1 falling to 0.29 at rank 16 (top-16 0.61-0.64) | +12 %, then +2 % with a better input | 2.8 ms per layer of drive-idle GPU time to fill |
| Spark, K3, first version | 64 % of predicted reads used | slower (1.33-1.35 vs 1.39-1.43 tok/s) | wasted reads competed with real ones on a saturated drive |
| Spark, GLM-5.3 | top-8 85.3 % | +15.3 % | same idle window shape |
| node-B, K3 | 83 % of predicted reads used, misses -20 % | slower (7.53 vs 7.75 tok/s) | the ~1 ms GPU gap is shorter than a read |

Sources: [S1], [S2], [S4], [S7], [S5].

A GPU attempt at per-expert dataflow, blocks spinning on a ready flag so each expert's rows start as its record
lands, lost 7 %: spinning GPU blocks cost more than the host wait they hid [S26].

### What it taught

- Work in the data path is free only when it hides under the stream it rides on. Dequant, scales, zero-skip and
  the shared expert all did; separate kernels for small steps cost launches.
- A predictor's value is set by timing, not precision: 83 % precision lost on node-B and 64 % lost on a saturated
  drive, while 61-64 % won where an idle window existed.
- GPUs pay for padding rows and for waiting on data inside a kernel. Both are structural.

### For the fabric

- Put every per-block transform in the pipeline as a stage: table lookup, sub-block scale, half rounding where the
  reference rounds, K-quant min terms. They cost LUTs and latency, not bandwidth.
- SwiGLU with clamp is a short unary pipeline (two table lookups, a multiply, a clamp) and can sit between a gate/up
  job and a down job without a host round trip. MUFU-exact results for a GPU reference are a separate problem: the
  verified CPU tables for `rcp` and `ex2` alone total 2,080 MiB (lesson 7), far beyond on-chip memory, so a fabric
  version needs a compact, verified exact implementation with its own resource and throughput budget, or a CPU
  reference instead.
- Zero rows and absent experts should never be streamed: a job descriptor that names the records to read makes the
  skip free, which the GPU could only approximate with a sentinel check.
- A fabric can do what the ready-flag kernel could not: start each expert's stream as its record arrives in DDR and
  emit rows in arrival order. That makes the trellis and entropy decoders natural passive stages too: they sit
  between the DDR read and the dot, add latency, and take no bus.
- Do not put prefetch prediction inside a stream that is already saturated. Prediction can help only the
  storage-to-DDR fill, where idle time exists.

## 6. Latency budgets and the network

### What was measured

**The window is the host's, and it shrank as the host got faster.**

| setting | window a remote reply must land in | source |
|---|---|---|
| K3 on the Spark, NVMe-bound | about 1.3 ms (the GPU wait at the real lookup) | [S6], roadmap |
| Flash at 2-bit-class, one stream | about 0.3 ms between the early post and the late merge | [S14] |
| Flash, two streams per step | about 1 ms | [S10] |
| Flash at 4-bit-class, one stream | about 1.7-2 ms per layer | [S16] |

**Round trips.** 16 KiB each way between the Spark and a NUC over a USB 10 GbE adapter: 120 us p50 with a spinning
receiver as shipped; 81-86 us p50 after turning off the xHCI interrupt moderation (a 40 us quantum) and tuning the
adapter's coalescing; the remaining ~70 us is wire serialization, USB bulk transfers, device aggregation and four
host hops, so below ~60 us needs a PCIe or Thunderbolt NIC [S20]. The older 2.5 GbE path was 0.50 ms p50 for 14 KB
[S6].

**Box compute against the window.** A 2-bit-class pair (8 MB record) took 0.29-0.40 ms on a NUC; a 4-bit-class pair
(16 MB) 190 us alone, and 1 / 2 / 4 / 8 pairs per request 190 / 382 / 896 / 1,924 us, already at the memory bus
[S14, S16].

| attempt | result | why |
|---|---|---|
| One remote expert per layer, Flash 2-bit-class, one stream | -10 %, every answer bit-exact (105,428 remote rows merged) | 0.18 ms of waiting per layer: 0.40 ms of compute plus the trip against a 0.3 ms window |
| Fixed caps of 4 and 3 pairs, 3 ms deadline, two streams | -37 %, breaker tripped all run | a 4-pair reply took ~2.2 ms against a ~1 ms window |
| Adaptive caps (start at 1, grow after 8 on-time replies, shrink after a late one) and a 100 us wait limit | resolve time 0.62 -> 0.03-0.10 ms per layer; +4.1-4.2 % at eight streams, every stream byte-identical | late pairs cost a late-matmul row, not a wait |
| Both NUCs as the 4-bit-class warm tier, late budget raised | 6.9 -> 9.1 tok/s, bit-exact | the window (1.7-2 ms) is wider than 4 pairs plus the trip |

Sources: [S14], [S10], [S19].

In the 4-bit-class run the real lookup waited 0.026 ms per layer for the NUCs' rows: the network was not on the
critical path, so kernel bypass or a user-space NIC driver could not gain anything there [S19]. For exact tensor
parallelism across boxes (about 140 waits per token, three per layer), the tuned 82 us link costs about 11.5 ms
per token. Those are projections, not end-to-end measurements: with the tuned 82 us link and the measured
74 GB/s exact kernels, two NUCs project to 20-21 tok/s (+10-17 %), a sub-40 us link to +20-30 % at most, and the
untuned 120 us link to a slower token than today [S20].

**Power states between requests.** In the K3 era the missing ~0.8 ms of every remote round trip was the NUC's
iGPU dropping into a sleep state (RC6) between requests 3-8 ms apart, then running 25-35 % slower after waking;
holding it awake took the engine round trip from 1.97 to 1.26 ms [S25]. Holding the Spark's CPU wake latency at
zero gave +3.5 % on its own (roadmap, 2026-10-28).

**Slots and buffers in flight.** Three bugs had one shape: something reused a slot or buffer while another party
still owned it. A fallback read planned only the late experts, and the cache protects only the current plan's
experts, so it could evict a slot the same layer's late matmul was about to read; found twice, by md5, and fixed by
planning the layer's whole union [S10, S19]. An I/O pool worker from a previous run grabbed the next run's job
[S4]. With the device bank, a copy that never completes now aborts the process, because a caller that gave up
would reuse the staging and the slot under it [S23].

### What it taught

- The window is set by the host's own speed. A faster host shrinks it; every remote helper has to fit the host's
  next optimization, not today's.
- Fixed cost per request (wake-up, interrupt moderation, sleep states) dominated more often than bandwidth did.
- Never wait for a late reply: a deadline with a local fallback, and caps that adapt to measured lateness, turned
  -37 % into a gain.
- Ownership of a slot or buffer must last until its consumer has read it. Timeouts are where that breaks.

### For the fabric

- Milestone 1's per-call cost (H2C 6-29 us, C2H 20-54 us, about 117 us of host overhead at ~200 calls per token)
  is the same class of problem as the NUC round trip. A command queue in DDR with one doorbell per layer, and
  results written progressively so the host can count arrived rows (as the NUC prompt-batch reply does), removes
  most of it.
- If the board ever serves experts for a GPU host, size the job to the host's window: on the Spark that was
  0.3 ms at 2-bit-class weights and about 2 ms at 4-bit-class. A reply that misses the window must be dropped and
  computed by the host, never waited for.
- Keep the clocks and the PCIe link out of low-power states while a stream is active; the sleep-state lesson cost
  more than any marshaling.
- A result buffer belongs to the engine until the host has consumed it; a timed-out job must not have its
  activation or result area reused until the engine reports it idle.

## 7. Instruction-set level

### What was measured

The exact CPU servers are short lists of rounding steps wrapped around integer dots [S21, S22]:

- **Integer part, any order**: `vpdpbusd` sums four unsigned-by-signed byte products into int32 lanes. For the
  2-bit-class rows the signs go onto the activations first (no xor-128 and `128*sum(y)` corrections), with the
  sign masks from one GFNI `gf2p8affineqb` per 32 values [S21].
- **Float part, fixed**: per block, the scale `mul(h2f(weight.d), h2f(y.ds.x))`, then `fma(d, float(I), acc)` per
  virtual GPU lane, then the cross-warp sum and butterfly. Built with `-ffp-contract=off` and explicit FMAs, so the
  compiler cannot fuse or reorder [S21, S22]. On one NUC P-core this float part is 54 of 177 ns per IQ2_XS row,
  about a third, and over 40 % on an E-core; it "cannot be vectorised away", because it is the emulation of 128
  independent GPU lanes [S21, S14].
- **K-quant float sequence (MMQ order)**, per sub-block: `sum = fma(dmx_s * d8_s, float(dot32_s), sum)` then
  `sum = fma(dmy_s, s8_s, sum)`, with `dmx` and `dmy` half-rounded; Q6_K accumulates four sub-blocks into a
  temporary from +0 and then `fma(tmp, d6, sum)` [S21]. In the GEMV order one SASS detail mattered: Q6_K fuses
  the final add into an FFMA where Q5_K does not [S20].
- **An exact reduction found by bounds**: `d8 * sum(y)` is precomputed per token, because an 11-bit half times an
  integer of at most 1016 is exact in float, so `fma(d8, float(sum * min), acc)` equals `fma(d8 * sum, min, acc)`
  bit for bit [S21].
- **FTZ without a branch per operation**: the fast rows skip the per-op flush-to-zero, then check the MXCSR flags
  and the row values once; if any flush could have mattered the task is redone with every flush in place [S21].
- **MUFU** `rcp`, `ex2` (and `tanh`) are emulated by tables indexed by mantissa and exponent, plus closed-form
  rules outside the tabulated exponent ranges: `rcp` 2^23 entries (32 MiB), `ex2` 31 x 2^23 entries for positive
  and 33 x 2^23 for negative inputs (992 and 1,056 MiB), `tanh` 15 x 2^23 (480 MiB): 2,080 MiB for `rcp` and `ex2`
  (what Flash's SwiGLU needs), 2,560 MiB with `tanh` (K3's SiTU) [S28]. Verification is separate from size: the
  emulation was checked against the GB10 over all 2^32 input patterns. On the NUCs the tables live in locked, huge-page memory: as page-cache mappings they were evicted when
  30 GB of records loaded, and the first requests took 10,173 major faults [S10].
- **Lanes as tokens**: in the MMQ order each lane is one token's chain for one row, so the weight's eight 4-byte
  groups are broadcast and one `vpdpbusd` per group gives 8 tokens' exact dots at once [S21].

### What it taught

- Exactness is not expensive in itself. What costs is emulating another machine's lane structure: horizontal sums
  and butterflies that the original got from warp shuffles.
- Every rounding point is visible and finite (the bullets above are the whole list for these formats). Each has to
  be in the same place, in the same width.
- Bounds analysis finds exact shortcuts (a product that is provably exact can be reassociated).

### For the fabric

What fabric gets for free:

- Fixed-order accumulation: a pipeline's adder tree and FMA chain are fixed by construction, so the order is the
  design, not a compiler outcome. Milestone 1's R = 4 row interleave is exactly "independent lanes, one chain
  each".
- Custom widths: integer sums can be exactly as wide as the bound requires (milestone 1 proves `|L| < 2^24`, int25),
  and the int-to-float conversion is then exact.
- Free reassociation of the integer part: any adder tree gives the same bits.
- Tables: codebooks (the IQ4_XS table is 16 bytes, the IQ grids a few KiB) are ROM or LUT reads, one per cycle.
  MUFU functions are not in this class: the CPU emulation's `rcp` and `ex2` tables are 2,080 MiB (2,560 MiB with
  `tanh`), so an exact fabric version needs a compact implementation verified over all 2^32 inputs, sized and timed
  before it is planned on.

What it must replicate to match a GPU reference:

- FTZ on fp32 inputs and results, with signed zeros kept.
- Half rounding exactly where the GPU rounds (`half(d * sc)`, `half(-dmin * m)`, the activation scale and sum).
- The fma-per-sub-block chains in the exact order, and the lane partition of the order chosen (128 virtual threads
  and the butterfly for four-warp; per-token chains for MMQ, plus the stream-k pieces when K is split).
- MUFU `rcp` and `ex2` bit for bit (the existing tables are too large for on-chip memory, see above), including in
  the activation quantizer if the fabric quantizes activations itself, and that quantizer in the variant of the
  chosen mode (decode and prompt paths differ).
- Truncating integer divisions where the source has them (IQ2_XS, IQ3_XXS scales).

Matching the CPU reference (milestone 1's choice) instead needs subnormals kept and the AVX2 lane split, both
already done.

## 8. Honest misses

Things that did not pay, and the reason, so the fabric plan does not repeat them:

| idea | measured | reason it failed | lesson for the fabric |
|---|---|---|---|
| Expert bank in device memory (GB10) | -1.6 %, then -0.5 % after pipelining the copies; no gain underneath [S15] | the fill path's blocking copies on the critical path; fewer slots | a faster tier needs a pipelined fill and must not cost capacity |
| Remote prefill at 16 experts per box per layer | 16k prompt 161 against 199 tok/s [S19] | the boxes became the bottleneck | an offload share above the helper's rate makes the whole step wait |
| Late-row caps tuned on one model | Q2-tuned late budget cost ~80 ms of a 147 ms token at Q4 [S19]; one remote row per post cost -10 % [S14] | a cap set for one regime was wrong in the next | make caps adaptive or per-format, and re-measure when the format changes |
| Next-layer predictor on node-B | 83 % used, still slower [S5] | the idle window was shorter than a read | prediction pays only when the bus has idle time |
| First predictor on the Spark | 64 % used, slower [S4] | wasted reads competed on a saturated drive | never add speculative reads to a saturated bus |
| Store v2 512 KiB stride on GLM-5.3 | -1.7 % [S7] | records already aligned; stride cost 4 % capacity | align to the medium's need, no further |
| Launch diet (about 370 quantize launches removed) | no change [S15] | the launches were not on the critical path | measure the critical path, not counts |
| Lossless compression of records | at most 3.4 % [S4] | quantized weights are near-random | density only from formats |
| GPU blocks spinning on per-expert ready flags | -7 % [S26] | spinning cost more than the wait it hid | dataflow belongs in hardware that waits for free |
| Exact speculative decoding (MTP head) | byte-exact, but slower: 48 -> 36 tok/s alone on node-B [S3, S8] | each drafted token selects its own experts, so verify reads grow | more tokens per step only help if they share weight reads |
| Miss-only staging for prefill | -10 % although 39 % fewer bytes [S26] | the extra serial copies cost more than the reads saved | bytes saved by adding copies are not saved |
| NUCs over 2.5 GbE, and as a byte tier over 10 GbE | predicted 0-1 % [S6]; an 8 MB record at ~1.1 GB/s is ~7 ms against ~1.1 ms from the SSD [S3] | link far slower than local storage | ship activations and rows, never weights, over a slow link |

## Sources

All in the public repo xerootg/kimi-k3-spark. "Ledger" is `docs/experiments.md`; entries are named by their heading
(or bold lead) and date.

| label | source |
|---|---|
| S1 | ledger, "Spark: speculative prefetch v2, reads under the GPU's part of the layer" (2026-10-21) |
| S2 | ledger, "Spark: precision of the speculative prefetch predictor" (2026-10-21) |
| S3 | ledger, "Cold-expert study, step one" (2026-11-29) and "node-B window mtp-g1" (2026-11-10) |
| S4 | ledger, "Both boxes / engine foundations" and "Spark read path" (2026-10-19); `docs/roadmap.md`, step 2 (aligned store, 2026-10-28) |
| S5 | ledger, "node-B bring-up and the first speed pass" (2026-10-18/19) and "node-B second pass" (2026-10-19) |
| S6 | ledger, "Spark + the Intel NUCs over the new Thunderbolt mesh: study and micro-benchmarks" (2026-10-26) |
| S7 | ledger, "GLM-5.3: byte-stride cache slots", "GLM-5.3: predictive prefetch", "GLM-5.3: store v2 on the Spark is a dead end" (2026-10-30) |
| S8 | ledger, "Spark Flash decode: where the token goes, and MTP (window fl)" and "Spark Flash: one late split-GEMV row (window sl)" (2026-11-05) |
| S9 | ledger, "Spark Flash decode roofline, and the NUC ceiling", "Spark: cold-cache GEMV bench at production shapes", "Spark: fewer small kernels per Flash decode token" (2026-11-07) |
| S10 | ledger, "NUC distribution, batched across streams" (windows nd, nd0-nd8, nd9, 2026-11-07) |
| S11 | ledger, "Spark Flash single stream: the expert bank in device memory, and the late zero-record exit" (window kw, 2026-11-27) |
| S12 | ledger, "node-B windows ghw: what the Spark work gives the node-B, and the HBM tier at 48000 MiB" (2026-11-30) |
| S13 | ledger, "Spark single-token trace on the fork-tree build" (window prof, 2026-12-02) |
| S14 | ledger, "Single-token remote offload, window rs" and "kernel speed (PR #17 and the Arc server)" (2026-12-02) |
| S15 | ledger, "The device-bank slowdown", "Window dv", "Window q8", "The device-bank loss found and mostly removed" (2026-12-02) |
| S16 | ledger, "Program change: GLM-5.3-Flash UD-Q4_K_XL", "Window Q4A", "Window Q4B", "latency versus pairs per request" (2026-12-03) |
| S17 | ledger, "Remote prefill" (2026-12-03 to 12-04) |
| S18 | ledger, "Routing-trace readout" (2026-12-05) |
| S19 | ledger, "Q4 with both NUCs as the warm tier" (2026-12-06) |
| S20 | `docs/EXACT_TENSOR_PARALLEL.md` (2026-12-01), sections 0, 1, 4, 5, 6 |
| S21 | `tools/glm53/flash/README.md` (f53s; f53q; prompt batches; MMQ order; 2026-12-02 to 12-04) |
| S22 | `tools/glm53/SPEC-glm.md` (arithmetic, q8_1, IQ vec dots, MMVQ reduction) |
| S23 | `archive/patches/README.md` (0003 expert store and chunked reads; 0054 batch-invariant decode; 0078 device bank) |
| S24 | `tools/repack-experts.py` (the K3XS store format) |
| S25 | ledger, "where the remote round trip went, and four fixes" (2026-10-29) |
| S26 | ledger, "GLM-5.3: the per-token budget at 4.90 tok/s" (2026-10-30); `docs/roadmap.md` log, 2026-10-31 entries (host-bank levers, ready flags, miss-only staging) |
| S27 | ledger, "Spark: split expert GEMV" (2026-10-22); `docs/roadmap.md` 2d item 1 (zero-record skip, patch 0009) |
| S28 | `tools/bitexact/mufu/mufu_emu.h` (MUFU table organization and the exhaustive verification) |
