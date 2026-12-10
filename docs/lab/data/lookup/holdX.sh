#!/bin/bash
# LLAMA_SPEC_EXACT: does it remove the MTP near-tie flips (A_new, D_prose), and what does it cost
cd ~/lab/lookup
./bench.sh x_plain 18 512 A_new,D_prose
./bench.sh x_mtp 18 512 A_new,D_prose --spec-type draft-mtp --spec-draft-n-max 2
env LLAMA_SPEC_EXACT=1 LLAMA_PREFILL_ISOLATE=1 ./bench.sh x_mtp_exact 18 512 A_new,D_prose --spec-type draft-mtp --spec-draft-n-max 2
echo HOLDX_DONE
# dispatch repeat, interleaved (the first default sweep looked loaded), CPU only (no PCIe offload)
cd ~/llama.cpp
B="./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa 1 -t 8 -n 0 -o csv -ctk q8_0 -ctv q8_0 -d 1024"
for rep in 1 2; do for cfg in default force off; do
  case $cfg in default) E="";; force) E="GGML_CPU_TILED_MM_FORCE=1";; off) E="GGML_CPU_TILED_MM=0";; esac
  echo "== disp2 $rep $cfg $(date +%T) $(cut -d" " -f1-3 /proc/loadavg)"
  env $E GGML_OP_OFFLOAD_MIN_BATCH=100000 timeout 900 $B -r 2 -p 1,2,4,6,7,8,16,24 2>/dev/null | tail -n +2 | sed "s/^/$rep,$cfg,/" >> ~/lab/lookup/pp_dispatch2.csv
done; done
# per-node CPU profile at K = 1, 4, 16, tiled forced vs off (thread-0 wall time per node)
for cfg in force off; do for K in 1 4 16; do
  case $cfg in force) E="GGML_CPU_TILED_MM_FORCE=1";; off) E="GGML_CPU_TILED_MM=0";; esac
  rm -f /tmp/prof_$cfg$K.tsv
  env $E GGML_OP_OFFLOAD_MIN_BATCH=100000 GGML_CPU_NODE_PROFILE=/tmp/prof_$cfg$K.tsv timeout 300 ./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa 1 -t 8 -n 0 -ctk q8_0 -ctv q8_0 -d 0 -r 1 -p $K >/dev/null 2>&1
  mv /tmp/prof_$cfg$K.tsv ~/lab/lookup/prof_$cfg$K.tsv
done; done
echo HOLDX2_DONE
