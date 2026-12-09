#!/bin/bash
# Batch 2: prose text (dump + sweep), then follow-ups on the code text: weight-norm-aware oracle,
# up-first at several keeps, and depth-shaped keep schedules (middle layers were most sensitive).
cd ~/lab/ffn-sparsity
mkdir -p dump_prose
W="FS_WNORM=wnorm.f32"
SH1="0.15@0-15+0.35@16-47+0.15@48-63"
SH2="0.25@0-15+0.5@16-47+0.25@48-63"
./run.sh prose.txt r_prose "oracle:0.5;oracle:0.35;oracle:0.25;oracle:0.15;oraclew:0.35;oraclew:0.25;up:0.5;up:0.35;gate:0.5;prev:0.75;prev:0.5;thresh:0.01;oracle:$SH1;up:$SH2" FS_DUMP=dump_prose $W
./run.sh code.txt r_code2 "oraclew:0.5;oraclew:0.35;oraclew:0.25;oraclew:0.15;up:0.75;up:0.35;up:0.25;oracle:$SH1;oraclew:$SH1;up:$SH2;gate:$SH2" $W
