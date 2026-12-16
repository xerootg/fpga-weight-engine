#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Build the reference generators, produce vectors, run the benches (dot bench again with FDEPTH=4096, AXI bench
# with three memory profiles).
# Usage: hw/sim/run_all.sh [llama.cpp dir] [vector dir] [seed]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
LLAMA="${1:-$HOME/llama.cpp}"
VEC="${2:-$here/vectors}"
SEED="${3:-12345}"
"$here/../../host/refgen/build.sh" "$LLAMA" "$here/work/refgen"
mkdir -p "$VEC"
"$here/work/refgen/refgen" "$VEC" "$SEED"
"$here/work/refgen/fmagen" 200000 "$SEED" > "$VEC/fma.hex"
"$here/run_sim.sh" "$VEC" all "SEED=$SEED"
# Large result FIFO: the credit counter must not wrap at FDEPTH >= 2048.
FDEPTH=4096 "$here/run_sim.sh" "$VEC" dot "SEED=$SEED"
# Smallest result FIFO (the elaboration minimum R*K_MAX): the K-scaled credit must actually stall, with
# K = 1..4 jobs reserving K*4 entries per row group against 16.
FDEPTH=16 "$here/run_sim.sh" "$VEC" dot "SEED=$SEED"
# AXI wrapper bench: random latency and stalls with 64-beat bursts, a burst length that is not a divisor of
# 4 KiB (every weight region has bursts cut at the boundary), and a fast memory for the streaming rate.
BURST=64 "$here/run_axi.sh" "$VEC" "SEED=$SEED"
BURST=48 "$here/run_axi.sh" "$VEC" "SEED=$((SEED + 1))" LATMIN=100 LATMAX=400 RGAP=40
BURST=64 "$here/run_axi.sh" "$VEC" "SEED=$((SEED + 2))" LATMIN=30 LATMAX=60 RGAP=0 ARSTALL=0 AWSTALL=0 WSTALL=0
