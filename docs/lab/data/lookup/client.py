#!/usr/bin/env python3
"""Run the prompt suite against a llama-server; one JSON per prompt plus a CSV row each."""
import hashlib, json, sys, urllib.request, os, glob, time
port, tag, outdir, npred = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
names = sys.argv[5].split(",") if len(sys.argv) > 5 else None
pdir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prompts")
os.makedirs(outdir, exist_ok=True)
for path in sorted(glob.glob(pdir + "/*.json")):
    name = os.path.basename(path)[:-5]
    if names and name not in names:
        continue
    body = json.load(open(path))
    body.update({"n_predict": npred, "temperature": 0, "top_k": 1, "cache_prompt": False,
                 "return_tokens": True, "seed": 1})
    req = urllib.request.Request(f"http://127.0.0.1:{port}/completion", json.dumps(body).encode(),
                                 {"Content-Type": "application/json"})
    t0 = time.time()
    d = json.load(urllib.request.urlopen(req, timeout=1200))
    wall = time.time() - t0
    json.dump(d, open(f"{outdir}/{tag}.{name}.json", "w"))
    tokp = f"{outdir}/prompt_tokens.{name}.json"
    if not os.path.exists(tokp):
        r2 = urllib.request.Request(f"http://127.0.0.1:{port}/tokenize",
                                    json.dumps({"content": body["prompt"], "add_special": False, "parse_special": True}).encode(),
                                    {"Content-Type": "application/json"})
        json.dump(json.load(urllib.request.urlopen(r2, timeout=60))["tokens"], open(tokp, "w"))
    t = d["timings"]
    md5 = hashlib.md5(d["content"].encode()).hexdigest()[:12]
    print(f"{tag},{name},{t['predicted_n']},{t['predicted_per_second']:.3f},{t['predicted_ms']:.0f},"
          f"{t.get('draft_n', 0)},{t.get('draft_n_accepted', 0)},{t['prompt_n']},{t['prompt_ms']:.0f},{wall:.1f},{md5}",
          flush=True)
