# The KU5P board (fpga_sio "XCKU5P_SINGLE_QSFP") in seattle-4

Source tags as in [README.md](README.md). Pin facts come from the
[Chester-Gillon/fpga_sio](https://github.com/Chester-Gillon/fpga_sio) constraints, which we build on.

## Summary

| Item | Value | Source |
|---|---|---|
| FPGA | xcku5p-ffvb676-2-i | [measured: part string in `~/fpga-build/fwe/build.log`, 2026-12-10] |
| DDR4 | 2 × Micron MT40A512M16TB-062E (8 Gb x16), 32-bit bus, 2 GiB, DDR4-2666 | [measured: MIG `.xci` in the `fwe` build, 2026-12-10] |
| PCIe (edge) | Gen3 x8 wired: GTY quads 225 (lanes 4–7) and 226 (lanes 0–3), refclk on P7, PERST# on K9 | [measured: fpga_sio `XCKU5P_SINGLE_QSFP/constraints/pcie.xdc`] |
| PCIe as trained in seattle-4 | **Gen3 x8** (`8 GT/s x8`, `0000:01:00.0` under CPU PEG root port `0000:00:01.0` since 2026-12-25; trained **Gen3 x4** when earlier fitted in PCH slot `0000:00:1c.0`) | [measured: `lspci -vv -s 01:00.0`, 2026-12-25; earlier PCH x4 kernel log, 2026-12-10] |
| PCIe hard block | PCIE40E4_X0Y0, clock region X3Y0 | [measured: Vivado site query `~/lab/sitequery/q.log`, 2026-12-10] |
| QSFP28 cage | 1; **GTY Quad 227** (`GTYE4_CHANNEL_X0Y12..X0Y15` in clock region `X3Y3`), **`156.250000 MHz` refclk on `MGTREFCLK0_227` (`K7`/`K6`, measured `156.249712 MHz`)**; 3.3V management pins on HD Banks 86/87: `SCL=A9`, `SDA=H9`, `MOD_SEL_L=J9`, `RESET_L=A10`, `LP_MODE=E11`, `INTERRUPT_L=C9`, `MOD_PRSN_L=C14` (`hw/shell/xcku5p_single_qsfp.xdc`) | [measured: volatile-JTAG refclk counter + open-drain SFF-8636 I2C/GPIO probes, 2026-12-30] |
| JTAG | Digilent FT232H cable to `hw_server` (`localhost:3121`) | [measured: hardware manager session] |
| Configuration | `MT25QU128` 1.8V QSPI x4 boot flash (`51 MHz SPIx4`, programmable via `BAR0 + 0x0000` `host/qspi/fwe_qspi_flash.c`), zero-reboot `ICAPE3` `IPROG` hot-reload (`BAR0 + 0x5040..0x5050`, `host/scripts/qsfp/fwe-hot-reload`), plus volatile JTAG override | [measured: `XCKU5P_SINGLE_QSFP/constraints/qaudspi.xdc`, `fwe_qspi_flash`, `fwe_icap_reload`] |
| FMC 12 V warning | Board schematic connects `VDD12` (12 V) to FMC pin `C39` (which VITA 57.1 defines as `3P3V`); plugging an FMC mezzanine that ties `C39` to its 3.3 V rail shorts 12 V to 3.3 V | [source: Chester Gillon `Notes_about_XCKU5P_Board.md` section 3] |

## GTY quads and clock regions

[measured: Vivado 2026.1 device query + GTY refclk frequency counter probe, 2026-12-30]

| Quad | Site | Clock region | Channels | Used by |
|---|---|---|---|---|
| 224 | GTYE4_COMMON_X0Y0 | X3Y0 | X0Y0–X0Y3 | FMC HPC |
| 225 | GTYE4_COMMON_X0Y1 | X3Y1 | X0Y4–X0Y7 | PCIe lanes 7..4 |
| 226 | GTYE4_COMMON_X0Y2 | X3Y2 | X0Y8–X0Y11 | PCIe lanes 3..0 (100 MHz refclk on `P7`/`P6`) |
| 227 | GTYE4_COMMON_X0Y3 | X3Y3 | X0Y12–X0Y15 | **QSFP28** (156.25 MHz refclk on `K7`/`K6`) |
| CMAC | CMACE4_X0Y0 | **X3Y3** | | 100G Ethernet + RS-FEC (co-located with Quad 227) |

PCIe pins and channels agree: `pcie.xdc` puts RX lanes 0–3 on F2, H2, K2, M2 (channels X0Y11..X0Y8) and lanes 4–7
on P2, T2, V2, Y2 (X0Y7..X0Y4).

**100G link placement verified on Quad 227.** Quad 227 (`X0Y12..X0Y15` in clock region `X3Y3`) has a live `156.25 MHz`
differential oscillator on `MGTREFCLK0_227` (`K7`/`K6`, measured `156,249,712 Hz` against the `100.000 MHz` `H23`/`H24`
system clock). The M7 unified shell (`hw/shell/m7_qsfp_100g_build.tcl`, `hw/rtl/fwe_qsfp_100g.sv`) drives all 4 lanes at
exact `25.78125 Gbps/lane` (`103.125 Gbps` aggregate) using Vivado BASIC-licensed `gtwizard_ultrascale:1.7` fractional-N
`QPLL0` (`N = 82.5`) + GTYE4's hard Asynchronous 64B/66B Gearbox (`390.625 MHz` `tx_usrclk2`/`rx_usrclk2`) mapped at
`BAR0 + 0x5000`.

## QSFP28 3.3V management pin map (`XCKU5P_SINGLE_QSFP`)

Unlike `XCKU5P_DUAL_QSFP` (which places Port A control pins in Bank 84), `XCKU5P_SINGLE_QSFP` routes Bank 84 to FMC
(all 24 Bank 84 pins float when no FMC card is fitted) and places all slow-speed QSFP28 signals in 3.3V HD Banks 86 & 87:

| Signal | Pin | Bank | I/O standard | Board pull | Verified behavior |
|---|---|---|---|---|---|
| `QSFP_I2C_SCL` | `A9` | 86 | `LVCMOS33` (open-drain) | External pull-up to 3.3V | SFF-8636 `0x50` I2C clock |
| `QSFP_I2C_SDA` | `H9` | 86 | `LVCMOS33` (open-drain) | External pull-up to 3.3V | SFF-8636 `0x50` I2C data |
| `QSFP_MOD_SEL_L` | `J9` | 86 | `LVCMOS33` (open-drain) | External pull-up to 3.3V | `1` = `0x50` NACKs; `0` = `0x50` ACKs |
| `QSFP_RESET_L` | `A10` | 86 | `LVCMOS33` (open-drain) | External pull-up to 3.3V | `0` = module hardware reset (`0x50` NACKs); `1` = normal |
| `QSFP_LP_MODE` | `E11` | 86 | `LVCMOS33` (open-drain) | External pull-up to 3.3V | `1` = Low-Power (lasers off); `0` = High-Power (lasers enabled) |
| `QSFP_INTERRUPT_L` | `C9` | 86 | `LVCMOS33` (input) | External pull-up to 3.3V | Driven `0` on unmasked SFF-8636 alarm; rises to `1` when masked/cleared |
| `QSFP_MOD_PRSN_L` | `C14` | 87 | `LVCMOS33` (input) | Module ties to `GND` | Reads `0` under internal `PULLUP` when module is inserted |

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
- PCIe hot plug works on the FPGA slot. Two zero-reboot reload paths exist:
  1. **QSPI flash + `ICAPE3` `IPROG` hot-reload (~1.3 s reload / ~2.0 s end-to-end, no JTAG cable required on the PCIe card):**
     program and 100% SHA-256 readback-verify `MT25QU128` via `host/qspi/fwe_qspi_flash.c` (`BAR0 + 0x0000`), then run
     `host/scripts/qsfp/fwe-hot-reload` (`host/qspi/fwe_icap_reload.c`). `fwe_icap_reload` verifies the Xilinx sync
     word (`AA 99 55 66`) in flash at `WBSTAR` and soft-resets `axi_quad_spi_0` (`SRR = 0x0A`) so `STARTUPE3` releases
     the SPI pins cleanly, pins the parent PCIe root port's runtime PM (`power/control = "on"`) so Linux `pcieport`
     does not autosuspend the empty root port (~100 ms `D3hot`/`D3cold`) while the endpoint is detached, masks transient
     `DLP`/`SDES`/`RxErr`/`ReplayTimeout` AER bits on the parent root port, arms the `78.125 MHz` `freerun_clk`
     countdown (`BAR0 + 0x5040..0x5048`, magic `"IPRG"` + `"GO"`), unmaps `BAR0` and removes the PCIe device via sysfs
     in `< 1 ms`, rescans PCIe after `51 MHz SPIx4` reload + MIG calibration, restores root-port AER masks and
     `power/control`, reloads `xdma`, and verifies `Gen3 x8` + `MIG_STATUS = 0xA501` + `BOOTSTS.INTERNAL_PROG_0 = 1`
     (`BAR0 + 0x5050`). Full register map, `STARTUPE3`/`ICAPE3` rules, Linux `pcieport` runtime-PM details, and
     Vivado 2026.1 synthesis/`xsim` notes: [qspi-icap-hotreload.md](qspi-icap-hotreload.md).
  2. **Volatile JTAG reload:** when JTAG is attached directly to the card, `rmmod xdma`, batch `program_hw_devices`,
     `echo 1 > /sys/bus/pci/rescan`, and `load-xdma.sh` reloads volatile SRAM without touching QSPI flash.
