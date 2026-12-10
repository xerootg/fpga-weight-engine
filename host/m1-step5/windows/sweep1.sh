#!/bin/bash
# sweep window 1: interleaved dry / per-role shares on A_new (127 single-token decodes), place8k
cd ~/m1s5; mkdir -p out/sweep1
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
run() { # label gate up down
  FWE_ENABLE=1 FWE_SHARE_GATE=$2 FWE_SHARE_UP=$3 FWE_SHARE_DOWN=$4 $R -m $M -f $P -o out/sweep1/$1 -n 128 -t 8 > out/sweep1/$1.log 2>&1
  echo "$1 g=$2 u=$3 d=$4: $(grep '^fwe_ref' out/sweep1/$1.log | sed 's/.*decodes//')  op_us: $(awk '/^  ffn_/{printf "%s=%s ", $1, $(NF-1)}' out/sweep1/$1.log)"
}
run dry1 0 0 0
run s068 0.060 0.070 0.060
run dry2 0 0 0
run s078 0.078 0.088 0.078
run dry3 0 0 0
run s098 0.095 0.105 0.095
run dry4 0 0 0
run s078b 0.078 0.088 0.078
