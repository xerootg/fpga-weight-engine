# The KU5P board (fpga_sio "XCKU5P_SINGLE_QSFP") in seattle-4

Source tags as in [README.md](README.md). Pin facts come from the
[Chester-Gillon/fpga_sio](https://github.com/Chester-Gillon/fpga_sio) constraints, which we build on. Register-level
detail (BARs, BAR0 segments, every CSR) is in [register-map.md](register-map.md); step-by-step procedures are in
[host-recipes.md](host-recipes.md). Fact-checked against the box on 2026-12-30 (`lspci -vv`, sysfs, build logs,
the archive); items that could not be checked say so.

## Summary

| Item | Value | Source |
|---|---|---|
| FPGA | xcku5p-ffvb676-2-i | [measured: part string in every build log on the box (M1 sub-builds, m4-fix), re-checked 2026-12-30] |
| DDR4 | 2 × Micron MT40A512M16TB-062E (8 Gb x16), 32-bit bus, 2 GiB (`AxiAddressWidth` 31), DDR4-2666 | [measured: MIG `.xci` in the `fwe` and `fwe-m4-fix` builds, re-checked 2026-12-30] |
| PCIe (edge) | Gen3 x8 wired: GTY quads 225 (lanes 4–7) and 226 (lanes 0–3), refclk on P7, PERST# on K9 | [measured: fpga_sio `XCKU5P_SINGLE_QSFP/constraints/pcie.xdc`, identical to `third_party/fpga_sio/constraints/pcie.xdc`] |
| PCIe as trained | **Gen3 x8** (8 GT/s) since 2026-12-25, when the GPU left and the card moved to CPU root port **00:01.0** (the "12th Gen Core Processor PCI Express x16 Controller #1"; its LnkCap says Port #2, 32 GT/s x16 capable). Before that: Gen3 x4 behind the chipset ("31.504 Gb/s available PCIe bandwidth, limited by 8.0 GT/s PCIe x4 link") | [measured: `lspci -vv` `LnkSta: Speed 8GT/s, Width x8` on 01:00.0 and 00:01.0, sysfs `current_link_width=8`, 2026-12-30; kernel log 2026-12-10 for the old slot] |
| PCIe device settings | MaxPayload 256 bytes, MaxReadReq 512 bytes (DevCap says MaxPayload 1024; the root port caps it at 256) | [measured: `lspci -vv -s 01:00.0` DevCtl, 2026-12-30] |
| PCIe hard block | PCIE40E4_X0Y0, clock region X3Y0 | [measured: Vivado site query, private box notes `sitequery/q.log`, 2026-12-10] |
| QSFP28 cage | 1, on **GTY quad 227**, with a dedicated 100 MHz LVDS oscillator on that quad's refclk0 | [datasheet: GIST, from the seller's schematic]; [assumption: same on our unit; an IBERT loopback on quad 227 would verify] |
| JTAG | Digilent FT232H cable to hw_server on seattle-4 (localhost:3121) | [measured: `prog_engine.tcl` on the box and HANDOFF-2026-12-09] |
| Configuration | QSPI flash (MT25QU128, part `mt25qu128-spi-x1_x2_x4` in Vivado; SPIx4, CONFIGRATE 51.0, compressed, `SPI_32BIT_ADDR NO`, `USR_ACCESS TIMESTAMP`). **Since 2026-12-28 the flash holds the M6 URAM-BAR engine design**; a power cycle or host reset loads it, not the factory demo. The factory image (16,777,216 bytes) was read back first and is archived on the box next to the bitstreams, sha256 `57294ea52ce1911c3e32a3bdc47ba84781bd7e8aba017db2d82df28c9b363f01`. JTAG loads stay volatile. The factory design enumerates as "Serial controller" with one 64 KiB BAR and fails the xdma probe with -22 | [measured: bitstream settings in the build logs, flash script and sha256 sidecar on the box, 2026-12-30; flash write and cold boot 2026-12-28; lspci after the 2026-12-10 resets] |
| FMC hazard | The schematic nets VDD12 to FMC pin C39, which VITA 57 defines as 3P3V. **Never plug an FMC module in unmodified.** Population: 4 GT lanes, 27 LVDS pairs, 24 HD-bank IO, 30 HP-bank IO at 1.8 V | [datasheet: GIST §3, from the seller's schematic; LISTING] |

## BARs by design

| Design | BAR0 | BAR2 | BAR4 | Source |
|---|---|---|---|---|
| M1 to M4 (main) | 32 KiB, AXI-Lite (engine at 0x6000) | 64 KiB, XDMA config | none | [measured: xdma probe in the kernel log, 2026-12-10; `build_fwe.tcl`] |
| M5 DDR4-BAR (branch `m2/packed-dsp-core`) | 32 KiB | 64 KiB | **256 MiB**, 64-bit prefetchable, lower 256 MiB of DDR4 | [code: `hw/shell/p2p_ddr4_bar_build.tcl` on the branch]; [measured: P2P bench 2026-12-27, agent-reported] |
| M6 URAM-BAR (branch; **in flash and the JTAG boot image today**) | 32 KiB at a 64-bit prefetchable address | 64 KiB, 64-bit non-prefetchable | **2 MiB**, 64-bit prefetchable, 2.00 MiB UltraRAM port A | [measured: `lspci -vv -s 01:00.0` Regions 0, 2, 4, 2026-12-30] |

Details, including what sits behind each BAR and the AXI addresses, are in [register-map.md](register-map.md) §1.

Why BAR0 is the AXI-Lite and BAR2 the DMA: the XDMA IP was built with 64-bit BARs and the AXI-Lite-first option.
PG195 v4.2 Table 4 p.17 (64-bit BARs, PCIe-to-AXI-Lite Master enabled) puts the AXI4-Lite master at BAR0, the DMA
registers at BAR2 and the PCIe-to-DMA Bypass at BAR4; the IP default (p.105) is DMA at BAR0, so a rebuild with default
BAR settings would move the engine registers. The DMA register space uses address bits [15:0] (Table 37 p.49), hence
64 KiB [datasheet: PG195 v4.2 Table 4 p.17, Table 37 p.49, p.105]. "Prefetchable" is a PCIe IP (PG213) attribute, not
a PG195 one; the values here are as `lspci` reports them [measured: 2026-12-30].

## GTY quads and clock regions

[measured: Vivado 2026.1 device query, private box notes `sitequery/q.log`, 2026-12-10]

| Quad | Site | Clock region | Channels | Used by |
|---|---|---|---|---|
| 224 | GTYE4_COMMON_X0Y0 | X3Y0 | X0Y0–X0Y3 | none known [assumption: not in the schematic notes we have] |
| 225 | GTYE4_COMMON_X0Y1 | X3Y1 | X0Y4–X0Y7 | PCIe lanes 7..4 |
| 226 | GTYE4_COMMON_X0Y2 | X3Y2 | X0Y8–X0Y11 | PCIe lanes 3..0 |
| 227 | GTYE4_COMMON_X0Y3 | X3Y3 | X0Y12–X0Y15 | QSFP28 (schematic) |
| CMAC | CMACE4_X0Y0 | **X3Y3** | | unused |

PCIe pins and channels agree: `pcie.xdc` puts RX lanes 0–3 on F2, H2, K2, M2 (channels X0Y11..X0Y8) and lanes 4–7
on P2, T2, V2, Y2 (X0Y7..X0Y4). The utilization reports confirm 8 GTYE4_CHANNEL and 2 GTYE4_COMMON in use
[measured: `util.rpt` of m3fix through m6-uram-bar, 2026-12-30].

**A 100G link needs the QSFP on quad 227.** PG203 requires the CAUI-4 lanes to come from one quad in the CMAC's
clock region or up to two regions above or below [datasheet: PG203 v3.1 "Transceiver Selection Rules" p.86-87; checked
2026-12-30]. Quad 227 shares X3Y3 with the CMAC; quad 224 (X3Y0) is three regions
away. The seller's schematic, as read in the Chester-Gillon gist, puts the QSFP on quad 227 [datasheet: GIST]. Still
to verify on our unit with an IBERT run and a loopback module.

## Clocks and pins from the constraints

- System and DDR4 reference: 100 MHz differential on **H23** (`DIFF_POD12_DCI`, 10 ns period) [measured:
  `sys_clk.xdc`, 2026-12-30]. Older notes also name H24 and bank 66; neither appears in the xdc (H24 is the implied
  negative pin of the pair) [assumption: H24 and bank 66 from the pin pattern, not from any file we have].
- PCIe refclk P7, PERST# K9 [measured: `pcie.xdc`].
- QSPI pins and `CONFIGRATE 51` from `qaudspi.xdc` [measured: `third_party/fpga_sio/constraints/qaudspi.xdc`].

## Host-side facts and incidents

- XDMA BARs on main: BAR0 32 KiB (user, AXI-Lite; engine at offset 0x6000), BAR2 64 KiB (XDMA config)
  [measured: xdma probe in the kernel log, 2026-12-10]. BAR4 exists only on the branch designs (table above).
- DDR4 is at AXI 0..2 GiB behind `/xdma_0/M_AXI` and behind `fwe_0/m_axi` [measured: `BUILDNOTE` address map in the
  M1 and m4-fix build logs, identical, 2026-12-30].
- **Never call `readv`, `preadv` or `preadv2` (including Python's `os.preadv`) on the xdma character devices: it
  panics the kernel.** Use `read()`/`pread()` (as `dd` and `fwe_test` do), which take the driver's ordinary path.
  - Mechanism: the vectored calls go through the driver's `read_iter` (aio) path, which returns `-EIOCBQUEUED` even
    for a synchronous request. The kernel hits `BUG at fs/read_write.c:742` in `do_iter_readv_writev`. Then the
    driver's completion worker (`engine_service_work` → `async_io_handler`) calls the request's `ki_complete`, which
    is NULL for a synchronous request: a NULL-pointer oops at RIP 0x0. With `panic_on_oops=1` and `kernel.panic=10`
    the box reboots 10 s later, and the FPGA comes back with whatever is in flash (the factory design then; M6 since 2026-12-28)
    [measured: EFI pstore records in `/var/lib/systemd/pstore/179689320x` and `179689345x` on seattle-4,
    2026-12-10; `XDMA/linux-kernel/xdma/cdev_sgdma.c` in the dma_ip_drivers checkout returns `-EIOCBQUEUED` at lines 509 and 583].
  - This caused both host resets on 2026-12-10. In both the crashing process was `python3` (the bulk C2H reader) in
    syscall 0x147 (`preadv2`): at 00:59:55 at offset 0x60000000 (1.5 GiB), and at about 01:04. Earlier notes blamed
    `dd`, out-of-range reads and the hardware; all three were wrong [measured: pstore records above; STATUS.md
    2026-12-10 09:50 UTC].
  - Bulk C2H with `read()`/`pread()` is fine: 64 MiB `dd` reads at 1.5–1.75 GiB ran for about 16 s, and `fwe_test`
    (small `pread` result reads, 1 GiB `pwrite` H2C staging) has never failed.
- **Crash logs on this host:** a panic happens before the journal flushes, so `journalctl -k -b -1` shows nothing.
  The kernel's last messages are saved to EFI variables (`efi_pstore`) and archived at the next boot by
  `systemd-pstore` into `/var/lib/systemd/pstore/<id>/<n>/dmesg.txt` (root only). Read those first after any
  unexpected reset [measured: seattle-4, 2026-12-10].
- PCIe hot plug works on the FPGA slot. The JTAG reload recipe (rmmod xdma, program, `echo 1 > /sys/bus/pci/rescan`,
  insmod xdma) has worked every time, including after a host reset
  [measured: `reload_and_test.sh` runs in the box run directory, 2026-12-10]. The full recipe with the post-move
  steps is in [host-recipes.md](host-recipes.md) §2.
- Driver: xdma module version **2025.2.0** (upstream dma_ip_drivers plus the poll-cpus patch), loaded with
  `poll_mode=1 poll_cpus=17,18,19`, `interrupt_mode=0`; udev rule gives `/dev/xdma0_*` group `fpga`, mode 0660
  [measured: `modinfo xdma.ko`, `/sys/module/xdma/parameters/*`, `/etc/udev/rules.d/60-xdma.rules`, 2026-12-30].

## Other board facts from the listing and the gist

- The seller's listing: 10-layer PCB; 12 V/2 A by PCIe edge, FMC or barrel jack; two 100 MHz
  oscillators (one GT, one system); 1 power LED plus 6 user LEDs; 1 reset button plus 1 user button; 10/100/1000
  Ethernet (PHY part not named); 14-pin 2.0 mm JTAG; no UART. Pin numbers for LEDs, buttons and PHY are only in the
  seller's schematic, which the gist author received as `XCKU5P-FFVB676.rar` on request [datasheet: LISTING; GIST].
- Speed grade: the listing says `XCKU5P-1FFVB676`, which is the schematic's title, not a reading. AMD's Device Lookup
  form decodes a device DNA into package, revision and speed grade; the gist author's identical board came back 2I.
  Ours is unverified; we build for -2 and DDR4-2666 calibrates and passes a 2 GiB random write/read, which a -1
  (capped at 2400 by DS922 Table 27 p.21: DDR4 single-rank component, 0.85 V, -1 = 2400, -2 = 2666) should not
  [assumption until the DNA lookup is done; datasheet: DS922 v1.18 Table 27 p.21 for the caps].
- DDR4 marking LY-062E-IT-E (FBGA code D9WFM) was read by the gist author on their board; ours has not been read.
  LY-062E and the MIG's TB-062E are both DDR4-3200 bins [datasheet: GIST, which cites Micron's part catalogue;
  pending check against the Micron sheet, see references.md].
- Flash JEDEC id `20 BB 18` = MT25QU128, 1.8 V [datasheet: GIST; not verified on our unit: the flash script names
  the part, Vivado never printed the id in any log we have].
- "The factory design ran DDR4-2400" (fpga_sio `readme.txt`) [assumption: upstream statement about the fpga_sio demo,
  not verified on our unit; the factory image in flash was never run with a MIG status readout].

## Host-side facts after the slot move (2026-12-25 onward)

- Topology [measured: `lspci -tv`, `lspci -vv`, 2026-12-30]: FPGA 01:00.0 under CPU root port **00:01.0**
  ("PCI Express x16 Controller #1", LnkCap Port #2, 32 GT/s x16 capable, trained 8 GT/s x8); the Samsung NVMe under
  CPU root port **00:06.0**; the SK hynix NVMe under PCH port 00:1a.0; the old FPGA slot's bus 05 behind 00:1c.0 is
  empty. Firmware still reports the FPGA slot as not hot-plug capable; the reload below works anyway [measured:
  `lspci`, 2026-12-27].
- Hot reload: write `on` to the root port's `power/control` **before** removing the device, or runtime PM drops the
  port to D3cold, cuts PERST# and the card reboots from flash. Then program, `echo 1 > /sys/bus/pci/rescan`, insmod
  xdma. After a cold boot from a 1-BAR image the root port's prefetchable window is sized 1 MiB; widen its window
  registers 0x24/0x28/0x2C before a design with a BAR4 (256 MiB or 2 MiB) can be assigned without a reboot
  [measured: 2026-12-27].
- Bridge window values [measured: `setpci` lines in the flash and restore scripts on the box; `lspci -vv -s 00:01.0`,
  2026-12-30]: the scripts set `0x24.L=1ff10001`, `0x28.L=00000041`, `0x2c.L=00000041` on 00:01.0, which is a
  **512 MiB prefetchable window at bus address 0x41_0000_0000** (enough for the M5 256 MiB BAR4). Today, after the
  2026-12-30 boot of the M6 image, firmware had sized the window itself: `Prefetchable memory behind bridge:
  6000000000-60002fffff [size=3M]` (BAR4 2 MiB + BAR0 32 KiB rounded), `Memory behind bridge: 81300000-813fffff
  [size=1M]` for BAR2. The scripts only rewrite the window when `0x24.L` does not already read `1ff10001`.
- BIOS: P2P support on and ACS off on both CPU root ports (2026-12-27). Peer **writes** pass in both directions
  (NVMe to FPGA BAR, FPGA to NVMe BAR); peer **reads** by the FPGA return Unsupported Request. Design rule for any
  P2P scheme: writes only (queues and PRP lists in host RAM, completion queue and data in the FPGA). The platform
  data sheets agree: chipset ports carry no peer traffic; CPU ports forward writes, not reads [measured: three
  hardware tests with zero AER errors, 2026-12-27, agent-reported, not re-run 2026-12-30; datasheet: INTEL-PCH600;
  INTEL-CORE12-VOL2].
- XDMA at Gen3 x8: H2C alone 5.10 GB/s at 128 KiB and 5.77 GB/s at 2 MiB transfers (M5 image, 2026-12-27). C2H and
  the per-call fixed cost have not been re-measured since the move [measured: P2P bench table, 2026-12-27,
  agent-reported; the bench log `m5-ddr4-bar-bench.log` sits in the m5 archive directory on the box, not re-read].
- BAR0 shell map: QSPI 0x0000, SYSMON 0x1000, GPIO0 (USR_ACCESS) 0x2000, DNA 0x3000, GPIO1 (DDR4 reset and status;
  tri 0x1E, data bit 0 = reset, never write it from the host) 0x4000 (4 KiB), 0x5000 free (the branch P2P probe CSR
  uses it), engine 0x6000 to 0x7FFF [measured: `BUILDNOTE MAP` lines, identical in the M1 and m4-fix build logs,
  2026-12-30]. Full detail: [register-map.md](register-map.md) §2 and §6.
- MIG health check from the host: `MIG_STATUS` (BAR0 + 0x60BC) `& 0xFF01 == 0xA501` means the diagnostic tap is live
  and the controller is up; the JTAG program step prints `MIG No errors detected during calibration. gate=RUNNING
  bit_time=375` [measured: journal of `fwe-fpga-up`, 2026-12-30; flash script assertions].
