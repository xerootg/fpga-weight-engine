#!/usr/bin/env bash
# Build the Xilinx XDMA driver with the poll_cpus patch and (re)load it in poll mode,
# with its completion threads on CPUs that the CPU compute pool does not use.
#
# Why: with poll_mode=1 each DMA engine is completed by a cmpl_status_thN kthread that
# busy-polls the descriptor writeback, bound to a CPU. Stock xdma binds them to the first
# online CPUs (0-7). fwe's RowWorkerPool spins on CPUs 0-15, so every H2C/C2H that
# overlaps the CPU share waits ~750 us for the scheduler to preempt a worker.
# The kthreads are created with kthread_bind (PF_NO_SETAFFINITY), so taskset cannot
# move them at runtime; the patch adds a poll_cpus=<cpulist> module parameter.
# See docs/xdma-poll-cpus.md.
#
# Usage: load-xdma.sh [--build-only]
# Environment:
#   DMA_IP_DRIVERS  checkout of github.com/Xilinx/dma_ip_drivers (default ~/dma_ip_drivers);
#                   it is not modified, the patch is applied to a copy.
#   BUILD_DIR       where the patched copy is built (default ~/.cache/fwe-xdma)
#   FPGA_CPU        CPU the fwe FPGA worker is pinned to (--fpga-cpu, default 16);
#                   left out of the automatic poll_cpus choice.
#   POLL_CPUS       CPU list for the completion threads. Default: the hybrid E-cores
#                   (/sys/devices/cpu_atom/cpus) minus FPGA_CPU.
# Does not program the FPGA, rescan PCIe or touch anything else; run it with the
# card already enumerated (after programming, see reload_and_test in docs).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
patch_file=$here/xdma-poll-cpus.patch
src=${DMA_IP_DRIVERS:-$HOME/dma_ip_drivers}
build=${BUILD_DIR:-$HOME/.cache/fwe-xdma}
fpga_cpu=${FPGA_CPU:-16}
build_only=0
[ "${1:-}" = "--build-only" ] && build_only=1

die() { echo "load-xdma: $*" >&2; exit 1; }

[ -d "$src/XDMA/linux-kernel/xdma" ] || die "no XDMA driver source under $src"

# 1. Patched copy, rebuilt only when the source commit or the patch changes.
stamp="$(git -C "$src" rev-parse HEAD 2>/dev/null || echo nogit) $(sha256sum "$patch_file" | cut -c1-16) $(uname -r)"
ko=$build/XDMA/linux-kernel/xdma/xdma.ko
if [ ! -f "$ko" ] || [ "$(cat "$build/.stamp" 2>/dev/null)" != "$stamp" ]; then
  rm -rf "$build"
  mkdir -p "$build"
  cp -a "$src/XDMA" "$build/"
  (cd "$build" && patch -p1 --forward < "$patch_file") || die "patch does not apply to $src"
  make -C "$build/XDMA/linux-kernel/xdma" clean >/dev/null 2>&1 || true
  make -C "$build/XDMA/linux-kernel/xdma" -j"$(nproc)" >"$build/make.log" 2>&1 \
    || die "build failed, see $build/make.log"
  echo "$stamp" > "$build/.stamp"
fi
grep -q '^poll_cpus:' <(modinfo -F parm "$ko") || die "$ko has no poll_cpus parameter"
echo "load-xdma: module $ko"
[ $build_only = 1 ] && exit 0

# 2. Choose the completion-thread CPUs.
if [ -z "${POLL_CPUS:-}" ]; then
  [ -r /sys/devices/cpu_atom/cpus ] || die "no hybrid E-core list; set POLL_CPUS"
  POLL_CPUS=$(python3 - "$(cat /sys/devices/cpu_atom/cpus)" "$fpga_cpu" <<'EOF'
import sys
cpus = []
for part in sys.argv[1].split(","):
    a, _, b = part.partition("-")
    cpus += range(int(a), int(b or a) + 1)
rest = [c for c in cpus if c != int(sys.argv[2])] or cpus
print(",".join(map(str, rest)))
EOF
)
fi
echo "load-xdma: poll_mode=1 poll_cpus=$POLL_CPUS (FPGA worker CPU $fpga_cpu)"

# 3. Reload. Anything holding /dev/xdma0_* must be stopped first.
if [ -d /sys/module/xdma ]; then
  sudo rmmod xdma || die "rmmod xdma failed (device in use?)"
fi
sudo insmod "$ko" poll_mode=1 poll_cpus="$POLL_CPUS"
sleep 1
sudo chmod 666 /dev/xdma0_* 2>/dev/null || true

[ "$(cat /sys/module/xdma/parameters/poll_mode)" = 1 ] || die "poll_mode is not 1"
echo "load-xdma: poll_cpus=$(cat /sys/module/xdma/parameters/poll_cpus)"
ps -eLo tid,psr,comm | awk '/cmpl_status_th/ {print "load-xdma:   " $3 " on cpu " $2}'
ls /dev/xdma0_user /dev/xdma0_h2c_0 /dev/xdma0_c2h_0 >/dev/null || die "xdma0 device nodes missing"
