#!/bin/bash
# Start a plain llama-server (CPU only, tokenizer use), tokenize the Python stdlib, stop it.
D=$HOME/lab/lookup; PORT=18$((RANDOM % 900 + 100))
~/llama.cpp/build/bin/llama-server -m ~/models/Qwen3.8-27B-UD-IQ4_XS.gguf -ngl 0 -c 512 -t 4 --host 127.0.0.1 --port $PORT > $D/logs/tok.log 2>&1 &
SP=$!
for i in $(seq 1 150); do curl -s localhost:$PORT/health | grep -q ok && break; sleep 2; done
python3 $D/tok_corpus.py $PORT /usr/lib/python3.12 $D/corpus_py.i32 8000000
python3 - $PORT $D <<'PY'
import json, sys, urllib.request
port, d = sys.argv[1], sys.argv[2]
f = open(d + "/prompts/jobqueue.py").read()
def tok(t):
    r = urllib.request.Request(f"http://127.0.0.1:{port}/tokenize", json.dumps({"content": t}).encode(), {"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(r))["tokens"]
json.dump({"raw": tok(f), "escaped": tok(json.dumps(f)[1:-1])}, open(d + "/out/jobqueue_tokens.json", "w"))
print("tokenized jobqueue raw/escaped")
PY
kill $SP; wait $SP 2>/dev/null
