#!/bin/bash
# decode-once kernels for IQ4_XS + IQ3_XXS + IQ3_S (kcol-lib2, GGML_KCOL=7 GGML_KCOL_LOWBIT=1) vs IQ4_XS only vs stock
cd ~/llama.cpp
L=$HOME/lab/lookup/kcol-lib2
B="./build/bin/llama-bench -m $HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa 1 -t 8 -n 0 -o csv -ctk q8_0 -ctv q8_0"
for rep in 1 2; do for cfg in stock iq4 lowbit; do
  case $cfg in stock) E="";; iq4) E="LD_LIBRARY_PATH=$L GGML_KCOL=7";; lowbit) E="LD_LIBRARY_PATH=$L GGML_KCOL=7 GGML_KCOL_LOWBIT=1";; esac
  echo "== k2bench $rep $cfg $(date +%T) $(cut -d" " -f1-3 /proc/loadavg)"
  env $E GGML_OP_OFFLOAD_MIN_BATCH=100000 timeout 900 $B -d 1024 -r 2 -p 1,2,3,4,6,7,8 2>/dev/null | tail -n +2 | sed "s/^/$rep,$cfg,1024,/" >> ~/lab/lookup/pp_kcol2.csv
done; done
cd ~/lab/lookup
env LD_LIBRARY_PATH=$L GGML_KCOL=7 GGML_KCOL_LOWBIT=1 ./bench.sh k2_mtp_low 18 512 A_new,C_tests,D_prose,E_shell,E_tool --spec-type draft-mtp --spec-draft-n-max 2
env LD_LIBRARY_PATH=$L GGML_KCOL=7 GGML_KCOL_LOWBIT=1 ./bench.sh k2_mtp3_low 18 512 A_new,C_tests,E_shell,E_tool --spec-type draft-mtp --spec-draft-n-max 3
env LD_LIBRARY_PATH=$L GGML_KCOL=7 GGML_KCOL_LOWBIT=1 GGML_OP_OFFLOAD_MIN_BATCH=8 ./bench.sh k2_best_low 18 512 A_new,C_tests,E_tool --spec-type ngram-simple,draft-mtp --spec-ngram-simple-size-n 6 --spec-draft-n-max 2
env LD_LIBRARY_PATH=$L GGML_KCOL=7 GGML_KCOL_LOWBIT=1 GGML_OP_OFFLOAD_MIN_BATCH=8 ./bench.sh k2_best_low 18 2400 B_edit --spec-type ngram-simple,draft-mtp --spec-ngram-simple-size-n 6 --spec-draft-n-max 2
echo HOLDK2_DONE
