#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Build fwe_ref against a CMake-built llama.cpp checkout (headers from the checkout, libraries from build/bin).
# Usage: host/llama-ref/build.sh <llama.cpp dir> [out dir]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
LLAMA="${1:?llama.cpp dir}"
OUT="${2:-$here/build}"
LIBDIR="$LLAMA/build/bin"
mkdir -p "$OUT"
g++ -O2 -std=c++17 -Wall -Wextra -I"$LLAMA/include" -I"$LLAMA/ggml/include" "$here/fwe_ref.cpp" -o "$OUT/fwe_ref" \
    -L"$LIBDIR" -lllama -lggml -lggml-base -Wl,-rpath,"$LIBDIR"
echo "built $OUT/fwe_ref against $LLAMA ($(git -C "$LLAMA" rev-parse --short HEAD 2>/dev/null || echo unknown))"
