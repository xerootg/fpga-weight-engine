# AXI shell: SmartConnect, outstanding limits, address map

The block design around the engine (from fpga_sio's `XCKU5P_SINGLE_QSFP_dma_ddr4`, extended by
`hw/shell/build_fwe.tcl`). Source tags as in [README.md](README.md). Register-level detail is in
[register-map.md](register-map.md).

## Topology

### Since M4 (2026-12-19; main `0ff2551` and every later bitstream)

[code: `hw/shell/build_fwe.tcl:56-71`; measured: m4-mig-efficiency.md §3, generated SmartConnect netlist]

| Path | Clock and width |
|---|---|
| `axi_smc` switchboard (`aclk` = `swbd_aclk`) | **`ddr4_0/c0_ddr4_ui_clk`, 333.25 MHz**, 256-bit: 10.66 GB/s capacity, the same as the MIG |
| `fwe_0/m_axi` → `axi_smc/S01_AXI` | `ui_clk` 333.25 MHz, 256-bit; **no clock or width conversion** anywhere on the engine-to-DDR4 path |
| `axi_smc/M00_AXI` → `ddr4_0/C0_DDR4_S_AXI` | `ui_clk`, 256-bit, synchronous with the switchboard |
| `xdma_0/M_AXI` → `axi_smc/S00_AXI` | XDMA `axi_aclk` 250 MHz on `axi_smc/aclk1`; **the only port that crosses clocks**. 250 to 333.25 is not an integer ratio, so the SmartConnect inserts an **asynchronous** clock converter (FIFO based), which adds latency on the XDMA path [datasheet: PG247 v1.0 "Clocking" p.41-42] |
| `axi_smc/aresetn` | `xdma_0/axi_aresetn AND rst_ddr4_0_333M/peripheral_aresetn` (1-bit `ilvector_logic` `axi_smc_rst_and`), so the switchboard resets when either PCIe or DDR4 resets |
| `xdma_0/M_AXI_LITE` → `axi_smc_1` (`NUM_MI 6`, `NUM_CLKS 3`) → `fwe_0/s_axil` | engine registers at BAR0 offset 0x6000; `fwe_0/s_axil` is on `ui_clk`, the third clock of `axi_smc_1` |

Branch designs (not on main) add `S02_AXI` (M5: XDMA bypass into DDR4) or a second SmartConnect `axi_smc_byp` into
the URAM (M6); see [register-map.md](register-map.md) §1.

### M1 to M3 (base fpga_sio shell wiring) `[stale: superseded by the M4 table above; kept because the M1 to M3 measurements were taken on it]`

[measured: `BUILDNOTE` lines in the M1 build logs and the generated block design, 2026-12-10]

| Path | Clock and width |
|---|---|
| `xdma_0/M_AXI` → `axi_smc/S00_AXI` | XDMA `axi_aclk` **250 MHz on `axi_smc/aclk`, which was also the switchboard clock**; the SmartConnect converted clocks internally on *both* sides of the engine path |
| `fwe_0/m_axi` → `axi_smc/S01_AXI` | `ui_clk` 333.25 MHz, 256-bit, same clock as the MIG: no width conversion, but (as M4 found) an async CDC into a 250 MHz switchboard and another out of it |
| `axi_smc/M00_AXI` → `ddr4_0/C0_DDR4_S_AXI` | `ui_clk`, 256-bit |
| `xdma_0/M_AXI_LITE` → `axi_smc_1` → `fwe_0/s_axil` | engine registers at BAR0 offset 0x6000 |

The 2026-12-10 note "the SmartConnect converts clocks internally" was right but hid the cost: a 256-bit switchboard
at 250 MHz carries at most 8.00 GB/s, 0.750 beats per `ui_clk`, which with refresh is the 0.731 measured at M3
[measured: m4-mig-efficiency.md §2].

## Address map

- DDR4: AXI 0x0000_0000–0x7FFF_FFFF (2 GiB) for both the XDMA and the engine [measured: `BUILDNOTE` address map,
  identical in the M1 and m4-fix logs, 2026-12-30].
- Engine: an **8 KiB segment** at BAR0 + 0x6000–0x7FFF, matching the engine's 13-bit AXI-Lite address
  [measured: `hw/shell/build_fwe.tcl`, `assign_bd_address -offset 0x00006000 -range 0x00002000`;
  `hw/rtl/fwe_axi_top.sv` `s_axil_araddr[12:0]`]. The implemented registers are listed in
  [register-map.md](register-map.md) §3 to §5: 0x000 to 0x124 (ID through `MIG_PRE_CNT`), and completion records at
  0x1000 to 0x17FC. (Corrected 2026-12-30: this file used to say "0x000 (ID) to 0x074 (FREE_HI)", which was the M1
  set as `fwe_test.cpp` read it; the queue block at 0x080 and the diagnostics from 0x0A0 came with M3 and M4.) The
  rest of the segment is reserved, not free for other IP.
- Nothing is mapped above 2 GiB on main; keep XDMA transfers inside the DDR4 window. (The 2026-12-10 host resets were an
  xdma driver bug triggered by `preadv`, not out-of-range reads; see [board.md](board.md).) On the M6 branch design the
  URAM sits at 0x8000_0000–0x801F_FFFF for both masters [code: `hw/shell/p2p_uram_bar_build.tcl` on the branch].

## Outstanding-transaction limits

| Stage | Setting | Source |
|---|---|---|
| `fwe_0/m_axi` interface | `NUM_READ_OUTSTANDING=32`, `NUM_WRITE_OUTSTANDING=8`, `MAX_BURST_LENGTH=128` | [measured: `BUILDNOTE`, re-checked 2026-12-30; set by `X_INTERFACE_PARAMETER` in `hw/rtl/fwe_axi_wrap.v`] |
| SmartConnect sub-IPs | `C_READ_ACCEPTANCE(32)`, `C_NUM_READ_OUTSTANDING(32)`, `C_SINGLE_ISSUING(0)` everywhere. These generic names come from the generated sub-IP RTL, not from PG247; the vendor backing is that SmartConnect in Performance mode inherits `NUM_READ_OUTSTANDING` from the master and always supports at least 32 outstanding reads and writes (Low-Area mode would allow one) | [measured: generated SmartConnect RTL under `ip/*_axi_smc_0/bd_0/ip/`, 2026-12-10; not re-read 2026-12-30]; [datasheet: PG247 v1.0 p.52 note; p.27 Low-Area mode] |
| Engine `fwe_axi_rd` | issues a burst only when the read FIFO (`RDEPTH` = 512 beats) has room for all of it; at most `LQ` = 32 ARs in flight | [measured: `hw/rtl/fwe_axi_rd.sv`] |
| `fwe_axi_wrap` defaults | `BURST=64`, `RDEPTH=512`, `FDEPTH=512`, `WDEPTH=32`, `LQ=32` | [measured: `hw/rtl/fwe_axi_wrap.v`; `BUILDNOTE` 2026-12-30] |
| MIG AXI shim read FIFO | `P_DEPTH` 30 (29 commands) as generated; patched to 62 / `P_D_DEPTH` 64 since M3 (`migfix=on`) | [measured: `ddr4_v2_2_axi_r_channel.sv`; m3-pipelined-engine.md §1] |

32 bursts × 64 beats = 2,048 beats may be in flight through the SmartConnect, so it is not the cap (PG247 throttles AR
only after R data accumulates, p.26). [datasheet: PG247 v1.0 p.26] The engine's own
512-beat credit is the tightest configured limit upstream of the MIG. The H4 counters at M1 showed it reached 512 at
least once (`OUTST_MAX` is a peak, not an average), so they did not show whether it stayed full during the stream. At
70 cycles of unloaded latency, 134 beats in flight would be enough; whether the credit was the bottleneck under load
was left open here.

**Verdict (M3 and M4):** the credit was never the limit. M3 found the MIG shim's 29-command cap (0.72 beats/cycle
arithmetic) and lifted it to 7.80 GB/s; the M4 counters then measured a mean of 476.9 beats in flight at the engine
(max 512), 11.1 M one-cycle `R` gaps (3 beats on, 1 off = the 250/333.25 switchboard ratio), and `MIG_SHIM_STARVE`
at 20.5%; moving the switchboard to `ui_clk` removed the starve entirely and gave 9.86 GB/s with first-beat latency
46 cycles [measured: m3-pipelined-engine.md §1; m4-mig-efficiency.md §2 and §4]. See [mig-ddr4.md](mig-ddr4.md) for
the DRAM-side floor that remains (7.48%).
