#!/bin/bash
# Pure Q4_K requant (from the Q6_K file) so every big matmul can use the AVX2 repack GEMM; then T(K) and KLD.
# Run inside the lock.
cd ~/lab/round2; L=~/llama.cpp/build/bin; Q=~/lab/round2/models/q4k-pure.gguf
echo "# start $(date +%T) load $(cut -d" " -f1-3 /proc/loadavg)" >> q4k.load
[ -s $Q ] || timeout 3000 ./llama-gr/build/bin/llama-quantize --allow-requantize --pure ~/models/Qwen3.8-27B-UD-Q6_K.gguf $Q Q4_K 8 > q4k_quant.log 2>&1
echo "# quant done $(date +%T) load $(cut -d" " -f1-3 /proc/loadavg)" >> q4k.load
cd ~/llama.cpp
for rep in 1 2; do
  timeout 1500 $L/llama-bench -m $Q -ngl 0 -fa 1 -p 1,2,3,4,5,6,8 -n 0 -r 2 -t 8,16 --repack 1,0 -o csv 2>/dev/null | tail -n +2 | sed "s/^/$rep,/" >> ~/lab/round2/q4k_tk.csv
  timeout 1500 $L/llama-bench -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 0 -fa 1 -p 1,2,3,4,5,6,8 -n 0 -r 2 -t 8,16 -o csv 2>/dev/null | tail -n +2 | sed "s/^/$rep,/" >> ~/lab/round2/iq4xs_tk_ngl0.csv
done
echo "# bench done $(date +%T) load $(cut -d" " -f1-3 /proc/loadavg)" >> ~/lab/round2/q4k.load
[ -s ~/lab/round2/q6k-wiki16.kld ] && timeout 1500 $L/llama-perplexity -m $Q --kl-divergence-base ~/lab/round2/q6k-wiki16.kld --kl-divergence -ngl 20 -fa on -t 8 -b 512 > ~/lab/round2/q4k_kld.log 2>&1
echo "# end $(date +%T)" >> ~/lab/round2/q4k.load
