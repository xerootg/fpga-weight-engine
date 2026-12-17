#!/usr/bin/env python3
"""Tokenize a directory of source files through a running llama-server (/tokenize); one int32 stream."""
import json, sys, os, glob, urllib.request, array
port, root, out, limit = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
files = sorted(glob.glob(os.path.join(root, "**/*.py"), recursive=True))
toks = array.array("i"); nbytes = 0; nfiles = 0
for f in files:
    if "/test" in f or "site-packages" in f or "dist-packages" in f:
        continue
    try:
        text = open(f, encoding="utf-8").read()
    except Exception:
        continue
    if not (2000 < len(text) < 60000):
        continue
    req = urllib.request.Request(f"http://127.0.0.1:{port}/tokenize", json.dumps({"content": text}).encode(),
                                 {"Content-Type": "application/json"})
    toks.extend(json.load(urllib.request.urlopen(req, timeout=120))["tokens"])
    toks.append(-1)          # file separator
    nbytes += len(text); nfiles += 1
    if nbytes > limit:
        break
toks.tofile(open(out, "wb"))
print(f"files {nfiles} bytes {nbytes} tokens {len(toks)}")
