#!/bin/bash
# P2 retry at 32k: smaller ubatch so the GPU compute buffer fits next to the attention weights and the 32k KV
cd ~/llama.cpp
for ub in 128 64; do
  echo "== p2b ub$ub $(date +%T)"
  timeout 1800 ./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -fa 1 -t 8 -n 0 -o csv -ngl 99 -ot "ffn_=CPU;output\.weight=CPU" -ctk q8_0 -ctv q8_0 -b $ub -ub $ub -d 32768 -r 1 -p 1,2,4,8,16 2>>~/lab/lookup/logs/holdP2.err | sed "s/^/q8_0_ub$ub,/" >> ~/lab/lookup/pp_p2.csv
  grep -q "q8_0_ub$ub,\"" ~/lab/lookup/pp_p2.csv && break
done
timeout 900 ./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -fa 1 -t 8 -ngl 99 -ot "ffn_=CPU;output\.weight=CPU" -ctk q8_0 -ctv q8_0 -b 128 -ub 128 -p 0 -n 32 -d 0,2048,32768 -r 2 -o csv 2>>~/lab/lookup/logs/holdP2.err | sed "s/^/p2ub128,/" >> ~/lab/lookup/tg_base.csv
echo HOLDP2B_DONE
