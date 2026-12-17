#!/bin/bash
# sweep window 3: helper spin length; interleaved with CPU-only runs; A_new, 127 single-token decodes, place8k
cd ~/m1s5; mkdir -p out/sweep4
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
run() { # label gate up down spin_ms
  FWE_ENABLE=1 FWE_SHARE_GATE=$2 FWE_SHARE_UP=$3 FWE_SHARE_DOWN=$4 FWE_SPIN_MS=$5 FWE_TRACE=out/sweep4/$1.trace.csv \
    $R -m $M -f $P -o out/sweep4/$1 -n 128 -t 8 > out/sweep4/$1.log 2>&1
  echo "$1 g=$2 u=$3 d=$4 spin=$5: $(grep '^fwe_ref' out/sweep4/$1.log | sed 's/.*decodes//') $(grep -o 'helper sleeps [0-9]*' out/sweep4/$1.log)"
}
run dry1 0 0 0 200
run p070 0.070 0.085 0.070 200
run dry2 0 0 0 200
run p080 0.080 0.092 0.080 200
run dry3 0 0 0 200
run p090 0.090 0.100 0.090 200
run dry4 0 0 0 200
for f in p070 p080 p090; do echo "== $f"; grep -E "^  (role|ffn_)" out/sweep4/$f.log; done
cat /sys/module/xdma/parameters/poll_mode
