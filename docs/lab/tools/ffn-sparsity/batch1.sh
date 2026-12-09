#!/bin/bash
# Batch 1: calibration dump (train text) and full policy sweep on the code text (with dump).
cd ~/lab/ffn-sparsity
mkdir -p dump_train dump_code dump_prose
G=""; for s in 0 8 16 24 32 40 48 56; do G="$G;oracle:0.25:$s-$((s+7))"; done
SWEEP="oracle:0.75;oracle:0.5;oracle:0.35;oracle:0.25;oracle:0.15;oracle:0.1;gate:0.75;gate:0.5;gate:0.35;gate:0.25;up:0.5;prev:0.9;prev:0.75;prev:0.5;random:0.9;random:0.75;thresh:0.01;thresh:0.05;thresh:0.1$G"
./run.sh train.txt r_train "oracle:0.5" FS_DUMP=dump_train
./run.sh code.txt r_code "$SWEEP" FS_DUMP=dump_code
