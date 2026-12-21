# M2 study 1: where the M4 build's 106k LUT goes

Date: 2026-12-20. Source: `~/fpga-build/archive/m4-fix-wns0.051/util_hier.rpt` (routed, Vivado 2026.1,
`report_utilization -hierarchical`) — no new Vivado run needed. Owner direction: keep the full-rate array
(~1,024 packed DSPs, ~1 TFLOP/s), keep bit-exact, find the area.

## Top level (106,061 LUT, 118 DSP, CLB sites ~75%)

| instance | LUT | notes |
|---|---|---|
| xdma_0 (PCIe DMA) | 22,660 | fixed |
| ddr4_0 (MIG) | 9,963 | fixed (includes 1,261 microblaze MCS + 2,693 cal) |
| axi_smc (SmartConnect switchboard, 333 MHz after M4) | 5,190 | **candidate for removal**: it exists for the 250→333 clock conversion the M4 fix removed; a direct fwe↔MIG AXI connection at ui_clk should replace it. Estimate only — needs a build to verify |
| axi_smc_1 (control lite) | 207 | |
| fwe_0 (engine) | 66,499 | broken down below |
| peripherals (SPI, GPIO, SM, DNA, dbg_hub) | ~1,542 | dbg_hub 430 + bscan 121 = XSDB; no ILA cores present (the M4 BAR0 counters replaced them) |

## fwe_0 = 66,499 (fwe_axi_top)

Shared, kept for M2: `iq4xs_decode` 5,591, `iq4xs_realign` 1,802, `result_fifo` 521, control/queue/debug/
read-write channels ≈ 8,224 (the remainder).

Replaced by the K=64 core — the K-column engine, 4 identical column groups plus activation buffers:

| per column group (x4) | LUT |
|---|---|
| dot64 (64 products/cycle) | 816 |
| lane_accum (16 scale-mults/cycle) | 368 (col 0: 1,164) |
| lane_fma (acc hold + 2 fp32_fma) | 3,100 |
| row_reduce (3 fp32_fma) | 4,106 |
| scale fp32_fma | 914 |
| **subtotal** | **9,304 → 37,216 for 4** |
| act_buf x4 (16 KiB ping-pong each) | 3,286 each → 13,144 |
| **total replaced** | **50,360** |

**Measured unit costs:** one `fp32_fma` = 914 LUT + 2 DSP (24 of them = 48 DSP); the 118-DSP total means
Vivado packs the small multiplies (256 dot products + 64 lane mults per cycle) at roughly 4-5 per DSP —
the "1,024 DSP array" of the plan is likely conservative; an OOC of the array block will measure it.

## What this buys the K=64 core

Freed by deleting the K-column path: **50,360 LUT**. The core must fit in that plus the CLB headroom above
today's 75% sites (~30-40k LUT at good packing, fragmented). Budget against study items 2-4:

| core block (full rate: 2,048 MAC/cycle, 64 columns per 160-cycle row) | LUT est. |
|---|---|
| quad adders + array control | ~5k |
| lane_accum (512 scale-mults/cycle) | ~8-12k |
| tail FMA+D units (72/cycle x 914) | **65.8k — the blocker** |
| acc hold + int25 conversion (64 cols x 8 lanes) | ~10-14k |
| 4 x row_reduce16 | 19.1k |
| activation store (URAM) + result packer | ~6-8k |
| **core total** | **~115-125k vs ~86-96k available** |

Gap ~25-35k. Closing levers, in the order of the study: cheaper tail units (study 2/3), the tail at twice
the clock (study 4), and dropping the decode path entirely - study 5 verifies the K=64 core serves decode
jobs at full stream rate (at K=4: 128 of 2,048 MAC lanes, 4.7 of ~75 tail units, row time = pure stream
time), so there is no prefill-only tradeoff to make.
