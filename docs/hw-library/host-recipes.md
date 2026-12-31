# Host recipes: driver, JTAG reload, QSPI flash, locks, Vivado wrapper

Step-by-step procedures for the KU5P card in seattle-4, written 2026-12-30 from the scripts on the box and in this
repository. Source tags as in [README.md](README.md). Placeholders: `<bit>` the `.bit` file, `<mcs>` and `<prm>` the
flash image and its map, `<backup.bin>` the factory flash readback. No paths below contain a user's home; the box
keeps bitstreams under `fpga-build/archive/<tag>/` in the build user's home and run scripts under a `fwe-run/`
directory there.

Rules that every recipe below obeys (from [board.md](board.md) and `host/scripts/box/README.md`):

- Only one process may have `/dev/xdma0_*` open; two openers hard-reset the host. Use `fwe-box --card`.
- Never `readv`/`preadv`/`preadv2` on an xdma node (kernel panic). `read()`/`pread()` only.
- Never write GPIO1 (BAR0 + 0x4000) from the host: bit 0 is the DDR4 reset.
- Anything that stops `fwe-serve`, programs the card or runs Vivado goes through `fwe-box run`.

## 1. Driver build and load (`host/scripts/xdma/load-xdma.sh`)

[code: `host/scripts/xdma/load-xdma.sh`; measured: journal of `fwe-fpga-up`, 2026-12-30]

1. Needs a checkout of `github.com/Xilinx/dma_ip_drivers` (`DMA_IP_DRIVERS`, default `$HOME/dma_ip_drivers`); the script
   copies `XDMA/` into a build directory it owns (`BUILD_DIR`, default `$HOME/.cache/fwe-xdma`, marker file
   `.fwe-xdma-build`), applies `host/scripts/xdma/xdma-poll-cpus.patch` with `patch -p1 --forward`, and runs
   `make -j` there. It rebuilds when the source hash, the patch hash or the kernel changes (`.stamp`).
2. Picks the completion-thread CPUs: `POLL_CPUS` if set, else the hybrid E-core list from
   `/sys/devices/cpu_atom/cpus` minus `FPGA_CPU` (default 16, the fwe FPGA worker's CPU). On this box that is
   `17,18,19`.
3. Creates group `fpga` if missing, adds the invoking user and the `fwe-serve` service user, installs
   `/etc/udev/rules.d/60-xdma.rules` = `SUBSYSTEM=="xdma", KERNEL=="xdma[0-9]*", GROUP="fpga", MODE="0660"` and reloads
   udev. The nodes are never world-accessible (BAR access plus DMA reaches host memory).
4. `rmmod xdma` if loaded (fails if something holds the nodes: stop `fwe-serve` first), then
   `insmod xdma.ko poll_mode=1 poll_cpus=17,18,19`, `udevadm settle`, and checks `poll_mode`, the three nodes
   `/dev/xdma0_user`, `/dev/xdma0_h2c_0`, `/dev/xdma0_c2h_0`, and prints each `cmpl_status_thN` with its CPU.
5. `load-xdma.sh --build-only` builds without loading. The script never programs the FPGA or rescans PCIe.

Why poll mode and these CPUs: with `poll_mode=1` each DMA engine is completed by a kthread that busy-polls the
descriptor writeback; stock xdma binds them to CPUs 0–7, where the CPU workers spin, so every transfer that overlapped
waited about 650–770 µs; interrupt mode (shared legacy INTx here) cost 57–75 µs per transfer and was rejected
[measured: docs/xdma-poll-cpus.md]. Loaded module today: version 2025.2.0, `interrupt_mode=0`, `h2c_timeout=10`,
`c2h_timeout=10`, `desc_blen_max=268435455` [measured: `/sys/module/xdma/parameters`, 2026-12-30].

## 2. JTAG program and hot reload

Two "slots" matter: the **root port** 00:01.0 (bridge) and the **device** 01:00.0 (the card). Both root ports
00:01.0 (FPGA) and 00:06.0 (Samsung NVMe) are CPU ports with P2P on and ACS off [measured: BIOS 2026-12-27; `lspci`
2026-12-30].

### 2.1 The power/control rule (since the slot move, 2026-12-25)

Before removing the device, write `on` to the **root port's** `power/control`; otherwise runtime PM drops the port to
D3cold when its only child disappears, PERST# is pulled, and the card reboots from flash while you are programming it
[measured: 2026-12-27; code: `verify_and_flash_m6.sh` and `restore-m4-engine.sh` on the box both start with it].

```
echo on | sudo tee /sys/bus/pci/devices/0000:00:01.0/power/control
```

### 2.2 Reload steps (hand recipe)

1. `fwe-box run --card -l "<label>" -- <script>` so the service is down and nobody else has the card.
2. `sudo rmmod xdma` (fails if a process still holds `/dev/xdma0_*`).
3. `echo 1 | sudo tee /sys/bus/pci/devices/0000:01:00.0/remove` (after the `power/control` write above). The older
   recipe skipped the remove and only rescanned; both have worked.
4. Program over JTAG with Vivado in batch mode (`vivado -mode batch -nojournal -nolog -source <tcl>`), the Tcl being
   [code: box `prog_engine.tcl`, 2026-12-30]:

   ```tcl
   open_hw_manager
   connect_hw_server -url localhost:3121
   open_hw_target
   set d [lindex [get_hw_devices xcku5p*] 0]
   set_property PROGRAM.FILE <bit> $d
   set_property PROBES.FILE {} $d
   program_hw_devices $d
   refresh_hw_device $d
   foreach m [get_hw_migs] { refresh_hw_mig $m; puts "MIG [get_property CAL_ERROR_MSG $m] gate=[get_property DQS_GATE_TRACKING $m] bit_time=[get_property BIT_TIME $m]" }
   ```

   Expect `End of startup status: HIGH` and `MIG No errors detected during calibration. gate=RUNNING bit_time=375`
   [measured: journal 2026-12-30].
5. **Bridge window step** (only for a design with BAR4, i.e. M5 or M6): read `sudo setpci -s 00:01.0 0x24.L`; if it
   is not `1ff10001`, run `sudo setpci -s 00:01.0 0x28.L=00000041 0x2c.L=00000041 0x24.L=1ff10001` (512 MiB
   prefetchable window at 0x41_0000_0000). After a cold boot from a 1-BAR image the firmware sizes the window at
   1 MiB and the BAR4 cannot be assigned without this; after today's boot from the M6 flash image firmware had
   already sized a 3 MiB window, so the step was a no-op [measured: `lspci -vv -s 00:01.0`, 2026-12-30; code:
   `verify_and_flash_m6.sh` `bringup_pcie_and_xdma`].
6. `echo 1 | sudo tee /sys/bus/pci/rescan`; wait for `/sys/bus/pci/devices/0000:01:00.0` (the scripts poll up to
   10 s). Check `sudo lspci -vv -s 01:00.0 | grep -E "Xilinx|Region|LnkSta:"`: want `Speed 8GT/s, Width x8` and, for
   M6, `Region 4: ... size=2M`.
7. `host/scripts/xdma/load-xdma.sh` (section 1) or, the old way, `sudo insmod .../xdma.ko poll_mode=1 poll_cpus=17,18,19`.
8. Verify: `fwe_test id` (H0: ID, PARAMS, MIG_STATUS) and `fwe verify-fpga --dev /dev/xdma0`; or read BAR0 directly:
   ID at 0x6000 = `0x46574531`, `PARAMS2 & 0xFF` = 4 (K_MAX), `MIG_STATUS` at 0x60BC `& 0xFF01` = `0xA501`.
9. `fwe-box` restarts `fwe-serve` and waits for the 401 when the command returns.

`fwe-box reprogram` does steps 1, 2, 4, 6, 7 and the ID check by restarting the `fwe-fpga-up` unit under the lock.
`fwe-fpga-up` does **not** do steps 2.1 or 5 [code: `host/scripts/systemd/fwe-fpga-up`; box copy, 2026-12-30].

### 2.3 Boot-time programming and the diverged script

`fwe-fpga-up.service` runs `/usr/local/bin/fwe-fpga-up` at boot, `Before=fwe-serve.service` (`TimeoutStartSec=600`:
a hung Vivado delays the server by up to ten minutes, then it starts GPU-only, which today means CPU-only)
[code: `host/scripts/systemd/README.md`].

- The **repo copy** (`host/scripts/systemd/fwe-fpga-up`) always unloads xdma, programs over JTAG, rescans and loads.
- The **box copy** has flash-aware skip logic the repo copy lacks: if `lspci -d 10ee:` finds the card (after one
  rescan and up to four 0.5 s retries) and `FWE_FORCE_JTAG` is not 1, it skips JTAG, loads xdma if needed and
  exits [measured: `/usr/local/bin/fwe-fpga-up` read on the box, 2026-12-30]. The two should be reconciled in git.
- **Open question:** the 2026-12-30 15:18 boot still took the JTAG path (journal: "programming FPGA
  (prog_engine.tcl)", then rescan, then "01:00.0 Memory controller: Xilinx Corporation Device 9038"). Either the card
  was not yet enumerated when the service ran (the M6 image boots from flash but may enumerate after the PCI bus
  scan the kernel did) or `FWE_FORCE_JTAG=1` is set in the unit's environment. Not investigated; check the unit file
  and `dmesg` timestamps for 01:00.0 before the service start.
- `prog_engine.tcl` on the box points at the **m6-uram-bar** bitstream since 2026-12-28 (the flash script rewrote it
  and kept a `.bak-2026-12-28`); before that it pointed at m4-fix [measured: file on the box, 2026-12-30].

## 3. QSPI flash: backup, program, boot, restore

From `verify_and_flash_m6.sh` as run on 2026-12-28 [code: box copy, 2026-12-30]. Vivado flash part name:
`mt25qu128-spi-x1_x2_x4` (UG908 lists mt25qu128, JEDEC `20 bb 18`, 128 Mb, x1/x2/x4/x8 for Kintex UltraScale+ SPI
configuration [datasheet: UG908 v2026.1 Table 61 p.460]; the `-spi-x1_x2_x4` string follows the naming convention of
the `create_hw_cfgmem` example [datasheet: UG908 p.150]). The board boots in Master SPI x4 mode (bus width from
`BITSTREAM.CONFIG.SPI_BUSWIDTH`) [datasheet: UG570 v1.20.1 ch.2 "Master SPI Configuration Mode" p.43]; CCLK comes from the
internal oscillator at the `CONFIGRATE` setting [datasheet: UG570 p.46 note 8, p.50], and 51.0 MHz is one of the valid
UltraScale+ values (10.6 to 170.0) [datasheet: UG908 Table 43 p.371]. Tcl command references: `create_hw_cfgmem` and
`get_cfgmem_parts` p.150; `program_hw_cfgmem` p.99-100; `readback_hw_cfgmem` p.100 (Tcl console only); `boot_hw_device`
p.95 (`boot_hw_device` then `after 1000` and `refresh_hw_device`); `write_cfgmem` p.69-70 (`-size` in megabytes)
[datasheet: UG908 v2026.1]. Each Tcl block runs as `vivado -mode batch -nojournal -nolog -source <file>`. Phase 1
(volatile JTAG test of the image) and the BAR4/NVMe verification that followed are described in
[measurements.md](measurements.md); the steps below are the flash procedure itself.

1. Preconditions: `sudo sysctl -w vm.nr_hugepages=8` (for the P2P test), the `power/control` write (§2.1),
   `rmmod xdma`, remove 01:00.0.
2. **Backup, only if `<backup.bin>` does not exist** (phase 2a):

   ```tcl
   open_hw_manager
   connect_hw_server -url localhost:3121
   open_hw_target
   set d [lindex [get_hw_devices xcku5p*] 0]
   current_hw_device $d
   refresh_hw_device $d
   create_hw_cfgmem -hw_device $d [lindex [get_cfgmem_parts {mt25qu128-spi-x1_x2_x4}] 0]
   set cfgMem [current_hw_cfgmem]
   create_hw_bitstream -hw_device $d [get_property PROGRAM.HW_CFGMEM_BITFILE $d]
   program_hw_devices $d
   refresh_hw_device $d
   readback_hw_cfgmem -all -format bin -force -file <backup.bin> $cfgMem
   close_hw_manager
   exit
   ```

   (`program_hw_devices` here loads Vivado's flash-access helper bitstream into the FPGA, not our design.)
3. **Backup gate before any erase** (Python): size must be exactly 16,777,216 bytes; at least 100,000 bytes must be
   neither 0xFF nor 0x00; a Xilinx sync word (`AA 99 55 66` or `55 99 AA 66`) must be present; print the sha256.
   Abort otherwise. Then write `<backup.bin>.sha256` with `sha256sum` and `chmod 444` both files. Result on
   2026-12-28: `57294ea52ce1911c3e32a3bdc47ba84781bd7e8aba017db2d82df28c9b363f01`, 16,777,216 bytes
   [measured: sidecar in the archive, 2026-12-30].
4. **Program, verify and boot from flash** (phase 2b):

   ```tcl
   open_hw_manager
   connect_hw_server -url localhost:3121
   open_hw_target
   set d [lindex [get_hw_devices xcku5p*] 0]
   current_hw_device $d
   refresh_hw_device $d
   create_hw_cfgmem -hw_device $d [lindex [get_cfgmem_parts {mt25qu128-spi-x1_x2_x4}] 0]
   set cfgMem [current_hw_cfgmem]
   set_property PROGRAM.ADDRESS_RANGE {use_file} $cfgMem
   set_property PROGRAM.FILES [list <mcs>] $cfgMem
   set_property PROGRAM.PRM_FILE <prm> $cfgMem
   set_property PROGRAM.UNUSED_PIN_TERMINATION {pull-none} $cfgMem
   set_property PROGRAM.BLANK_CHECK 0 $cfgMem
   set_property PROGRAM.ERASE 1 $cfgMem
   set_property PROGRAM.CFG_PROGRAM 1 $cfgMem
   set_property PROGRAM.VERIFY 1 $cfgMem
   set_property PROGRAM.CHECKSUM 0 $cfgMem
   create_hw_bitstream -hw_device $d [get_property PROGRAM.HW_CFGMEM_BITFILE $d]
   program_hw_devices $d
   refresh_hw_device $d
   program_hw_cfgmem $cfgMem
   puts "FLASH_PROGRAM_AND_VERIFY_OK"
   set booted [boot_hw_device $d]
   puts "BOOT_FROM_FLASH_RET=$booted"
   if {$booted != 1} { error "boot_hw_device returned $booted (DONE did not assert from MT25QU128)" }
   after 2000
   refresh_hw_device $d
   foreach m [get_hw_migs] { refresh_hw_mig $m; puts "POST_FLASH_BOOT_MIG msg=[get_property CAL_ERROR_MSG $m] gate=[get_property DQS_GATE_TRACKING $m]" }
   close_hw_manager
   exit
   ```

   `boot_hw_device` must return 1 (DONE asserted from the flash image); the MIG print after 2 s must show no
   calibration errors and `gate=RUNNING`.
5. Bring-up after the boot (phase 2c): §2.2 steps 5 to 8 (window check, rescan, require `8GT/s x8` and
   `Region 4 ... size=2M`, `load-xdma.sh`, `fwe_test id`, `fwe verify-fpga`).
6. Make the boot script agree: copy `prog_engine.tcl` to `prog_engine.tcl.bak-<date>` and `sed` its `PROGRAM.FILE`
   to the same `<bit>` that is in flash, so a forced JTAG reload gives the same design.
7. **Restore to factory (inferred, not yet run):** the phase 2b Tcl with `PROGRAM.FILES [list <backup.bin>]`,
   `PROGRAM.ADDRESS_RANGE {entire_device}` and no `PROGRAM.PRM_FILE` line. Untested; `readback_hw_cfgmem -format bin`
   output is a raw image, so `entire_device` rather than `use_file` is the expected range setting.
8. **MCS generation (inferred, not captured):** the `.mcs` and `.prm` in the m6 archive (sha256 in
   [measurements.md](measurements.md)) were made with a line equivalent to
   `write_cfgmem -format mcs -interface SPIx4 -size 16 -loadbit "up 0 <bit>" -file <mcs>` (`-size` 16 = 128 Mb flash in
   megabytes [datasheet: UG908 v2026.1 p.69-70]); the actual command was not found on the box. Matches the bitstream settings `SPI_BUSWIDTH 4`, `SPI_32BIT_ADDR NO` [measured: build log].

What the flash change implies: a power cycle, a host reset or a dropped PERST# now loads M6 (2 MiB URAM BAR4, no
DDR4 BAR4), not the factory "Serial controller" demo; every doc and script that assumed the factory demo returns was
wrong from 2026-12-28 on (KNOWLEDGE-INDEX gap D3).

## 4. The box lock: `fwe-box`

[code: `host/scripts/box/fwe-box`, `host/scripts/box/README.md`; measured: `fwe-box status` output 2026-12-30]

| Command | Effect |
|---|---|
| `fwe-box status` | lock holder, `fwe-serve` state and health code (want 401), processes holding the card, GPU state, Vivado or benches running |
| `fwe-box wait [-t S]` | block until the lock is free |
| `fwe-box run [-l LABEL] [-t S] [--keep-serve] [--card] [--no-restore] -- CMD...` | take the lock, stop `fwe-serve` (unless `--keep-serve`), run `CMD`, start the unit again, wait until `GET http://127.0.0.1:8090/v1/models` answers 401, release. Exit code is the command's; 4 means the command passed but the service did not come back |
| `fwe-box card-check` | exit 0 when no process has an xdma node open |
| `fwe-box reprogram` | under the lock: restart `fwe-fpga-up` and check that BAR0 reads `FWE1` |

Files: `box.lock`, `box.lock.holder` (pid, user, time, label) and `box.log` in the run directory of the build
user's home (override with `FWE_BOX_DIR`); unit `FWE_BOX_UNIT` (default `fwe-serve`); health URL and code
`FWE_BOX_HEALTH_URL`/`FWE_BOX_HEALTH_CODE`. Builds: `fwe-box run -t 10800 -l "<label>" -- bash <build script>`
(as `launch_m4_fix.sh` does, with `nohup ... &` and a log file so no session blocks on it).

The old lock `/tmp/llm.lock` and the old unit `llama-fpga` are still referenced by `vivado-wrapper.sh`,
`run-build.sh` and `reload_and_test.sh` on the box; they do not coordinate with `fwe-box` [measured: scripts on the
box, 2026-12-30].

## 5. Vivado run wrapper (`vivado-wrapper.sh` on the box)

[code: box copy, 2026-12-30]

```bash
#!/bin/bash
# Serialize on the shared lock, run Vivado under a 27 GB cgroup with swap off, as this user.
# Job limits belong in the Tcl (launch_runs -jobs 1), not on the command line.
set -u
exec 9>/tmp/llm.lock
flock 9
UNIT="vivado-$(date +%s)"
rc=0
sudo systemd-run --wait --pipe -q --unit="$UNIT" \
    -p MemoryMax=27G -p MemorySwapMax=0 \
    --uid="$(id -u)" --gid="$(id -g)" \
    --setenv=HOME="$HOME" --setenv=LANG=en_US.UTF-8 \
    --working-directory="$PWD" \
    "$HOME/Xilinx/2026.1/Vivado/bin/vivado" "$@" || rc=$?
sudo systemctl reset-failed "$UNIT" 2>/dev/null || true
exit $rc
```

The milestone build scripts use the user-scope variant instead: `systemd-run --user --scope -q -p MemoryMax=20G
-p MemorySwapMax=0 nice -n 19 taskset -c 17-19 bash -lc "source <Vivado settings64.sh>; vivado -mode batch -nojournal
-source hw/shell/build_fwe.tcl -tclargs <fpga_sio> <repo> 1 full 64 on > build.log 2>&1"`, refuse to start while
`fwe-serve` is active, and on `BUILDNOTE TIMING_OK` copy the `.bit`, `timing.rpt`, `util.rpt` and `util_hier.rpt` to
`fpga-build/archive/<tag>-wns<wns>/` [code: `build-m3fix.sh`, `build-m4-fix.sh` on the box]. Memory and job limits:
[build-box.md](build-box.md). The M6 build (`build_m6_uram_bar.sh`) first runs the xsim testbench `tb_fwe_uram`
against `xpm_memory` and requires `URAM BENCH PASS` before launching `p2p_uram_bar_build.tcl`.
