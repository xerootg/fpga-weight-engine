#!/usr/bin/env python3
"""Summarise the fork's GGML_CPU_NODE_PROFILE output (graph, node, op, us; thread-0 wall time per node).
A decode step spans several CPU graphs (backend splits); a step starts at the graph whose first node is
model.input_embed. Averages the last N steps and prints CPU ms per step by op, plus flash-attention by layer.
GPL-3.0-only."""
import sys, collections
path, last = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 16
steps, cur, gid = [], None, None
for l in open(path):
    p = l.rstrip("\n").split("\t")
    if len(p) != 4: continue
    g, node, op, us = int(p[0]), p[1], p[2], float(p[3])
    if g != gid:
        gid = g
        if node == "model.input_embed":
            cur = []; steps.append(cur)
    if cur is not None: cur.append((node, op, us))
steps = steps[-last:]
agg = collections.Counter(); fa = collections.Counter()
for s in steps:
    for node, op, us in s:
        agg[op] += us
        if op == "FLASH_ATTN_EXT": fa[node] += us
n = len(steps); tot = sum(agg.values())
print(f"steps={n} cpu_ms_per_step={tot/n/1000:.1f}")
for op, us in agg.most_common(10):
    print(f"  {op:22s} {us/n/1000:8.2f} ms  {us/tot*100:5.1f}%")
if fa:
    print("  flash-attention nodes per step:", len(fa), " ms each:", " ".join(f"{v/n/1000:.1f}" for k, v in sorted(fa.items(), key=lambda x: int(x[0].split('-')[-1]) if x[0].split('-')[-1].isdigit() else 0)))
