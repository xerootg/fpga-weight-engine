#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Build refgen and fmagen against a llama.cpp checkout that has been built with CMake (x86, GGML_NATIVE=ON).
# Usage: host/refgen/build.sh [llama.cpp dir] [out dir]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
LLAMA="${1:-$HOME/llama.cpp}"
OUT="${2:-$here/build}"
LIBDIR="$LLAMA/build/bin"
mkdir -p "$OUT"
g++ -O2 -std=c++17 -Wall -I"$LLAMA/ggml/include" "$here/refgen.cpp" "$here/refgen_core.cpp" -o "$OUT/refgen" \
    -L"$LIBDIR" -lggml-cpu -lggml-base -Wl,-rpath,"$LIBDIR"
# fmaf must be correctly rounded: no fast-math, no flush-to-zero.
gcc -O2 -std=c11 -Wall "$here/fmagen.c" -o "$OUT/fmagen" -lm
echo "built $OUT/refgen $OUT/fmagen"
