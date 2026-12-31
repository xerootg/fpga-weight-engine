# MIG DDR4 controller as built, and measured read efficiency

The DDR4 controller in the `fwe` bitstreams (inherited from fpga_sio's `XCKU5P_SINGLE_QSFP_dma_ddr4`). Source tags as in
[README.md](README.md). Configuration values were read from our own builds' generated IP on seattle-4 (MIG `.xci`;
`rtl/ip_top/*_ddr4.sv`; `rtl/ui/ddr4_v2_2_ui_cmd.sv`; `rtl/controller/ddr4_v2_2_mc_ctl.sv`) and are tagged
`[measured: MIG RTL]`; re-read from the `fwe-m4-fix` build on 2026-12-30 and found identical except where noted.
Fact check 2026-12-30 against PG150 v1.4 and the Vivado 2026.1 DDR4 IP memory-part table: see the timing section.

## Configuration

| Item | Value | Source |
|---|---|---|
| Memory | 2 × MT40A512M16TB-062E (8 Gb x16), 32-bit, 1 rank, 2 GiB. "TB" is the MIG's part string; the Micron Rev. N sheet lists the 96-ball x16 package codes HA, JY and LY only | [measured: MIG `.xci` `C0.DDR4_MemoryPart`, `DataWidth 32`, `AxiAddressWidth 31`, 2026-12-30]; [assumption: TB package code not in the 2018 sheet; LY is]; [datasheet: Micron Rev. N p.1, p.3 part numbering] |
| Rate | DDR4-2666, tCK 750 ps, CL 19, CWL 14, BL8 | [measured: MIG `.xci` `TimePeriod 750`, `CasLatency 19`, `CasWriteLatency 14`; `BUILDNOTE TimePeriod=750`] |
| Input clock | 100 MHz (`InputClockPeriod 10000`), set in the same `-dict` as `TimePeriod` (see the gotcha in KNOWLEDGE-INDEX §4) | [measured: MIG `.xci`] |
| PHY ratio and UI clock | 4:1, `ui_clk` 333.25 MHz | [measured: MIG `.xci` `PhyClockRatio 4:1`; `BUILDNOTE FREQ_HZ 333250000`] |
| AXI slave | 256-bit data, 31-bit address, ID width 1, no narrow bursts | [measured: MIG `.xci`] |
| AXI arbitration | `RD_PRI_REG` (reads and writes equal priority; writes when no reads pending, read starve limit 256, read wait limit 16) | [measured: MIG `.xci`]; [datasheet: PG150 v1.4 p.369 and IDE default p.437] |
| Ordering | **`Normal` in the M1 builds; `Strict` from M3 onward** (PG150 spells the parameter `ORDERING = NORM / STRICT`: NORM reorders between group machines, never within one; STRICT issues CAS in acceptance order and "can degrade data bandwidth" [datasheet: PG150 v1.4 "Reordering" p.29]) (m3, m3fix, migonly, m4-counters, m4-fix, m6-uram-bar). The two `.xci` sha256 families on the box differ in exactly this one key; `build_fwe.tcl` sets Strict when `migfix=on` | [measured: `sha256sum` and `diff` of every `ddr4_0_0.xci` on the box, 2026-12-30; code: `hw/shell/build_fwe.tcl:50-52`] |
| Address map | `ROW_COLUMN_BANK` | [measured: MIG `.xci` `C0.DDR4_Mem_Add_Map`] |
| Organisation | 2 bank groups × 4 banks, 10 column bits, 16 row bits, 2 KB page (x16 devices) | [measured: MIG RTL `BANK_GROUP_WIDTH=1`, `BANK_WIDTH=2`, `COL_WIDTH=10`, `ROW_WIDTH=16`]; [datasheet: Micron Rev. N p.1-2] |
| Periodic reads | `PER_RD_INTVL = 334` (DQS gate tracking), tracking `RUNNING` in hardware. The name and value are RTL-only; PG150 gives the mechanism: the PHY needs at least one DRAM RD every 1 µs for VT tracking, and 334 × 3 ns = 1.0 µs | [measured: MIG RTL (2026-12-10 reading; not in the 2026-12-30 parameter extract, so not re-verified); `refresh_hw_mig` prints `gate=RUNNING bit_time=375`, 2026-12-30]; [datasheet: PG150 v1.4 "Periodic Reads" p.232, p.34] |
| Other `.xci` settings | `DM_NO_DBI`, no ECC, `OutputDriverImpedenceControl RZQ/7`, `OnDieTermination RZQ/6`, `AutoPrecharge false`, `UserRefresh_ZQCS false`, `Clamshell false`, `MemoryVoltage 1.2V` | [measured: MIG `.xci`, 2026-12-30] |
| Peak | 1 AXI beat (32 B) per `ui_clk` = 10.66 GB/s | [datasheet arithmetic: 2666 MT/s × 4 B] |

### Timing, in DRAM clocks

Values as generated into the MIG RTL (`rtl/ip_top/*_ddr4.sv` parameters) [measured: MIG RTL, re-read 2026-12-30,
identical to the 2026-12-10 reading]. Fact check 2026-12-30: each value was compared with the memory-part table the
MIG wizard ships, `[datasheet: Vivado 2026.1 DDR4 IP timingparams.csv, 8Gb x16]`: tRFC 350,000 ps, tFAW 30,000 ps,
tRRD_S 5,300 ps, tRRD_L 6,400 ps, tRAS 32,000 ps, tRTP 7,500 ps, tWTR_S 2,500 ps, tWTR_L 7,500 ps all match at
tCK 750 ps; tREFI 7.8 µs matches PG150 v1.4 ("refresh interval is 7.8 µs"); tCCD_S 4 is the JEDEC constant.
Round 2 (Micron 8Gb DDR4 Rev. N): **CL 19, CWL 14, tRCD 19 and tRP 19 are confirmed** as the -062E (3200, 22-22-22,
tAA = tRCD = tRP = 13.75 ns) bin downbinned to 2666 MT/s at tCK 0.750 ns: CL 19 non-DBI (22 with DBI), CWL 14 or 18;
13.75 / 0.750 = 18.33 → 19 [datasheet: Micron Rev. N Table 159 p.358-359]. tRFC1 for 8 Gb = 350 ns → 467 clocks
[datasheet: Micron Table 51 p.149]; tREFI 7.8125 µs exact (truncated to 7.8), halving to 3.9 µs above 85 °C
[datasheet: Micron Table 51 p.149, p.21]; tRRD_S = max(4 CK, 5.3 ns) → 8, tRRD_L = max(4 CK, 6.4 ns) → 9, tFAW (2 KB
page) = max(28 CK, 30 ns) → 40 [datasheet: Micron Table 162 p.364]. tCCD_L 7 was read from
`MR6[12:10] = 3` in `ddr4_v2_2_mc_ctl.sv` on 2026-12-10 and could not be re-verified from the 2026-12-30 extract.

| tCCD_S | tCCD_L | tRRD_S / L | tFAW | tRCD | tRP | tRAS | tRTP | tWTR_S / L | tWR | tRFC | tREFI | tXPR | tZQCS |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 4 | 7 | 8 / 9 | 40 | 19 | 19 | 43 | 10 | 4 / 10 | 20 | 467 (350 ns) | 10,400 (7.8 µs) | 120 (fabric clocks) | 128 |

tWR = 20, tXPR = 120 (counted in fabric `ui_clk` cycles, per the RTL comment) and tZQCS = 128 were added on
2026-12-30 from the generated RTL (`ORDERING = "STRICT"` in the same parameter block)
[measured: `mig-rtl-params` extract of `rtl/ip_top`, 2026-12-30]. The `TXN_FIFO_DEPTH = 4` / `CAS_FIFO_DEPTH = 4`
named in the M3 and M4 documents are likewise RTL names; PG150 shows the four group machines each with a stage-1
transaction FIFO and a stage-2 FIFO but gives no depth [datasheet: PG150 v1.4 "Group Machines" p.29-30, Figure 5].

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
- Confirmed on hardware by the M4 counters: `MIG_BG0_CAS` = `MIG_BG1_CAS` = 16,777,028 on the 1 GiB stream (exact
  50/50) and the four group FSMs each accepted exactly 25% [measured: m4-mig-efficiency.md §2].

## Measured read efficiency (engine, `fwe_test bw 1024 20`, 1 GiB sequential)

| Bitstream | Burst | Beats/cycle | GB/s | `stall_ddr` (cycles) | `OUTST_MAX` (peak) | First-beat latency, idle | Source |
|---|---|---|---|---|---|---|---|
| `burst64-3e068db` (M1) | 64 | 0.719 | 7.66 | 13,136,773 | 512 | 70–78 cycles | [measured: `docs/data/hw-h4-2026-12-09.log` in this repo; `burst64-restore.log` on the box, 2026-12-10] |
| `burst128-1ec5e62` (M1) | 128 | 0.719 | 7.66 | 13,138,094 | 512 | 70–80 cycles | [measured: `burst128-1ec5e62.log` on the box, 2026-12-10; agent-reported] |
| `burst64-3e068db`, FFN shapes (20 to 2,000 calls) | 64 | 0.717 | 7.65 | | 512 | | [measured: `eng_alone.txt` on the box, 2026-12-10; agent-reported] |
| m3 / m3fix (Strict, shim 62) | 64 | 0.731 | 7.80 | | | 71–78 cycles | [measured: m3-pipelined-engine.md §4; m4-mig-efficiency.md §2] |
| m4-fix (switchboard on `ui_clk`) | 64 | **0.925** | **9.86** | | | **46 cycles** | [measured: m4-mig-efficiency.md §4] |

**At M1, efficiency was 72% of peak (0.719 beats/cycle), and it did not move with burst length.** The rows below the
line show the two fixes; the analysis that follows was written at M1 and is kept with its verdicts.

### Expected ceiling from DRAM timing

[assumption: estimates from the timing table, not measured; the M4 counters later measured the real floor at 7.48%,
m4-mig-efficiency.md §4]

| Loss | Estimate |
|---|---|
| Refresh: tRFC / tREFI = 467 / 10,400, plus precharge-all and row reopen | about 4.5–5% (measured at M4: 5.43%) |
| Row change every 32 KiB: 8 activates under tRRD_S and tFAW, about 80 DRAM clocks (20 `ui_clk` cycles) per 1,024 beats, partly hidden | up to about 2% (measured at M4: about 1.77% including post-refresh re-activates and result writes) |
| Periodic DQS-tracking reads, 1 per 334 cycles | under 1% (measured at M4: 0.28%) |
| **Expected ceiling** | **about 0.92–0.95 beats/cycle** (achieved at M4: 0.925) |

About 20 points of the 28% loss were not explained by the DRAM itself.

### Is the engine's 512-beat credit the limit? Not yet known (at M1)

`[stale: superseded by m3-pipelined-engine.md §1 and m4-mig-efficiency.md §2: the credit was never the limit; the
M4 counters measured mean 476.9 beats in flight with `CREDIT_STALL` not the cause]`

- `OUTST_MAX` is a **peak**: `fwe_axi_top.sv` latches the largest `rd_inflight` seen
  [measured: `hw/rtl/fwe_axi_top.sv`, `if (rd_inflight > c_outst)`]. A peak of 512 shows the credit window filled at
  least once. It does not show that the window stays full, so it gives no mean loaded latency for Little's law.
- What the arithmetic does give: covering 70 cycles of unloaded latency plus one 64-beat burst needs about 134 beats in
  flight, well under 512 [assumption: holds only if loaded latency stays near the unloaded 70–80 cycles].
- If the window really does stay full at 0.719 beats/cycle, the mean loaded latency is about 712 cycles and the
  stream queues below the engine. If it doesn't, the engine itself (credit return, FIFO drain) could be the limit.
- **To settle it** (each needs a rebuild): add an average-occupancy counter (sum of `rd_inflight` per cycle) or a
  loaded-latency counter, or sweep `RDEPTH` (256, 512, 1024). Throughput that moves with `RDEPTH` points at the engine;
  flat throughput with a full window points below it. (Done in M4: `OUTST_SUM_LO/HI` at 0x0A0, see
  [register-map.md](register-map.md) §5.)

## Dead ends

- **Longer AXI bursts (BURST=128): no effect.** Built 2026-12-10 (`diag/ddr-burst` 1ec5e62, `build_fwe.tcl` 5th
  argument), timing met (WNS +0.128 ns), bit-exact (H1 18 jobs, H2 1,000 jobs, H4: 0 mismatches). It halved the AR
  count, the SmartConnect transactions and the MIG AXI commands, and throughput stayed at 0.719 with `stall_ddr`
  within 0.01%. The loss is a rate limit, not a per-transaction cost [measured: `burst128-1ec5e62.log` on the box,
  2026-12-10; agent-reported, the log was not re-read 2026-12-30]. (M4 explained it: the 250 MHz switchboard capped
  the path at 0.75 beats per `ui_clk` regardless of burst length.)
- **Engine-versus-DMA contention test: paused, not a dead end.** The idea is to read DDR4 over XDMA C2H (through
  the SmartConnect's other port) while the engine streams; a combined rate above 7.66 GB/s would show the MIG has
  headroom. The first attempt crashed the host twice, but the cause was the reader's `preadv` call hitting an xdma
  driver bug, not the DMA traffic (see [board.md](board.md)). The `dd` reader (plain `read()`) ran safely but managed
  only about 1–2 GB/s. Redo it with a `pread()` reader using large chunks. (The M5 concurrent NVMe-fill test is the
  closest later measurement: engine 6.85 GB/s plus NVMe 2.69 GB/s, 9.54 GB/s combined, [measurements.md](measurements.md).)

## Peer result: Li et al., DATE 2025 (arXiv:2502.10659)

They reach 85% of theoretical bandwidth on a KV260 with 64-bit DDR4-2400 (19.2 GB/s) [paper: arXiv:2502.10659 §I,
Table II]. What they did and how it maps to us:

| Their technique | Where | Applies to us? |
|---|---|---|
| Weights, scales and zero-points interleaved into one sequential stream, so every transfer is a large consecutive burst and no small metadata fetches happen (Fig. 4A: 512-bit transactions; one scale transaction covers 2,048 weights) | [paper: arXiv:2502.10659 §IV-B] | **Already done.** IQ4_XS blocks carry `d` and the scales inside each 136-byte block, and each engine job is one consecutive address stream in 2 KiB bursts [measured: `hw/rtl/fwe_axi_rd.sv`]. |
| Large bursts (an AXI DataMover per port) | [paper: arXiv:2502.10659 §VI-A, §VII-B] | **Tested, no effect here.** BURST=128 gave the same 0.719 as BURST=64 (dead end above). |
| Four 128-bit HP ports at 300 MHz (4 × 4.8 GB/s) read in parallel and concatenated to 512 bits; commands split four ways | [paper: arXiv:2502.10659 §VI-A] | **Not directly.** The MIG has one AXI slave. A variant worth one build: two engine read streams with distinct AXI IDs, merged by the SmartConnect, would show whether the MIG's single-ID in-order read return is the limit [assumption: untested; nothing in the paper speaks to the MIG]. |
| KV-cache scale/zero packs gathered in an on-chip FIFO and written back bus-aligned every 16 tokens | [paper: arXiv:2502.10659 §IV-B2] | Not relevant: the engine writes only small result blocks. |

(Tags changed from `[datasheet: arXiv:...]` to `[paper: ...]` on 2026-12-30; the citations themselves are unchanged.)

Two differences limit the comparison:

- Their controller is the Zynq UltraScale+ PS hard DDR controller, a different design from the soft MIG.
- Their 85% is end-to-end decode speed against the bandwidth-bound limit, not a raw stream benchmark.

**Conclusion (at M1):** the techniques we could adopt are already in place or tested, so none of them closes our 72%.
They do show that an UltraScale+ DDR4 system can stream at 85% or more. Where our loss sits, in the engine's credit
loop or below it in the SmartConnect and MIG, was still open at the time (see the credit section above); M3 and M4
found it below the engine, in the MIG AXI shim depth and the SmartConnect switchboard clock. We now stream at 92.5%.

## Found (2026-12-18): the MIG AXI shim's read FIFO

The generated `ddr4_v2_2_axi_r_channel.sv` holds at most 29 read commands in flight (`P_DEPTH = 30`), and the
controller's read buffer caps reads at about 31 with `Ordering = Normal`. Over a read loop of about 40 cycles that
is 29 / 40 = 0.72 beats per cycle, the measured 0.719. The build now sets `Ordering = Strict` and patches the shim to
62 / 64 entries (`build_fwe.tcl` `migfix`). Details and measurements: [../m3-pipelined-engine.md](../m3-pipelined-engine.md).
This moved the stream from 7.66 to 7.80 GB/s only; the rest was the switchboard clock, found in M4
([../m4-mig-efficiency.md](../m4-mig-efficiency.md)). The candidates below were written before either was found;
candidate 1 was half of it.

## Open: where the 20 points go

`[stale: superseded by m4-mig-efficiency.md, 9.86 GB/s]` (kept for the record; the verdict on each candidate is in
parentheses)

Candidates (each needs a rebuild):

0. The engine itself: settle the credit question first (average-occupancy counter or `RDEPTH` sweep, above). Do this
   before the MIG experiments below, which assume the loss is below the engine. (M4 counters: mean 476.9 beats in
   flight; the engine was not the limit.)
1. The AXI front end's read path with `Ordering = Normal`: the controller may reorder, and the AXI shim restores
   order. Try `Ordering = Strict`. (Done in M3 together with the shim depth: +0.012 beats/cycle.)
2. Controller command issue: whether the controller sustains one CAS per `ui_clk` when alternating two bank groups
   (x16 parts have only 2) [assumption: unknown; PG150 does not say, it has no per-pattern efficiency table; an ILA
   or a test would be needed]. (Answered by the M4 counters: `MIG_CMD_ACC` 92.52% of cycles, `MIG_CAS_STALL` 0.28%;
   the controller keeps up.)
3. An ILA on the MIG native interface (`app_en`, `app_rdy`, `app_rd_data_valid`) would show whether the bubbles are
   at `app_rdy` (controller back-pressure) or in the read-data return. (Done without an ILA: the M4 `dbg_bus` tap and
   BAR0 counters; `app_rdy` low only 6.16%, the 20.5% was `MIG_SHIM_STARVE`.)
4. Two engine read streams with distinct AXI IDs (from Li et al.'s multi-port idea, above). (Not needed.)
