#!/usr/bin/env python3
"""Summarise kv_lsh.py output: per strategy and per-query-head budget, the KV rows actually read
(union over the 6 query heads of a KV head), attention mass kept, output error, and total bytes per
key-head relative to reading all of K+V in f16 (1,024 B per key-head). GPL-3.0-only."""
import csv, glob, re, sys
from collections import defaultdict
import numpy as np
rows = []
for f in sys.argv[1:]:
    rows += list(csv.DictReader(open(f)))
INDEX_B = {"oracle": 0, "window": 0, "k4": 130, "k2": 66, "sparq32": 64}
def idx_bytes(s):
    if s in INDEX_B: return INDEX_B[s]
    m = re.fullmatch(r"pca(\d+)i8", s)   # kv_lowrank.py: r int8 projections + 2 B scale
    if m: return int(m.group(1)) + 2
    b = int("".join(c for c in s if c.isdigit()))   # kv_lsh.py bit signatures
    return b / 8
agg = defaultdict(list)
for r in rows:
    agg[(r["strat"], float(r["frac"]))].append((float(r["union_frac"]), float(r["mass"]), float(r["relerr"])))
print("strategy,per_head_frac,union_rows_read,mass,relerr_mean,relerr_p90,index_B,total_bytes_vs_full_f16")
for (s, f), v in sorted(agg.items()):
    v = np.array(v)
    u = v[:, 0].mean()
    tot = (idx_bytes(s) + u * 1024) / 1024
    print(f"{s},{f},{u:.3f},{v[:,1].mean():.3f},{v[:,2].mean():.3f},{np.percentile(v[:,2],90):.3f},{idx_bytes(s):g},{tot:.3f}")
