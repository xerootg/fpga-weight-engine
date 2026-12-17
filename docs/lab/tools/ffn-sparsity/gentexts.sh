#!/bin/bash
# Generate greedy model outputs for three prompts; the prompt+output token streams are later
# teacher-forced through the sparsity tool, so measurements reflect the model's own decoding.
set -e
PORT=18431
cd ~/lab/ffn-sparsity
~/llama.cpp/build/bin/llama-server -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 18 -fa on -c 4096 -t 8 \
  --host 127.0.0.1 --port $PORT > srv-gen.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null; wait $PID 2>/dev/null' EXIT
for i in $(seq 1 150); do curl -s localhost:$PORT/health | grep -q ok && break; sleep 2; done
gen() { # name prompt
  python3 - "$1" "$2" $PORT <<'PY'
import json,sys,urllib.request
name,prompt,port=sys.argv[1],sys.argv[2],sys.argv[3]
full="<|im_start|>user\n"+prompt+"<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
req=urllib.request.Request(f"http://127.0.0.1:{port}/completion",data=json.dumps({"prompt":full,"n_predict":480,"temperature":0,"cache_prompt":False}).encode(),headers={"Content-Type":"application/json"})
d=json.load(urllib.request.urlopen(req,timeout=900))
open(name+".txt","w").write(full+d["content"])
print(name, d["timings"]["predicted_per_second"], len(d["content"]))
PY
}
gen code  "Write a Python module implementing a thread-safe LRU cache class with get, put, and a decorator, plus pytest unit tests."
gen prose "Explain to a curious teenager how a refrigerator moves heat out of its inside, and why the back of it feels warm. Use plain language."
gen train "Write a short history of the bicycle, then write a C function that parses one line of a CSV file into fields, handling quoted fields."
