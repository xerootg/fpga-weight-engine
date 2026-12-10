#!/bin/bash
# T(K) dispatch and depth sweeps with llama-bench (one forward pass of K tokens after a depth-D prefill)
cd ~/llama.cpp
O=~/lab/lookup; B="./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa 1 -t 8 -n 0 -o csv"
# 1) which CPU matmul path: default (tiled k-quant kernel for >= 8 columns), tiled forced for every K, tiled off.
#    PCIe offload disabled so every K stays on the CPU.
for cfg in default force off; do
  case $cfg in default) E="";; force) E="GGML_CPU_TILED_MM_FORCE=1";; off) E="GGML_CPU_TILED_MM=0";; esac
  echo "== disp $cfg $(date +%T) $(cut -d' ' -f1-3 /proc/loadavg)"
  env $E GGML_OP_OFFLOAD_MIN_BATCH=100000 timeout 900 $B -ctk q8_0 -ctv q8_0 -d 1024 -r 2 -p 1,2,3,4,6,7,8,12,16,17,24,32 2>/dev/null | sed "s/^/$cfg,/" >> $O/pp_dispatch.csv
done
# 2) depth: K = 1..16 at 1k / 8k / 32k, f16 and q8_0 KV (default offload threshold)
for kv in f16 q8_0; do
  for d in 1024 8192 32768; do
    r=2; [ $d = 32768 ] && r=1
    echo "== depth $kv $d $(date +%T) $(cut -d' ' -f1-3 /proc/loadavg)"
    timeout 2400 $B -ctk $kv -ctv $kv -d $d -r $r -p 1,2,4,8,16 2>/dev/null | sed "s/^/$kv,/" >> $O/pp_depth.csv
  done
done
# 3) plain decode baselines (tg64 at depth 0 and 2k) for the 4.7 tok/s question
for ngl in 18 22; do for kv in q8_0 f16; do
  echo "== tg ngl$ngl $kv $(date +%T)"
  timeout 600 ./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl $ngl -fa 1 -t 8 -ctk $kv -ctv $kv -p 0 -n 64 -d 0,2048 -r 3 -o csv 2>/dev/null | sed "s/^/ngl$ngl,/" >> $O/tg_base.csv
done; done
echo HOLDT_DONE
