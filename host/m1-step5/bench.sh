#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# llama-bench with the lab's place8k placement (every layer on the GPU, IQ4_XS model, ffn_gate/up/down weights on
# the CPU), q8_0 KV (f16 KV runs out of VRAM at depth 8192 on the 6 GB RTX 3050), 8 threads, decode only.
# Usage: bench.sh <llama.cpp build bin dir> <label> [reps] [n_gen]     (env is passed through, e.g. FWE_*)
set -u
BIN=$1; LABEL=$2; REPS=${3:-5}; NGEN=${4:-64}
LOGDIR=${LOGDIR:-$HOME/m1s5/logs}
M=${MODEL:-$HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf}
FFN='blk\.[0-9]+\.ffn_(gate|up|down)\.weight=CPU'
mkdir -p "$LOGDIR"
echo "# $(date -u +%FT%TZ) bench $LABEL bin=$BIN env: $(env | grep -E '^(FWE_|GGML_)' | tr '\n' ' ')" > "$LOGDIR/$LABEL.bench.err"
"$BIN/llama-bench" -m "$M" -ngl 99 -ot "$FFN" -fa 1 -ctk q8_0 -ctv q8_0 -t 8 -d 0,8192 -p 0 -n "$NGEN" -r "$REPS" \
    -o json > "$LOGDIR/$LABEL.bench.json" 2>> "$LOGDIR/$LABEL.bench.err"
rc=$?
python3 - "$LOGDIR/$LABEL.bench.json" <<'EOF'
import json, sys
for r in json.load(open(sys.argv[1])):
    print(f"depth {r['n_depth']:5d}  n_gen {r['n_gen']}  {r['avg_ts']:.3f} +- {r['stddev_ts']:.3f} t/s  samples {['%.3f' % s for s in r['samples_ts']]}")
EOF
exit $rc
