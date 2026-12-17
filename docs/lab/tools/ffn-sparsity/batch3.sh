#!/bin/bash
# Batch 3: end-to-end quality with low-rank (Deja Vu style) predictors, factors from the calibration text.
# usage: batch3.sh FACTORFILE TAG
cd ~/lab/ffn-sparsity
./run.sh code.txt "r_code_$2" "lr:0.75;lr:0.5;lr:0.35;lrg:0.5;lr:0.25@0-15+0.5@16-47+0.25@48-63" FS_LOWRANK="$1"
