#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Build and run the host-only unit test of fwe_hook's data formats against refgen.
# Usage: host/llama-hook/build_test.sh <llama.cpp dir with a CMake build> [out dir]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
LLAMA="${1:?llama.cpp dir}"
OUT="${2:-$here/build}"
LIBDIR="$LLAMA/build/bin"
mkdir -p "$OUT"
g++ -O2 -std=c++17 -Wall -Wextra -I"$LLAMA/ggml/include" -I"$here" -I"$here/../refgen" \
    "$here/test_hook.cpp" "$here/fwe_hook.cpp" "$here/../refgen/refgen_core.cpp" -o "$OUT/test_hook" \
    -L"$LIBDIR" -lggml-cpu -lggml-base -lggml -Wl,-rpath,"$LIBDIR"
"$OUT/test_hook"
