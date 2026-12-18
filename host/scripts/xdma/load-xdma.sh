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
# Run as a normal user with sudo rights (it calls sudo itself), or as root.
# Environment:
#   DMA_IP_DRIVERS  checkout of github.com/Xilinx/dma_ip_drivers (default ~/dma_ip_drivers);
#                   it is not modified, the patch is applied to a copy.
#   BUILD_DIR       where the patched copy is built (default ~/.cache/fwe-xdma). The script
#                   only ever deletes a directory it created itself (marker file inside).
#   FPGA_CPU        CPU the fwe FPGA worker is pinned to (--fpga-cpu, default 16);
#                   never used for a completion thread.
#   POLL_CPUS       CPU list for the completion threads. Default: the hybrid E-cores
#                   (/sys/devices/cpu_atom/cpus) minus FPGA_CPU.
#   FPGA_GROUP      group that may open /dev/xdma* (default fpga). Created if missing;
#                   the invoking user and the fwe-serve service user are added to it.
#
# Device access: a udev rule (/etc/udev/rules.d/60-xdma.rules) gives the xdma nodes
# mode 0660 and group FPGA_GROUP. The nodes are never world-accessible: BAR access
# plus DMA is enough to read and write host memory through the card.
#
# Does not program the FPGA or rescan PCIe; run it with the card already enumerated.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
patch_file=$here/xdma-poll-cpus.patch
src=${DMA_IP_DRIVERS:-$HOME/dma_ip_drivers}
build=${BUILD_DIR:-$HOME/.cache/fwe-xdma}
fpga_cpu=${FPGA_CPU:-16}
group=${FPGA_GROUP:-fpga}
marker=.fwe-xdma-build
udev_rule=/etc/udev/rules.d/60-xdma.rules
build_only=0
[ "${1:-}" = "--build-only" ] && build_only=1

die() { echo "load-xdma: $*" >&2; exit 1; }
as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

[ -d "$src/XDMA/linux-kernel/xdma" ] || die "no XDMA driver source under $src"
[[ $fpga_cpu =~ ^[0-9]+$ ]] || die "FPGA_CPU must be one CPU number, got '$fpga_cpu'"

# 1. Build directory: refuse anything the script did not create.
src_real=$(realpath "$src")
build_real=$(realpath -m "$build")
case "$build_real" in
  / | "$(realpath "$HOME")" | "$src_real" | "$src_real"/* | "$here" | "$here"/*)
    die "BUILD_DIR $build_real is not a dedicated build directory" ;;
esac
mkdir -p "$build_real"
if [ ! -e "$build_real/$marker" ]; then
  [ -z "$(ls -A "$build_real")" ] \
    || die "BUILD_DIR $build_real is not empty and was not created by this script ($marker missing); remove it or pick another"
  echo "fwe xdma build directory, owned by load-xdma.sh" > "$build_real/$marker"
fi

# 2. Patched copy, rebuilt when the driver sources (committed or not), the patch or the
# kernel change. The stamp hashes the source files themselves, so a dirty tree counts.
src_hash=$(cd "$src_real/XDMA/linux-kernel" \
  && find xdma include -type f \( -name '*.[ch]' -o -name Makefile -o -name Kbuild \) -print0 2>/dev/null \
  | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-16)
stamp="src=$src_hash patch=$(sha256sum "$patch_file" | cut -c1-16) kernel=$(uname -r)"
ko=$build_real/XDMA/linux-kernel/xdma/xdma.ko
if [ ! -f "$ko" ] || [ "$(cat "$build_real/.stamp" 2>/dev/null)" != "$stamp" ]; then
  rm -rf "$build_real/XDMA" "$build_real/.stamp" "$build_real/make.log"
  cp -a "$src_real/XDMA" "$build_real/"
  (cd "$build_real" && patch -p1 --forward < "$patch_file") || die "patch does not apply to $src"
  make -C "$build_real/XDMA/linux-kernel/xdma" clean >/dev/null 2>&1 || true
  make -C "$build_real/XDMA/linux-kernel/xdma" -j"$(nproc)" >"$build_real/make.log" 2>&1 \
    || die "build failed, see $build_real/make.log"
  echo "$stamp" > "$build_real/.stamp"
fi
grep -q '^poll_cpus:' <(modinfo -F parm "$ko") || die "$ko has no poll_cpus parameter"
echo "load-xdma: module $ko ($stamp)"
[ $build_only = 1 ] && exit 0

# 3. Choose and check the completion-thread CPUs.
if [ -z "${POLL_CPUS:-}" ]; then
  [ -r /sys/devices/cpu_atom/cpus ] || die "no hybrid E-core list; set POLL_CPUS"
  base=$(cat /sys/devices/cpu_atom/cpus)
  drop_fpga=1
else
  base=$POLL_CPUS
  drop_fpga=0
fi
POLL_CPUS=$(python3 - "$base" "$fpga_cpu" "$drop_fpga" <<'EOF'
import sys
spec, fpga, drop = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "1"
cpus = []
try:
    for part in spec.split(","):
        a, _, b = part.strip().partition("-")
        cpus += range(int(a), int(b or a) + 1)
except ValueError:
    sys.exit(f"load-xdma: bad CPU list '{spec}'")
if fpga in cpus:
    if not drop:
        sys.exit(f"load-xdma: POLL_CPUS {spec} contains FPGA_CPU {fpga}; the completion "
                 "threads would busy-poll on the FPGA worker's CPU")
    cpus.remove(fpga)
if not cpus:
    sys.exit(f"load-xdma: no CPU left for the completion threads ({spec} minus FPGA_CPU "
             f"{fpga}); set POLL_CPUS explicitly")
print(",".join(map(str, cpus)))
EOF
) || exit 1
echo "load-xdma: poll_mode=1 poll_cpus=$POLL_CPUS (FPGA worker CPU $fpga_cpu)"

# 4. Device access: group + udev rule (no world access).
getent group "$group" >/dev/null || as_root groupadd --system "$group"
users=()
invoker=${SUDO_USER:-$(id -un)}
[ "$invoker" != root ] && users+=("$invoker")
svc_user=$(systemctl show -P User fwe-serve.service 2>/dev/null || true)
[ -n "$svc_user" ] && [ "$svc_user" != root ] && users+=("$svc_user")
for u in $(printf '%s\n' "${users[@]}" | sort -u); do
  if ! id -nG "$u" | tr ' ' '\n' | grep -qx "$group"; then
    as_root usermod -aG "$group" "$u"
    echo "load-xdma: added $u to group $group (new logins and service restarts pick it up)"
  fi
done
rule="SUBSYSTEM==\"xdma\", KERNEL==\"xdma[0-9]*\", GROUP=\"$group\", MODE=\"0660\""
if [ "$(cat "$udev_rule" 2>/dev/null)" != "$rule" ]; then
  echo "$rule" | as_root tee "$udev_rule" >/dev/null
  as_root udevadm control --reload
  echo "load-xdma: installed $udev_rule"
fi

# 5. Reload. Anything holding /dev/xdma0_* must be stopped first.
if [ -d /sys/module/xdma ]; then
  as_root rmmod xdma || die "rmmod xdma failed (device in use? stop fwe-serve first)"
fi
as_root insmod "$ko" poll_mode=1 poll_cpus="$POLL_CPUS"
as_root udevadm settle --timeout=10

[ "$(cat /sys/module/xdma/parameters/poll_mode)" = 1 ] || die "poll_mode is not 1"
echo "load-xdma: poll_cpus=$(cat /sys/module/xdma/parameters/poll_cpus)"
nodes=(/dev/xdma0_user /dev/xdma0_h2c_0 /dev/xdma0_c2h_0)
for n in "${nodes[@]}"; do
  if [ ! -e "$n" ]; then
    echo "load-xdma: $n missing after insmod; last xdma kernel messages:" >&2
    as_root dmesg | grep -i xdma | tail -n 15 >&2 || true
    die "xdma0 device nodes missing (card not enumerated, or probe failed, e.g. bad poll_cpus)"
  fi
done
ps -eLo tid,psr,comm | awk '/cmpl_status_th/ {print "load-xdma:   " $3 " on cpu " $2}'
bad=$(find /dev -maxdepth 1 -name 'xdma*' \( ! -group "$group" -o -perm /o=rwx \) -print)
[ -z "$bad" ] || die "udev rule not applied (want group $group, no world access): $bad"
echo "load-xdma: /dev/xdma* group $group mode 0660"
