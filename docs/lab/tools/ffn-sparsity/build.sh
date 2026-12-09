#!/bin/bash
# Build ffnsparse out of tree against an already built llama.cpp (LLAMA=~/llama.cpp).
set -e
L=${LLAMA:-$HOME/llama.cpp}
g++ -O2 -march=native -fopenmp -std=c++17 -I$L/include -I$L/common -I$L/ggml/include -I$L/vendor \
  ffnsparse.cpp -o ffnsparse.new -L$L/build/bin -lllama-common -lllama -lggml -lggml-base -Wl,-rpath,$L/build/bin
mv ffnsparse.new ffnsparse   # atomic replace: a queued or running batch keeps a consistent binary
