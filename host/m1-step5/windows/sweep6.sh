#!/bin/bash
# sweep window 6: what in an FPGA call slows the rest of the token (FWE_DIAG timing diagnostics; diag outputs invalid)
cd ~/m1s5; mkdir -p out/sweep6
R=/home/xero/m1s5/bin-hook/fwe_ref; M=/home/xero/models/Qwen3.8-27B-UD-IQ4_XS.gguf; P=/home/xero/m1s5/prompts/A_new.txt
run() { # label gate up down diag
  env FWE_ENABLE=1 FWE_SHARE_GATE=$2 FWE_SHARE_UP=$3 FWE_SHARE_DOWN=$4 FWE_SPIN_MS=200 FWE_HELPER_CPU=19 ${5:+FWE_DIAG=$5} \
    FWE_TRACE=out/sweep6/$1.trace.csv $R -m $M -f $P -o out/sweep6/$1 -n 128 -t 8 > out/sweep6/$1.log 2>&1
  echo "$1 g=$2 u=$3 d=$4 diag=$5: $(grep '^fwe_ref' out/sweep6/$1.log | sed 's/.*decodes//') $(grep -c FATAL out/sweep6/$1.log) fatal"
}
run dry1 0 0 0
run d_nodma 0.075 0.088 0.075 nodma
run dry2 0 0 0
run d_noengine 0.075 0.088 0.075 noengine
run dry3 0 0 0
run d_nopoll 0.075 0.088 0.075 nopoll
run dry4 0 0 0
run p075 0.075 0.088 0.075
run dry5 0 0 0
python3 - <<'PY'
import csv, re
for lab in ["dry1","d_nodma","dry2","d_noengine","dry3","d_nopoll","dry4","p075","dry5"]:
    try:
        rows=list(csv.DictReader(open(f"out/sweep6/{lab}.trace.csv")))
        tot=float(re.search(r"decodes ([0-9.]+) s", open(f"out/sweep6/{lab}.log").read()).group(1))*1000/127
    except Exception as e:
        print(lab, "n/a", e); continue
    n=len(rows)/118
    hooked=sum(int(r["cpu_ns"])+int(r["wait_ns"]) for r in rows)/1e6/n
    print(f"{lab:11s} per token: total {tot:7.2f} ms  hooked {hooked:6.2f} ms  rest {tot-hooked:7.2f} ms")
PY
