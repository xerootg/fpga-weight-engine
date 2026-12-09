#!/bin/bash
# Batch 4: gate-sign sparsity and the ReLU what-if, on both texts; low-rank sign prediction (PCA factors).
cd ~/lab/ffn-sparsity
./run.sh code.txt r_code4 "gpos:0;gpos:-0.25;gpos:-0.5;relu:0;lrpos:0;lrpos:-0.25" FS_LOWRANK=lr_pca128.bin
./run.sh prose.txt r_prose4 "gpos:0;gpos:-0.5;relu:0;up:0.75;oracle:0.75" FS_WNORM=wnorm.f32
