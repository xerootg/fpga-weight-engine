#!/bin/bash
# Batch 5: human-written text (a wikitext-2 test slice) so sparsity KLD can be set beside the quant KLD table
# (that table was measured on wikitext-2 against Q6_K).
cd ~/lab/ffn-sparsity
[ -f wiki.txt ] || head -c 60000 ~/kld/wiki.test.raw | tail -c 2600 > wiki.txt
./run.sh wiki.txt r_wiki "oracle:0.75;oracle:0.5;oracle:0.35;oracle:0.25;up:0.75;up:0.5;gate:0.5;gpos:0;prev:0.75;oracle:0.15@0-15+0.35@16-47+0.15@48-63" FS_SKIP=8
