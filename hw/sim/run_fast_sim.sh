#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Local bit-exactness bench for the restricted fp32 tail units (M2 study 3): Verilator, no Vivado needed.
# The reference is glibc fmaf (DPI-C, dpi_fp32.cpp) and the bench's own single-rounding add/mul.
# Usage: hw/sim/run_fast_sim.sh   (runs ~900k ops total; takes a couple of minutes)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
rtl="$here/../rtl"
work="${SIM_WORK:-$here/work-fast}"
mkdir -p "$work"
verilator --binary -j 8 --timing -Wno-fatal \
    --top-module tb_fp32_fast -Mdir "$work" -o fast_sim \
    "$rtl/fp32_add_fast.sv" "$rtl/fp32_fma_fast.sv" "$rtl/fp32_mul_fast.sv" \
    "$here/tb_fp32_fast.sv" "$here/dpi_fp32.cpp" > "$work/verilator_build.log" 2>&1 ||
  { tail -40 "$work/verilator_build.log"; exit 1; }
"$work/fast_sim" 2>&1 | tee "$work/fast_sim.log"
grep -q "FAST PASS" "$work/fast_sim.log"
