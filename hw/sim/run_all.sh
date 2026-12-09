#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Build the reference generators, produce vectors, run both benches (dot bench again with FDEPTH=4096).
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
