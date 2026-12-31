# Sixteen 64 GB LRDIMMs on 8 or 16 XCKU5P dies: what 1 TiB of DDR4 behind FPGAs can run

Status: model, 2026-12-30. Companion to [ku5p-custom-board-max-ddr4.md](ku5p-custom-board-max-ddr4.md),
which fixes the per-die memory ceilings in Vivado 2026.1. This document asks the next question: with
sixteen used 64 GB 4Rx4 PC4-2666V LRDIMM sticks (1,024 GiB), spread over eight or sixteen XCKU5P-2FFVB676
dies, what throughput and which models follow, today and after the three engineering steps the engine
roadmap already names.

**Every number in every table is produced by one script from one formula per metric:**
`hw/scripts/ku5p-board-probe/prove_1tb_cluster.py`. `python3 prove_1tb_cluster.py test` runs the
calibration proofs against the one-die bench measurements; `python3 prove_1tb_cluster.py check docs/ku5p-1tb-scaleout-study.md`
fails if any table here drifts from the generator. Numbers quoted in the prose are read off those tables.
Tags: `[measured]` on the bench card or the owner's production boxes, `[vivado]` IP validation,
`[datasheet]`, `[literature]`, `[assumption]` (a modelling choice, swept where it matters).

## 0. Answers first

- **Sixteen dies beat eight on the same sticks by 2.25x.** One stick per die runs the IP at DDR4-2400;
  two sticks per die drop to DDR4-2133 (four ranks per channel), and there are half as many channels.
  Cluster sustained read: 284 GB/s (16 dies) against 126 GB/s (8 dies), see §2.
- **Kimi K3.1 Pro (2.8T, 104B active) is the flagship case, and its per-token bytes are dominated by
  the dense spine, not the experts.** The 594 GB UD-IQ1_S file fits in 1 TiB with 475 GiB to spare; a
  2-bit expert tier with the owner's Q6_K spine is 696 GiB and still fits; native MXFP4 (1,386 GiB) needs
  the 32-stick 2 TiB build. But the Q6_K spine alone is 40 GB per token (50 GB with UD-IQ1_S experts,
  53 GB with 2-bit experts), so 16 dies with spine and attention on the pool deliver 5.3 tok/s plain and
  5.8 with MTP at 2-bit experts (4.9 and 5.4 with the spine on a Strix Halo host): just under the DGX
  Spark's RAM-resident ceiling of 6.2 and 2.7x its SSD-bound 1.93. The owner's 10 to 20 tok/s needs 24
  to 32 single-stick dies, or a Q4 spine, or both: 32 dies with a Q4_K_M spine model at 13 plain, 14
  with MTP (§6.4).
- **A 1T MoE fits with room to spare.** Kimi K2.5 at IQ4_XS experts and a Q8_0 spine is 513 GiB;
  DeepSeek-V3 at Q8_0 everything is 664 GiB. At 2-bit experts Kimi K2.5 is 255 to 284 GiB, so the pool
  holds three to four such models at once, or a 3.7 to 4.1 trillion parameter MoE. Kimi K3.1 Pro (2.8T) fits
  from IQ3_XXS down: 15 GiB of KV room at IQ3_XXS, 250 to 475 GiB at 2-bit and below (§6.3, §6.4).
- **Decode, one stream, 16 dies, 3090-class host doing attention (§8.1):** Kimi K2.5 18.8 tok/s at
  IQ4_XS and 31 at 2-bit; DeepSeek-V3 17 and 26; Qwen3-235B 27 and 42; GLM-5.3-Flash 48 and 76;
  Qwen3-Next-80B 193 and 259; Llama-3.1-405B dense 1.4 and 2.6. These assume the experts are
  **sliced across every die**, not whole experts per die; the whole-expert placement is 1.9 to 3.3x slower
  because 8 routed experts never land evenly on 16 dies (§8.2, exact expectation computed).
- **MTP speculation is worth between -6% and +19% on a MoE here (9% at the measured acceptance), not 2 to 3x.** Every extra verify column routes
  to mostly new experts; the owner's own ledger measured 61% of a step per extra column on
  GLM-5.3-Flash. On the dense Llama it is a real 3x (§8.3). The 2.2 to 2.5x in the brief is a dense-model
  number.
- **Prefill is the weak side until Tier 3.** Today's K<=4 engine gets prefill only 1.4x above decode on a
  MoE (26 against 18.8 tok/s on Kimi K2.5), because four columns touch 30 of 384 experts, nearly four
  tokens' worth of bytes. The packed DSP array (Tier 3) lifts it to ~420 tok/s on 16 dies, stream-bound (§8.4).
- **Three free quads per die give a degree-3 fabric, not a 4x4 torus.** A ring plus opposite chords has
  diameter 4 on 16 dies (same as the torus) and keeps full 100G links; the torus needs 4 links per die or
  half-width links, which lose on serialisation (§3).
- **Sub-4-bit is where the fabric wins outright.** The IQ2_XXS grid and the CPTC trellis decode at the
  DDR4 wire rate in 15 block RAMs (3% of the die) or ~5,700 LUTs (2.6%), where CPUs and GPUs pay
  instructions per weight: the owner's DGX Spark measures IQ2_XS experts at 80% of its bandwidth ceiling and
  IQ3_XXS at 71% against 92 to 94% for Q5_K/Q6_K (§7).
- **No XCKU5P module on the market exposes enough HP I/O for a 72-bit DIMM.** ALINX ACKU5 brings out
  107 HP pins with 2 GB soldered on; iWave's module 144 HP pins in three banks with an unpublished
  pinout; the Chinese core boards publish no pinout. The bare FFVB676 on the carrier, or a small
  single-die sub-module with the DIMM socket on it, is the route to 64 to 128 GiB per die (§10).

## 1. What changed from the brief

The brief that framed this study carried several numbers that the model does not reproduce. Listed so
they are not re-used:

| Brief | Model | Why |
|---|---|---|
| "4 x 4 2D torus, 400 Gbps bisection" on 16 dies | needs 4 links per die; dies have 3 free quads | PCIE4 takes quad 224 for the NVMe root port; 225, 226, 227 remain. A torus on half-quads (50G links) has the same diameter and a worse per-layer sync (§3) |
| MTP K=3 gives "2.2 to 2.5x decode" | 0.94 to 1.19x on MoE, 2.6 to 3.3x on dense | extra verify columns read new experts: 0.61 of a step each `[measured]` (§8.3) |
| "92.5% MIG sustained read" for the LRDIMM channels | used, but as an extrapolation | the 92.5% was measured on a 32-bit single-rank component channel; refresh and DQS overhead are the same mechanism on a DIMM, rank switching on a 4-rank LRDIMM is not in it (§4) |
| Kimi K3 at "~530 GiB IQ4_XS" | Kimi K3.1 Pro is 2.8T `[brief]`: 1,386 GiB at IQ4_XS experts with a Q6_K spine | the 1T figures belong to Kimi K2.5 (K2 architecture); the roster says which is which (§6) |
| Prefill "not bottlenecked at K=4" in Tier 3 | true only with the DSP array | Tier 1 and Tier 2 prefill is 1.4x to 1.7x decode on a MoE (4x only on a dense model): the pass is stream-bound, repeats every 4 columns, and 4 columns touch nearly 4 tokens' worth of experts (§8.4) |
| Kimi K3.1 Pro "13 to 15 tok/s with MTP on 16 dies" | 5.8 with the Q6_K spine; 7.2 with a Q4_K_M spine | 104B active parameters: the spine alone is 40 GB per token at Q6_K, and MTP on a MoE is a 10% lever (§6.4, §8.3) |
| "CPTC 2.2 to 3.1 bpw" and "CPTC-2.5b" | the shipped codec is 2-bit (2.04 to 2.13 bpw with its row scale) | higher-rate trellis variants are not written; the 2-bit one is modelled (§7) |

## 2. Hardware: eight dies with two sticks, or sixteen with one

Per die: one 72-bit DDR4 channel on three HP banks (report §4.2), the 512-bit AXI user interface at
ui_clk = MT/s / 8, one PCIe Gen3 x4 root port with one M.2 NVMe, three free GTY quads.

<!-- TABLE:hardware -->
| Configuration | Pool GiB | Pin peak GB/s per die | Sustained GB/s per die | Cluster pin peak GB/s | Cluster sustained GB/s | ui_clk MHz (512-bit AXI) | DSP48E2 | URAM MiB | NVMe load GB/s | Cold load 1 TiB s |
|---|---|---|---|---|---|---|---|---|---|---|
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | 1,024 | 17.06 | 15.79 | 136.5 | 126.3 | 267 | 14,592 | 18.0 | 28.0 | 39 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | 1,024 | 19.20 | 17.76 | 307.2 | 284.2 | 300 | 29,184 | 36.0 | 56.0 | 20 |
<!-- /TABLE -->

Pin peak is MT/s x 8 data bytes; sustained applies the measured refresh + DQS + residual floor (§4).
Cold load is the whole 1 TiB from the NVMe drives in parallel. The per-die rates:
`[vivado]` LRDIMM 4-rank one slot validates at 833 ps (DDR4-2400), two slots at 938 ps (DDR4-2133), report
§10.2; the 64 GB 8 Gb-DDP 4Rx4 part itself validates the same way in §11.

Compute per configuration, two engines:

<!-- TABLE:compute -->
| Configuration | ui_clk MHz | Tier 1 GMAC/s per die | Tier 1 cluster TOPS | Tier 3 TMAC/s per die | Tier 3 cluster TOPS |
|---|---|---|---|---|---|
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | 267 | 136.5 | 2.18 | 1.54 | 24.58 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | 300 | 153.6 | 4.92 | 1.54 | 49.15 |
<!-- /TABLE -->

Tier 1 is today's dot path (256 MAC per cycle, `[measured]` on the bench at 333 MHz) doubled for the
512-bit AXI and clocked at ui_clk. Tier 3 is 1,536 of the 1,824 DSP48E2 with two INT4xINT8 products per
slice at 500 MHz `[assumption]`, the "packed DSP core" branch of the engine.

## 3. Interconnect: what three free quads can build

Per link: four GTY lanes at 25.78125 Gb/s with Aurora 64b66b, 12.1 GB/s payload. Per-layer
synchronisation is a reduce and a broadcast of the hidden vector (7,168 x 2 bytes): 2 x (diameter x hop
latency + serialisation). Hop latency 250 ns `[assumption]`, swept below.

<!-- TABLE:topology -->
| Topology | Links per die | GB/s per link | Fits 3 free quads | Diameter (hops) | Bisection GB/s | Per-layer sync us | 61 layers ms/token |
|---|---|---|---|---|---|---|---|
| 8-die one-way daisy chain (directed ring) | 1 | 12.1 | yes | 7 | 24.2 | 5.86 | 0.36 |
| 8-die bidirectional ring | 2 | 12.1 | yes | 4 | 48.5 | 4.36 | 0.27 |
| 8-die hypercube (degree 3) | 3 | 12.1 | yes | 3 | 97.0 | 3.86 | 0.24 |
| 16-die one-way daisy chain (directed ring) | 1 | 12.1 | yes | 15 | 24.2 | 9.86 | 0.60 |
| 16-die bidirectional ring | 2 | 12.1 | yes | 8 | 48.5 | 6.36 | 0.39 |
| 16-die ring + opposite chords (degree 3) | 3 | 12.1 | yes | 4 | 97.0 | 4.36 | 0.27 |
| 16-die hypercube (degree 4) | 4 | 12.1 | no (needs 4 quads) | 4 | 194.0 | 4.36 | 0.27 |
| 4x4 torus (degree 4) | 4 | 6.1 | yes | 4 | 97.0 | 6.73 | 0.41 |
<!-- /TABLE -->

On 8 dies the hypercube is exactly degree 3 and has diameter 3. On 16 dies the degree-3 answer is the ring
with a chord to the opposite die (a Möbius ladder): diameter 4, the same as a 4x4 torus, and it keeps full
100G links. The torus on half-quads doubles serialisation and loses. A one-way daisy chain costs 0.33 ms
per token more than the chorded ring at 250 ns per hop on a 61-layer model:

<!-- TABLE:hop_sweep -->
| Hop latency | Daisy chain 16 ms/tok | Ring 16 ms/tok | Ring + chords ms/tok |
|---|---|---|---|
| 100 ns | 0.33 | 0.24 | 0.19 |
| 250 ns | 0.60 | 0.39 | 0.27 |
| 500 ns | 1.06 | 0.63 | 0.39 |
| 1000 ns | 1.97 | 1.12 | 0.63 |
<!-- /TABLE -->

The sync cost is small next to the weight stream (0.27 ms against 40 ms per token for Kimi K2.5 on 16
dies), so the topology choice is about not losing a millisecond, not about winning one. The 100G uplink
to the host shares a quad with one ring link on one die, or the host hangs off a 17th die.

## 4. Proof anchor: the one-die measurements the model must reproduce

The bench card is an XCKU5P-2FFVB676 with 2 GiB of DDR4-2666 on a 32-bit bus. The measured facts the
model is pinned to:

<!-- TABLE:calibration -->
| Quantity | Model | Measured | Where |
|---|---|---|---|
| Bench peak GB/s (2666 MT/s x 4 B) | 10.66 | 10.66 | ui_clk x 32 B |
| Stream floor (fraction of peak = beats/cycle) | 0.9252 | 0.925 | H4 stream |
| Sustained GB/s | 9.87 | 9.86 | H4 stream |
| K=4 GFLOP/s at the measured 9.67 GB/s call rate | 145.6 | 145.6 | m2-step1-measurements.md |
<!-- /TABLE -->

The sustained fraction is 1 - refresh 5.43% - DQS tracking 0.28% - other 1.77% `[measured]`, the physical
DRAM floor after the M4 MIG fix. The same three terms are applied to the DIMM channels. What is not in
them: rank-to-rank turnaround on a 4-rank LRDIMM, which the IP hides behind the data buffer but which
costs cycles on random access; expect a few percent less than the table on mixed read patterns.

Formulas (all in the script):

- **footprint** = FFN params x expert bpw / 8 + spine params x dense bpw / 8. FFN = routed experts plus
  dense FFN layers; spine = attention, shared experts, routers, embeddings, head, kept at Q8_0 (the
  owner's production mix keeps the spine at Q5_K/Q6_K/Q8_0 and only the routed experts at 2-bit).
- **decode ms** = pool + sync + spine + link. Pool = busiest-die weight bytes / per-die sustained. Spine =
  (spine bytes + context x KV bytes) / host DRAM GB/s, or / cluster sustained when attention is sharded on
  the pool. Link = layers x (one 100G round trip + hidden vector both ways).
- **MTP tok/s** = expected accepted tokens (1 - a^(K+1)) / (1 - a) divided by (step factor x plain step +
  K draft-layer passes). Step factor 1 + 0.61 K on MoE `[measured]`, 1.006 on dense `[measured]`.
- **prefill tok/s** = chunk / (passes x per-pass time + host attention). Per pass: distinct experts
  touched by K x active draws (exact expectation), sliced across dies, / per-die sustained, against K x
  active MACs / cluster MAC rate; the larger wins.
- **expected busiest die** = exact expectation of the maximum bin load for `active` experts on `dies`
  dies (dynamic programme over bins), used for the whole-expert placement.

## 5. The three engineering tiers

| Tier | What changes | Bytes per weight | Decode | Prefill | Fabric cost |
|---|---|---|---|---|---|
| 1 | today's bit-exact IQ4_XS engine, datapath doubled to the 512-bit AXI at ui_clk | 4.25 | stream-bound | 1.4x decode on MoE, 4x on dense (K<=4) | engine 66.5k LUT + 118 DSP, shell 39.6k LUT `[measured at 256-bit]`; a doubled engine is ~173k LUT = 80% of the die `[calc]`, tight but it fits |
| 2 | inline codebook/trellis decode (2-bit experts) + MTP K=3 verify in one pass | 2.04 to 2.31 | half the bytes per token | 1.7x decode on MoE | 15 RAMB36 or ~5,700 LUTs (§7) |
| 3 | packed INT4xINT8 DSP array for the prefill GEMMs, shared-exponent blocks | as Tier 2 | unchanged (stream-bound) | one pass per chunk | 1,536 DSP48E2, 500 MHz `[assumption]` |

Tier 3 does not change decode: one token streams every active weight once and no DSP count changes
that. It changes prefill, and it changes how much the host has to do.

## 6. The model roster

Dimensions come from the public configs unless tagged; the script recomputes total and active parameters
from the dimensions and the test asserts they land within 4% of the published totals (12% for active).
Two rosters are fitted, not published: GLM-5.3-Flash (expert size chosen to reproduce the measured
15 to 18 MB Q4 expert record) and Qwen4-35B-A3B (expert count fitted to 35B).

<!-- TABLE:roster -->
| Model | Layers | Experts | Attention | Params B (from dims) | Active B (from dims) | Published total / active B | Routed share % | KV KiB per token (q8_0) | Dims source |
|---|---|---|---|---|---|---|---|---|---|
| Kimi K3.1 Pro (2.8T MoE, flagship case) | 93 | 92 x 896 (16+2 used) | MLA | 2,773.5 | 98.2 | 2800 / 104 | 98.2 | 14 | [brief] 93 layers, 896 experts top-16 + 2 shared, expert hidden 3072 in a 3584 latent, hidden 7168, 96 heads, KDA + gated DSA; [measured] 896 experts / 16 used. Attention is modelled with the MLA shape in every layer (the KDA layers' projections are of that size) plus a fitted 250M per layer for KDA gates, the DSA indexer and conv kernels; latent projections are counted explicitly. 23 layers keep a KV cache [assumption] |
| Kimi K2.5 (K2 architecture, 1T MoE) | 61 | 60 x 384 (8+1 used) | MLA | 1,026.4 | 31.7 | 1043 / 32 | 98.9 | 36 | [literature] Kimi K2 config.json (K2.5 reuses it) |
| DeepSeek-V3 / R1 (671B MoE) | 61 | 58 x 256 (8+1 used) | MLA | 671.0 | 36.6 | 671 / 37 | 97.4 | 36 | [literature] DeepSeek-V3 config.json / technical report |
| Qwen3-235B-A22B | 94 | 94 x 128 (8+0 used) | GQA | 235.1 | 21.6 | 235 / 22 | 96.6 | 100 | [literature] Qwen3 config.json |
| GLM-5.3-Flash (owner's live 2-bit model) | 43 | 43 x 288 (8+1 used) | hybrid | 297.3 | 12.5 | not published | 98.3 | 12 | [measured] 43 MoE layers x 288 experts, 8 routed + 1 shared, record 15-18 MB at Q4 (QUANT_COMBOS.md); hidden/inter chosen to reproduce the record size; attention split [assumption] |
| Qwen3-Next-80B-A3B | 48 | 48 x 512 (10+1 used) | hybrid | 79.0 | 2.9 | 80 / 3 | 97.8 | 13 | [literature] Qwen3-Next config.json; [measured] 48 x 512 = 24,576 experts, 1.46 GiB dense trunk at IQ4_XS |
| Qwen4-35B-A3B | 41 | 41 x 256 (8+1 used) | hybrid | 34.6 | 2.3 | 35 / 3 | 95.5 | 12 | [measured] experts 512 x 2048 gate/up (m3-pipelined-engine.md), 30 GDN + 11 QSA layers; expert count 256 is fitted to 35B [assumption] |
| Llama-3.1-405B (dense) | 126 | dense | GQA | 405.8 | 403.7 | 405 / 405 | 0.0 | 268 | [literature] Llama-3.1 config.json |
<!-- /TABLE -->

### 6.1 Footprints

<!-- TABLE:footprint -->
| Model (footprint GiB: spine at Q8_0, or Q6_K where the model says so; FFN at the column format) | FFN Q8_0 | FFN Q6_K | FFN IQ4_XS | FFN IQ3_XXS | FFN IQ2_XS | FFN CPTC-2b |
|---|---|---|---|---|---|---|
| Kimi K3.1 Pro (2.8T MoE, flagship case) | 2,733 (no fit) | 2,118 (no fit) | 1,386 (no fit) | 1,009 | 771 | 696 |
| Kimi K2.5 (K2 architecture, 1T MoE) | 1,016 | 786 | 513 | 373 | 284 | 255 |
| DeepSeek-V3 / R1 (671B MoE) | 664 | 516 | 340 | 249 | 192 | 173 |
| Qwen3-235B-A22B | 233 | 181 | 120 | 89 | 69 | 63 |
| GLM-5.3-Flash (owner's live 2-bit model) | 294 | 228 | 150 | 109 | 84 | 76 |
| Qwen3-Next-80B-A3B | 78 | 61 | 40 | 29 | 23 | 22 |
| Qwen4-35B-A3B | 34 | 27 | 18 | 13 | 10 | 10 |
| Llama-3.1-405B (dense) | 402 | 327 | 238 | 193 | 164 | 153 |
<!-- /TABLE -->

Llama-3.1-405B is the honest contrast: dense, so its FFN is read every token and its footprint tracks the
FFN format alone. Kimi K3.1 Pro uses the geometry of §6.4 with its Q6_K spine.

### 6.2 Room left for KV cache and prompt cache

<!-- TABLE:kv -->
| Model | KV KiB/token | Free after IQ4_XS | Free after IQ2_XS | Free after CPTC-2b |
|---|---|---|---|---|
| Kimi K3.1 Pro (2.8T MoE, flagship case) | 13.7 | no fit | 253 GiB = 19.3 M tokens | 328 GiB = 25.0 M tokens |
| Kimi K2.5 (K2 architecture, 1T MoE) | 36.5 | 511 GiB = 14.7 M tokens | 740 GiB = 21.3 M tokens | 769 GiB = 22.1 M tokens |
| DeepSeek-V3 / R1 (671B MoE) | 36.5 | 684 GiB = 19.7 M tokens | 832 GiB = 23.9 M tokens | 851 GiB = 24.5 M tokens |
| Qwen3-235B-A22B | 99.9 | 904 GiB = 9.5 M tokens | 955 GiB = 10.0 M tokens | 961 GiB = 10.1 M tokens |
| GLM-5.3-Flash (owner's live 2-bit model) | 11.7 | 874 GiB = 78.4 M tokens | 940 GiB = 84.4 M tokens | 948 GiB = 85.0 M tokens |
| Qwen3-Next-80B-A3B | 12.8 | 984 GiB = 80.9 M tokens | 1,001 GiB = 82.4 M tokens | 1,002 GiB = 82.4 M tokens |
| Qwen4-35B-A3B | 11.7 | 1,006 GiB = 90.3 M tokens | 1,014 GiB = 90.9 M tokens | 1,014 GiB = 91.0 M tokens |
<!-- /TABLE -->

MLA models cache 576 values per layer per token; Qwen3-235B keeps 4 KV heads x 128 in all 94 layers;
the hybrid models (GDN or KDA recurrence with a few full-attention layers) cache only their full-attention
layers. Those millions of tokens are the point of standalone attention on the pool (§9): a prompt cache
that never leaves DDR4.

### 6.3 Capacity at 2-bit

<!-- TABLE:capacity_2bit -->
| Expert format | Expert bpw | Whole-model bpw (Kimi K2.5, spine Q8_0) | Kimi K2.5 GiB | Copies of Kimi K2.5 in 1 TiB | Largest MoE that fits, T params | Kimi K3.1 Pro GiB (Q6_K spine) |
|---|---|---|---|---|---|---|
| IQ4_XS | 4.25 | 4.30 | 513 | 1.99 | 2.05 | 1,386 (no fit) |
| IQ3_XXS | 3.06 | 3.12 | 373 | 2.75 | 2.82 | 1,009 |
| IQ2_XS | 2.31 | 2.38 | 284 | 3.60 | 3.70 | 771 |
| CPTC-2b | 2.04 | 2.14 | 255 | 4.01 | 4.12 | 696 |
<!-- /TABLE -->

### 6.4 Flagship: Kimi K3.1 Pro

What is known: 2.8T total, 104B active `[brief]`; 896 routed experts per layer with 16 used
`[measured, routing trace]`; the owner served the Unsloth UD-IQ1_S file (594 GB, Q6_K spine kept) on a
128 GB DGX Spark at 1.93 tok/s, SSD-bound, streaming about 44 GB per token, with a RAM-resident ceiling of
4 to 6 tok/s and the note that 10 to 20 needs a bigger box `[measured, squeeze ledger]`. The layer
geometry in the roster (93 layers, 1 dense + 92 latent-MoE, expert hidden 3072 in a 3584 latent, hidden
7168, 96 heads, KDA + gated DSA) comes from the brief and is checked only against those anchors: the
script's parameter count from the dimensions lands within 1% of 2.8T; attention is modelled with the MLA
shape in every layer plus a fitted 250M parameters per layer (KDA gates, DSA indexer, convolutions), the
hidden-to-latent projections are counted explicitly, and the active count from the dimensions comes to
98B, 6% under the published 104B. The 1.61 bpw of "UD-IQ1_S" is a fit: the expert rate that makes the
file 594 GB with a Q6_K spine (nominal IQ1_S is 1.56; the Unsloth mix lifts some tensors), so the file-size
test is a consistency check of that fit; the independent checks are the bytes per token (within 15% of
the measured 44 GB) and the active parameters.

<!-- TABLE:k3_spark -->
| Case | File GB | GB per token | tok/s | Source |
|---|---|---|---|---|
| Measured DGX Spark, 128 GB, SSD-bound | 594 | 44.0 | 1.93 | [measured] |
| Spark RAM-resident ceiling (273 GB/s / 44 GB) | 594 | 44.0 | 6.20 | arithmetic; the ledger rounds it to 4 to 6 |
| Model, UD-IQ1_S, 16 dies, Strix Halo host | 589 | 50.2 | 5.14 | this script |
<!-- /TABLE -->

**Fit.** Spine at Q6_K throughout (the owner's rule for this model):

<!-- TABLE:k3_fit -->
| Expert format (spine Q6_K) | Expert bpw | Footprint GB | Footprint GiB | Active GB per token | 8 dies x 2 stick(s) = 1024 GiB | 16 dies x 1 stick(s) = 1024 GiB | 16 dies x 2 stick(s) = 2048 GiB |
|---|---|---|---|---|---|---|---|
| UD-IQ1_S | 1.61 | 589 | 549 | 50.2 | fits, 475 GiB free | fits, 475 GiB free | fits, 1,499 GiB free |
| CPTC-2b | 2.07 | 748 | 696 | 53.1 | fits, 328 GiB free | fits, 328 GiB free | fits, 1,352 GiB free |
| IQ2_XS | 2.31 | 828 | 771 | 54.5 | fits, 253 GiB free | fits, 253 GiB free | fits, 1,277 GiB free |
| IQ3_XXS | 3.06 | 1,083 | 1,009 | 59.1 | fits, 15 GiB free | fits, 15 GiB free | fits, 1,039 GiB free |
| MXFP4 | 4.25 | 1,488 | 1,386 | 66.4 | 362 GiB overflow | 362 GiB overflow | fits, 662 GiB free |
<!-- /TABLE -->

Native MXFP4 (4-bit mantissas with one shared 8-bit exponent per block of 32) does not fit sixteen
sticks; it fits the 16-die dual-slot build (32 sticks, 2 TiB, DDR4-2133) with 662 GiB spare, and it maps
onto the DSP48E2 as an integer dot product with one exponent shift per block, no per-sub-block fp32 in
the LUTs. Every other format fits 1 TiB. IQ3_XXS fits with 15 GiB to spare, about 1.1 million tokens of KV.

**Throughput.** Host for the spine: the Strix Halo class box (the 24 GB GPU cannot hold a 40 GB spine).
MXFP4 rows on the 1 TiB builds assume the overflow is streamed from the NVMe array at every token
(uniform expert hotness; a hot-set cache does better).

<!-- TABLE:k3_throughput -->
| Dies x sticks | Experts | GiB | NVMe overflow GiB | pool ms | NVMe ms | host spine+KV ms | sync+link ms | K=1 tok/s | MTP K=3 tok/s (a=0.84) | Prefill Tier 1 tok/s | Prefill Tier 3 tok/s |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 8x2 | UD-IQ1_S | 549 | 0 | 78.10 | 0.00 | 158.12 | 1.51 | 4.2 | 4.6 | 13 | 78 |
| 8x2 | CPTC-2b | 696 | 0 | 100.66 | 0.00 | 158.12 | 1.51 | 3.8 | 4.2 | 10 | 65 |
| 8x2 | IQ2_XS | 771 | 0 | 112.06 | 0.00 | 158.12 | 1.51 | 3.7 | 4.0 | 9 | 60 |
| 8x2 | IQ3_XXS | 1,009 | 0 | 148.45 | 0.00 | 158.12 | 1.51 | 3.2 | 3.6 | 7 | 49 |
| 8x2 | MXFP4 | 1,386 | 362 | 152.78 | 240.84 | 158.12 | 1.51 | 1.8 | 2.0 | - | - |
| 16x1 | UD-IQ1_S | 549 | 0 | 34.71 | 0.00 | 158.12 | 1.56 | 5.1 | 5.6 | 26 | 123 |
| 16x1 | CPTC-2b | 696 | 0 | 44.73 | 0.00 | 158.12 | 1.56 | 4.9 | 5.4 | 21 | 108 |
| 16x1 | IQ2_XS | 771 | 0 | 49.80 | 0.00 | 158.12 | 1.56 | 4.8 | 5.2 | 19 | 102 |
| 16x1 | IQ3_XXS | 1,009 | 0 | 65.97 | 0.00 | 158.12 | 1.56 | 4.4 | 4.9 | 15 | 87 |
| 16x1 | MXFP4 | 1,386 | 362 | 67.89 | 120.42 | 158.12 | 1.56 | 2.9 | 3.2 | - | - |
| 16x2 | UD-IQ1_S | 549 | 0 | 39.05 | 0.00 | 158.12 | 1.56 | 5.0 | 5.5 | 24 | 116 |
| 16x2 | CPTC-2b | 696 | 0 | 50.33 | 0.00 | 158.12 | 1.56 | 4.8 | 5.2 | 19 | 102 |
| 16x2 | IQ2_XS | 771 | 0 | 56.03 | 0.00 | 158.12 | 1.56 | 4.6 | 5.1 | 17 | 96 |
| 16x2 | IQ3_XXS | 1,009 | 0 | 74.22 | 0.00 | 158.12 | 1.56 | 4.3 | 4.7 | 13 | 80 |
| 16x2 | MXFP4 | 1,386 | 0 | 103.09 | 0.00 | 158.12 | 1.56 | 3.8 | 4.2 | 10 | 64 |
<!-- /TABLE -->

The pool is not the limit: on 16 dies the routed experts cost 35 to 66 ms per token, the Q6_K spine on a
256 GB/s host costs 158 ms. Moving the spine onto the pool (§8.5 style, all 284 GB/s shared) gives 5.3
tok/s at 2-bit experts. Reaching the owner's goal is a bandwidth question with three levers, swept here
with attention and spine on the pool and 2-bit experts:

<!-- TABLE:k3_path -->
| Dies (1 stick each) | Pool GiB | Sustained GB/s | Spine format | GB per token (CPTC-2b experts) | Footprint GiB | K=1 tok/s, pool attention | MTP K=3 tok/s |
|---|---|---|---|---|---|---|---|
| 16 | 1,024 | 284.2 | Q6_K | 53.1 | 696 | 5.3 | 5.8 |
| 16 | 1,024 | 284.2 | Q4_K_M | 42.8 | 687 | 6.6 | 7.2 |
| 24 | 1,536 | 426.3 | Q6_K | 53.1 | 696 | 8.0 | 8.8 |
| 24 | 1,536 | 426.3 | Q4_K_M | 42.8 | 687 | 9.9 | 10.8 |
| 32 | 2,048 | 568.4 | Q6_K | 53.1 | 696 | 10.6 | 11.6 |
| 32 | 2,048 | 568.4 | Q4_K_M | 42.8 | 687 | 13.1 | 14.4 |
<!-- /TABLE -->

Twenty-four single-stick dies (1.5 TiB, 426 GB/s) with a Q4_K_M spine reach about 10 tok/s plain;
thirty-two (2 TiB, 568 GB/s) reach 13 plain and 14 with MTP. Keeping the Q6_K spine costs about a fifth of
that. The 2-bit expert tier over UD-IQ1_S is a quality move at a small bandwidth cost (53.1 against 50.2
GB per token), because three quarters of the bytes per token are the spine, not the experts.

**Long context.** KDA layers keep a fixed recurrent state and only the gated-DSA layers (modelled as 23
of 93, MLA-style 576 values per token) hold a KV cache, so a million tokens is 13 GiB of KV, against
189 GiB for the same model with dense GQA attention in every layer:

<!-- TABLE:k3_context -->
| Context | K3.1 KV GiB (23 DSA layers) | K3.1 tok/s, Strix Halo host | K3.1 tok/s, pool attention | dense-GQA KV GiB | dense tok/s, host | dense tok/s, pool |
|---|---|---|---|---|---|---|
| 8,192 | 0.1 | 4.9 | 5.3 | 1.5 | 4.5 | 4.9 |
| 131,072 | 1.7 | 4.7 | 5.2 | 24.7 | 3.1 | 3.4 |
| 1,000,000 | 13.1 | 3.9 | 4.2 | 188.5 | 1.0 (no fit) | 1.1 |
<!-- /TABLE -->

That is why this architecture suits a DDR4 pool at 1M context: the per-token KV read is 13.75 KiB x
context, 14 GB at a million tokens, a 28% tax on the 50 GB weight stream; a dense-attention model of the
same size would read 200 GB of KV per token at that depth, four times its weights, and its 44 GB spine
plus KV would outgrow a 120 GB host at about 400k tokens.

## 7. Sub-4-bit weights: the fabric's unfair advantage

The owner's production GLM-5.3-Flash runs its 288 routed experts per layer at IQ2_XS / IQ3_XXS with the
dense spine at Q5_K / Q6_K / Q8_0 `[measured]`, and holds up in daily use. That mix is what this section
assumes for every MoE: 2-bit experts, 8-bit spine.

### 7.1 Formats

<!-- TABLE:formats -->
| Format | bpw (row 7168) | Bandwidth multiplier vs IQ4_XS | Quality evidence | Evidence class |
|---|---|---|---|---|
| Q8_0 | 8.50 | 0.50 | reference class; KLD not in local corpus | literature |
| Q6_K | 6.56 | 0.65 | KLD 0.0055 vs FP16 (Llama-3-8B, UD-Q6_K) | literature |
| Q4_K_M | 4.89 | 0.87 | KLD 0.028 to 0.031 (Llama-3-8B) | literature |
| IQ4_XS | 4.25 | 1.00 | KLD 0.036 (Llama-3-8B); 0.0088 (Mistral-7B) | literature |
| IQ3_XXS | 3.06 | 1.39 | KLD 0.18 at 3.05 bpw (Llama-3-8B); 0.033 (Mistral-7B) | literature |
| IQ2_XS | 2.31 | 1.84 | no local KLD; in production as the expert tier of the owner's 2-bit GLM-5.3-Flash | measured-live |
| IQ2_XXS | 2.06 | 2.06 | no local KLD; QTIP 2-bit (trellis) Llama-2-7B ppl 6.08 vs FP16 5.12 is the 2-bit reference | literature |
| CPTC-2b | 2.04 | 2.09 | shipped codec; +0.87 dB SQNR over flat 2-bit Lloyd-Max; no KLD measured | measured |
| UD-IQ1_S | 1.61 | 2.64 | effective expert bpw FITTED so the Kimi K3 file with a Q6_K spine is 594 GB (nominal IQ1_S 1.56; the Unsloth mix lifts some tensors); served at 1.93 tok/s SSD-bound on the owner's DGX Spark | fitted to a measured file size |
| MXFP4 | 4.25 | 1.00 | native QAT format of Kimi K3.1 Pro: 4-bit mantissas, one 8-bit shared exponent per 32 (4.25 bpw); no requantisation loss | literature |
<!-- /TABLE -->

The quality column is the honest one. The local corpus has literature KLD for the k-quants and IQ4/IQ3 on
8B models, the shipped CPTC codec has an SQNR gain but no KLD, and the only evidence for 2-bit experts on
a large MoE is the owner's live model. A per-tensor KLD run of UD-Q6_K against Q8_0 and of the 2-bit expert
tier against IQ4_XS is the open measurement that would settle the quality tier (QUANT_COMBOS.md lists it).

### 7.2 Effective bandwidth

<!-- TABLE:effective_bw -->
| Configuration | Expert format | Sustained GB/s | x | IQ4_XS-equivalent GB/s |
|---|---|---|---|---|
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | IQ4_XS | 126.3 | 1.00 | 126.3 |
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | IQ3_XXS | 126.3 | 1.39 | 175.4 |
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | IQ2_XS | 126.3 | 1.84 | 232.4 |
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | CPTC-2b | 126.3 | 2.09 | 263.7 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | IQ4_XS | 284.2 | 1.00 | 284.2 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | IQ3_XXS | 284.2 | 1.39 | 394.8 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | IQ2_XS | 284.2 | 1.84 | 522.9 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | CPTC-2b | 284.2 | 2.09 | 593.4 |
<!-- /TABLE -->

### 7.3 Why the fabric decodes codebooks and trellises for free

On a CPU or GPU an IQ2_XXS block costs a 256-entry grid lookup per 8 weights, a sign table lookup, a
scale multiply and the unpack shuffles: instructions per weight byte, and the measured result on the
owner's DGX Spark is IQ2_XS experts at 80% and IQ3_XXS at 71% of the box's bandwidth ceiling where Q5_K and
Q6_K reach 92 to 94% `[measured]`. A trellis (CPTC) is worse for a SIMD machine: the state transition
is sequential along the row.

On the die the grid is a ROM. One RAMB36E2 (4,608 bytes) holds the 2 KB IQ2_XXS grid and serves two
lookups per clock from its two ports; the trellis is a 3-bit state register, an 8 x 4 next-state table and
an 8-entry centroid mux per decoder, one weight per clock, and rows decode independently so the wire rate
sets the decoder count:

<!-- TABLE:decoders -->
| Configuration | Wire GB/s per die | ui_clk MHz | IQ2_XXS weights/clk | grid lookups/clk | RAMB36 needed | % of 480 | CPTC weights/clk | trellis decoders | LUTs (24 each) | % of LUTs |
|---|---|---|---|---|---|---|---|---|---|---|
| 8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133) | 15.8 | 267 | 229.7 | 28.7 | 15 | 3.1 | 236.9 | 237 | 5,688 | 2.6 |
| 16 x XCKU5P, 1 stick per die (single slot, DDR4-2400) | 17.8 | 300 | 229.7 | 28.7 | 15 | 3.1 | 236.9 | 237 | 5,688 | 2.6 |
<!-- /TABLE -->

About three percent of the block RAM (3.1%) or under three percent of the LUTs turns 17.8 GB/s of 2-bit codes into
INT8 operands for the DSP array at the DDR4 wire rate. The CPU-side cost disappears, and the bytes per
token halve. That is the whole Tier 2 case.

## 8. Throughput

Host partner for the "host attention" tables: a 24 GB 3090/4090-class GPU over the 100G tether. The
other partners and the no-host case are in §9. Context 8,192 tokens. Acceptance 0.84 for MTP `[measured,
GLM-5.3-Flash exact MTP at temperature 0]`.

Hosts considered:

<!-- TABLE:hosts -->
| Host partner | DRAM GB/s | TFLOP/s used | Memory for spine + KV GB | Source |
|---|---|---|---|---|
| mini-PC x86 (Ryzen 9 7945HX class, DDR5-5600 dual) | 80.0 | 0.9 | 90 | [datasheet] 89.6 GB/s spec; 80 used; 96 GB DDR5, 90 usable. 0.92 TFLOP/s = measured CPU IQ4_XS kernel on the bench i7, used as the CPU proxy |
| RTX 3090/4090 24 GB | 936.0 | 80.0 | 22 | [datasheet] 3090 936 GB/s; 80 TFLOP/s = conservative fp16 tensor share; 22 of 24 GB usable |
| Strix Halo 128 GB box | 256.0 | 25.0 | 120 | [datasheet] 256 GB/s LPDDR5X-8000; 25 TFLOP/s fp16 class; 120 of 128 GB usable |
<!-- /TABLE -->

### 8.1 Attention on the host, experts sliced across the pool

<!-- TABLE:decode_host -->
| Dies | Model | Tier | Experts | GiB | pool ms | sync ms | host spine+KV ms | link ms | K=1 tok/s | MTP K=3 tok/s (a=0.84) | Prefill tok/s (512 chunk) | Prefill bound |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 1 | IQ4_XS | 1,386 | 206.18 (weights exceed the pool: not runnable) | 0.36 | 43.25 (spine + KV exceed host memory) | 1.15 | 4.0 | - | 5 | stream (K=4) |
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 2 | CPTC-2b | 696 | 100.66 | 0.36 | 43.25 (spine + KV exceed host memory) | 1.15 | 6.9 | 7.5 | 10 | stream (K=4) |
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 3 | CPTC-2b | 696 | 100.66 | 0.36 | 43.25 (spine + KV exceed host memory) | 1.15 | 6.9 | 7.5 | 80 | stream (K=512) |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 1 | IQ4_XS | 513 | 90.58 | 0.24 | 11.85 | 0.75 | 9.7 | - | 12 | stream (K=4) |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 2 | CPTC-2b | 255 | 44.01 | 0.24 | 11.85 | 0.75 | 17.6 | 19.2 | 24 | stream (K=4) |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 3 | CPTC-2b | 255 | 44.01 | 0.24 | 11.85 | 0.75 | 17.6 | 19.2 | 216 | stream (K=512) |
| 8x | DeepSeek-V3 / R1 (671B MoE) | Tier 1 | IQ4_XS | 340 | 90.95 | 0.24 | 17.35 | 0.75 | 9.1 | - | 12 | stream (K=4) |
| 8x | DeepSeek-V3 / R1 (671B MoE) | Tier 2 | CPTC-2b | 173 | 44.16 | 0.24 | 17.35 | 0.75 | 16.0 | 17.4 | 25 | stream (K=4) |
| 8x | DeepSeek-V3 / R1 (671B MoE) | Tier 3 | CPTC-2b | 173 | 44.16 | 0.24 | 17.35 | 0.75 | 16.0 | 17.4 | 301 | stream (K=512) |
| 8x | Qwen3-235B-A22B | Tier 1 | IQ4_XS | 120 | 59.70 | 0.27 | 9.27 | 1.07 | 14.2 | - | 19 | stream (K=4) |
| 8x | Qwen3-235B-A22B | Tier 2 | CPTC-2b | 63 | 29.46 | 0.27 | 9.27 | 1.07 | 25.0 | 27.4 | 38 | stream (K=4) |
| 8x | Qwen3-235B-A22B | Tier 3 | CPTC-2b | 63 | 29.46 | 0.27 | 9.27 | 1.07 | 25.0 | 27.4 | 614 | compute (K=512) |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 1 | IQ4_XS | 150 | 34.14 | 0.14 | 5.04 | 0.50 | 25.1 | - | 31 | stream (K=4) |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 2 | CPTC-2b | 76 | 16.78 | 0.14 | 5.04 | 0.50 | 44.5 | 48.2 | 62 | stream (K=4) |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 3 | CPTC-2b | 76 | 16.78 | 0.14 | 5.04 | 0.50 | 44.5 | 48.2 | 722 | stream (K=512) |
| 8x | Qwen3-Next-80B-A3B | Tier 1 | IQ4_XS | 40 | 6.35 | 0.10 | 1.72 | 0.51 | 115.0 | - | 161 | stream (K=4) |
| 8x | Qwen3-Next-80B-A3B | Tier 2 | CPTC-2b | 22 | 3.36 | 0.10 | 1.72 | 0.51 | 175.3 | 190.2 | 300 | stream (K=4) |
| 8x | Qwen3-Next-80B-A3B | Tier 3 | CPTC-2b | 22 | 3.36 | 0.10 | 1.72 | 0.51 | 175.3 | 190.2 | 2,412 | stream (K=512) |
| 8x | Qwen4-35B-A3B | Tier 1 | IQ4_XS | 18 | 4.34 | 0.09 | 1.51 | 0.44 | 156.9 | - | 240 | stream (K=4) |
| 8x | Qwen4-35B-A3B | Tier 2 | CPTC-2b | 10 | 2.30 | 0.09 | 1.51 | 0.44 | 230.9 | 249.6 | 445 | stream (K=4) |
| 8x | Qwen4-35B-A3B | Tier 3 | CPTC-2b | 10 | 2.30 | 0.09 | 1.51 | 0.44 | 230.9 | 249.6 | 4,721 | stream (K=512) |
| 8x | Llama-3.1-405B (dense) | Tier 1 | IQ4_XS | 238 | 1,387.10 | 0.87 | 86.37 (spine + KV exceed host memory) | 1.94 | 0.7 | - | 3 | stream (K=4) |
| 8x | Llama-3.1-405B (dense) | Tier 2 | CPTC-2b | 153 | 656.68 | 0.87 | 86.37 (spine + KV exceed host memory) | 1.94 | 1.3 | 4.1 | 3 | compute (K=4) |
| 8x | Llama-3.1-405B (dense) | Tier 3 | CPTC-2b | 153 | 656.68 | 0.87 | 86.37 (spine + KV exceed host memory) | 1.94 | 1.3 | 4.1 | 33 | compute (K=512) |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 1 | IQ4_XS | 1,386 | 91.62 (weights exceed the pool: not runnable) | 0.41 | 43.25 (spine + KV exceed host memory) | 1.15 | 7.3 | - | 11 | stream (K=4) |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 2 | CPTC-2b | 696 | 44.73 | 0.41 | 43.25 (spine + KV exceed host memory) | 1.15 | 11.2 | 12.2 | 22 | stream (K=4) |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 3 | CPTC-2b | 696 | 44.73 | 0.41 | 43.25 (spine + KV exceed host memory) | 1.15 | 11.2 | 12.2 | 157 | stream (K=512) |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 1 | IQ4_XS | 513 | 40.25 | 0.27 | 11.85 | 0.75 | 18.8 | - | 26 | stream (K=4) |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 2 | CPTC-2b | 255 | 19.56 | 0.27 | 11.85 | 0.75 | 30.8 | 33.6 | 52 | stream (K=4) |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 3 | CPTC-2b | 255 | 19.56 | 0.27 | 11.85 | 0.75 | 30.8 | 33.6 | 419 | stream (K=512) |
| 16x | DeepSeek-V3 / R1 (671B MoE) | Tier 1 | IQ4_XS | 340 | 40.42 | 0.27 | 17.35 | 0.75 | 17.0 | - | 27 | stream (K=4) |
| 16x | DeepSeek-V3 / R1 (671B MoE) | Tier 2 | CPTC-2b | 173 | 19.62 | 0.27 | 17.35 | 0.75 | 26.3 | 28.7 | 54 | stream (K=4) |
| 16x | DeepSeek-V3 / R1 (671B MoE) | Tier 3 | CPTC-2b | 173 | 19.62 | 0.27 | 17.35 | 0.75 | 26.3 | 28.7 | 536 | stream (K=512) |
| 16x | Qwen3-235B-A22B | Tier 1 | IQ4_XS | 120 | 26.53 | 0.32 | 9.27 | 1.07 | 26.9 | - | 42 | stream (K=4) |
| 16x | Qwen3-235B-A22B | Tier 2 | CPTC-2b | 63 | 13.09 | 0.32 | 9.27 | 1.07 | 42.1 | 46.2 | 82 | stream (K=4) |
| 16x | Qwen3-235B-A22B | Tier 3 | CPTC-2b | 63 | 13.09 | 0.32 | 9.27 | 1.07 | 42.1 | 46.2 | 951 | compute (K=512) |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 1 | IQ4_XS | 150 | 15.17 | 0.16 | 5.04 | 0.50 | 47.9 | - | 68 | stream (K=4) |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 2 | CPTC-2b | 76 | 7.46 | 0.16 | 5.04 | 0.50 | 76.0 | 82.2 | 137 | stream (K=4) |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 3 | CPTC-2b | 76 | 7.46 | 0.16 | 5.04 | 0.50 | 76.0 | 82.2 | 1,371 | stream (K=512) |
| 16x | Qwen3-Next-80B-A3B | Tier 1 | IQ4_XS | 40 | 2.82 | 0.13 | 1.72 | 0.51 | 192.8 | - | 355 | stream (K=4) |
| 16x | Qwen3-Next-80B-A3B | Tier 2 | CPTC-2b | 22 | 1.49 | 0.13 | 1.72 | 0.51 | 259.1 | 281.1 | 649 | stream (K=4) |
| 16x | Qwen3-Next-80B-A3B | Tier 3 | CPTC-2b | 22 | 1.49 | 0.13 | 1.72 | 0.51 | 259.1 | 281.1 | 4,388 | stream (K=512) |
| 16x | Qwen4-35B-A3B | Tier 1 | IQ4_XS | 18 | 1.93 | 0.11 | 1.51 | 0.44 | 251.1 | - | 525 | stream (K=4) |
| 16x | Qwen4-35B-A3B | Tier 2 | CPTC-2b | 10 | 1.02 | 0.11 | 1.51 | 0.44 | 325.1 | 351.5 | 952 | stream (K=4) |
| 16x | Qwen4-35B-A3B | Tier 3 | CPTC-2b | 10 | 1.02 | 0.11 | 1.51 | 0.44 | 325.1 | 351.5 | 7,571 | stream (K=512) |
| 16x | Llama-3.1-405B (dense) | Tier 1 | IQ4_XS | 238 | 616.39 | 0.93 | 86.37 (spine + KV exceed host memory) | 1.94 | 1.4 | - | 6 | stream (K=4) |
| 16x | Llama-3.1-405B (dense) | Tier 2 | CPTC-2b | 153 | 291.81 | 0.93 | 86.37 (spine + KV exceed host memory) | 1.94 | 2.6 | 8.0 | 7 | compute (K=4) |
| 16x | Llama-3.1-405B (dense) | Tier 3 | CPTC-2b | 153 | 291.81 | 0.93 | 86.37 (spine + KV exceed host memory) | 1.94 | 2.6 | 8.0 | 59 | compute (K=512) |
<!-- /TABLE -->

Reading the Kimi K2.5 row on 16 dies: 40 ms of the 53 ms token is the pool streaming 8 experts x 60
layers (11.2 GB at IQ4_XS, 5.4 GB at 2-bit) at 284 GB/s; 12 ms is the host reading the 10 GB Q8_0 spine
plus KV; the fabric sync and the host link are about 1 ms together. The per-die stream is the only big
term; the 16-channel build wins 1.9x over the 8-channel one (9.7 to 18.8 tok/s), short of the 2.25x
bandwidth ratio only because the host spine term does not scale with dies.

### 8.2 Placement: slice every expert, do not place whole experts

<!-- TABLE:placement -->
| Dies | Model | E[busiest die experts/layer] whole-expert | experts/die/layer sliced | pool ms sliced | pool ms whole-expert | tok/s sliced | tok/s whole-expert |
|---|---|---|---|---|---|---|---|
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | 4.20 | 2.00 | 206.18 | 431.28 | 4.0 | 2.1 |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | 2.60 | 1.00 | 90.58 | 232.60 | 9.7 | 4.1 |
| 8x | DeepSeek-V3 / R1 (671B MoE) | 2.60 | 1.00 | 90.95 | 228.24 | 9.1 | 4.1 |
| 8x | Qwen3-235B-A22B | 2.60 | 1.00 | 59.70 | 155.06 | 14.2 | 6.0 |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | 2.60 | 1.00 | 34.14 | 88.66 | 25.1 | 10.6 |
| 8x | Qwen3-Next-80B-A3B | 3.02 | 1.25 | 6.35 | 15.34 | 115.0 | 56.5 |
| 8x | Qwen4-35B-A3B | 2.60 | 1.00 | 4.34 | 11.27 | 156.9 | 75.2 |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | 3.08 | 1.00 | 91.62 | 280.49 | 7.3 | 3.1 |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | 2.06 | 0.50 | 40.25 | 163.76 | 18.8 | 5.7 |
| 16x | DeepSeek-V3 / R1 (671B MoE) | 2.06 | 0.50 | 40.42 | 159.81 | 17.0 | 5.6 |
| 16x | Qwen3-235B-A22B | 2.06 | 0.50 | 26.53 | 109.46 | 26.9 | 8.3 |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | 2.06 | 0.50 | 15.17 | 62.59 | 47.9 | 14.6 |
| 16x | Qwen3-Next-80B-A3B | 2.33 | 0.62 | 2.82 | 10.52 | 192.8 | 77.6 |
| 16x | Qwen4-35B-A3B | 2.06 | 0.50 | 1.93 | 7.96 | 251.1 | 99.9 |
<!-- /TABLE -->

With whole experts on single dies, a token's 8 experts land on about 6 of 16 dies and the busiest die
holds 2 of them on average (the exact expectation is in the table), while the others idle for that layer.
Slicing each expert's rows across all dies (tensor-parallel inside the expert) streams exactly 1/16 of the
active bytes per die, at the cost of the per-layer reduce the sync column already pays. The sliced
placement is the one assumed everywhere else in this document.

### 8.3 MTP on a MoE is a small win

<!-- TABLE:mtp_moe -->
| Acceptance source | Model | a | tokens/step K=3 | step cost factor | net speedup |
|---|---|---|---|---|---|
| Qwen4-35B-A3B MTP (measured, 128k ctx) | Kimi K2.5 (K2 architecture, 1T MoE) | 0.90 | 3.42 | 2.83 | 1.19 |
| Qwen4-35B-A3B MTP (measured, 128k ctx) | Llama-3.1-405B (dense) | 0.90 | 3.42 | 1.01 | 3.32 |
| GLM-5.3-Flash exact MTP alone, temp 0 | Kimi K2.5 (K2 architecture, 1T MoE) | 0.84 | 3.14 | 2.83 | 1.09 |
| GLM-5.3-Flash exact MTP alone, temp 0 | Llama-3.1-405B (dense) | 0.84 | 3.14 | 1.01 | 3.05 |
| GLM-5.3-Flash exact MTP, temp 1.0 | Kimi K2.5 (K2 architecture, 1T MoE) | 0.74 | 2.69 | 2.83 | 0.94 |
| GLM-5.3-Flash exact MTP, temp 1.0 | Llama-3.1-405B (dense) | 0.74 | 2.69 | 1.01 | 2.62 |
<!-- /TABLE -->

The step factor is the measured marginal cost of a verify column on GLM-5.3-Flash (0.61 of a step each,
set by new expert bytes). The "net speedup" column is accepted tokens per step over step cost. At the
measured acceptance of 0.84 a MoE gains 9%; at temperature 1.0 it loses. The dense Llama keeps the
textbook 3x because its K<=4 verify shares every weight read `[measured: +0.6% engine time at K=4]`. A
verify path that reads each expert once for all columns that routed to it is already assumed here; the
remaining cost is that different columns want different experts.

### 8.4 Prefill: K<=4 is the wall until the DSP array lands

<!-- TABLE:prefill_k -->
| Dies | Tier (Kimi K2.5, 512-token chunk, 3090 host) | K per pass | passes | stream s | compute s | host s | tok/s | bound |
|---|---|---|---|---|---|---|---|---|
| 8x | Tier 1 | 4 | 128 | 43.95 | 10.10 | 0.22 | 12 | stream |
| 8x | Tier 2 | 4 | 128 | 21.36 | 10.10 | 0.22 | 24 | stream |
| 8x | Tier 3 | 512 | 1 | 2.07 | 0.90 | 0.22 | 216 | stream |
| 16x | Tier 1 | 4 | 128 | 19.53 | 4.49 | 0.22 | 26 | stream |
| 16x | Tier 2 | 4 | 128 | 9.49 | 4.49 | 0.22 | 52 | stream |
| 16x | Tier 3 | 512 | 1 | 0.92 | 0.45 | 0.22 | 419 | stream |
<!-- /TABLE -->

Tier 1 and 2 repeat the expert stream every 4 columns (128 passes for a 512-token chunk); each pass
touches 30 of the 384 experts per layer, nearly four tokens' worth of bytes, so the pass is stream-bound
and prefill is only 1.4x decode (Tier 1) to 1.7x (Tier 2). On a dense model the same K=4 pass is a true
4x. Tier 3 processes the whole chunk in one pass: all 384 experts per layer once (0.9 s at 2-bit on 16
dies), with the DSP array needing 0.45 s for the MACs, so the pass stays stream-bound and prefill reaches
~420 tok/s on Kimi K2.5. The host attention term (0.22 s on the 3090 for a 512-token chunk at 8k context) is
not the limit at this context; at 128k it is.

### 8.5 Attention sharded on the pool (no GPU)

<!-- TABLE:decode_fpga -->
| Dies | Model | Tier | Experts | GiB | pool ms | sync ms | pool spine+KV ms | link ms | K=1 tok/s | MTP K=3 tok/s (a=0.84) | Prefill tok/s (512 chunk) | Prefill bound |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 1 | IQ4_XS | 1,386 | 206.18 (weights exceed the pool: not runnable) | 0.36 | 320.49 | 0.00 | 1.9 | - | 4 | stream (K=4) |
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 2 | CPTC-2b | 696 | 100.66 | 0.36 | 320.49 | 0.00 | 2.4 | 2.6 | 7 | stream (K=4) |
| 8x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 3 | CPTC-2b | 696 | 100.66 | 0.36 | 320.49 | 0.00 | 2.4 | 2.6 | 65 | stream (K=512) |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 1 | IQ4_XS | 513 | 90.58 | 0.24 | 87.81 | 0.00 | 5.6 | - | 10 | stream (K=4) |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 2 | CPTC-2b | 255 | 44.01 | 0.24 | 87.81 | 0.00 | 7.6 | 8.3 | 17 | stream (K=4) |
| 8x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 3 | CPTC-2b | 255 | 44.01 | 0.24 | 87.81 | 0.00 | 7.6 | 8.3 | 178 | stream (K=512) |
| 8x | DeepSeek-V3 / R1 (671B MoE) | Tier 1 | IQ4_XS | 340 | 90.95 | 0.24 | 128.62 | 0.00 | 4.5 | - | 10 | stream (K=4) |
| 8x | DeepSeek-V3 / R1 (671B MoE) | Tier 2 | CPTC-2b | 173 | 44.16 | 0.24 | 128.62 | 0.00 | 5.8 | 6.3 | 17 | stream (K=4) |
| 8x | DeepSeek-V3 / R1 (671B MoE) | Tier 3 | CPTC-2b | 173 | 44.16 | 0.24 | 128.62 | 0.00 | 5.8 | 6.3 | 218 | stream (K=512) |
| 8x | Qwen3-235B-A22B | Tier 1 | IQ4_XS | 120 | 59.70 | 0.27 | 68.67 | 0.00 | 7.8 | - | 15 | stream (K=4) |
| 8x | Qwen3-235B-A22B | Tier 2 | CPTC-2b | 63 | 29.46 | 0.27 | 68.67 | 0.00 | 10.2 | 11.1 | 26 | stream (K=4) |
| 8x | Qwen3-235B-A22B | Tier 3 | CPTC-2b | 63 | 29.46 | 0.27 | 68.67 | 0.00 | 10.2 | 11.1 | 415 | compute (K=512) |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 1 | IQ4_XS | 150 | 34.14 | 0.14 | 37.38 | 0.00 | 14.0 | - | 27 | stream (K=4) |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 2 | CPTC-2b | 76 | 16.78 | 0.14 | 37.38 | 0.00 | 18.4 | 19.9 | 48 | stream (K=4) |
| 8x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 3 | CPTC-2b | 76 | 16.78 | 0.14 | 37.38 | 0.00 | 18.4 | 19.9 | 594 | stream (K=512) |
| 8x | Qwen3-Next-80B-A3B | Tier 1 | IQ4_XS | 40 | 6.35 | 0.10 | 12.78 | 0.00 | 52.0 | - | 127 | stream (K=4) |
| 8x | Qwen3-Next-80B-A3B | Tier 2 | CPTC-2b | 22 | 3.36 | 0.10 | 12.78 | 0.00 | 61.6 | 66.8 | 201 | stream (K=4) |
| 8x | Qwen3-Next-80B-A3B | Tier 3 | CPTC-2b | 22 | 3.36 | 0.10 | 12.78 | 0.00 | 61.6 | 66.8 | 1,930 | stream (K=512) |
| 8x | Qwen4-35B-A3B | Tier 1 | IQ4_XS | 18 | 4.34 | 0.09 | 11.17 | 0.00 | 64.1 | - | 178 | stream (K=4) |
| 8x | Qwen4-35B-A3B | Tier 2 | CPTC-2b | 10 | 2.30 | 0.09 | 11.17 | 0.00 | 73.8 | 79.7 | 271 | stream (K=4) |
| 8x | Qwen4-35B-A3B | Tier 3 | CPTC-2b | 10 | 2.30 | 0.09 | 11.17 | 0.00 | 73.8 | 79.7 | 3,301 | stream (K=512) |
| 8x | Llama-3.1-405B (dense) | Tier 1 | IQ4_XS | 238 | 1,387.10 | 0.87 | 640.09 | 0.00 | 0.5 | - | 2 | stream (K=4) |
| 8x | Llama-3.1-405B (dense) | Tier 2 | CPTC-2b | 153 | 656.68 | 0.87 | 640.09 | 0.00 | 0.8 | 2.3 | 2 | compute (K=4) |
| 8x | Llama-3.1-405B (dense) | Tier 3 | CPTC-2b | 153 | 656.68 | 0.87 | 640.09 | 0.00 | 0.8 | 2.3 | 27 | compute (K=512) |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 1 | IQ4_XS | 1,386 | 91.62 (weights exceed the pool: not runnable) | 0.41 | 142.42 | 0.00 | 4.3 | - | 9 | stream (K=4) |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 2 | CPTC-2b | 696 | 44.73 | 0.41 | 142.42 | 0.00 | 5.3 | 5.8 | 16 | stream (K=4) |
| 16x | Kimi K3.1 Pro (2.8T MoE, flagship case) | Tier 3 | CPTC-2b | 696 | 44.73 | 0.41 | 142.42 | 0.00 | 5.3 | 5.8 | 139 | stream (K=512) |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 1 | IQ4_XS | 513 | 40.25 | 0.27 | 39.02 | 0.00 | 12.6 | - | 22 | stream (K=4) |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 2 | CPTC-2b | 255 | 19.56 | 0.27 | 39.02 | 0.00 | 17.0 | 18.5 | 39 | stream (K=4) |
| 16x | Kimi K2.5 (K2 architecture, 1T MoE) | Tier 3 | CPTC-2b | 255 | 19.56 | 0.27 | 39.02 | 0.00 | 17.0 | 18.5 | 376 | stream (K=512) |
| 16x | DeepSeek-V3 / R1 (671B MoE) | Tier 1 | IQ4_XS | 340 | 40.42 | 0.27 | 57.15 | 0.00 | 10.2 | - | 22 | stream (K=4) |
| 16x | DeepSeek-V3 / R1 (671B MoE) | Tier 2 | CPTC-2b | 173 | 19.62 | 0.27 | 57.15 | 0.00 | 13.0 | 14.1 | 37 | stream (K=4) |
| 16x | DeepSeek-V3 / R1 (671B MoE) | Tier 3 | CPTC-2b | 173 | 19.62 | 0.27 | 57.15 | 0.00 | 13.0 | 14.1 | 451 | stream (K=512) |
| 16x | Qwen3-235B-A22B | Tier 1 | IQ4_XS | 120 | 26.53 | 0.32 | 30.51 | 0.00 | 17.4 | - | 34 | stream (K=4) |
| 16x | Qwen3-235B-A22B | Tier 2 | CPTC-2b | 63 | 13.09 | 0.32 | 30.51 | 0.00 | 22.8 | 25.0 | 57 | stream (K=4) |
| 16x | Qwen3-235B-A22B | Tier 3 | CPTC-2b | 63 | 13.09 | 0.32 | 30.51 | 0.00 | 22.8 | 25.0 | 788 | compute (K=512) |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 1 | IQ4_XS | 150 | 15.17 | 0.16 | 16.61 | 0.00 | 31.3 | - | 60 | stream (K=4) |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 2 | CPTC-2b | 76 | 7.46 | 0.16 | 16.61 | 0.00 | 41.3 | 44.7 | 107 | stream (K=4) |
| 16x | GLM-5.3-Flash (owner's live 2-bit model) | Tier 3 | CPTC-2b | 76 | 7.46 | 0.16 | 16.61 | 0.00 | 41.3 | 44.7 | 1,230 | stream (K=512) |
| 16x | Qwen3-Next-80B-A3B | Tier 1 | IQ4_XS | 40 | 2.82 | 0.13 | 5.68 | 0.00 | 115.9 | - | 284 | stream (K=4) |
| 16x | Qwen3-Next-80B-A3B | Tier 2 | CPTC-2b | 22 | 1.49 | 0.13 | 5.68 | 0.00 | 137.0 | 148.6 | 446 | stream (K=4) |
| 16x | Qwen3-Next-80B-A3B | Tier 3 | CPTC-2b | 22 | 1.49 | 0.13 | 5.68 | 0.00 | 137.0 | 148.6 | 3,896 | stream (K=512) |
| 16x | Qwen4-35B-A3B | Tier 1 | IQ4_XS | 18 | 1.93 | 0.11 | 4.96 | 0.00 | 142.8 | - | 397 | stream (K=4) |
| 16x | Qwen4-35B-A3B | Tier 2 | CPTC-2b | 10 | 1.02 | 0.11 | 4.96 | 0.00 | 164.1 | 177.4 | 600 | stream (K=4) |
| 16x | Qwen4-35B-A3B | Tier 3 | CPTC-2b | 10 | 1.02 | 0.11 | 4.96 | 0.00 | 164.1 | 177.4 | 6,352 | stream (K=512) |
| 16x | Llama-3.1-405B (dense) | Tier 1 | IQ4_XS | 238 | 616.39 | 0.93 | 284.44 | 0.00 | 1.1 | - | 5 | stream (K=4) |
| 16x | Llama-3.1-405B (dense) | Tier 2 | CPTC-2b | 153 | 291.81 | 0.93 | 284.44 | 0.00 | 1.7 | 5.3 | 6 | compute (K=4) |
| 16x | Llama-3.1-405B (dense) | Tier 3 | CPTC-2b | 153 | 291.81 | 0.93 | 284.44 | 0.00 | 1.7 | 5.3 | 54 | compute (K=512) |
<!-- /TABLE -->

Without a GPU the spine and the KV cache stream from the same DDR4 at 284 GB/s: the 10 GB Q8_0 spine per
token costs 39 ms on 16 dies, which is why Kimi K2.5 falls from 18.8 to 12.6 tok/s at IQ4_XS. The spine
could drop to Q6_K (0.77x bytes) at a literature KLD of 0.0055, which this table does not do. Prefill in
this table runs the attention FLOPs on the pool's own engine, so Tier 3 lands at 376 instead of 419 tok/s.

### 8.6 Long context

<!-- TABLE:context_sweep -->
| Context tokens (Kimi K2.5, IQ4_XS, 16 dies) | mini-PC x86 (Ryzen 9 7945HX class, DDR5-5600 dual) tok/s | RTX 3090/4090 24 GB tok/s | Strix Halo 128 GB box tok/s | FPGA-sharded attention tok/s |
|---|---|---|---|---|
| 8,192 | 5.6 | 18.8 | 11.8 | 12.6 |
| 131,072 | 4.2 | 17.2 | 9.8 | 10.5 |
| 1,000,000 | 1.6 | 10.8 (no fit) | 4.4 | 4.8 |
<!-- /TABLE -->

The x86 mini-PC (80 GB/s) loses at 1M tokens because 37 GB of KV per token crosses its DRAM; the 24 GB
GPU cannot hold the 10 GB spine plus that KV at all (marked "no fit"); the pool can: at 1M tokens the
pool-sharded attention (4.8 tok/s) edges the Strix Halo box (4.4) and triples the mini-PC (1.6), while
holding room for a 14-million-token KV at IQ4_XS.

## 9. The host partner, honestly

- **GPU 24 GB over 100G.** Fastest spine at short context, cannot hold a 1T model's spine plus a long
  KV. The tether is one CMAC quad on one die; the measured 10GbE PCIe round trips on the owner's boxes were
  53 to 108 us, the model assumes 10 us for raw-L2 over 100G `[assumption]`; at 61 layers that is 0.75 ms
  per token, so even 50 us would be tolerable (3 ms, 6%).
- **x86 mini-PC (7945HX class, 96 GB DDR5).** Holds everything, 80 GB/s is 28% of the pool. Fine for
  the spine at short context, slow at long context.
- **Strix Halo 128 GB.** The middle: 256 GB/s and enough memory for a long KV.
- **No host.** The pool does attention and KV itself (§8.5); a stateless blade with the management tether
  described in the board report. 1.5x slower on decode than the GPU case for the 1T models at short
  context, ahead of the Strix Halo box past 100k tokens, the only option at 1M where the GPU cannot hold
  the spine, and it holds million-token prompt caches.

## 10. Modules instead of soldering the FFVB676

A web survey on 2026-12-30 of XCKU5P system-on-modules and complete cards (authorised-distributor and
marketplace pages block automated fetches; those prices are search-engine snapshots and are marked):

| Vendor, model | Price | Part | On-module DDR4 | I/O on the board-to-board connectors | Connector, rate | 72-bit DIMM from the carrier? | Source |
|---|---|---|---|---|---|---|---|
| ALINX ACKU5 | not listed | XCKU5P FFVB676 (grade unclear in the manual) | 2 GB, 32-bit, on banks 66 and 67 (all of 67, 42 pins of 66) | 179 user I/O on two 240-pin connectors: HP bank 64 = 51 pins, 65 = 46, 66 = 10 (107 HP); HD 84/86/87 = 72; all 16 GTY + 8 refclks | 2 x 240-pin, make and rate not stated | **No.** 72-bit needs 9 byte groups + ~30 CA/CTL (~147 pins); two near-full HP banks give 8 byte groups. 32 or 40-bit possible | manual: https://doc.platan.ru/pdf/datasheets/alinx/ACKU5.pdf |
| iWave iG-G74M | contact sales | KU5P/KU3P FFVB676, grade not stated | 2 GB, 16-bit, from bank 67 | HP banks 64, 65, 66 = 144 single-ended; HD 66; 16 GTY | 2 x 320-pin "high speed", make not stated | **Marginal, unverified.** 144 HP pins against ~147 needed; byte-group completeness and strobe pairs not published | https://iwave-global.com/product/kintex-ultrascale-fpga-system-on-module/ |
| Puzhi PZ-KU5P-SOM | ~US $499 (marketplace snapshot, 2025) | XCKU5P-2FFVB676I | 2 GB | "168 single-ended / 84 pairs", HP/HD split not stated; 16 GTY | not stated | Unknown, no pinout | marketplace listing |
| HAMGEEK KU5P board (complete card) | ~US $295 to 300 (marketplace) | XCKU5P-1FFVB676 | 2 GB, 32-bit | QSFP28 cage, PCIe Gen3 x8 edge, FMC HPC | n/a | n/a | https://www.hgeek.com/ |
| AMD KCU116 (complete card) | ~US $7,170 | XCKU5P-2FFVB676E | 1 GB, 32-bit, banks 66 and 67 | FMC HPC (4 GTY + 23 LA pairs), 4 x zSFP+, PCIe x8 | Samtec FMC | n/a | https://docs.amd.com/v/u/en-US/ug1239-kcu116-eval-bd |
| Autonoe "Ceres" (open design, not for sale yet) | author estimate ~US $450 to 500 | XCKU5P-2FFVB676 | **none soldered: a 260-pin DDR4 SO-DIMM socket** (DDR4-2400 to 16 GiB, 2133 to 32 GiB) | PCIe Gen3 x8, QSFP28, SYZYGY | n/a (one PCB) | Proves the die drives a SO-DIMM from its HP banks on one PCB | https://www.crowdsupply.com/autonoe-systems/ceres-fpga-development-board, https://git.sr.ht/~mxsparks/ceres-hardware |

Checked and ruled out (no KU5P product): Enclustra Mercury+ (Kintex-7 and Zynq US+ only), Trenz TE08xx
(KU035/040 and Zynq US+), Opal Kelly XEM8350/8320 (KU060/KU115, AU25P), MYiR, Digilent, HiTech Global,
Numato, Sundance, Opsero.

**Signal integrity across two connectors.** UG583's DIMM topology has a package segment, a breakout
(L0, 0 to 1.5 in), a main run (L1, 0 to 4.0 in), an optional second-slot stub (L2 under 0.5 in) and a
budget of 2 vias per net (3 with two slots). A board-to-board connector adds two pad and via transitions
per net and takes trace length out of the 4.0 in budget, and no AMD, Samtec, Hirose or DIMM-vendor note
covers a mezzanine in series with a DIMM socket. Expect to simulate and derate below DDR4-2400. For the
GTY side, Samtec AcceleRate HD (ADM6/ADF6) is rated 32 Gb/s NRZ per pair, so a 25.78 Gb/s lane can cross
a module connector; Hirose FX10 is rated 15 Gb/s and cannot. None of the modules above name their
connector.

**Bare die prices (snapshots, 2026-12-30):** XCKU5P-2FFVB676E US $2,925 to 3,297 at authorised
distributors with 0 to 4 in stock and 16 to 280-week lead times; US $90 to 300 at LCSC and brokers with
unstated provenance; the -I grade US $2,579 to 3,652 authorised. The US $300 complete boards from
Shenzhen are consistent with the broker price, not the distributor price.

**Verdict.** A module does not get the DIMM. The straight route is the bare FFVB676 on a JLCPCB carrier
(1.0 mm pitch, Standard PCBA, report §7), or, if the 676-ball reflow is the thing to de-risk, a small
single-die sub-module that carries the FPGA, its regulators and the DIMM socket on one PCB and exposes
only GTY and power to a backplane: the DDR4 never crosses a connector, and the GTY does so within the
AcceleRate rating.

## 11. Vivado anchor for the 64 GB 4Rx4 stick

<!-- PROBE6 -->
Projectless Vivado 2026.1 probe on xcku5p-ffvb676-2-e, `ddr4:2.2`, AXI enabled
(`hw/scripts/ku5p-board-probe/06_lrdimm_64gb_4rx4.tcl`, run 2026-12-30; the STATE and VALIDATE lines of
the log are committed as `hw/scripts/ku5p-board-probe/logs/probe6-lrdimm-64gb-4rx4.txt`). The IP's stock LRDIMM list
already holds the 64 GB 4Rx4 8 Gb-DDP part, MTA72ASS8G72LZ-2G3 (the PC4-2666V -2G6D2 and the Samsung
M386A8K40BM2-CTD are the same geometry under other names and are not in the list; the IP sets the rate,
not the stick's label):

| Case | Accepted periods (ps) | Chosen | AXI address bits | Ranks / CS / CKE / ODT / CK | AXI data width | ui_clk |
|---|---|---|---|---|---|---|
| One stick, 72-bit, ECC on | 833, 938, 1071, 1250, 1600 | **833 = DDR4-2400** | **36 = 64 GiB** | 4 / 4 / 2 / 2 / 1 | 512 accepted (also 256, 64) | 300 MHz |
| Two sticks (Slot Dual), 72-bit, ECC on | 938, 1071, 1250, 1600 | **938 = DDR4-2133** | **37 = 128 GiB** | 4 / 8 / 4 / 4 / 2 | 512 accepted | 266.5 MHz |

Both configurations return VALIDATE_OK; 750 ps is refused in both (the 4-rank DIMM row of DS922 Table 27).
This is exactly the pair of rates the tables above use: 2400 for the 16-die single-stick build, 2133 for
the dual-slot builds. The 512-bit AXI at ui_clk = memory clock / 4 carries 64 bytes per cycle, which equals
the pin rate (19.2 GB/s at 2400, 17.1 at 2133), so the user interface is not the bottleneck.
<!-- /PROBE6 -->

## 12. Open items

- Measure, not model: per-tensor KLD of 2-bit expert tiers against IQ4_XS on GLM-5.3-Flash (the owner's
  live model is the natural test), and UD-Q6_K against Q8_0 for the spine.
- The sustained fraction on a 4-rank LRDIMM under mixed access: run the H4 stream test on the BCU1525's
  RDIMM slot before trusting 92.5% on sticks.
- Hop latency and Aurora framing: an IBERT loopback on the bench card's free quad, then a two-card Aurora
  link, pins the 250 ns and 97% assumptions.
- The MoE MTP step factor (0.61) was measured on a GPU with the expert store over C2C; a pool that reads
  every expert once per step for all columns may do better. Measure once the K-column verify exists.
- Tier 3 clock and packing (500 MHz, two products per DSP48E2) are to be proven by the packed-DSP core
  build, not assumed.
- Add GLM-5 (full) when its config is public; replace the Kimi K3.1 Pro geometry taken from the brief
  with the published config and re-run the anchors (file size, bytes per token).

## Reproduce

```
python3 hw/scripts/ku5p-board-probe/prove_1tb_cluster.py test
python3 hw/scripts/ku5p-board-probe/prove_1tb_cluster.py write docs/ku5p-1tb-scaleout-study.md
python3 hw/scripts/ku5p-board-probe/prove_1tb_cluster.py check docs/ku5p-1tb-scaleout-study.md
```
