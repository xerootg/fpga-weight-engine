#!/bin/bash
# Round-2 llama-bench runs. Run inside the model lock. Each step logs the load average first.
# usage: macro.sh STEP...   steps: tk_threads hash8k hash32k place8k place32k placetk
cd ~/llama.cpp
B=./build/bin/llama-bench
M=~/models/Qwen3.8-27B-UD-IQ4_XS.gguf
MK=~/models/Qwen3.8-27B-UD-Q4_K_M.gguf
D=~/lab/round2/macro; mkdir -p $D
FFN='blk\.[0-9]+\.ffn_(gate|up|down)\.weight=CPU'
ld() { echo "# $1 start $(date +%T) load $(cut -d' ' -f1-3 /proc/loadavg); top: $(ps -eo pcpu,comm --sort=-pcpu | sed -n 2,3p | tr '\n' ' ')" >> $D/load.log; }
for s in "$@"; do
  ld $s
  case $s in
    tk_threads)   # CPU-only T(K) by thread count, IQ4_XS and Q4_K_M (repack on and off)
      timeout 1500 $B -m $M -ngl 0 -fa 1 -p 1,2,3,4,8,16 -n 0 -r 3 -t 8,12,16,20 -o csv > $D/tk_iq4xs.csv 2>$D/tk_iq4xs.err
      timeout 1500 $B -m $MK -ngl 0 -fa 1 -p 1,2,3,4,8,16 -n 0 -r 3 -t 8,16 --repack 1,0 -o csv > $D/tk_q4km.csv 2>$D/tk_q4km.err ;;
    hash8k)
      timeout 2700 $B -m $M -ngl 12 -fa 1 -d 8192 -p 0 -n 32 -r 3 -t 8,16 -ctk f16,q8_0 -ctv f16,q8_0 -o csv > $D/hash8k.csv 2>$D/hash8k.err ;;
    hash32k)
      timeout 2700 $B -m $M -ngl 12 -fa 1 -d 32768 -p 0 -n 32 -r 2 -t 8,16 -o csv > $D/hash32k.csv 2>$D/hash32k.err ;;
    place8k)      # every attention/SSM layer and its KV on the GPU, all FFN weights on the CPU
      timeout 2700 $B -m $M -ngl 99 -ot "$FFN" -fa 1 -d 0,8192 -p 0 -n 32 -r 3 -t 8,16 -ctk f16,q8_0 -ctv f16,q8_0 -o csv > $D/place8k.csv 2>$D/place8k.err ;;
    place32k_skipped)     # output head on the CPU and a small ubatch so the 32k KV fits in 6 GB
      timeout 2700 $B -m $M -ngl 99 -ot "$FFN;output\.weight=CPU" -ub 128 -fa 1 -d 32768 -p 0 -n 32 -r 2 -t 8,16 -ctk q8_0 -ctv q8_0 -o csv > $D/place32k.csv 2>$D/place32k.err ;;
    place8kb)     # place8k OOMed at 8k with the output head on the GPU: small ubatch; and output head on the CPU
      timeout 2700 $B -m $M -ngl 99 -ot "$FFN" -ub 128 -fa 1 -d 0,8192 -p 0 -n 32 -r 3 -t 8,16 -ctk f16,q8_0 -ctv f16,q8_0 -o csv > $D/place8kb.csv 2>$D/place8kb.err
      timeout 2700 $B -m $M -ngl 99 -ot "$FFN;output\.weight=CPU" -fa 1 -d 0,8192 -p 0 -n 32 -r 3 -t 8 -ctk q8_0 -ctv q8_0 -o csv > $D/place8kc.csv 2>$D/place8kc.err ;;
    placetk_skipped)      # T(K) for the GPU-attention placement
      timeout 1500 $B -m $M -ngl 99 -ot "$FFN" -fa 1 -d 1024 -p 1,2,3,4,5,6,8,12,16 -n 0 -r 3 -t 8 -ctk q8_0 -ctv q8_0 -o csv > $D/placetk.csv 2>$D/placetk.err ;;
  esac
  ld "$s end"
done
