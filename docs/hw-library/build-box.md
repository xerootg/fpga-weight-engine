# seattle-4: build box, FPGA host and production LLM server

Source tags as in [README.md](README.md).

| Item | Value | Source |
|---|---|---|
| CPU | Intel Core i7-12700: 12 cores (8 P + 4 E), 20 threads, up to 4.9 GHz, 12 MiB L2, 25 MiB L3 | [measured: `lscpu`, 2026-12-10] |
| Memory | 2 × 16 GB DDR5-4800 (SK hynix HMCG78MEBUA081N), one single-rank DIMM per channel in DIMM1 and DIMM2; DIMM3 and DIMM4 empty | [measured: `dmidecode -t memory`, 2026-12-10] |
| Memory peak | 2 channels × 4800 MT/s × 8 B = 76.8 GB/s | [datasheet arithmetic] |
| Memory measured | **70 GB/s** read with 8 threads (91% of peak); more threads add nothing | [measured: STATUS.md entry 2026-12-10 07:50 UTC, decode profile] |
| GPU | NVIDIA GeForce RTX 3050 6 GB; see [gpu-3050.md](gpu-3050.md) | [measured: `nvidia-smi`, 2026-12-10] |
| FPGA | XCKU5P board in a slot that trains **PCIe Gen3 x4** (root port 0000:00:1c.0); see [board.md](board.md) | [measured: kernel log, 2026-12-10] |
| OS | Ubuntu 24.04.5 LTS, kernel 6.8.0-155-generic | [measured: `/etc/os-release`, `uname -r`, 2026-12-10] |
| Vivado | 2026.1 in `~/Xilinx/2026.1`; hw_server on localhost:3121 | [measured: build logs, `ss -ltn`] |
| Services | `llama-fpga` (llama-server on :8090), earlyoom; AC Recovery = Power On | [measured: `ss -ltnp`; HANDOFF-2026-12-09] |
| Shared-RAM lock | `/tmp/llm.lock`: builds and large tests take it, and builds stop `llama-fpga` while they run | [measured: `~/fpga-build/*/run.log`] |

## Notes

- A full engine build (synthesis, implementation, bitstream) takes about 23 minutes and stops production for that
  time [measured: `~/fpga-build/fwe-b128/run.log`, 00:29:55–00:53:14 on 2026-12-10].
- The decode profile puts 57.9% of decode time in CPU layers, which are memory-bound: 8.92 GB of weights per pass,
  127 ms floor at 70 GB/s, against 40.6–49.8 GB/s achieved [measured: STATUS.md 2026-12-10 07:50 UTC].
- The host panicked and rebooted twice on 2026-12-10 because a reader called `preadv` on an xdma device (a driver
  bug; see [board.md](board.md)). The box is set to `panic_on_oops=1`, `kernel.panic=10`, so any kernel oops
  reboots it within about 10 s. After a reboot, read `/var/lib/systemd/pstore/` for the crash log (the journal won't
  have it), and reload the FPGA bitstream (`~/fwe-run/reload_and_test.sh <bit> <label> quick`)
  [measured: `sysctl kernel.panic kernel.panic_on_oops`, 2026-12-10].
