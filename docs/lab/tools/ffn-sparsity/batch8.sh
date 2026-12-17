#!/bin/bash
# Batch 8: whole-block input sparsity (TEAL style) frontier: a (down input), x (gate/up input), attention input.
cd ~/lab/ffn-sparsity
C="none:1:all:1:0.75;none:1:all:1:0.5;oracle:0.5:all:0.75;oracle:0.6:all:0.8:0.8;oracle:0.5:all:0.75:0.75;oracle:0.4:all:0.7:0.7;oracle:0.7:all:0.9:0.9"
./run.sh code.txt r_code8 "$C"
./run.sh wiki.txt r_wiki8 "$C;none:1:all:0.75;none:1:all:0.5" FS_SKIP=8
