#!/bin/bash
# M1 step 5 measurement, replicate (measure3): longer warm-up, other rotation; llama-bench place8k, depth 0 and 8192, 5 x 64 tokens per invocation.
# B = stock fork main 2f7ea8b0b (llama-base), F = hook build with the FPGA (gate 8.5 %, up 9.5 %, down 8.5 %),
# H = hook build with the hook off. Three rounds in rotated order after a warm-up past the PL2 window.
cd ~/m1s5
F=~/m1s5/fwe/host/m1-step5
B=/home/xero/m1s5/llama-base/build/bin; HK=/home/xero/m1s5/llama-hook/build/bin
echo "poll_mode $(cat /sys/module/xdma/parameters/poll_mode); llama-hook $(git -C ~/m1s5/llama-hook rev-parse --short HEAD) clean=$(git -C ~/m1s5/llama-hook status --short | wc -l)"
run() { # config round
  case $1 in
    B) bash $F/bench.sh $B r_B_$2 5 64 ;;
    F) env FWE_ENABLE=1 FWE_SHARE_GATE=0.085 FWE_SHARE_UP=0.095 FWE_SHARE_DOWN=0.085 bash $F/bench.sh $HK r_F_$2 5 64 ;;
    H) bash $F/bench.sh $HK r_H_$2 5 64 ;;
  esac | sed "s/^/$1$2 /"
}
bash $F/bench.sh $B r_warmup 5 64 | sed "s/^/warmup /"
for c in H F B; do run $c 1; done
for c in B H F; do run $c 2; done
for c in F B H; do run $c 3; done
grep -h "^  ffn_\|^fwe_hook summary" logs/r_F_*.bench.err
