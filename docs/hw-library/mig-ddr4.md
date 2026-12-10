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

| Bitstream | Burst | Beats/cycle | GB/s | `stall_ddr` (cycles) | `OUTST_MAX` | First-beat latency, idle | Source |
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

### Little's law check

512 beats in flight at 0.719 beats/cycle means a loaded latency of about 712 cycles, against 70 unloaded. Covering 70
cycles of latency plus one 64-beat burst needs about 134 beats in flight; the engine keeps 512. So the engine's
credit limit is not what holds throughput down: the stream queues somewhere below the engine, which serves about
0.72 beats/cycle [measured: H4 counters; the arithmetic is ours].

## Dead ends

- **Longer AXI bursts (BURST=128): no effect.** Built 2026-12-10 (`diag/ddr-burst` 1ec5e62, `build_fwe.tcl` 5th
  argument), timing met (WNS +0.128 ns), bit-exact (H1 18 jobs, H2 1,000 jobs, H4: 0 mismatches). It halved the AR
  count, the SmartConnect transactions and the MIG AXI commands, and throughput stayed at 0.719 with `stall_ddr`
  within 0.01%. The loss is a rate limit, not a per-transaction cost [measured: `~/fwe-run/burst128-1ec5e62.log`,
  2026-12-10].
- **Engine-versus-DMA contention test: abandoned.** The idea was to read DDR4 over XDMA C2H (through the
  SmartConnect's other port) while the engine streams; a combined rate above 7.66 GB/s would prove the MIG has
  headroom. The `dd` reader managed only about 1–2 GB/s, and bulk C2H reads reset the host twice (see
  [board.md](board.md)). Not repeatable safely on this host.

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

**Conclusion:** none of their techniques explains or closes our 72%; the gap is inside the MIG path. They do show that
an UltraScale+ DDR4 system can stream at 85% or more.

## Open: where the 20 points go

Candidates, all inside the MIG or at its AXI front end (each needs a rebuild):

1. The AXI front end's read path with `Ordering = Normal`: the controller may reorder, and the AXI shim restores
   order. Try `Ordering = Strict`.
2. Controller command issue: whether the controller sustains one CAS per `ui_clk` when alternating two bank groups
   (x16 parts have only 2) [assumption: unknown; PG150's efficiency figures would say].
3. An ILA on the MIG native interface (`app_en`, `app_rdy`, `app_rd_data_valid`) would show whether the bubbles are
   at `app_rdy` (controller back-pressure) or in the read-data return.
4. Two engine read streams with distinct AXI IDs (from Li et al.'s multi-port idea, above).
