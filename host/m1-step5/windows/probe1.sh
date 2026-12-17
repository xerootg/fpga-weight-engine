#!/bin/bash
# probe window 1: dry (share 0, timing only) and share 0.11 on A_new, place8k
cd ~/m1s5; mkdir -p out/probe1
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
FWE_ENABLE=1 FWE_SHARE=0 $R -m $M -f $P -o out/probe1/dry -n 128 -t 8 > out/probe1/dry.log 2>&1
FWE_ENABLE=1 FWE_SHARE=0.11 FWE_TRACE=out/probe1/s11.trace.csv $R -m $M -f $P -o out/probe1/s11 -n 128 -t 8 > out/probe1/s11.log 2>&1
for f in dry s11; do echo "== $f"; grep -E "^fwe_hook|^  (role|ffn_|verify)|^fwe_ref|FATAL" out/probe1/$f.log; done
