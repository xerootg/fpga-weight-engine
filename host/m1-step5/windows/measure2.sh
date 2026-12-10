#!/bin/bash
# Interrupt-mode data point (xdma poll_mode=0, the driver default): same F and H as measure1, depth 0 only.
cd ~/m1s5
HK=/home/xero/m1s5/llama-hook/build/bin
echo "poll_mode $(cat /sys/module/xdma/parameters/poll_mode)"
b() { # label reps [env...]
  local l=$1 r=$2; shift 2
  env "$@" /home/xero/m1s5/llama-hook/build/bin/llama-bench -m /home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 99 \
    -ot 'blk\.[0-9]+\.ffn_(gate|up|down)\.weight=CPU' -fa 1 -ctk q8_0 -ctv q8_0 -t 8 -d 0 -p 0 -n 64 -r $r -o json \
    > logs/$l.bench.json 2> logs/$l.bench.err
  python3 -c "import json,sys; r=json.load(open('logs/$l.bench.json'))[0]; print('$l', '%.3f +- %.3f' % (r['avg_ts'], r['stddev_ts']), ['%.3f' % s for s in r['samples_ts']])"
}
b i_warmup 3
b i_H_1 5
b i_F_1 5 FWE_ENABLE=1 FWE_SHARE_GATE=0.085 FWE_SHARE_UP=0.095 FWE_SHARE_DOWN=0.085
b i_H_2 5
b i_F_2 5 FWE_ENABLE=1 FWE_SHARE_GATE=0.085 FWE_SHARE_UP=0.095 FWE_SHARE_DOWN=0.085
grep -h "WARNING\|^  ffn_" logs/i_F_*.bench.err
