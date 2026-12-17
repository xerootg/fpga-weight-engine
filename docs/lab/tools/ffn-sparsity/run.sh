#!/bin/bash
# usage: run.sh TEXT OUTPREFIX "CONFIGS" [extra env...]   (run inside the systemd-run/flock wrapper)
# CPU only (no GPU devices) so activations live in host memory and can be edited in place.
cd ~/lab/ffn-sparsity
TEXT=$1; OUT=$2; CONF=$3; shift 3
env "$@" FS_CONFIGS="$CONF" FS_OUT="$OUT" CUDA_VISIBLE_DEVICES= OMP_NUM_THREADS=12 \
  ./ffnsparse -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -f "$TEXT" -c ${CTX:-2048} -b 2048 -ub 512 -t 12 -ngl 0 \
  --no-op-offload 2> "$OUT.log"
