#!/bin/bash
# sweep window 7: inline design (thread 0 drives the card, no helper), xdma poll_mode=1; dry0 is a warm-up past PL2
cd ~/m1s5; mkdir -p out/sweep7
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
run() { # label gate up down
  env FWE_ENABLE=1 FWE_SHARE_GATE=$2 FWE_SHARE_UP=$3 FWE_SHARE_DOWN=$4 FWE_TRACE=out/sweep7/$1.trace.csv \
    $R -m $M -f $P -o out/sweep7/$1 -n 128 -t 8 > out/sweep7/$1.log 2>&1
  echo "$1 g=$2 u=$3 d=$4: $(grep '^fwe_ref' out/sweep7/$1.log | sed 's/.*decodes//') $(grep -c FATAL out/sweep7/$1.log) fatal"
}
echo "poll_mode $(cat /sys/module/xdma/parameters/poll_mode)"
run dry0 0 0 0
run dry1 0 0 0
run i070 0.070 0.080 0.070
run dry2 0 0 0
run i085 0.085 0.095 0.085
run dry3 0 0 0
run i100 0.100 0.110 0.100
run dry4 0 0 0
run i085b 0.085 0.095 0.085
run dry5 0 0 0
for f in i070 i085 i100; do echo "== $f"; grep -E "^  (role|ffn_)" out/sweep7/$f.log; done
python3 - <<'PY'
import csv, re
for lab in ["dry0","dry1","i070","dry2","i085","dry3","i100","dry4","i085b","dry5"]:
    rows=list(csv.DictReader(open(f"out/sweep7/{lab}.trace.csv")))
    tot=float(re.search(r"decodes ([0-9.]+) s", open(f"out/sweep7/{lab}.log").read()).group(1))*1000/127
    n=len(rows)/118
    hooked=sum(int(r["cpu_ns"])+int(r["wait_ns"]) for r in rows)/1e6/n
    print(f"{lab:7s} per token: total {tot:7.2f} ms  hooked {hooked:6.2f} ms  rest {tot-hooked:7.2f} ms")
PY
