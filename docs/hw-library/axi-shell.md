# AXI shell: SmartConnect, outstanding limits, address map

The block design around the engine (from fpga_sio's `XCKU5P_SINGLE_QSFP_dma_ddr4`, extended by
`hw/shell/build_fwe.tcl`). Source tags as in [README.md](README.md).

## Topology

[measured: `BUILDNOTE` lines in `~/fpga-build/fwe/build.log` and the generated block design, 2026-12-10]

| Path | Clock and width |
|---|---|
| `xdma_0/M_AXI` → `axi_smc/S00_AXI` | XDMA `axi_aclk` 250 MHz; the SmartConnect converts clocks internally |
| `fwe_0/m_axi` → `axi_smc/S01_AXI` | `ui_clk` 333.25 MHz, 256-bit, same clock as the MIG: no clock or width conversion on the engine's path |
| `axi_smc/M00_AXI` → `ddr4_0/C0_DDR4_S_AXI` | `ui_clk`, 256-bit |
| `xdma_0/M_AXI_LITE` → `axi_smc_1` → `fwe_0/s_axil` | engine registers at BAR0 offset 0x6000 |

## Address map

- DDR4: AXI 0x0000_0000–0x7FFF_FFFF (2 GiB) for both the XDMA and the engine [measured: `BUILDNOTE` address map].
- Engine: an **8 KiB segment** at BAR0 + 0x6000–0x7FFF, matching the engine's 13-bit AXI-Lite address
  [measured: `hw/shell/build_fwe.tcl`, `assign_bd_address -offset 0x00006000 -range 0x00002000`;
  `hw/rtl/fwe_axi_top.sv` `s_axil_araddr[12:0]`]. The implemented registers occupy only 0x000 (ID) to 0x074
  (FREE_HI) [measured: `host/fwe-test/fwe_test.cpp`]; the rest of the segment is reserved, not free for other IP.
- Nothing is mapped above 2 GiB; keep XDMA transfers inside the DDR4 window. (The 2026-12-10 host resets were an
  xdma driver bug triggered by `preadv`, not out-of-range reads; see [board.md](board.md).)

## Outstanding-transaction limits

| Stage | Setting | Source |
|---|---|---|
| `fwe_0/m_axi` interface | `NUM_READ_OUTSTANDING=32`, `NUM_WRITE_OUTSTANDING=8`, `MAX_BURST_LENGTH=128` | [measured: `BUILDNOTE`; set by `X_INTERFACE_PARAMETER` in `hw/rtl/fwe_axi_wrap.v`] |
| SmartConnect sub-IPs | `C_READ_ACCEPTANCE(32)`, `C_NUM_READ_OUTSTANDING(32)`, `C_SINGLE_ISSUING(0)` everywhere | [measured: generated SmartConnect RTL under `ip/*_axi_smc_0/bd_0/ip/`] |
| Engine `fwe_axi_rd` | issues a burst only when the read FIFO (`RDEPTH` = 512 beats) has room for all of it; at most `LQ` = 32 ARs in flight | [measured: `hw/rtl/fwe_axi_rd.sv`] |
| `fwe_axi_wrap` defaults | `BURST=64`, `RDEPTH=512`, `FDEPTH=512`, `WDEPTH=32` | [measured: `hw/rtl/fwe_axi_wrap.v`] |

32 bursts × 64 beats = 2,048 beats may be in flight through the SmartConnect, so it is not the cap. The engine's own
512-beat credit is the tightest configured limit upstream of the MIG. The H4 counters show it reached 512 at least
once (`OUTST_MAX` is a peak, not an average), so they do not show whether it stays full during the stream. At 70
cycles of unloaded latency, 134 beats in flight would be enough; whether the credit is the bottleneck under load is
open. See [mig-ddr4.md](mig-ddr4.md) for the efficiency analysis and the measurements that would settle it.
