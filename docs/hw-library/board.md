# The KU5P board (fpga_sio "XCKU5P_SINGLE_QSFP") in seattle-4

Source tags as in [README.md](README.md). Pin facts come from the
[Chester-Gillon/fpga_sio](https://github.com/Chester-Gillon/fpga_sio) constraints, which we build on.

## Summary

| Item | Value | Source |
|---|---|---|
| FPGA | xcku5p-ffvb676-2-i | [measured: part string in `~/fpga-build/fwe/build.log`, 2026-12-10] |
| DDR4 | 2 × Micron MT40A512M16TB-062E (8 Gb x16), 32-bit bus, 2 GiB, DDR4-2666 | [measured: MIG `.xci` in the `fwe` build, 2026-12-10] |
| PCIe (edge) | Gen3 x8 wired: GTY quads 225 (lanes 4–7) and 226 (lanes 0–3), refclk on P7, PERST# on K9 | [measured: fpga_sio `XCKU5P_SINGLE_QSFP/constraints/pcie.xdc`] |
| PCIe as trained in seattle-4 | **Gen3 x4** (8 GT/s): "31.504 Gb/s available PCIe bandwidth, limited by 8.0 GT/s PCIe x4 link at 0000:00:1c.0 (capable of 63.008 Gb/s with 8.0 GT/s PCIe x8 link)" | [measured: seattle-4 kernel log, 2026-12-10 00:58] |
| PCIe hard block | PCIE40E4_X0Y0, clock region X3Y0 | [measured: Vivado site query `~/lab/sitequery/q.log`, 2026-12-10] |
| QSFP28 cage | 1; **GTY quad not documented in fpga_sio** (the single-QSFP constraints cover PCIe, QSPI and DDR4 only). It must be quad 224 or 227, the two not used by PCIe | [measured: fpga_sio constraint list]; quad unknown |
| JTAG | Digilent FT232H cable to hw_server on seattle-4 (localhost:3121) | [measured: `/tmp/prog4.tcl` and HANDOFF-2026-12-09] |
| Configuration | volatile JTAG load; **power cycle or host reset reloads the factory flash design**, which enumerates as "Serial controller" instead of the engine's "Memory controller" | [measured: lspci after the 2026-12-10 resets] |
| FMC 12 V warning | **Owner to fill in.** Mentioned in the owner's library brief (2026-12-10), but no repo, handoff or STATUS note I can see records the details | — |

## GTY quads and clock regions

[measured: Vivado 2026.1 device query, `~/lab/sitequery/q.log`, 2026-12-10]

| Quad | Site | Clock region | Channels | Used by |
|---|---|---|---|---|
| 224 | GTYE4_COMMON_X0Y0 | X3Y0 | X0Y0–X0Y3 | QSFP? |
| 225 | GTYE4_COMMON_X0Y1 | X3Y1 | X0Y4–X0Y7 | PCIe lanes 7..4 |
| 226 | GTYE4_COMMON_X0Y2 | X3Y2 | X0Y8–X0Y11 | PCIe lanes 3..0 |
| 227 | GTYE4_COMMON_X0Y3 | X3Y3 | X0Y12–X0Y15 | QSFP? |
| CMAC | CMACE4_X0Y0 | **X3Y3** | | unused |

PCIe pins and channels agree: `pcie.xdc` puts RX lanes 0–3 on F2, H2, K2, M2 (channels X0Y11..X0Y8) and lanes 4–7
on P2, T2, V2, Y2 (X0Y7..X0Y4).

**A 100G link needs the QSFP on quad 227.** PG203 requires the CAUI-4 lanes to come from one quad in the CMAC's
clock region or up to two regions above or below [datasheet: PG203, CMAC/GT selection rules]. Quad 227 shares X3Y3
with the CMAC; quad 224 (X3Y0) is three regions away.
[assumption: the single-QSFP board wires the QSFP to quad 227, by analogy with the dual-QSFP board, whose IBERT
example uses channels X0Y8–X0Y15 (quads 226 and 227). Not verified: needs the board schematic or vendor XDC, or an
IBERT run on quads 224 and 227 with a loopback module.]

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
    the box reboots 10 s later, and the FPGA comes back with the factory design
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
