# xdma poll-mode completion threads off the compute CPUs

Measured 2026-12-17 on the KU5P board host (i7-12700: P-cores 0-15 as HT pairs 0/1 … 14/15,
E-cores 16-19; RTX 3050), fwe-engine main 99985650.

## Problem

With `poll_mode=1` the xdma driver completes each DMA engine on a `cmpl_status_thN` kthread
that busy-polls the descriptor writeback while a transfer is in flight. Stock xdma creates
one per channel and binds them (`kthread_bind`) to the first online CPUs, 0-7; the H2C and
C2H engines land on CPUs 0 and 1. fwe's `RowWorkerPool` spins 16 threads on CPUs 0-15, so
every H2C `pwrite` / C2H `pread` that overlaps the CPU share waits ~650-770 us until the
scheduler preempts a worker (fwe-engine PR #30).

`kthread_bind` sets `PF_NO_SETAFFINITY`: `taskset` cannot move the threads at runtime
("affinity cannot be set due to PF_NO_SETAFFINITY flag set").

## Fix

`host/scripts/xdma/xdma-poll-cpus.patch` adds one module parameter to
`XDMA/linux-kernel/xdma/xdma_thread.c` (Xilinx dma_ip_drivers a918c51):
`poll_cpus=<cpulist>`. The completion threads are bound to those CPUs, wrapping round
the list; unset keeps the stock placement. `host/scripts/xdma/load-xdma.sh` builds a
patched copy (the source checkout is not touched) and reloads the driver with
`poll_mode=1 poll_cpus=<E-cores minus the FPGA worker CPU>`, here 17,18,19, with the fwe
FPGA worker on CPU 16 (`--fpga-cpu 16`).

```
host/scripts/xdma/load-xdma.sh            # DMA_IP_DRIVERS=~/dma_ip_drivers, FPGA_CPU=16
host/scripts/xdma/load-xdma.sh --build-only
POLL_CPUS=18,19 host/scripts/xdma/load-xdma.sh
```

It does not program the FPGA or rescan PCIe; stop anything holding `/dev/xdma0_*` first.

Device access goes through a udev rule the script installs (`/etc/udev/rules.d/60-xdma.rules`):
the `/dev/xdma*` nodes get group `fpga` (created if missing; the invoking user and the
`fwe-serve` service user are added) and mode 0660, never world access, since the user BAR
plus DMA reaches host memory. The script refuses a `BUILD_DIR` it did not create, rebuilds
when the driver sources change even without a commit, and refuses a `POLL_CPUS` that
includes `FPGA_CPU`. If the nodes are missing after `insmod` (probe failure, for example
an unusable `poll_cpus`), it prints the last xdma kernel messages. With `poll_mode=0` a
set `poll_cpus` is ignored and the driver logs a warning.

**Not persistent.** Nothing loads xdma at boot on the board host, and the FPGA is
programmed over JTAG after boot. After a reboot: program the bitstream, rescan, then run
`load-xdma.sh` (in place of the plain `insmod ... poll_mode=1` in the reload script).

## Options measured (`fwe bench-fpga-calls`)

`taskset -c 0-16 fwe bench-fpga-calls --threads 16 --fpga-cpu 16 --shares 0.05,0.10,0.15
--k 2 --iters 200 --warmup 10`: 16 workers on CPUs 0-15, FPGA worker on 16, two reps per
option, driver reloaded between runs. Median us per call, K=2, the two reps shown as a/b.
All-CPU for the same calls: gate 733-822, up 650-681, down 643-675.

| option | share | split gate / up / down | stalled transfer | producer wait gate / up / down |
|---|---|---|---|---|
| stock, `poll_mode=1` (threads on 0-7) | 0.05 | 1054-1073 / 830-849 / 1150-1154 | gate H2C 621-686, down H2C 766, up C2H 462-477 | 424-439 / 132-159 / 494-499 |
| | 0.10 | 1357 / 816-823 / 1421-1427 | same | 760 / 140-152 / 814 |
| `poll_mode=0` (interrupts) | 0.05 | 658-948 / 654-961 / 628-1428 | down H2C 81-1000, up C2H 58-607 | 0-270 / 0-261 / 0-642 |
| | 0.10 | 797-799 / 765-786 / 1681-1699 | down H2C 949-966; every transfer 57-75 | 206-210 / 100-108 / 947-951 |
| stock + `chrt -f 1` on the threads (still on 0/1) | 0.05 | 630-646 / 649-657 / 618-639 | none: H2C 33-39, C2H 15-16 | 0.1 / 0.1 / 0.1 |
| | 0.10 | 717 / 666-667 / 720 | none | 112-117 / 46-48 / 129-131 |
| **patched, `poll_cpus=17-19`** | 0.05 | **639 / 654-656 / 628-637** | **none: H2C 33-40, C2H 14-16** | **0.1 / 0.1 / 0.1** |
| | 0.10 | 716 / 667-668 / 719 | none | 115-133 / 44-46 / 115-137 |
| | 0.15 | 1029-1030 / 1023-1102 / 1036-1147 | none | 473-484 / 384-419 / 450-467 |

- Interrupt mode: the card uses a shared legacy INTx line here, each transfer costs
  57-75 us and the down-projection H2C still stalls ~950 us. Rejected.
- SCHED_FIFO on the stock threads gives the same medians as the patch, but the threads
  still busy-poll on P-cores 0/1 for every transfer (taking that time from a pool worker),
  needs a `chrt` after every load, and puts an RT spinner on a compute core. The patch
  moves the polling to idle E-cores and costs the CPU path nothing.
- With the patch the split beats all-CPU at 0.05 and roughly at 0.10; at 0.15 the FPGA
  side (7.6 GB/s against ~60 GB/s for 16 CPU threads) is the long pole.

## Production settings, GPU on

`fwe generate` with the fwe-serve flags (`--threads 16 --max-seq-len 32768 --kv q8_0
--gpu-vram-mib 5250 --use-mtp --spec-ngram 6 --spec-draft-max 1`), 256 tokens greedy,
same 314-token prompt, CPUs 0-15 for the process plus CPU 16 for the FPGA worker
(`--fpga-cpu 16 --fpga-max-k 4`), patched driver. Reps interleaved (GPU-only, 0.05, 0.10,
0.15) x3, then (0.10, GPU-only) x3. Per-step times from `--profile`.

| config | decode tok/s (reps) | median | prefill tok/s median | fpga_split ms/step | FPGA wait ms/step | cpu_iq4xs ms/step |
|---|---|---|---|---|---|---|
| GPU-only | 6.43 5.83 6.07 6.02 6.07 5.85 | 6.05 | 11.0 | - | - | 81.2 (75-87) |
| share 0.05 | 6.19 6.19 6.17 | 6.19 (+2.4%) | 11.3 | 77.6 | 0.4 | - |
| **share 0.10** | 6.19 6.27 6.27 6.31 6.25 6.28 | **6.27 (+3.7%)** | 11.1 | 75.7 | 2.1 | - |
| share 0.15 | 5.30 5.30 5.31 | 5.30 (-12.3%) | 11.3 | 107.0 | 34.8 | - |

`fpga_split` covers all IQ4_XS FFN rows (CPU and FPGA parts), so compare it with
`cpu_iq4xs` of the GPU-only run. Share 0.10 was faster than GPU-only in five of the six pairs; the exception is
the first pair (GPU-only 6.43 vs 6.19), where GPU-only ran above its other five reps.
Before the fix the same settings measured 5.00-5.04 tok/s at 0.05, 4.64-4.71 at 0.11 and
4.47 at 0.15. Generated token ids identical in all 18 runs (sha256 of the 256 `gen[i] = id`
pairs).

0.10 is the best measured share; 0.15 is past the point where the FPGA finishes after the
CPU. The gain matches the PR #30 model (+2-3%): the ceiling is FPGA DDR4 bandwidth.
