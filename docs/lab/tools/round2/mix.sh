#!/bin/bash
# Same UD-IQ4_XS type layout requantized from Q6_K without imatrix ("same"), and the same with every IQ3/IQ2
# tensor as Q3_K ("mapped"): do the slow grid kernels cost decode time, and what quality does dropping them cost?
cd ~/lab/round2; Q=./llama-gr/build/bin/llama-quantize; S=~/models/Qwen3.8-27B-UD-Q6_K.gguf; B=~/llama.cpp/build/bin
echo "# start $(date +%T) load $(cut -d" " -f1-3 /proc/loadavg)" >> mix.load
for v in same mapped; do
  [ -s models/mix-$v.gguf ] || timeout 2400 $Q --allow-requantize --tensor-type-file types_$v.txt $S models/mix-$v.gguf Q4_K 8 > mix_quant_$v.log 2>&1
done
echo "# quant done $(date +%T)" >> mix.load
for rep in 1 2; do for m in models/mix-same.gguf models/mix-mapped.gguf ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf; do
  timeout 900 $B/llama-bench -m $m -ngl 0 -fa 1 -p 1,2,3,4 -n 0 -r 2 -t 8 -o csv 2>/dev/null | tail -n +2 | sed "s/^/$rep,/" >> mix_tk.csv
  timeout 900 $B/llama-bench -m $m -ngl 18 -fa 1 -ctk q8_0 -ctv q8_0 -p 0 -n 32 -r 2 -t 8 -o csv 2>/dev/null | tail -n +2 | sed "s/^/$rep,/" >> mix_tg.csv
done; done
echo "# bench done $(date +%T)" >> mix.load
for v in same mapped; do for c in wiki16 code; do
  [ -s q6k-$c.kld ] && timeout 1500 $B/llama-perplexity -m models/mix-$v.gguf --kl-divergence-base q6k-$c.kld --kl-divergence -ngl 16 -fa on -t 8 -b 512 > kld_${c}_mix_$v.log 2>&1
done; done
grep -H -E "^Mean +KLD|^Same top p" kld_*_mix_*.log >> mix.load
echo "# end $(date +%T)" >> mix.load
