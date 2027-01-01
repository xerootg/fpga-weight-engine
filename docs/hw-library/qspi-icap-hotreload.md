# `MT25QU128` QSPI flash, zero-reboot `ICAPE3` `IPROG` hot-reload, and Vivado 2026.1 lessons

Source tags as in [README.md](README.md). Covers userspace QSPI programming (`host/qspi/fwe_qspi_flash.c`),
zero-reboot `ICAPE3` `IPROG` reconfiguration over PCIe (`hw/rtl/fwe_qsfp_100g.sv`, `host/qspi/fwe_icap_reload.c`,
`host/scripts/qsfp/fwe-hot-reload`), and the Vivado 2026.1 synthesis / `xsim` rules established during M7–M8 bring-up.

## 1. End-to-end flash & zero-reboot hot-reload command

When the PCIe card has no JTAG cable attached, new bitstreams are gated first in volatile SRAM on an off-PCIe sibling
card over JTAG, then written to the PCIe card's `MT25QU128` (`16 MiB` 1.8V QSPI x4 flash) via `BAR0 + 0x0000` with a
mandatory 100% full-image SHA-256 readback verification, and activated in place via `ICAPE3` `IPROG` without rebooting
or power-cycling the host:

```sh
fwe-box run -l "flash and hot-reload PCIe card" --card -- bash -c '
  fwe-box card-check &&
  ./fwe_qspi_flash program-and-verify /dev/xdma0_user /path/to/image.mcs &&
  host/scripts/qsfp/fwe-hot-reload --bdf 0000:01:00.0 --image /path/to/image.mcs
'
```

- **Measured timings:** `1.31 s` from `ICAPE3` countdown trigger to PCIe `Gen3 x8` (`8 GT/s x8`) re-enumeration,
  DDR4-2666 calibration (`MIG_STATUS = 0xA501`), and `BOOTSTS.INTERNAL_PROG_0 = 1`; **`1.98 s` total wall time**
  including `xdma` module unload/reload (`host/scripts/xdma/load-xdma.sh`)
  [measured: two consecutive zero-reboot reloads with unchanged `/proc/sys/kernel/random/boot_id`, 2026-12-31].
- Passing `--image /path/to/image.mcs` (or `.bin`) to `fwe-hot-reload` reads 256 bytes from QSPI flash at `WBSTAR`
  before arming `ICAPE3` and aborts unless the Xilinx sync word (`AA 99 55 66`) is present in flash.

## 2. Unified M8/M9 `BAR0` (`32 KiB`) & `BAR4` (`2 MiB`) register map

[measured: `hw/shell/m7_qsfp_100g_build.tcl`, `hw/rtl/fwe_qsfp_100g.sv`, `hw/rtl/fwe_uram_sram.sv`, 2027-01-01]

| Aperture / Offset | Block | Purpose & key registers |
|---|---|---|
| `BAR0 + 0x0000` | `axi_quad_spi_0` | `MT25QU128` via internal `STARTUPE3` (`0x40` `SRR`, `0x60` `SPICR`, `0x64` `SPISR`, `0x68` `DTR`, `0x6C` `DRR`, `0x70` `SPISSR`) |
| `BAR0 + 0x1000` | `system_management_wiz_0` | SYSMON die temperature and supply voltages |
| `BAR0 + 0x2000` | `axi_gpio_0` | `USR_ACCESSE2` 32-bit bitstream timestamp/ID |
| `BAR0 + 0x3000` | `AXI_DNA_v1_0_0` | 96-bit `EFUSE_DNA` (`0x00`, `0x04`, `0x08`) |
| `BAR0 + 0x4000` | `axi_gpio_1` | **Hazard:** bit 0 drives MIG DDR4 reset; never write during normal operation |
| `BAR0 + 0x5000` | `fwe_qsfp_0` | `4 × 25.78125 Gbps` (`103.125 Gbps`) Quad 227 64B/66B link, SFF-8636 open-drain GPIO (`0x5034`/`0x5038`), `ICAPE3` hot-reload (`0x5040`–`0x5050`), M9 `100G` Remote Worker Bridge (`0x5058`–`0x507C`), and 64 B `USER` packet FIFOs (`0x5080`–`0x50E0`) |
| `BAR0 + 0x6000` | `fwe_0` | `"FWE1"` (`0x46574531`) weight engine (`0x603C` `PARAMS2 = 0x08000004` -> `2048 KiB` URAM, `K_MAX = 4`; `0x6090` `Q_PARAMS = 0x00010200` -> depth `512`) |
| `BAR4` (`2 MiB`, 64-bit pref) | `fwe_uram_0` | `64 × URAM288` True-Dual-Port SRAM @ `333.25 MHz`: Port A on `BAR4` (`M_AXI_BYPASS`, zero MIG contention for peer-to-peer NVMe writes); Port B at AXI `0x8000_0000..0x801F_FFFF` (`10.66 GB/s` into `fwe_0` and `fwe_qsfp_0` alongside `0x0000_0000..0x7FFF_FFFF` `2 GiB` DDR4) |

### M9 `100G` Remote Worker Bridge CSRs inside `fwe_qsfp_0` (`BAR0 + 0x5058..0x507C`)

Enables a PCIe-attached master card to pool an off-PCIe sibling card (`2 GiB` DDR4 + `2 MiB` UltraRAM + `fwe_0`) over
the `103.125 Gbps` QSFP28 link (`WNS = +0.003 ns`, `WHS = +0.005 ns`, `USR_ACCESS = 0x08B6355B`). Multi-megabyte
`AXI4` transfers are chunked in hardware into `<= 4 KiB` (`128 × 32 B`) CRC32-protected optical packets with hardware
sequence tracking, timeout retry (`~8.0 µs`, up to 64 retries), and idempotent responder deduplication
[measured: `16 KiB` DDR4 write in `7.32 µs` (`2438` `ui_clk` cycles) and `16 KiB` DDR4 -> local UltraRAM read in
`7.27 µs` (`2424` `ui_clk` cycles) with `0` retries over live CWDM4 fiber, 2027-01-01].

| Byte offset | Name | Access | Description |
|---|---|---|---|
| `0x5058` | `REM_CAP` | R | Bridge capability magic `0x52420001` (`"RB\x00\x01"`) |
| `0x505C` | `REM_LOC_ADDR` | R/W | Master card 32-bit `m_axi` address (`0x0000_0000..0x7FFF_FFFF` DDR4 or `0x8000_0000..0x801F_FFFF` UltraRAM; 32 B aligned) |
| `0x5060` | `REM_REM_ADDR` | R/W | Remote card 32-bit `m_axi` (`32 B` aligned) or `m_axil` (`4 B` aligned, `0x5000..0x7FFF`) target address |
| `0x5064` | `REM_BYTE_LEN` | R/W | Transfer byte length (`32 B` multiple, `32 B..16 MiB`) for `AXI4` burst DMA commands |
| `0x5068` | `REM_AXIL_WDATA` | R/W | 32-bit write payload for remote `AXI4-Lite` CSR writes |
| `0x506C` | `REM_AXIL_RDATA` | R | 32-bit read result returned by remote `AXI4-Lite` CSR reads |
| `0x5070` | `REM_CMD` | R/W | `[31] = 1` starts `[2:0]` op (`1` = `REM_OP_AXI_WRITE`, `2` = `REM_OP_AXI_READ`, `3` = `REM_OP_AXIL_READ`, `4` = `REM_OP_AXIL_WRITE`); writing `7` (`REM_OP_ABORT_CLR`) aborts an in-flight command after safely draining any active local `m_axi` burst |
| `0x5074` | `REM_STATUS` | R | `[0]` `busy`, `[1]` `done`, `[2]` `err_timeout`, `[3]` `err_loc_axi`, `[4]` `err_rem_axi`, `[5]` `err_align`, `[7:6]` `last_resp`, `[15:8]` `cmd_retries`, `[31:16]` `total_retries` |
| `0x5078` | `REM_ELAPSED` | R | `333.25 MHz` `ui_clk` cycles elapsed for the last completed bridge command |
| `0x507C` | `REM_RESP_CNT` | R | Responder request packets serviced on this card |

**Non-disruptive GTY RX gearbox re-sync rule (`CTRL = 0x5004`):** Across an optical loss-of-signal transient (or an
SFF-8679 `RESET_L` reboot of the local transceiver, whose RX CML outputs squelch and re-lock ~2.5 s *after* an early
`gt_reset_all`), `gtwizard_ultrascale`'s hard Asynchronous 64B/66B RX Gearbox FIFO pointers can drift (`ch_up = 0` or a
single lane stuck unlocked). When both CWDM4 transceivers are already powered (`LP_MODE = 0`) and emitting light, pulse
**only** `gt_reset_all` (`0x0002000D` for `25 ms` -> `0x00020005`, keeping bit 17 `freeze_auto_pol = 1`) **without**
dropping `RESET_L`; reserve full `gt_reset_all` -> `RESET_L` (`60 ms` low, `2.8 s` boot) -> post-boot `gt_reset_all`
for cold or TX-squelched transceivers [measured: `LINK_STATUS = 0xA3FFFFFF`, `ERR_CNTS = 0x00000000`, 2027-01-01].

### `ICAPE3` CSRs inside `fwe_qsfp_0` (`BAR0 + 0x5040..0x5050`)

| Byte offset | Name | Access | Description |
|---|---|---|---|
| `0x5040` | `ICAP_WBSTAR` | R/W | Flash byte address loaded into `WBSTAR` (`0x00000000` for primary image) |
| `0x5044` | `ICAP_UNLOCK` | R/W | Magic unlock latch; must hold `0x49505247` (`"IPRG"`) before `ICAP_CTRL` will arm |
| `0x5048` | `ICAP_CTRL` | W | `[31:16] == 0x474F` (`"GO"`) arms countdown when unlocked (`ICAP_UNLOCK` auto-clears); `[11:0]` = countdown delay in ms (`0` = immediate, `1..4095` ms; `fwe_icap_reload` uses `350` ms). Writing `0x43414E43` (`"CANC"`) cancels an armed countdown |
| `0x504C` | `ICAP_STATUS` | R | `[0]` `ICAPE3.AVAIL`, `[1]` `armed`, `[2]` `fired`, `[3]` `bootsts_valid`, `[15:4]` remaining `ms`, `[31:16]` `BOOTSTS[15:0]` |
| `0x5050` | `ICAP_BOOTSTS` | R | Full 32-bit `UG570` `BOOTSTS` register captured automatically after startup |

**Linux x86 PAT rule for `BAR4`:** Always `mmap` `resource4_wc` *before* (or without) opening `resource4` (`UC-`); if
an uncached mapping exists first on the same physical PFN range, Linux `track_pfn_remap` rejects `WC` with `-EINVAL`
[measured: x86_64 kernel 6.8 PAT PFN tracking, 2026-12-28].

## 3. `STARTUPE3` & `MT25QU128` QSPI flash rules

1. **`STARTUPE3` 3-clock `CCLK` mux delay:** After configuration completes, `STARTUPE3.USRCCLKO` needs three clock
   cycles to switch the `CCLK` output mux from the configuration controller to user logic
   [datasheet: AMD AR#000040459 / PG153 `axi_quad_spi`]. The **first** SPI `0x9F` (`RDID`) transaction after power-on or
   `IPROG` therefore returns `ff:ff:ff`; `fwe_qspi_flash.c` and `fwe_icap_reload.c` always execute one dummy `0x9F`
   transaction before reading the `MT25QU128` JEDEC ID (`20:bb:18`).
2. **Releasing `STARTUPE3` pins before `IPROG`:** After any userspace flash check or write, write `0x0000000A` to
   `axi_quad_spi_0` `SRR` (`BAR0 + 0x40`) so the IP deasserts `FCS_B` and releases `DQ[3:0]`/`CCLK` cleanly before the
   UltraScale+ configuration logic takes over for `SPIx4` boot [measured: `host/qspi/fwe_icap_reload.c`, 2026-12-31].
3. **Fast `51.0 MHz SPIx4` bitstream settings (`hw/shell/m7_qsfp_100g_build.tcl`):**
   - `BITSTREAM.GENERAL.COMPRESS TRUE` (~`12.63 MB` payload inside the `16 MiB` flash -> `~0.25 s` `SPIx4` read time),
   - `BITSTREAM.CONFIG.SPI_BUSWIDTH 4`, `BITSTREAM.CONFIG.SPI_32BIT_ADDR YES`,
   - `BITSTREAM.CONFIG.CONFIGRATE 51.0`, `BITSTREAM.CONFIG.SPI_FALL_EDGE YES`.

## 4. `ICAPE3` hardware rules (`UG570`)

1. **Independent crystal clock:** `ICAPE3` (`MAX_CLK_FREQ <= 100 MHz`) must run on an independent free-running crystal
   clock — **never** on XDMA `axi_aclk` (`250 MHz`, vanishes as soon as the PCIe link drops) or MIG `ui_clk` (`333.25 MHz`,
   vanishes during reset). `fwe_qsfp_100g.sv` clocks `ICAPE3` and its millisecond countdown timer from `freerun_clk`
   (`78.125 MHz`), derived directly from Quad 227's `156.25 MHz` crystal (`IBUFDS_GTE4.ODIV2 -> BUFG_GT DIV=2`)
   [measured: `hw/shell/m7_qsfp_100g_build.tcl`, 2026-12-31].
2. **Per-byte bit reversal (`icap_swap32`):** Every 32-bit word presented on `ICAPE3.I` or sampled from `ICAPE3.O` uses
   SelectMAP per-byte bit ordering (`swapped[by*8 + bi] = raw[by*8 + (7 - bi)]` for `by = 0..3`, `bi = 0..7`)
   [datasheet: UG570 Table 9-19 / Fig. 61; verified against Vivado `SIM_CONFIGE3`]. For example, `0xAA995566` is driven
   on `ICAPE3.I` as `0x5599AA66`.
3. **4th-edge `BOOTSTS` readback:** When reading `BOOTSTS` (register `5'b10110`, Type-1 read packet `0x2802C001`
   followed by four `0x20000000` `NOOP`s), `ICAPE3.O` outputs the valid 32-bit register value on the **exact 4th rising
   clock edge after `CSIB` asserts low (`0`)** with `RDWRB = 1` [datasheet: UG570 Fig. 61; verified in `xsim` against
   `SIM_CONFIGE3` and on KU5P silicon]. Always follow readback with a `DESYNC` command (`0x30008001`, `0x0000000D`) so
   the configuration packet parser returns to idle before any subsequent `IPROG`.
4. **`IPROG` register preservation & `BOOTSTS` shift:** `IPROG` (`CMD = 0x0000000F`) preserves `WBSTAR`, `BSPI`
   (`0x0000026B` = `SPIx4` `0x6B` fast quad output read), and `TIMER`, and shifts `BOOTSTS` (`Status_0 -> Status_1`,
   setting `VALID_0 = 1` and `INTERNAL_PROG_0 = 1`). Measured hardware progression across cold boot + two consecutive
   hot-reloads: `0x00000001 -> 0x00000105 -> 0x00000505` [measured: KU5P silicon, 2026-12-31].

## 5. Linux PCIe root-port runtime-PM trap & AER sequence

Triggering `IPROG` while Linux still owns the endpoint causes a surprise link down (and potential root-port AER fatal
errors or hangs). Removing the endpoint first via `/sys/bus/pci/devices/<bdf>/remove` avoids the surprise link drop,
**but exposes a Linux `pcieport` runtime-PM trap**:

- **Root cause:** As soon as `<bdf>/remove` unregisters the sole child on parent root port `<root_bdf>` (e.g.
  `0000:00:01.0`), `runtime_active_kids` drops to `0`. With the kernel's default `<root_bdf>/power/control = auto`,
  `pcieport` autosuspends the empty root port after ~100 ms (`power/runtime_status` transitions to `suspended`,
  entering `D3hot`/`D3cold`), which disables link training (`DLActive-`) so `/sys/bus/pci/rescan` sees an empty slot
  and never enumerates the reloaded FPGA [measured: `/sys/bus/pci/devices/0000:00:01.0/power/runtime_status`, 2026-12-31].
- **Fix (`host/qspi/fwe_icap_reload.c`):**
  1. Resolve the parent root port dynamically via `realpath("/sys/bus/pci/devices/<bdf>/..")`.
  2. Save `<root_bdf>/power/control` and write `"on\n"` **before** removing the endpoint, keeping the root port in `D0`
     with active PCIe link training throughout the reload window.
  3. Walk the root port's PCIe Extended Capability list to AER (`0x0001`) and temporarily mask transient link-retrain
     bits (`UEMsk |= DLP | SDES`, `CEMsk |= RxErr | ReplayTimeout`).
  4. Verify `ICAPE3.AVAIL == 1`, write `ICAP_WBSTAR`, `ICAP_UNLOCK = "IPRG"`, and `ICAP_CTRL = "GO" | 350`, then
     immediately `munmap(BAR0)` and write `"1\n"` to `<bdf>/remove` (measured `< 0.35 ms`, leaving `> 349 ms` margin
     before `ICAPE3` fires `IPROG`).
  5. Wait for `SPIx4` load + link training, write `"1\n"` to `/sys/bus/pci/rescan`, clear sticky RW1C `UESta`/`CESta`/
     `DevSta` bits on the root port **before** restoring the original AER masks, and restore `<root_bdf>/power/control`
     (`"auto\n"`) on all exit paths.

## 6. Vivado 2026.1 synthesis, fast OOC rebuild & `xsim` lessons

1. **Distributed LUTRAM (`RAM32M16`) inference at `390.625 MHz` (`hw/rtl/fwe_qsfp_100g.sv`):**
   - Vivado 2026.1 Synthesis **never** infers distributed LUTRAM or BRAM from a multi-dimensional unpacked array
     (`logic [65:0] deskew_mem [0:3][0:31]`) OR when the memory write sits inside a reset clause
     (`if (!rst_n) ... else mem[a] <= d`). A `4 × 32 × 66` 4-lane alignment marker deskew FIFO written that way
     synthesized into `8,448` flip-flops + `~6,000` read-mux LUTs (`99%` `INT` tile congestion) and failed `390.625 MHz`
     setup timing (`WNS = -0.371 ns`) [measured: M8 run 1 timing/utilization report, 2026-12-31].
   - **Rule:** Use `generate for (genvar gk = 0; gk < 4; gk++)` with a **1D unpacked array**
     (`(* ram_style = "distributed" *) logic [67:0] dsk_lutram [0:31]`) inside its own **reset-free**
     `always_ff @(posedge clk)` (`5 × RAM32M16` = 70 bits/lane; pack pre-decoded `{is_idle, is_am}` flags into spare
     bits `[67:66]`) and register the `4:1` physical-to-logical lane crossbar in a dedicated pipeline stage. That cut
     the deskew buffer to `20 × RAM32M16` primitives and closed `390.625 MHz` cleanly (`WNS = +0.036 ns`,
     `WHS = +0.010 ns`) [measured: M8 run 2, 2026-12-31].
2. **Fast OOC incremental Vivado rebuild (`hw/shell/m7_qsfp_100g_fast_rebuild.tcl`):**
   - Reusing the 19 untouched Out-of-Context (OOC) IP `.dcp` checkpoints in an existing Vivado project (`reset_run`
     only on the modified `module_ref` synthesis run, `synth_1`, and `impl_1`, capped at `-jobs 2` so peak memory stays
     within 32 GiB host RAM) cuts full bitstream turnaround from ~45 minutes to ~20 minutes while still enforcing post-route
     assertions on all four MIG patches, `URAM == 64`, `WNS >= 0`, and `WHS >= 0`.
3. **Vivado `xsim` v2026.1 bugs & Tcl VIO traps:**
   - **Nested unpacked-array indexing miscompilation:** In `xsim` v2026.1, indexing an unpacked array with another
     unpacked array inside a procedural loop (`unpacked_a[unpacked_b[k]]`) silently miscompiles in `xsim` C codegen as
     `unpacked_a[k]`. Always declare index maps as **packed** vectors (`logic [3:0][1:0]`) and select lanes with an
     explicit `case` over constant indices `0..3` [measured: `tb_fwe_qsfp_100g.sv` lane-swap failure & fix, 2026-12-31].
   - **`SIM_CONFIGE3` `IPROG` asserts global `glbl.GSR`:** When `SIM_CONFIGE3` decodes `IPROG` (`CMD = 0x0F`), it pulses
     `iprog_b_0 = 0` and asserts `glbl.GSR = 1`, resetting simulated fabric/XPM registers. Testbenches must observe
     `@(negedge ...SIM_CONFIGE3_INST.iprog_b_0)` rather than polling AXI-Lite status registers post-`IPROG`.
   - **Vivado Tcl VIO radix & JTAG teardown:** `hw_probe` `OUTPUT_VALUE` defaults to **binary** unless
     `set_property OUTPUT_VALUE_RADIX HEX $probe` is set first (`00000010` without `HEX` writes `0x02`, not `0x10`).
     Select VIO output probes by name (`get_hw_probes -of_objects $vio *vio_ctrl*`) rather than `DIRECTION == OUT`
     (which errors on `<const0>` nets), and wrap zero-delay VIO `IPROG` triggers in `catch { commit_hw_vio $probe }`
     because `IPROG` resets the JTAG debug hub mid-transaction.
4. **333.25 MHz AXI address-window validation pipeline (`hw/rtl/fwe_qsfp_100g.sv`):**
   - Computing `end_addr = {1'b0, base} + {1'b0, byte_len}` and two range comparisons in the same `333.25 MHz` (`3.000 ns`)
     `ui_clk` cycle as `init_cur_loc_q.CE` created a 10-logic-level `CARRY8` + LUT cone (`WNS = -0.056 ns`)
     [measured: M9 build 1 timing summary, 2027-01-01].
   - **Rule:** Register `init_loc_end_q`, `init_rem_end_q`, and alignment/length checks in `INIT_IDLE -> INIT_VALIDATE`,
     and exploit power-of-two window sizes (`2 GiB` DDR4 `[0x0000_0000, 0x8000_0000)` and `2 MiB` UltraRAM
     `[0x8000_0000, 0x8020_0000)`) so `INIT_VALIDATE` checks upper address bits with zero `CARRY8` comparators
     (`WNS = +0.003 ns`, `TNS = 0.000 ns`, `WHS = +0.005 ns`, `THS = 0.000 ns`) [measured: M9 build 2, 2027-01-01].
