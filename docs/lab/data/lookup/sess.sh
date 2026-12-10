#!/bin/bash
# usage: sess.sh TAG [llama-server args...]  -> server (IQ4_XS, ngl 18, same layout as the lookup lab), agent session
TAG=$1; shift
D=$HOME/lab/lookup; PORT=18$((RANDOM % 900 + 100))
cd ~/llama.cpp
{ echo "start $(date +%T) $(cut -d' ' -f1-3 /proc/loadavg)"; } > $D/logs/$TAG.load
LLAMA_TRACE=1 ./build/bin/llama-server -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa on -ctk q8_0 -ctv q8_0 \
  -c 16384 -t 8 -np 1 --host 127.0.0.1 --port $PORT -lv 4 "$@" > $D/logs/$TAG.log 2>&1 &
SP=$!
ok=0
for i in $(seq 1 150); do curl -s localhost:$PORT/health | grep -q ok && { ok=1; break; }; kill -0 $SP 2>/dev/null || break; sleep 2; done
if [ $ok = 1 ]; then python3 $D/agent_session.py $PORT $TAG $D/agent.csv $D/prompts
else echo "$TAG,SERVER_FAILED" | tee -a $D/agent.csv; tail -5 $D/logs/$TAG.log; fi
echo "end $(date +%T) $(cut -d' ' -f1-3 /proc/loadavg)" >> $D/logs/$TAG.load
kill $SP 2>/dev/null; wait $SP 2>/dev/null
