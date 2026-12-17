#!/bin/bash
# P2: T(K) at depth with the attention + DeltaNet weights and the KV cache on the GPU, FFNs (and lm_head) on the CPU
cd ~/llama.cpp
B="./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -fa 1 -t 8 -n 0 -o csv"
for kv in q8_0 f16; do for d in 1024 8192 32768; do
  r=2; [ $d = 32768 ] && r=1
  echo "== p2 $kv $d $(date +%T) $(cut -d" " -f1-3 /proc/loadavg)"
  timeout 1800 $B -ngl 99 -ot "ffn_=CPU;output\.weight=CPU" -ctk $kv -ctv $kv -d $d -r $r -p 1,2,4,8,16 2>>~/lab/lookup/logs/holdP2.err | sed "s/^/$kv,/" >> ~/lab/lookup/pp_p2.csv
done; done
# plain decode with that placement at depth 0 / 2k / 32k
echo "== p2 tg $(date +%T)"
timeout 900 ./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -fa 1 -t 8 -ngl 99 -ot "ffn_=CPU;output\.weight=CPU" -ctk q8_0 -ctv q8_0 -p 0 -n 32 -d 0,2048,32768 -r 2 -o csv 2>>~/lab/lookup/logs/holdP2.err | sed "s/^/p2,/" >> ~/lab/lookup/tg_base.csv
echo HOLDP2_DONE
