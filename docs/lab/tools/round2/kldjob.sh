#!/bin/bash
# ffn-sparsity round 2: KLD of sparse IQ4_XS against Q6_K logits, wikitext and human-written code, same tokens.
# usage: kldjob.sh base|runs   (each inside the model lock)
cd ~/lab/round2; B=~/llama.cpp/build/bin; MQ6=~/models/Qwen3.8-27B-UD-Q6_K.gguf; M4=~/models/Qwen3.8-27B-UD-IQ4_XS.gguf
CH=16
echo "# $1 start $(date +%T) load $(cut -d" " -f1-3 /proc/loadavg)" >> kld.load
case $1 in
  base)   # Q6_K logits on the code corpus and on the first 16 chunks of wikitext-2 (KLD mode ignores --chunks, so the base sets the length)
    timeout 1800 $B/llama-perplexity -m $MQ6 -f code_human.txt --kl-divergence-base q6k-code.kld -c 512 -b 512 --chunks $CH -ngl 12 -fa on -t 8 > kld_base_code.log 2>&1
    timeout 1800 $B/llama-perplexity -m $MQ6 -f ~/kld/wiki.test.raw --kl-divergence-base q6k-wiki16.kld -c 512 -b 512 --chunks $CH -ngl 12 -fa on -t 8 > kld_base_wiki.log 2>&1 ;;
  runs)
    # pure-Q4_K requant against the same 16-chunk Q6_K wiki base (GPU-assisted, fast)
    timeout 1500 $B/llama-perplexity -m ~/lab/round2/models/q4k-pure.gguf --kl-divergence-base q6k-wiki16.kld --kl-divergence -ngl 14 -fa on -t 8 -b 512 > kld_wiki_q4kpure.log 2>&1
    timeout 1500 $B/llama-perplexity -m $M4 --kl-divergence-base q6k-wiki16.kld --kl-divergence -ngl 18 -fa on -t 8 -b 512 > kld_wiki_iq4xs_gpu.log 2>&1
    timeout 1500 $B/llama-perplexity -m ~/lab/round2/models/q4k-pure.gguf --kl-divergence-base q6k-code.kld --kl-divergence -ngl 14 -fa on -t 8 -b 512 > kld_code_q4kpure.log 2>&1
    timeout 1500 $B/llama-perplexity -m $M4 --kl-divergence-base q6k-code.kld --kl-divergence -ngl 18 -fa on -t 8 -b 512 > kld_code_iq4xs_gpu.log 2>&1
    grep -H -E "^Mean +KLD|^Same top p" kld_*_q4kpure.log kld_*_iq4xs_gpu.log >> kld.load
    for corp in code wiki; do
      [ $corp = code ] && KB=q6k-code.kld || KB=q6k-wiki16.kld
      for cfg in dense 0.6:0.8:0.8 0.4:0.7:0.7; do
        E=""; [ $cfg != dense ] && IFS=: read a x t <<< "$cfg" && E="FS_A=$a FS_X=$x FS_ATTN=$t"
        echo "== $corp $cfg $(date +%T) $(cut -d" " -f1-3 /proc/loadavg)" >> kld.load
        env CUDA_VISIBLE_DEVICES= $E timeout 2400 ./ppl_sparse -m $M4 --kl-divergence-base $KB --kl-divergence -c 512 -b 512 --chunks $CH -ngl 0 -t 16 > kld_${corp}_${cfg//:/_}.log 2>&1
        grep -E "^Mean +KLD|^Same top p|^Mean PPL" kld_${corp}_${cfg//:/_}.log >> kld.load
      done
    done ;;
esac
echo "# $1 end $(date +%T)" >> kld.load
