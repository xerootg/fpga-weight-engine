# seattle-4: build box, FPGA host and production LLM server

Source tags as in [README.md](README.md). Re-checked against the box on 2026-12-30 where a tag says so.

| Item | Value | Source |
|---|---|---|
| CPU | Intel Core i7-12700: 12 cores (8 P + 4 E), 20 threads, up to 4.9 GHz, 12 MiB L2, 25 MiB L3 | [measured: `lscpu`, 2026-12-10; not re-run 2026-12-30] |
| Memory | 2 × 16 GB DDR5-4800 (SK hynix HMCG78MEBUA081N), one single-rank DIMM per channel in DIMM1 and DIMM2; DIMM3 and DIMM4 empty | [measured: `dmidecode -t memory`, 2026-12-10; not re-run 2026-12-30] |
| Memory peak | 2 channels × 4800 MT/s × 8 B = 76.8 GB/s | [datasheet arithmetic] |
| Memory measured | **70 GB/s** read with 8 threads (91% of peak); more threads add nothing | [measured: STATUS.md entry 2026-12-10 07:50 UTC, decode profile; agent-reported] |
| GPU | **None since 2026-12-25.** Until then: NVIDIA GeForce RTX 3050 6 GB; see [gpu-3050.md](gpu-3050.md) for its specs and its role in the M1 to M4 measurements | [measured: `nvidia-smi`, 2026-12-10; `lspci -d 10de:` empty and NVML "No supported GPUs were found", 2026-12-30] |
| FPGA | XCKU5P board at 01:00.0 under CPU root port **00:01.0**, trained **PCIe Gen3 x8**; see [board.md](board.md). Before 2026-12-25 it was in a chipset slot (root port 00:1c.0) at Gen3 x4 | [measured: `lspci -vv`, sysfs link speed/width, 2026-12-30; kernel log 2026-12-10 for the old slot] |
| OS | Ubuntu 24.04.5 LTS, kernel 6.8.0-155-generic | [measured: `/etc/os-release`, `uname -r`, 2026-12-10; kernel re-checked in the xdma load log 2026-12-30] |
| Vivado | 2026.1, SW Build **6511674** (2026-06-16), installed under the build user's home; devices installed: Kintex UltraScale+ only; licence **Vivado_Basic_Package** plus Simulation, Synthesis, Implementation, all to 2027-12-09; **BASIC does not cover Incremental Compile** (the build logs carry the CRITICAL WARNING); **Vitis is not configured** (`Vitis Embedded Development:0` in the install config; a Vitis directory exists); board store has kcu105, kcu116, kcu1500 (KU5P only as kcu116); hw_server on localhost:3121 | [measured: `install_config.txt`, `installed.devices`, licence INCREMENT lines, board store listing, build log banner, 2026-12-30] |
| Driver | xdma 2025.2.0 with the poll-cpus patch, `poll_mode=1 poll_cpus=17,18,19`, built into a cache directory in the build user's home by `host/scripts/xdma/load-xdma.sh`; udev group `fpga` | [measured: `modinfo`, module parameters, 2026-12-30] |
| Services | **`fwe-serve`** (the fwe-engine OpenAI server on **port 8090**; health check = `GET /v1/models` must answer **401** without a key, anything else means it runs without auth), `fwe-fpga-up` (oneshot at boot, `Before=fwe-serve`), earlyoom; AC Recovery = Power On. The older `llama-fpga` unit (llama-server on :8090) is gone | [measured: `fwe-box status` output "fwe-serve active, health 401", `systemctl status fwe-fpga-up`, 2026-12-30; HANDOFF-2026-12-09 for AC Recovery] |
| Shared-RAM lock | **`fwe-box`** (`host/scripts/box/fwe-box`): one lock file in the run directory of the build user's home, holder record and log; `fwe-box run` stops `fwe-serve`, runs the command, restarts the service and waits for the 401. **Old scripts still take `/tmp/llm.lock`** (`vivado-wrapper.sh`, `run-build.sh`, `reload_and_test.sh`'s H4 step); that lock no longer protects anything the service does | [measured: scripts read on the box, 2026-12-30; `host/scripts/box/README.md`] |

## Vivado memory and job settings

[measured: box build logs and journals of 2026-12-09 and 2026-12-18, not in git; m1-hw-integration.md §6.2 for the
OOM case; reconciled in KNOWLEDGE-INDEX gap D5 and re-checked against the scripts on the box 2026-12-30]

| `launch_runs -jobs` | Memory cap | Outcome | Source |
|---|---|---|---|
| 16 | none | memory livelock of the whole box (2026-12-09) | [measured: box build logs, not in git] |
| 4 | 22 GB | OOM-killed after 2.5 minutes, peak 13.8 GB before the kill (2026-12-09) | [measured: box build logs, not in git] |
| 2 | 27 GB | about 40 minutes for the MIG-only shell (2026-12-09) and about 69 minutes for M3 (2026-12-18); **but one 2-job M1 build hit the 27 GB cap after 4 minutes and was OOM-killed** (the DDR4 and XDMA IP syntheses overlap, each with up to 7 processes of 2.4–4.6 GB), so 2 jobs is marginal | [measured: box build logs, not in git; m1-hw-integration.md §6.2] |
| 1 | 27 GB | about 23 minutes for M1; the `build_fwe.tcl` default | [measured: `fwe-b128/run.log` 00:29:55–00:53:14 on 2026-12-10; m1-hw-integration.md §6.2] |
| 1 | 20 GB, `nice -n 19 taskset -c 17-19` | the M3fix and M4 builds (`build-m3fix.sh`, `build-m4-fix.sh`): peak near 10 GB for M3fix; the xdma OOC synthesis spawns 4 helper vivados (about 16 GB total) and hit a 13 GB cap on 2026-12-18, so the cap was raised to 20 GB; the scripts refuse to start while `fwe-serve` is active | [measured: comments and `systemd-run --user --scope -p MemoryMax=20G` lines in the box scripts, 2026-12-30] |

- `-jobs` is a Tcl `launch_runs` argument, not a `vivado` command-line flag; `build_fwe.tcl` takes it as its third
  `-tclargs` value [code: `hw/shell/build_fwe.tcl`; the wrapper comment "Job limits belong in the Tcl"].
- `fwe-serve` holds about 17.5 to 18 GB resident on the 31 GB box, so a build cannot overlap it: on 2026-12-18 a build
  pushed the box under earlyoom's 10% line and earlyoom killed `fwe-serve` [measured: `build-m3fix.sh` header, box].
- The box wrapper for ad-hoc Vivado runs (`vivado-wrapper.sh`) takes `/tmp/llm.lock` and runs Vivado under
  `systemd-run -p MemoryMax=27G -p MemorySwapMax=0`; the full text is in [host-recipes.md](host-recipes.md) §5.

## Notes

- A full engine build (synthesis, implementation, bitstream) takes about 23 minutes with 1 job and stops production
  for that time [measured: `fwe-b128/run.log`, 00:29:55–00:53:14 on 2026-12-10]. Use `fwe-box run -t 10800 -l
  "<label>" -- <build script>` so the service is stopped and restored around it.
- The decode profile (with the GPU, before 2026-12-25) put 57.9% of decode time in CPU layers, which are memory-bound:
  8.92 GB of weights per pass, 127 ms floor at 70 GB/s, against 40.6–49.8 GB/s achieved [measured: STATUS.md
  2026-12-10 07:50 UTC; agent-reported].
- The host panicked and rebooted twice on 2026-12-10 because a reader called `preadv` on an xdma device (a driver
  bug; see [board.md](board.md)). The box is set to `panic_on_oops=1`, `kernel.panic=10`, so any kernel oops
  reboots it within about 10 s. After a reboot, read `/var/lib/systemd/pstore/` for the crash log (the journal won't
  have it). Since 2026-12-28 a reboot brings the M6 image up from flash; `fwe-fpga-up` then runs at boot (see
  [host-recipes.md](host-recipes.md) §2 for why it still took the JTAG path on 2026-12-30)
  [measured: `sysctl kernel.panic kernel.panic_on_oops`, 2026-12-10; `journalctl -u fwe-fpga-up -b`, 2026-12-30].
- The kernel command line still carries a `gpu_unlock.targets=0000:01:00.0` entry from the GPU era; that PCI address
  is now the FPGA. Harmless so far (see [gpu-3050.md](gpu-3050.md)) [measured: `/proc/cmdline`, 2026-12-30].
