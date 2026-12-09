#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compile and run the XSIM benches in batch mode.
# Usage: hw/sim/run_sim.sh <vector dir> [fma|dot|all] [extra xsim plusargs...]
# Expects Vivado's settings64.sh already sourced (xvlog/xelab/xsim on PATH), or VIVADO_SETTINGS set.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
rtl="$here/../rtl"
VEC="$(cd "$1" && pwd)"
WHAT="${2:-all}"
shift 2 || true
if ! command -v xvlog >/dev/null; then
    # shellcheck disable=SC1090
    source "${VIVADO_SETTINGS:?source Vivado settings64.sh or set VIVADO_SETTINGS}"
fi
work="${SIM_WORK:-$here/work}"
mkdir -p "$work"
cd "$work"
RTL=("$rtl/fwe_pkg.sv" "$rtl/fp32_fma.sv" "$rtl/iq4xs_realign.sv" "$rtl/act_buf.sv" "$rtl/iq4xs_decode.sv"
     "$rtl/dot64.sv" "$rtl/lane_accum.sv" "$rtl/lane_fma.sv" "$rtl/row_reduce.sv" "$rtl/result_fifo.sv"
     "$rtl/fwe_dot_top.sv")
xvlog -sv "${RTL[@]}" "$here/tb_fp32_fma.sv" "$here/tb_fwe_dot.sv" > xvlog.log 2>&1 || { tail -40 xvlog.log; exit 1; }
rc=0
if [[ "$WHAT" == fma || "$WHAT" == all ]]; then
    xelab -debug off tb_fp32_fma -s tb_fma > xelab_fma.log 2>&1 || { tail -40 xelab_fma.log; exit 1; }
    xsim tb_fma -R -testplusarg "VEC=$VEC/fma.hex" > xsim_fma.log 2>&1 || true
    grep -E "BAD|fp32_fma:|FMA (PASS|FAIL)|ERROR|Fatal" xsim_fma.log | tail -30
    grep -q "FMA PASS" xsim_fma.log || rc=1
fi
if [[ "$WHAT" == dot || "$WHAT" == all ]]; then
    xelab -debug off tb_fwe_dot -s tb_dot ${FDEPTH:+-generic_top FDEPTH=$FDEPTH} > xelab_dot.log 2>&1 || { tail -40 xelab_dot.log; exit 1; }
    args=(-testplusarg "VEC=$VEC")
    for a in "$@"; do args+=(-testplusarg "$a"); done
    xsim tb_dot -R "${args[@]}" > xsim_dot.log 2>&1 || true
    grep -vE "^(INFO|Time resolution|source|run|quit|##|Vivado Simulator|Copyright)" xsim_dot.log | tail -40
    grep -q "^PASS" xsim_dot.log || rc=1
fi
exit $rc
