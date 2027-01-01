# fwe-box: the one lock for the bench box

The bench host runs the serving process, the GPU benches, the FPGA card and the Vivado
builds, and more than one agent works on it at a time. Two things went wrong before this
tool existed: two processes opened the XDMA device nodes at once and hard-reset the host
(twice in one evening), and a Vivado build was started while the serving process held
most of the RAM, so the OOM killer took the service down. `fwe-box` makes the protocol
a command instead of a convention.

## Install

```sh
sudo install -m 755 host/scripts/box/fwe-box /usr/local/bin/fwe-box
```

It needs `flock` (util-linux), `curl`, `sudo systemctl` for the serving unit, and
optionally `fuser` (psmisc) and `nvidia-smi` for `status`.

## Commands

| command | what it does |
|---|---|
| `fwe-box status` | lock holder, serving state and health code, processes holding the card, GPU memory, benches or Vivado running |
| `fwe-box wait [-t S]` | block until the lock is free |
| `fwe-box run [-l LABEL] [-t S] [--keep-serve] [--card] -- CMD...` | take the lock, stop the serving unit (unless `--keep-serve`), run `CMD`, start the unit again, wait until it answers `401` without a key, release the lock. Exit code is the command's; `4` means the command passed but the service did not come back |
| `fwe-box card-check` | exit 0 when no process has an xdma node open, 1 otherwise, listing them |
| `fwe-box reprogram` | under the lock: restart the boot programming unit (`fwe-fpga-up`, which skips JTAG when the PCIe card is already enumerated from QSPI flash unless `FWE_FORCE_JTAG=1` and the JTAG cable is attached to the PCIe card) and check that BAR0 reads the engine ID `FWE1` |

## Rules the tool enforces

- One holder at a time, recorded in `box.lock.holder` (pid, user, time, label) and in `box.log`.
- `--card` refuses to start while any other process has `/dev/xdma0_*` open.
- The serving unit is always restored and checked for `401` before the lock is released.

## Rules the tool cannot enforce

- Use it for every step that stops the service, benches with the service down, opens the
  card, or runs Vivado. Wrap the whole step as one script so the lock is held for the work
  and not for your thinking.
- Run long steps in the background with a log and check back; never block a session on them.
- Never run ad-hoc DMA tests against the card. Use the engine's own tools (`fwe-test`,
  `fwe bench-fpga-*`) under `fwe-box run --card`.

## Examples

```sh
# a bench pass that needs the GPU to itself
fwe-box run -l "q4 chat bench, PR 37" -- bash ~/fwe-run/pr37-bench.sh

# a Vivado build (the build script itself refuses to run while the service is active)
fwe-box run -l "m4 ILA build" -t 10800 -- bash ~/fpga-build/build-m4.sh

# board tests that open the card
fwe-box run -l "H0-H5 on m4" --card -- bash ~/fwe-run/m4_test.sh

# program + 100% SHA-256 verify MT25QU128 QSPI flash and zero-reboot ICAPE3 hot-reload (~2 s, no host reboot;
# see docs/hw-library/qspi-icap-hotreload.md)
fwe-box run -l "flash and hot-reload PCIe card" --card -- bash -c '
  fwe-box card-check &&
  ./fwe_qspi_flash program-and-verify /dev/xdma0_user /path/to/image.mcs &&
  host/scripts/qsfp/fwe-hot-reload --bdf 0000:01:00.0 --image /path/to/image.mcs
'

# a micro-bench that can share the GPU with the service
fwe-box run -l "qsa kernel microbench" --keep-serve -- ~/fwe-pr2/target/release/fwe bench-qsa-kernel
```

The lock file is `~/fwe-run/box.lock`; a plain `flock ~/fwe-run/box.lock CMD` interoperates
with the tool (it shows up in `status` as a raw flock user without a holder record).
