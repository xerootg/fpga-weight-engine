#!/bin/bash
# Batch 6: TEAL-style input sparsity. x-sparsity on the FFN input (skips gate/up input columns) alone and
# combined with |a| sparsity on the ffn_down input: every decision uses values known at matmul time.
cd ~/lab/ffn-sparsity
C="none:1:all:0.75;none:1:all:0.5;none:1:all:0.35;none:1:all:0.25;oracle:0.5:all:0.5;oracle:0.35:all:0.5;oracle:0.5:all:0.35;oracle:0.35:all:0.35"
./run.sh code.txt r_code6 "$C"
./run.sh prose.txt r_prose6 "$C"
