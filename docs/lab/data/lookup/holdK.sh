#!/bin/bash
# decode-once IQ4_XS kernel (GGML_KCOL, private libggml-cpu in kcol-lib/) vs stock
cd ~/llama.cpp
L=$HOME/lab/lookup/kcol-lib
B="./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa 1 -t 8 -n 0 -o csv -ctk q8_0 -ctv q8_0"
for rep in 1 2; do for cfg in stock kcol libonly; do
  case $cfg in stock) E="";; kcol) E="LD_LIBRARY_PATH=$L GGML_KCOL=16";; libonly) E="LD_LIBRARY_PATH=$L";; esac
  echo "== kbench $rep $cfg $(date +%T) $(cut -d" " -f1-3 /proc/loadavg)"
  env $E GGML_OP_OFFLOAD_MIN_BATCH=100000 timeout 900 $B -d 1024 -r 2 -p 1,2,3,4,6,8,12,16 2>/dev/null | tail -n +2 | sed "s/^/$rep,$cfg,1024,/" >> ~/lab/lookup/pp_kcol.csv
done; done
for cfg in stock kcol; do
  case $cfg in stock) E="";; kcol) E="LD_LIBRARY_PATH=$L GGML_KCOL=16";; esac
  echo "== kbench8k $cfg $(date +%T)"
  env $E GGML_OP_OFFLOAD_MIN_BATCH=100000 timeout 900 $B -d 8192 -r 2 -p 1,2,3,4,8,16 2>/dev/null | tail -n +2 | sed "s/^/1,$cfg,8192,/" >> ~/lab/lookup/pp_kcol.csv
done
cd ~/lab/lookup
P=A_new,C_tests,D_prose,E_shell,E_tool
./bench.sh k_plain 18 512 $P
./bench.sh k_mtp 18 512 $P --spec-type draft-mtp --spec-draft-n-max 2
env LD_LIBRARY_PATH=$L GGML_KCOL=16 ./bench.sh k_mtp_kcol 18 512 $P --spec-type draft-mtp --spec-draft-n-max 2
env LD_LIBRARY_PATH=$L GGML_KCOL=16 ./bench.sh k_mtp3_kcol 18 512 $P --spec-type draft-mtp --spec-draft-n-max 3
env LD_LIBRARY_PATH=$L GGML_KCOL=16 GGML_OP_OFFLOAD_MIN_BATCH=17 ./bench.sh k_best_kcol 18 2400 A_new,B_edit,C_tests --spec-type ngram-simple,draft-mtp --spec-ngram-simple-size-n 6 --spec-draft-n-max 2
echo HOLDK_DONE
