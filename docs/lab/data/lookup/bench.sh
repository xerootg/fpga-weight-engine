#!/bin/bash
# usage: bench.sh TAG NGL NPRED PROMPTS|all [llama-server args...]
# Starts llama-server (IQ4_XS), runs the prompt suite, stops the server by PID. Run inside the lock.
TAG=$1; NGL=$2; NPRED=$3; PR=$4; shift 4
D=$HOME/lab/lookup; PORT=18$((RANDOM % 900 + 100))
cd ~/llama.cpp
# record other CPU load (other jobs on the box perturb decode timing)
{ echo "start $(date +%T) $(cut -d' ' -f1-3 /proc/loadavg)"; ps -eo pcpu,comm --sort=-pcpu | sed -n 2,4p; } > $D/logs/$TAG.load
LLAMA_TRACE=1 ./build/bin/llama-server -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl $NGL -fa on -ctk q8_0 -ctv q8_0 \
  -c 8192 -t 8 -np 1 --host 127.0.0.1 --port $PORT -lv 4 "$@" > $D/logs/$TAG.log 2>&1 &
SP=$!
ok=0
for i in $(seq 1 150); do curl -s localhost:$PORT/health | grep -q ok && { ok=1; break; }; kill -0 $SP 2>/dev/null || break; sleep 2; done
if [ $ok = 1 ]; then
  P=""; [ "$PR" != all ] && P=$PR
  python3 $D/client.py $PORT $TAG $D/out $NPRED $P | tee -a $D/results.csv
else echo "$TAG,SERVER_FAILED" | tee -a $D/results.csv; tail -5 $D/logs/$TAG.log; fi
{ echo "end $(date +%T) $(cut -d' ' -f1-3 /proc/loadavg)"; ps -eo pcpu,comm --sort=-pcpu | sed -n 2,4p; } >> $D/logs/$TAG.load
kill $SP 2>/dev/null; wait $SP 2>/dev/null
