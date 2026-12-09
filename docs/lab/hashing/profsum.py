#!/usr/bin/env python3
"""Sum the fork's GGML_CPU_NODE_PROFILE output (graph, node, op, us; thread-0 wall time per node) over the
last N CPU graphs (the decode steps) and print ms per graph by op. GPL-3.0-only."""
import sys, collections
path, last = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 12
rows = [l.rstrip("\n").split("\t") for l in open(path) if l.count("\t") == 3]
graphs = sorted({int(r[0]) for r in rows})
keep = set(graphs[-last:])
agg = collections.Counter(); tot = 0.0
for g, node, op, us in rows:
    if int(g) in keep:
        agg[op] += float(us); tot += float(us)
n = len(keep)
print(f"graphs={n} total_ms_per_graph={tot/n/1000:.1f}")
for op, us in agg.most_common(12):
    print(f"{op:24s} {us/n/1000:8.2f} ms  {us/tot*100:5.1f}%")
