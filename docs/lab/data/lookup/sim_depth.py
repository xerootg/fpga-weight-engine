#!/usr/bin/env python3
"""Flat-verifier ceiling at agent context lengths (round 1).

Replays the full-length B_edit / B_doc plain streams with the n-gram drafter (sim.Simple, key 6, draft 48) and
prices every pass with T(K, D) = W + K * a(D): W = weight time of one pass (flat: read once for all K), a(D) =
per-token attention cost at depth D. a(D) is the slope of the measured T(K) between K = 8 and 16 at depth D
(the CPU tiled matmul is flat there, so the slope is the per-token non-weight work), W = T(1, D) - a(D).
MTP n2 is priced analytically from its measured mean accepted length (L tokens per 3-token pass).

usage: sim_depth.py STREAMDIR   (reads p6base.<prompt>.json, prompt_tokens.<prompt>.json)
"""
import json, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sim

# measured, q8_0 KV, -ngl 18, -fa 1, 8 threads (pp_depth.csv): T(1, D) and per-token slope a(D) in ms
MEAS = {1024: (220, (889 - 841) / 8), 8192: (266, (1229 - 1003) / 8), 32768: (442, (4544 - 2656) / 8)}
if len(sys.argv) > 2:   # alternative table: "D:T1:a,D:T1:a,..."
    MEAS = {int(x.split(':')[0]): (float(x.split(':')[1]), float(x.split(':')[2])) for x in sys.argv[2].split(',')}

def mk_T(T1, a, batched_attn):
    W = T1 - a
    if batched_attn:            # KV read once for all K queries: attention priced like weights (flat)
        return lambda k, model=None: T1
    return lambda k, model=None: W + k * a

sd = sys.argv[1]
print("prompt,depth,attention,ngram_tok_per_pass,ngram_speedup,ngram_tok_s,mtp_speedup,plain_tok_s")
for p in ("B_edit", "B_doc"):
    gen = json.load(open(f"{sd}/p6base.{p}.json"))["tokens"]
    pt = json.load(open(f"{sd}/prompt_tokens.{p}.json"))
    for D, (T1, a) in sorted(MEAS.items()):
        for batched in (False, True):
            sim.T = mk_T(T1, a, batched)
            r = sim.run(pt, gen, sim.Simple(6, 48), rs=64, tmodel="x")
            base = len(gen) * T1
            L = 2.9                      # MTP n2 mean accepted length on code (measured 2.7-3.0)
            mtp = L * T1 / sim.T(3)
            print(f"{p},{D},{'batched' if batched else 'per-token'},{r['tok_per_pass']:.2f},{base / r['t_ms']:.2f},"
                  f"{r['tok_s']:.1f},{mtp:.2f},{1000 / T1:.2f}")
