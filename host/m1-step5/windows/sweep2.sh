#!/bin/bash
# sweep window 1: interleaved dry / per-role shares on A_new (127 single-token decodes), place8k
cd ~/m1s5; mkdir -p out/sweep2
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
run() { # label gate up down
  FWE_ENABLE=1 FWE_SHARE_GATE=$2 FWE_SHARE_UP=$3 FWE_SHARE_DOWN=$4 $R -m $M -f $P -o out/sweep2/$1 -n 128 -t 8 > out/sweep2/$1.log 2>&1
  echo "$1 g=$2 u=$3 d=$4: $(grep '^fwe_ref' out/sweep2/$1.log | sed 's/.*decodes//')  "
}
run dry1 0 0 0
run h065 0.065 0.080 0.065
run dry2 0 0 0
run h075 0.075 0.088 0.075
run dry3 0 0 0
run h085 0.085 0.095 0.085
run dry4 0 0 0
run h075b 0.075 0.088 0.075
for f in h065 h075 h085; do echo "== $f"; grep -E "^  (role|ffn_)" out/sweep2/$f.log; done
