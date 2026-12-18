# MIG DDR4 controller as built, and measured read efficiency

The DDR4 controller in the `fwe` bitstream (inherited from fpga_sio's `XCKU5P_SINGLE_QSFP_dma_ddr4`). Source tags as in
[README.md](README.md). Configuration values were read from our own build's generated IP on seattle-4 (MIG `.xci`;
`rtl/ip_top/*_ddr4.sv`; `rtl/ui/ddr4_v2_2_ui_cmd.sv`; `rtl/controller/ddr4_v2_2_mc_ctl.sv`) and are tagged
`[measured: MIG RTL]`.

## Configuration

| Item | Value | Source |
|---|---|---|
| Memory | 2 × MT40A512M16TB-062E (8 Gb x16), 32-bit, 1 rank, 2 GiB | [measured: MIG `.xci`] |
| Rate | DDR4-2666, tCK 750 ps, CL 19, CWL 14, BL8 | [measured: MIG `.xci`; `BUILDNOTE TimePeriod=750`] |
| PHY ratio and UI clock | 4:1, `ui_clk` 333.25 MHz | [measured: MIG `.xci`; `BUILDNOTE FREQ_HZ`] |
| AXI slave | 256-bit data, 31-bit address, ID width 1, no narrow bursts | [measured: MIG `.xci`] |
| AXI arbitration | `RD_PRI_REG` | [measured: MIG `.xci`] |
| Ordering | `Normal` (the controller may reorder) | [measured: MIG `.xci`] |
| Address map | `ROW_COLUMN_BANK` | [measured: MIG `.xci` `C0.DDR4_Mem_Add_Map`] |
| Organisation | 2 bank groups × 4 banks, 10 column bits, 16 row bits (x16 devices) | [measured: MIG RTL `BANK_GROUP_WIDTH=1`, `BANK_WIDTH=2`, `COL_WIDTH=10`, `ROW_WIDTH=16`] |
| Periodic reads | `PER_RD_INTVL = 334` (DQS gate tracking), tracking `RUNNING` in hardware | [measured: MIG RTL; `refresh_hw_mig`, 2026-12-10] |
| Peak | 1 AXI beat (32 B) per `ui_clk` = 10.66 GB/s | [datasheet arithmetic: 2666 MT/s × 4 B] |

### Timing, in DRAM clocks

[measured: MIG RTL; tCCD_L from `MR6[12:10] = 3` in `ddr4_v2_2_mc_ctl.sv`]

| tCCD_S | tCCD_L | tRRD_S / L | tFAW | tRCD | tRP | tRAS | tRTP | tWTR_S / L | tRFC | tREFI |
|---|---|---|---|---|---|---|---|---|---|---|
| 4 | 7 | 8 / 9 | 40 | 19 | 19 | 43 | 10 | 4 / 10 | 467 (350 ns) | 10,400 (7.8 µs) |

### Address bits under ROW_COLUMN_BANK

[measured: `ddr4_v2_2_ui_cmd.sv`, `ROW_COLUMN_BANK` branch for DDR4, translated to AXI byte addresses]

| Byte address bits | Field |
|---|---|
| [4:0] | within one 32-byte beat (one BL8 on 4 bytes of DQ) |
| [5] | bank group |
| [7:6] | bank |
| [14:8] | column [9:3] |
| [30:15] | row |

- Consecutive beats alternate bank groups, so a sequential stream can issue reads at tCCD_S (4 clocks) rather than
  tCCD_L (7). Same-group back-to-back reads would cap the bus at 4/7 = 57%.
- All 8 banks hold the same row for 32 KiB, so a sequential stream opens new rows once per 1,024 beats.
- For sequential streaming this map is already right; strides that keep bit 5 fixed (any multiple of 64 B) would sit
  on one bank group.

## Measured read efficiency (engine, `fwe_test bw 1024 20`, 1 GiB sequential)

| Bitstream | Burst | Beats/cycle | GB/s | `stall_ddr` (cycles) | `OUTST_MAX` (peak) | First-beat latency, idle | Source |
|---|---|---|---|---|---|---|---|
| `burst64-3e068db` | 64 | 0.719 | 7.66 | 13,136,773 | 512 | 70–78 cycles | [measured: `~/fwe-run/burst64-restore.log`, 2026-12-10] |
| `burst128-1ec5e62` | 128 | 0.719 | 7.66 | 13,138,094 | 512 | 70–80 cycles | [measured: `~/fwe-run/burst128-1ec5e62.log`, 2026-12-10] |
| `burst64-3e068db`, FFN shapes (20 to 2,000 calls) | 64 | 0.717 | 7.65 | | 512 | | [measured: `~/fwe-run/eng_alone.txt`, 2026-12-10] |

**Efficiency is 72% of peak (0.719 beats/cycle), and it does not move with burst length.**

### Expected ceiling from DRAM timing

[assumption: estimates from the timing table, not measured]

| Loss | Estimate |
|---|---|
| Refresh: tRFC / tREFI = 467 / 10,400, plus precharge-all and row reopen | about 4.5–5% |
| Row change every 32 KiB: 8 activates under tRRD_S and tFAW, about 80 DRAM clocks (20 `ui_clk` cycles) per 1,024 beats, partly hidden | up to about 2% |
| Periodic DQS-tracking reads, 1 per 334 cycles | under 1% |
| **Expected ceiling** | **about 0.92–0.95 beats/cycle** |

About 20 points of the 28% loss are not explained by the DRAM itself.

### Is the engine's 512-beat credit the limit? Not yet known

- `OUTST_MAX` is a **peak**: `fwe_axi_top.sv` latches the largest `rd_inflight` seen
  [measured: `hw/rtl/fwe_axi_top.sv`, `if (rd_inflight > c_outst)`]. A peak of 512 shows the credit window filled at
  least once. It does not show that the window stays full, so it gives no mean loaded latency for Little's law.
- What the arithmetic does give: covering 70 cycles of unloaded latency plus one 64-beat burst needs about 134 beats in
  flight, well under 512 [assumption: holds only if loaded latency stays near the unloaded 70–80 cycles].
- If the window really does stay full at 0.719 beats/cycle, the mean loaded latency is about 712 cycles and the
  stream queues below the engine. If it doesn't, the engine itself (credit return, FIFO drain) could be the limit.
- **To settle it** (each needs a rebuild): add an average-occupancy counter (sum of `rd_inflight` per cycle) or a
  loaded-latency counter, or sweep `RDEPTH` (256, 512, 1024). Throughput that moves with `RDEPTH` points at the engine;
  flat throughput with a full window points below it.

## Dead ends

- **Longer AXI bursts (BURST=128): no effect.** Built 2026-12-10 (`diag/ddr-burst` 1ec5e62, `build_fwe.tcl` 5th
  argument), timing met (WNS +0.128 ns), bit-exact (H1 18 jobs, H2 1,000 jobs, H4: 0 mismatches). It halved the AR
  count, the SmartConnect transactions and the MIG AXI commands, and throughput stayed at 0.719 with `stall_ddr`
  within 0.01%. The loss is a rate limit, not a per-transaction cost [measured: `~/fwe-run/burst128-1ec5e62.log`,
  2026-12-10].
- **Engine-versus-DMA contention test: paused, not a dead end.** The idea is to read DDR4 over XDMA C2H (through
  the SmartConnect's other port) while the engine streams; a combined rate above 7.66 GB/s would show the MIG has
  headroom. The first attempt crashed the host twice, but the cause was the reader's `preadv` call hitting an xdma
  driver bug, not the DMA traffic (see [board.md](board.md)). The `dd` reader (plain `read()`) ran safely but managed
  only about 1–2 GB/s. Redo it with a `pread()` reader using large chunks.

## Peer result: Li et al., DATE 2025 (arXiv:2502.10659)

They reach 85% of theoretical bandwidth on a KV260 with 64-bit DDR4-2400 (19.2 GB/s) [datasheet: arXiv:2502.10659 §I,
Table II]. What they did and how it maps to us:

| Their technique | Where | Applies to us? |
|---|---|---|
| Weights, scales and zero-points interleaved into one sequential stream, so every transfer is a large consecutive burst and no small metadata fetches happen (Fig. 4A: 512-bit transactions; one scale transaction covers 2,048 weights) | [datasheet: arXiv:2502.10659 §IV-B] | **Already done.** IQ4_XS blocks carry `d` and the scales inside each 136-byte block, and each engine job is one consecutive address stream in 2 KiB bursts [measured: `hw/rtl/fwe_axi_rd.sv`]. |
| Large bursts (an AXI DataMover per port) | [datasheet: arXiv:2502.10659 §VI-A, §VII-B] | **Tested, no effect here.** BURST=128 gave the same 0.719 as BURST=64 (dead end above). |
| Four 128-bit HP ports at 300 MHz (4 × 4.8 GB/s) read in parallel and concatenated to 512 bits; commands split four ways | [datasheet: arXiv:2502.10659 §VI-A] | **Not directly.** The MIG has one AXI slave. A variant worth one build: two engine read streams with distinct AXI IDs, merged by the SmartConnect, would show whether the MIG's single-ID in-order read return is the limit [assumption: untested; nothing in the paper speaks to the MIG]. |
| KV-cache scale/zero packs gathered in an on-chip FIFO and written back bus-aligned every 16 tokens | [datasheet: arXiv:2502.10659 §IV-B2] | Not relevant: the engine writes only small result blocks. |

Two differences limit the comparison:

- Their controller is the Zynq UltraScale+ PS hard DDR controller, a different design from the soft MIG.
- Their 85% is end-to-end decode speed against the bandwidth-bound limit, not a raw stream benchmark.

**Conclusion:** the techniques we could adopt are already in place or tested, so none of them closes our 72%. They do
show that an UltraScale+ DDR4 system can stream at 85% or more. Where our loss sits, in the engine's credit loop or
below it in the SmartConnect and MIG, is still open (see the credit section above).

## Found (2026-12-18): the MIG AXI shim's read FIFO

The generated `ddr4_v2_2_axi_r_channel.sv` holds at most 29 read commands in flight (`P_DEPTH = 30`), and the
controller's read buffer caps reads at about 31 with `Ordering = Normal`. Over a read loop of about 40 cycles that
is 29 / 40 = 0.72 beats per cycle, the measured 0.719. The build now sets `Ordering = Strict` and patches the shim to
62 / 64 entries (`build_fwe.tcl` `migfix`). Details and measurements: [../m3-pipelined-engine.md](../m3-pipelined-engine.md).
The candidates below were written before this was found; candidate 1 was half of it.

## Open: where the 20 points go

Candidates (each needs a rebuild):

0. The engine itself: settle the credit question first (average-occupancy counter or `RDEPTH` sweep, above). Do this
   before the MIG experiments below, which assume the loss is below the engine.
1. The AXI front end's read path with `Ordering = Normal`: the controller may reorder, and the AXI shim restores
   order. Try `Ordering = Strict`.
2. Controller command issue: whether the controller sustains one CAS per `ui_clk` when alternating two bank groups
   (x16 parts have only 2) [assumption: unknown; PG150's efficiency figures would say].
3. An ILA on the MIG native interface (`app_en`, `app_rdy`, `app_rd_data_valid`) would show whether the bubbles are
   at `app_rdy` (controller back-pressure) or in the read-data return.
4. Two engine read streams with distinct AXI IDs (from Li et al.'s multi-port idea, above).
