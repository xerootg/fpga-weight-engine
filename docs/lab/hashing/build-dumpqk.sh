#!/bin/sh
# Build dumpqk against an existing llama.cpp build tree (LLAMA=~/llama.cpp by default).
set -e
L=${LLAMA:-$HOME/llama.cpp}
g++ -O2 -std=c++17 -march=native -o dumpqk "$(dirname "$0")/dumpqk.cpp" \
  -I"$L/include" -I"$L/common" -I"$L/ggml/include" -I"$L/vendor" \
  -L"$L/build/bin" -lllama-common -lllama -lggml -lggml-base -Wl,-rpath,"$L/build/bin"
