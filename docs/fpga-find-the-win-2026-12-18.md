# FPGA find-the-win: where the KU5P card can and cannot help LLM inference on this host (2026-12-18)

Synthesis of four passes run on 2026-12-18: the benchmark and kernel audit, the hardware budget audit, the literature sweep, and three rounds of proposals with skeptic verdicts. Source material and logs live on the host under `~/fwe-run/logs/2026-12-18/find-the-win/`; nothing in this document depends on them being readable. Numbers are measured unless marked "modelled".

Scope reminders. Hardware under test: Kintex UltraScale+ XCKU5P card, 2 GB DDR4 on a 32-bit bus (10.7 GB/s peak, engine streams 7.8 GB/s), PCIe trained Gen3 x4 behind the chipset (about 3.5 GB/s payload, 2.0 to 2.7 GB/s measured with `dd`), 1,824 DSPs of which 118 are used, URAM idle, LUTs 48 percent but CLBs 75 percent full with 0.037 ns of slack at 333 MHz. Host: 8 P-cores with hyper-threading, 70 GB/s measured DRAM, and an RTX 3050 with six gigabytes of VRAM (the brief said eight; six is correct). The settled result that the card cannot help Qwen4's routed experts at K of four or less is taken as given and not redone.

Operational note before anything else. Two host hard-resets happened during the audit while two processes were touching `/dev/xdma0*` at the same time. Before any experiment below: reprogram the card with `fwe-fpga-up`, make sure exactly one process opens the XDMA devices, and do not run the ad-hoc `pwritev` PCIe test script that caused the first reset.

## 1. Why the K-of-four weight streamer could not win here

The card is a bandwidth device on a host that already has far more bandwidth. The engine streams weights from its own DDR4 at 7.8 GB/s; the CPU's IQ4_XS kernel streams them from host DRAM at 69 GB/s at K of two (99 percent of the measured 70 GB/s DRAM peak), and in the real model the FFN stage runs at about 51 GB/s. In decode the trunk runs at a mean K of two (one MTP verify pass per 1.8 generated tokens), so each weight byte is used for 7.5 floating-point operations and both devices are purely bandwidth-bound; the card can only add its 7.8 GB/s to the CPU's 51 to 69, which caps its balanced row share at ten to thirteen percent of the IQ4_XS matrices and its end-to-end gain at the measured 2.5 percent (5.90 to 6.05 tok/s on Qwen3.8 chat decode). Residency compounds this: two gigabytes hold about a quarter of Qwen3.8's 8.3 GB of IQ4_XS FFN rows and about six percent of Qwen4's experts, and re-streaming anything from host RAM over Gen3 x4 arrives at 3.5 GB/s, slower than the card's own DDR4. In prefill the picture inverts but the engine is bypassed: chunks are 32 columns wide, the CPU is compute-bound at 753 GFLOP/s (81 percent of its 0.93 TFLOP/s kernel ceiling), and the card's K-max of four makes `gguf_model.rs` route every chunk past it, so the card idles through the one phase where its compute would matter. Finally the fixed cost of about 110 microseconds per descriptor batch is the same order as a whole 47 MB matrix call at K of two (0.85 ms), so any scheme with many small jobs loses a visible fraction to dispatch. In short: 7.8 GB/s against 70, two gigabytes against 9.5 to 17, K of two where compute would need K of forty or more, and a K-max of four that excludes prefill.

## 2. Rooflines

| Device and feed | Memory roofline | Compute roofline | Measured ceilings | Crossover (IQ4_XS columns K where compute binds) |
|---|---|---|---|---|
| CPU, 8 P-cores AVX2, DDR5-4800 two channels | 70.2 GB/s measured (76.8 spec) | about 4.7 TOPS int8 theoretical; 1.2 TFLOP/s fp32 FMA | IQ4_XS kernel 0.93 TFLOP/s (K 8 to 32), 69.4 GB/s at K 2; Q8_0 kernel 0.49 TFLOP/s | K about 3.5 |
| GPU, RTX 3050 6 GB, GDDR6 96-bit, Gen4 x8 link (about 14 GB/s) | 168 GB/s spec | about 6.8 TFLOP/s fp32; about 13 TMAC/s int8 dense | lm_head 96 to 130 GB/s; fused GDN 51 GB/s decode, 508 GFLOP/s prefill; SM 30 to 55 percent, launch- and recurrence-bound, not roofline-bound | not reached in these models (latency-bound) |
| FPGA fed from its DDR4 (32-bit, one rank) | 7.8 GB/s engine, 10.7 peak; honest ceiling 9.6 to 9.9 after MIG debug | current engine 256 MAC/cycle = 85 GMAC/s (118 DSPs, LUT dot path) | 0.731 beats/cycle, `stall_ddr` 27 percent; 29.4 x K GFLOP/s on IQ4_XS (K 1: 29, K 4: 117, K 32: 940) | K about 41 at one MAC per DSP, 83 packed, about 190 against a full 2 to 3 TMAC/s array |
| FPGA as a DSP array (new dataflow, all free resources) | same 7.8 GB/s unless fed otherwise | 1,706 free DSPs x 2 packed int8 MACs x 333 MHz = 1.14 TMAC/s (2.3 TOPS); plus about 1,000 to 1,500 LUT MACs; realistic after routing and control 2 to 3 TMAC/s, 1.4 to 1.7 TFLOP/s sustained is the planning figure | not built; literature (CD-LLM) reached 83 percent of peak on a clean compute-only datapath, FlightLLM-class designs 6 to 23 percent | about 2x the CPU's practical compute, one fifth of the GPU's |
| FPGA fed over PCIe from host RAM | Gen3 x4: 3.5 GB/s payload, 2.0 to 2.3 GB/s measured H2C via the char device (page pinning per call); Gen3 x8 after a slot swap about 7 GB/s payload | as above | 110 us fixed cost per batch; a DDR4 staging ring doubles DDR4 traffic (write then read) so mixed read/write MIG efficiency, likely 5 to 6 GB/s, becomes a co-bottleneck | at 3.5 GB/s feed and 1.7 TFLOP/s compute, balance is K about 128 |

Arithmetic intensity needed to beat the CPU on an FFN slice: 927 GFLOP/s divided by 7.8 GB/s is 119 FLOP per weight byte, which for IQ4_XS (3.765 FLOP per byte per column) means K of 32 or more. The workloads on this host offer K of two in decode and K of 32 in prefill chunks; K of 64 to 128 exists only if `MAX_BATCH_COLUMNS` is raised.

## 3. Surviving proposals, ranked by corrected gain per unit of effort

Each entry carries the skeptic-corrected numbers, not the proposers'. Baselines: Qwen3.8 chat decode 169.5 ms/step (5.90 tok/s), chat prefill 82.2 ms/token (12.2 tok/s), 30k prefill 174 ms/token (5.75 tok/s, 88 minutes), 30k decode 2.9 tok/s; Qwen4 chat decode 17.9 tok/s, prefill 30.5 tok/s.

### 3.1 Zero-RTL: let the resident slice work during prefill as queued K-of-four tiles, and sweep the decode share (P1)

- Mechanism. Lift the `k > fpga_max_k` bypass in `gguf_model.rs` for the IQ4_XS split path. For each 32-column chunk, split the Q8_K activation set into eight K-of-four tiles and submit them as one descriptor batch per matrix; the CPU keeps the other rows with the existing batched micro-panel kernel. Decode is unchanged; the share sweep is zero code.
- Workload. Qwen3.8 chat and 30k prefill; Qwen3.8 chat decode share sweep at 0.08, 0.10, 0.12, 0.14.
- Corrected gain. Chat prefill plus four to six percent (12.2 to about 12.8 tok/s); 30k prefill plus two to three percent (88 to about 86 minutes); decode most likely stays at the measured plus 2.5 percent because share 0.10 is already at the balance point (the card finishes 21 microseconds late per call today). Share about 0.11 to 0.12 of IQ4_XS rows (0.9 to 1.0 GB). Needs ten or more interleaved runs to be visible above the 2.4 to 3.6 percent run-to-run spread.
- Effort. Host three to five days; RTL none.
- Bit-exact. Yes; each tile is the existing vec_dot-order pipeline on disjoint rows.
- Resources. No fabric change; 1.0 GB DDR4 plus staging and result arenas (fit in the 4 MiB and 12 MiB regions).
- First experiment. After the reprogram: `fwe bench-fpga-calls --probe on` alone on an idle box to split the fixed cost; then five interleaved rounds of chat decode at the four shares; then the prefill path with the bypass lifted at share 0.12 on the 293-token and 1,768-token prompts, comparing `cpu_iq4xs` ms/token (45.5 and 50.9 baselines).
- Why it ranks first. It is the only gain available without a bitstream, and it produces the datum every later milestone needs: the real queued-job rate of the card beside a saturated CPU.

### 3.2 Measurement only: deeper speculative verify (P5) and trellis quants on the CPU

- Mechanism. Run the chat and long prompts with `--spec-draft-max 4` and `8`, log mean accepted tokens per pass and ms/step. Separately, quantize Qwen3.8's FFN to ik_llama.cpp IQ3_KT or IQ2_KT (QTIP-style trellis quants with shipped AVX2 kernels) and measure decode against IQ4_XS.
- Corrected gain. Spec verify: zero to plus five percent decode, and only if a draft reaches four or more accepted tokens per pass; today's acceptance is 1.8. CPU trellis kernel: minus ten to plus ten percent, most likely zero at three bits and a loss at two; prefill minus ten to twenty percent because the batched kernel is already ALU-bound.
- Effort. One to two days each, CPU only, no RTL.
- Bit-exact. Not applicable (CPU only).
- Why it is here. Both settle, cheaply and in the negative direction most likely, whether a wide-K decode regime or a trellis format can ever exist on this host. If the ik_llama KT quants are not faster than IQ4_XS on this box, a hand-written CPTC CPU kernel will not be either, and the trellis direction loses its CPU leg.

### 3.3 DDR4 efficiency debug: ILA on the MIG native interface, then controller tuning

- Mechanism. Add an ILA on `app_en`, `app_rdy`, `app_rd_data_valid` (about 2,000 LUT, 8 to 16 BRAM), find where `app_rdy` drops at 0.731 beats per cycle. Suspects in order: per-bank-group command queues (`TXN_FIFO_DEPTH` 4 with one bank-group bit on x16 parts), refresh batching via user-controlled refresh (up to four percent).
- Corrected gain. Weight stream 7.8 to 9.6 or 9.9 GB/s (plus 23 to 27 percent). In the system: decode balance share moves from about 10 to about 12 percent, worth about plus one percent of the Qwen3.8 step on top of today's 2.5. Nothing for the prefill roles (the card is idle most of the chunk in 3.1 and 3.5, and PCIe-fed in 3.4).
- Effort. One ILA build plus two to four days of MIG debug; the fix may be a controller setting rather than RTL, and may yield less than the full 23 percent.
- Bit-exact. Unaffected.
- Resources. ILA only; removed after.
- First experiment. The ILA build itself; no software precursor exists.
- Why it ranks here. Small system gain, but it is the one hardware measurement the gymnasium has not made, and the number (fraction of DDR4 peak achieved) is the headline figure every FPGA LLM paper reports.

### 3.4 Host-streamed wide-K GEMM, K of 128, card as a compute co-processor (P3)

- Mechanism. Raise `MAX_BATCH_COLUMNS` to 128. For each matrix the host DMA-streams the card's row range from the model mmap through a pinned ring into DDR4 staging while the engine consumes it; the resident two-gigabyte slice streams from DDR4 in parallel. A new dot core: one 256-bit weight beat per cycle feeds a packed-DSP MAC array (1,300 to 1,500 DSPs, two int8 MACs each), activations stationary in URAM (128 x 5,120 Q8_K is 748 KB), fp32 tail via an in-order FMA pool of eight to ten units replaying the per-column vec_dot order. Results fp32 row-major over C2H.
- Workload. Qwen3.8 prefill only (chat and 30k). Decode keeps the K-of-four engine.
- Corrected gain. Chat prefill 1.35 to 1.45x (12.2 to about 16.5 to 17.7 tok/s); 30k prefill 1.15 to 1.2x (88 to about 73 to 76 minutes). Card share 0.55 to 0.65 of IQ4_XS rows. Conditional on the DSP array sustaining at least 1.4 TFLOP/s and the DDR4 holding 5 to 6 GB/s under mixed read and write (the staging ring writes then reads every streamed byte, so DDR4 is a co-bottleneck with PCIe and compute). The 293-token prompt has a partial last chunk of 37 columns where the card is feed-bound.
- Effort. RTL four to six months (new dataflow, second ingress, timing closure on a 75-percent-CLB die); host one to two months (pinned ring, DMA pacing, split scheduler, 128-column GPU buffers).
- Bit-exact. Achievable: integer sums exact, fp32 order preserved by the in-order FMA pool. Returning int32 partials instead is ruled out (20x the result traffic).
- Resources. DSP 1,300 to 1,500 of 1,706 free plus 30 for the pool; URAM 48 to 64 of 64; BRAM about 100 of 342 free; LUT 30 to 45k estimated (CLB fill is the risk); DDR4 two gigabytes resident plus a 128 to 256 MB staging ring.
- First experiment. Software only: (a) `fwe bench-cpu --k 128` to confirm the CPU stays near 927 GFLOP/s; (b) sustained H2C from pinned memory into DDR4 through the engine's own DMA path while the K-of-32 kernel bench saturates the CPU, to get the feed rate under DRAM contention (model assumes at least 2.3 GB/s); (c) a cycle model of a 1,024- and 1,408-DSP array to check the 1.7 TFLOP/s assumption; (d) the comparator: stream the IQ4_XS FFN to the RTX 3050 per 512-token chunk and measure, because it models to 5 to 9 ms/token FFN against this proposal's 16 to 20.
- Why it ranks here despite the largest absolute gain. It is the only FPGA role on this host with a wall-clock change above ten percent, and it is the gymnasium's thesis (a DDR-only FPGA as a compute co-processor beside a desktop CPU, as CD-LLM and SpecMamba do). It is also dominated three to one by the GPU-streaming software route on the same box, which must be stated in any write-up.

### 3.5 Wide-K core on the resident slice only, K of 64 (P2), as the stepping stone to 3.4

- Mechanism. The dot core of 3.4 without the PCIe ingress: weights only from the two-gigabyte DDR4 slice, activations in URAM, time-shared fp32 tail. At K of 32 the card is still DDR4-bound (0.94 TFLOP/s delivered versus 1.36 for a 1,024-DSP array); K of 64 is where it becomes compute-bound, so `MAX_BATCH_COLUMNS` goes to 64 and the CPU kernel is re-verified there.
- Corrected gain. Chat prefill plus twelve to thirteen percent total (about 13.7 tok/s), about plus seven over 3.1; 30k prefill plus five percent (about 6.05 tok/s, about four minutes off 88). Share capped at 0.25 of IQ4_XS rows by the 2.13 GB weight region; the card finishes its slice in about a quarter of the chunk and idles.
- Effort. RTL three to four months; host medium.
- Bit-exact. Yes with the in-order FMA pool.
- Resources. About 1,024 packed DSPs, 16 to 32 URAM, FMA pool, 15 to 25k LUT control.
- First experiment. 3.1's measured prefill numbers, then the cycle model; no RTL until the residency-limited 36 ms/token FFN figure is confirmed against 3.1's measured value.
- Why it is here. Not worth building for its own gain; its value is that it proves the compute-bound regime on this card (the hypothesis's mechanism) and is 3.4's datapath minus the ingress.

### 3.6 Trellis (CPTC, two to three bit) slice resident on the card for Qwen3.8 decode

- Mechanism. The card's two limits are both in bytes, so fewer bits per weight raises both its weights per second and its resident share. CPTC K of 2 or 3 decodes to int8 with two 16-bit multiplies and a 64-entry fold table per lane (256 DSPs, 10 to 15k LUT for 128 lanes per beat); the int8 drops into the existing Q8_K dot path. Host: CPTC encoder (tail-biting Viterbi plus Lloyd tables, no public code), a bit-exact int8 reference decoder, mixed-format bundle, input-side-only Hadamard rotation (left rotation would mix card and CPU rows). The repo's existing `WeightFormat::FpgaCptcTrellis` is a different 8-state TCQ with f32 output and gets replaced or kept as a second unused format.
- Corrected gain. Chat decode plus seven to ten percent at two bits (5.90 to about 6.3 to 6.5 tok/s), plus four to seven at three bits (the realistic quality choice); 30k decode plus five to seven. If the CPU also gets a trellis kernel the card's additive part falls to plus four to seven. Quality: a 22-percent two-bit slice adds about 0.06 KL on top of IQ4_XS's own 0.056, roughly doubling the model's quantization loss for half a token per second; input-only rotation is unpublished and will be worse.
- Effort. RTL three to four months including a pipelining pass to recover slack first; host four to eight weeks.
- Bit-exact. Against a reference we write (the trellis rows define their own decoder and per-row scale chain); CPU rows stay bit-exact with ggml.
- Resources. Plus 256 DSP, plus 10 to 15k LUT, 8 KiB LUTRAM; 1.1 GB DDR4.
- First experiment. 3.1's share sweep (if the IQ4_XS slice at 0.11 to 0.13 does not reach plus four percent, stop); then on the training box, a Python CPTC encoder and decoder, 22 percent of each FFN matrix's rows at K 2 and 3 with input-only rotation, KL against BF16 on held-out text; go only under about 0.06 KL at K 3.
- Why it is here. It is the project's one genuine research contribution (no published FPGA trellis decoder), not a speedup: the gain is small and the quality price is real.

### 3.7 Side model resident on the card beside production Qwen4 (capability demo)

- Mechanism. A dense 0.6B or 1.7B model's linear layers in IQ4_XS resident in DDR4, run by the existing engine with a new host runner on the four E-cores (norms, RoPE, attention over a short KV, SiLU, sampling); four dependent batches per layer. Must live inside `fwe serve` because only one process may own the XDMA device.
- Corrected gain. Not a speedup. About 20 tok/s single-stream decode and 80 to 90 tok/s embedding at K of four for a 0.6B model (232 MB IQ4_XS, 30 ms stream plus 12 ms fixed cost plus host turnaround per pass); about 7 tok/s for a 1.7B. Interference with Qwen4 plausibly under one percent but unmeasured. The GPU's 2.5 GB of free VRAM would run the same model ten to twenty times faster from a stock server with zero code, at a few percent SM contention.
- Effort. Host two to three weeks; RTL none.
- Bit-exact. Yes for every matmul.
- Resources. 0.23 to 1.0 GB DDR4; E-cores; a few hundred MB host RAM.
- First experiment. Half a day: `fwe bench-fpga-queue` with the three matrix shapes of a 0.6B model at K 1 and 4 on the idle card; sum per layer; run Qwen4 chat decode with and without a synthetic card load on CPU 16 to measure interference.
- Why it is here. Only as the demonstration that the card hosts a whole LLM beside production, and as a second set of shapes for the engine.

### 3.8 Enabler, not a gain: time-share the fp32 tail; never block-floating or logarithmic accumulation

- Decision holds: `row_reduce` (fires once per 80 to 272 beats) can serve about ten columns per instance and `scale_mul` four, saving about 4.4k LUT per column; `lane_fma` issues every cycle and cannot be shared. Per added column still costs about 10k LUT whole-design, so K-max rises from four to about nine or ten, not twenty, and delivered rate at K 10 is a third of the CPU's. Block-floating and LNS re-associate the fp32 sum and break the `ids` match (`b5d380bbe7e9` identical with the card on and off). Do it only inside the K-of-64 design of 3.5, where it is a minor saving.

## 4. Refuted proposals and dead ends

- Multi-sequence batched decode with the card as a wide-K row share (P4): VRAM caps concurrent sequences at two to four (about 130 MB each beside 4.88 GB of GPU weights in a 5,242 MiB budget), so K stays at four to eight and the card's role collapses to the ten-percent bandwidth share; the per-column gain was overstated 3.5x versus 1.8x; the GPU GDN recurrence does not batch without a new kernel.
- Recovering exposed per-call overhead on the host side: already implemented (`worker.rs` async pinned worker; `gguf_model.rs` submits, runs the CPU slice, then joins). The 21 microseconds of wait per call is the card finishing late, not the host.
- Extending the K-column architecture to K 5 to 8: 14.4k LUT per column on a 75-percent-CLB die; K 8 is about 163k LUT and will not close.
- Second `fwe_dot_top` or second engine on the same MIG port: shares one 7.8 GB/s stream; 166 to 171k LUT.
- Host-RAM weights at K 32: card rate 0.42 TFLOP/s on its share, slower per row than the CPU; pays only at K 96 to 128 (hence 3.4).
- Filling idle DSPs for decode: at K 2 compute is irrelevant below K about 40.
- Qwen4 MoE anywhere on the card: decode settled; prefill is bound by the K-of-one-per-slot host kernel at 199 GFLOP/s (a software fix worth up to four times, before any hardware); two gigabytes hold six percent of the experts; hot-expert residency changes which bytes stream, not how many.
- Int32 partial sums to the host for bit-exactness: twenty values per output, 116 MB per matrix at K 128.
- Raising the fabric clock: 0.037 ns of slack; plan at 333 MHz.
- DDR4 efficiency as a prefill lever: the card is idle most of each chunk (resident roles) or PCIe-fed (3.4); matters only for decode share.
- Trellis or two-bit as a multiplier on 3.4: at K 128 the card is DSP-bound, so halving bytes does not raise its rate; useful only if the PCIe feed lands under 2 GB/s.
- Whole small sub-networks on the card (lm_head 874 MB, a draft model, GDN state, shared experts, router, QSA indexer, Engram table): streamed at 7.8 GB/s they take 35 to 110 ms per token against the GPU's 168 GB/s with 2.5 GB spare; the Engram table is 20.5 GB; on-chip 3.8 MB holds nothing hot.
- Long-context KV or attention on the card: 1.06 GB at 30k fits, but 136 ms per pass against 6 to 11 ms on the GPU; the software fix for the latency-bound GPU attention is 12 to 25 times better.
- Qwen4 MTP draft layer or any card-resident draft model: refuted in the Qwen4 plan; drafts at 7 to 17 tok/s, slower than the CPU; Qwen3.8's MTP layer is Q6_K and would need requantizing.
- Ternary or BitNet math: no ternary model in use, cannot be post-training requantized, and the CPU at 350 Gweights/s handles it anyway.
- LUT-based (T-MAC style) matmul for IQ4_XS: the engine's 16-entry table folded into a 12-LUT6 product is already the natural mapping; bit-serial tables cost more LUTs, and the card is stream-bound.
- Block-floating or logarithmic accumulation: breaks bit-exactness for no gain over time-sharing.
- Changing the CPU rows' format to help the card: CPU rows never touch the card. Entropy or delta coding of IQ4_XS indices: measured 3.91 of 4 bits entropy, delta worse.
- QTIP 3INST and HYB as card formats: fp16 adders or one RAMB18 per two weights; CPTC gives int8 for less. IQ*_KT: no quality headroom at four bits, poor at two; only a bring-up vehicle.
- Activation-side formats (W4A4, codebook activations): activations are not the bottleneck on either bus; codebooks need retraining.
- Layer-wise instead of row-wise partitioning: whole layers serialize behind the card's stream (145 ms versus 42 for the CPU).
- Two-model serving with Qwen3.8 beside Qwen4: Qwen3.8 needs 4.88 GB of GPU weights; does not fit.
- Not a card item, but larger than anything the card adds: Qwen3.8 decode is a strict relay (CPU FFN 102 ms, then GPU 52 ms with the CPU idle). Interleaving two sequences would raise aggregate throughput up to about 1.5x in software. And GPU weight streaming for prefill (8.3 GB per 512-token chunk over Gen4 x8 at 12 to 14 GB/s, int8 tensor compute) models to 5 to 9 ms/token of FFN against the CPU's 45, roughly 1.8x prefill with zero RTL; it bounds every FPGA prefill proposal above.

## 5. Recommended programme for the gymnasium

Three milestones, each one RTL pull request and one host pull request, each ending in a number the project can state. The ordering is by de-risking: milestone one costs days and produces the measurements milestones two and three are modelled on.

### Milestone 1: the card works in every phase, and we know its real DDR4 efficiency

- Host PR: lift the prefill bypass and tile 32-column chunks into eight K-of-four jobs per matrix, one batch per matrix; add `--fpga-share` for Qwen3.8; interleaved five-round bench protocol for shares 0.08 to 0.14 in decode and 0.12 in prefill; accepted-length histogram and `--spec-draft-max` 4 and 8 runs.
- RTL PR: ILA on the MIG native interface, then whatever controller or refresh change it points to; remove the ILA.
- Headline: "Chat prefill 12.2 to about 12.8 tok/s and the card no longer idles through prefill, bit-exact; weight stream 7.8 to about 9.7 GB/s (about 90 percent of DDR4 peak)." Decode stays near plus three percent; say so.
- Time: two to three weeks including bench runs.
- Cheap experiment before any RTL is written. (a) Reprogram the card; confirm a single XDMA owner. (b) `fwe bench-fpga-calls --probe on` alone, to split the 110 microseconds into H2C, start, polls and C2H. (c) The host-only prefill tiling run at share 0.12 on the 293- and 1,768-token prompts: this measures the card's queued-job rate beside a saturated CPU, the single number that every model in milestones two and three assumes. (d) `fwe bench-cpu --k 64` and `--k 128` to confirm the CPU kernel's 927 GFLOP/s plateau holds at the chunk widths milestones two and three need. If (c) shows the card falling behind the CPU at share 0.12 in prefill, the resident-slice part of milestone two shrinks accordingly and the programme should say why before continuing.

### Milestone 2: the compute-bound regime, proven on the resident slice

- RTL PR: new dot core for K of 64 on DDR4-resident weights: packed-DSP MAC array (about 1,024 DSPs), activations stationary in URAM, in-order fp32 FMA pool, K-wide result packer; preceded by the pipelining pass that recovers timing slack.
- Host PR: `MAX_BATCH_COLUMNS` 64, activation-tile job layout, split scheduler for the 0.25 resident share, CPU kernel verified at K 64.
- Headline: "The card runs at about one TFLOP/s on its slice, DSP-bound rather than DDR4-bound, bit-exact with the CPU; chat prefill 12.2 to about 13.7 tok/s." This is the hypothesis's mechanism demonstrated; the system gain is small because residency caps the slice, and the write-up says that plainly.
- Time: three to four months.
- De-risking before RTL: the cycle model of the 1,024-DSP array checked against milestone one's measured tile rate; an out-of-context synthesis of one shared `row_reduce` fed by a 16-way arbiter to confirm it closes at 333 MHz.

### Milestone 3: the co-processor, fed from host RAM

- RTL PR: second weight ingress (PCIe staging ring in DDR4, two-source arbitration), K of 128 activation store with URAM port multiplexing, array widened to 1,300 to 1,500 DSPs.
- Host PR: `MAX_BATCH_COLUMNS` 128, pinned host ring with DMA pacing, split scheduler overlapping CPU rows, DMA and result readback; prefill-only path.
- Headline: "30k prefill from 88 to about 73 to 76 minutes; chat prefill from 12.2 to about 16.5 to 17.7 tok/s; the card carries 55 to 65 percent of the FFN rows during prefill."
- Time: four to six months RTL plus one to two months host, after milestone two.
- De-risking before RTL: sustained H2C into DDR4 under CPU DRAM contention (needs at least 2.3 GB/s); a mixed read/write MIG efficiency measurement (needs 5 to 6 GB/s); and the comparator run of GPU weight streaming for prefill. If the GPU route lands at the modelled 5 to 9 ms/token FFN, milestone three is still the gymnasium's demonstration but is not the fastest route on the box, and the project should decide knowingly.

What not to put in the programme: anything from section 4, and the trellis slice (3.6) until the CPU-side KT-quant measurement in milestone one has shown whether the format has any leg on this host.

## 6. The slot-swap option (owner decision, never a dependency)

Moving the Kintex into the CPU-attached x16 slot and the RTX 3050 into the chipset slot would train the card at Gen3 x8 (about 7 GB/s payload, expect 4.5 to 5.5 measured) and drop the fixed batch cost by an estimated 10 to 25 percent from the shorter root-port round trip.

Gains. Milestone one decode share: under half a percent of the step (the fixed cost is hidden behind the CPU slice; only the balance share moves, from about 10 to 11 percent). Side-model demo: about plus four to five percent on a 0.6B pass (fixed cost is exposed on dependent batches). Milestone three: the feed becomes DSP-bound instead of PCIe-bound, share rises from about 0.65 to 0.70, about plus three to five percent on top of its numbers.

Costs. The GPU moves to Gen3 x4 behind the chipset, sharing the DMI link with the NVMe that serves Qwen4's Engram lookups and with the NIC: about minus half to two percent on Qwen4 chat decode, minus one to three percent on Qwen4 prefill, and the old weight-streaming GPU mode (inactive today) becomes four times slower. The GPU-streaming prefill route named in section 4 would also lose most of its bandwidth, which argues against the swap if that route is pursued.

Blocking question. The chipset slot reports a 25 W slot power limit, the CEM figure for an x4 or x8 connector; the RTX 3050 6 GB is a full-length card with no auxiliary power connector and draws its 70 W from the slot. The swap is only safe if that connector is physically a full-length, 75 W x16-wired connector. Inspect it before moving anything. If it is an open-ended x4 or x8 connector, the option is closed.

Verdict. It changes no conclusion in this document: the card's limits are its DDR4 stream, its two-gigabyte residency and its fixed batch cost, not PCIe. List it as "about plus three to five percent on milestone three, under one percent elsewhere, for about one to two percent off production Qwen4, probably mechanically impossible"; not worth a trip on its own.
