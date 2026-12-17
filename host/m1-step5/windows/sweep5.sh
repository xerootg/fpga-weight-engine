#!/bin/bash
# sweep window 5: cost of the helper thread itself (near-zero share), helper pinned to an E-core, spin length
cd ~/m1s5; mkdir -p out/sweep5
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
run() { # label gate up down spin_ms helper_cpu
  FWE_ENABLE=1 FWE_SHARE_GATE=$2 FWE_SHARE_UP=$3 FWE_SHARE_DOWN=$4 FWE_SPIN_MS=$5 FWE_HELPER_CPU=$6 FWE_TRACE=out/sweep5/$1.trace.csv \
    $R -m $M -f $P -o out/sweep5/$1 -n 128 -t 8 > out/sweep5/$1.log 2>&1
  echo "$1 g=$2 u=$3 d=$4 spin=$5 cpu=$6: $(grep '^fwe_ref' out/sweep5/$1.log | sed 's/.*decodes//') $(grep -o 'helper sleeps [0-9]*' out/sweep5/$1.log)"
}
run dry1 0 0 0 200 -1
run z_free 0.004 0.004 0.004 200 -1
run dry2 0 0 0 200 -1
run z_e19 0.004 0.004 0.004 200 19
run dry3 0 0 0 200 -1
run p075_e19 0.075 0.088 0.075 200 19
run dry4 0 0 0 200 -1
run p075_e19_s1 0.075 0.088 0.075 1 19
run dry5 0 0 0 200 -1
for f in z_free z_e19 p075_e19 p075_e19_s1; do echo "== $f"; grep -E "^  (role|ffn_)" out/sweep5/$f.log; done
