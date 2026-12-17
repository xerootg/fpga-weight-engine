#!/bin/bash
# Batch 7: long calibration (about 24k wikitext tokens, disjoint from wiki.txt) for the low-rank predictor
# question: accumulate x x^T for layers 8,24,40,56.
cd ~/lab/ffn-sparsity
mkdir -p cov_wiki
[ -f wikical.txt ] || head -c 200000 ~/kld/wiki.test.raw | tail -c 100000 > wikical.txt
env FS_COV=cov_wiki FS_COVLAYERS=8,24,40,56 FS_MAXTOK=30000 CUDA_VISIBLE_DEVICES= OMP_NUM_THREADS=12 \
  ./ffnsparse -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -f wikical.txt -c 2048 -b 2048 -ub 512 -t 12 -ngl 0 \
  --no-op-offload 2> cov_wiki.log
