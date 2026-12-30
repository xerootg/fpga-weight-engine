# The KU5P board (fpga_sio "XCKU5P_SINGLE_QSFP") in seattle-4

Source tags as in [README.md](README.md). Pin facts come from the
[Chester-Gillon/fpga_sio](https://github.com/Chester-Gillon/fpga_sio) constraints, which we build on.

## Summary

| Item | Value | Source |
|---|---|---|
| FPGA | xcku5p-ffvb676-2-i | [measured: part string in `~/fpga-build/fwe/build.log`, 2026-12-10] |
| DDR4 | 2 × Micron MT40A512M16TB-062E (8 Gb x16), 32-bit bus, 2 GiB, DDR4-2666 | [measured: MIG `.xci` in the `fwe` build, 2026-12-10] |
| PCIe (edge) | Gen3 x8 wired: GTY quads 225 (lanes 4–7) and 226 (lanes 0–3), refclk on P7, PERST# on K9 | [measured: fpga_sio `XCKU5P_SINGLE_QSFP/constraints/pcie.xdc`] |
| PCIe as trained | **Gen3 x8** (8 GT/s) since 2026-12-25, when the GPU left and the card moved to the CPU root port. Before that: Gen3 x4 behind the chipset ("31.504 Gb/s available PCIe bandwidth, limited by 8.0 GT/s PCIe x4 link") | [measured: `lspci` `LnkSta: Speed 8GT/s, Width x8`, 2026-12-27; kernel log 2026-12-10 for the old slot] |
| PCIe hard block | PCIE40E4_X0Y0, clock region X3Y0 | [measured: Vivado site query `~/lab/sitequery/q.log`, 2026-12-10] |
| QSFP28 cage | 1, on **GTY quad 227**, with a dedicated 100 MHz LVDS oscillator on that quad's refclk0 | [datasheet: GIST, from the seller's schematic]; [assumption: same on our unit; an IBERT loopback on quad 227 would verify] |
| JTAG | Digilent FT232H cable to hw_server on seattle-4 (localhost:3121) | [measured: `/tmp/prog4.tcl` and HANDOFF-2026-12-09] |
| Configuration | QSPI flash (MT25QU128, SPIx4, CONFIGRATE 51, compressed). **Since 2026-12-28 the flash holds the M6 URAM-BAR engine design**; a power cycle or host reset loads it, not the factory demo. The factory image (16 MiB) was read back first and is archived on the box next to the bitstreams, sha256 `57294ea52ce1911c3e32a3bdc47ba84781bd7e8aba017db2d82df28c9b363f01`. JTAG loads stay volatile. The factory design enumerates as "Serial controller" with one 64 KiB BAR and fails the xdma probe with -22 | [measured: flash write and cold boot 2026-12-28; lspci after the 2026-12-10 resets] |
| FMC hazard | The schematic nets VDD12 to FMC pin C39, which VITA 57 defines as 3P3V. **Never plug an FMC module in unmodified.** Population: 4 GT lanes, 27 LVDS pairs, 24 HD-bank IO, 30 HP-bank IO at 1.8 V | [datasheet: GIST §3, from the seller's schematic; LISTING] |

## GTY quads and clock regions

[measured: Vivado 2026.1 device query, `~/lab/sitequery/q.log`, 2026-12-10]

| Quad | Site | Clock region | Channels | Used by |
|---|---|---|---|---|
| 224 | GTYE4_COMMON_X0Y0 | X3Y0 | X0Y0–X0Y3 | none known [assumption: not in the schematic notes we have] |
| 225 | GTYE4_COMMON_X0Y1 | X3Y1 | X0Y4–X0Y7 | PCIe lanes 7..4 |
| 226 | GTYE4_COMMON_X0Y2 | X3Y2 | X0Y8–X0Y11 | PCIe lanes 3..0 |
| 227 | GTYE4_COMMON_X0Y3 | X3Y3 | X0Y12–X0Y15 | QSFP28 (schematic) |
| CMAC | CMACE4_X0Y0 | **X3Y3** | | unused |

PCIe pins and channels agree: `pcie.xdc` puts RX lanes 0–3 on F2, H2, K2, M2 (channels X0Y11..X0Y8) and lanes 4–7
on P2, T2, V2, Y2 (X0Y7..X0Y4).

**A 100G link needs the QSFP on quad 227.** PG203 requires the CAUI-4 lanes to come from one quad in the CMAC's
clock region or up to two regions above or below [datasheet: PG203, CMAC/GT selection rules]. Quad 227 shares X3Y3
with the CMAC; quad 224 (X3Y0) is three regions away.
The seller's schematic, as read in the Chester-Gillon gist, puts the QSFP on quad 227 [datasheet: GIST]. Still to
verify on our unit with an IBERT run and a loopback module.

## Host-side facts and incidents

- XDMA BARs: BAR0 32 KiB (user, AXI-Lite; engine at offset 0x6000), BAR2 64 KiB (XDMA config)
  [measured: xdma probe in the kernel log, 2026-12-10].
- DDR4 is at AXI 0..2 GiB behind `/xdma_0/M_AXI` [measured: `BUILDNOTE` address map].
- **Never call `readv`, `preadv` or `preadv2` (including Python's `os.preadv`) on the xdma character devices: it
  panics the kernel.** Use `read()`/`pread()` (as `dd` and `fwe_test` do), which take the driver's ordinary path.
  - Mechanism: the vectored calls go through the driver's `read_iter` (aio) path, which returns `-EIOCBQUEUED` even
    for a synchronous request. The kernel hits `BUG at fs/read_write.c:742` in `do_iter_readv_writev`. Then the
    driver's completion worker (`engine_service_work` → `async_io_handler`) calls the request's `ki_complete`, which
    is NULL for a synchronous request: a NULL-pointer oops at RIP 0x0. With `panic_on_oops=1` and `kernel.panic=10`
    the box reboots 10 s later, and the FPGA comes back with whatever is in flash (the factory design then; M6 since 2026-12-28)
    [measured: EFI pstore records in `/var/lib/systemd/pstore/179689320x` and `179689345x` on seattle-4,
    2026-12-10; `~/dma_ip_drivers/XDMA/linux-kernel/xdma/cdev_sgdma.c` returns `-EIOCBQUEUED` at lines 509 and 583].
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
  [measured: `~/fwe-run/reload_and_test.sh` runs, 2026-12-10].

## Other board facts from the listing and the gist

- The seller's listing: 10-layer PCB; 12 V/2 A by PCIe edge, FMC or barrel jack; two 100 MHz
  oscillators (one GT, one system); 1 power LED plus 6 user LEDs; 1 reset button plus 1 user button; 10/100/1000
  Ethernet (PHY part not named); 14-pin 2.0 mm JTAG; no UART. Pin numbers for LEDs, buttons and PHY are only in the
  seller's schematic, which the gist author received as `XCKU5P-FFVB676.rar` on request [datasheet: LISTING; GIST].
- Speed grade: the listing says `XCKU5P-1FFVB676`, which is the schematic's title, not a reading. AMD's Device Lookup
  form decodes a device DNA into package, revision and speed grade; the gist author's identical board came back 2I.
  Ours is unverified; we build for -2 and DDR4-2666 calibrates and passes a 2 GiB random write/read, which a -1
  (capped at 2400 by DS922) should not [assumption until the DNA lookup is done].
- DDR4 marking LY-062E-IT-E (FBGA code D9WFM) was read by the gist author on their board; ours has not been read.
  LY-062E and the MIG's TB-062E are both DDR4-3200 bins [datasheet: GIST, which cites Micron's part catalogue; our MT40A512M16 row says the sheet itself is unread].
- Flash JEDEC id `20 BB 18` = MT25QU128 [datasheet: GIST].

## Host-side facts after the slot move (2026-12-25 onward)

- Topology: FPGA under CPU root port 2 (PEG10); the NVMe under CPU root port 1. Firmware still reports the FPGA
  slot as not hot-plug capable; the reload below works anyway [measured: `lspci`, 2026-12-27].
- Hot reload: write `on` to the root port's `power/control` **before** removing the device, or runtime PM drops the
  port to D3cold, cuts PERST# and the card reboots from flash. Then program, `echo 1 > /sys/bus/pci/rescan`, insmod
  xdma. After a cold boot from a 1-BAR image the root port's prefetchable window is sized 1 MiB; widen its window
  registers 0x24/0x28/0x2C before a design with a BAR4 (256 MiB or 2 MiB) can be assigned without a reboot
  [measured: 2026-12-27].
- BIOS: P2P support on and ACS off on both CPU root ports (2026-12-27). Peer **writes** pass in both directions
  (NVMe to FPGA BAR, FPGA to NVMe BAR); peer **reads** by the FPGA return Unsupported Request. Design rule for any
  P2P scheme: writes only (queues and PRP lists in host RAM, completion queue and data in the FPGA). The platform
  data sheets agree: chipset ports carry no peer traffic; CPU ports forward writes, not reads [measured: three
  hardware tests with zero AER errors, 2026-12-27; datasheet: INTEL-PCH600; INTEL-CORE12-VOL2].
- XDMA at Gen3 x8: H2C alone 5.10 GB/s at 128 KiB and 5.77 GB/s at 2 MiB transfers (M5 image, 2026-12-27). C2H and the per-call fixed cost have not been
  re-measured since the move [measured: P2P bench table, 2026-12-27].
- BAR0 shell map: QSPI 0x0000, SYSMON 0x1000, GPIO0 (USR_ACCESS) 0x2000, DNA 0x3000, GPIO1 (DDR4 reset and status;
  tri 0x1E, data bit 0 = reset, never write it from the host) 0x4000 (4 KiB), 0x5000 free (the branch P2P probe CSR
  uses it), engine 0x6000 to 0x7FFF [measured: `build_fwe.tcl` validate output, 2026-12-09].
