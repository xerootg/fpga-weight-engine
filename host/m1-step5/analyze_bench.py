#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Summary of an interleaved llama-bench measurement (host/m1-step5/windows/measure*.sh).

Reads <logdir>/<prefix>_<config>_<round>.bench.json for configs B (stock), F (FPGA), H (hook build, hook off).
Per config and depth: mean and SD over all samples, Welch t against B and H, and the mean of the per-round
differences (rounds pair each F with the B and H of the same round). --skip lists invocations to leave out (for
example one still inside the CPU's PL2 window), as config+round, e.g. B1. --drop-first leaves out the first
sample of every invocation and depth (after the depth-8192 prefill, the first repetition runs about 5 % faster in
every configuration).
Usage: analyze_bench.py <logdir> [--prefix m] [--skip B1 ...] [--drop-first]"""
import argparse, json, math, os, statistics as st

ap = argparse.ArgumentParser()
ap.add_argument("logdir")
ap.add_argument("--prefix", default="m")
ap.add_argument("--skip", nargs="*", default=[])
ap.add_argument("--drop-first", action="store_true")
a = ap.parse_args()

data = {}  # (config, round, depth) -> samples
for name in sorted(os.listdir(a.logdir)):
    if not (name.startswith(a.prefix + "_") and name.endswith(".bench.json")):
        continue
    parts = name[len(a.prefix) + 1:-len(".bench.json")].split("_")
    if len(parts) != 2 or parts[0] not in "BFH" or not parts[1].isdigit():
        continue
    cfg, rnd = parts[0], int(parts[1])
    if f"{cfg}{rnd}" in a.skip:
        continue
    for r in json.load(open(os.path.join(a.logdir, name))):
        data[(cfg, rnd, r["n_depth"])] = r["samples_ts"][1:] if a.drop_first else r["samples_ts"]

def welch(x, y):
    vx, vy = st.variance(x) / len(x), st.variance(y) / len(y)
    return (st.mean(x) - st.mean(y)) / math.sqrt(vx + vy)

depths = sorted({k[2] for k in data})
rounds = sorted({k[1] for k in data})
print(f"skipped: {a.skip or 'none'}, first sample of each invocation dropped: {a.drop_first}")
for d in depths:
    pooled = {c: [s for (cc, r, dd), v in data.items() if cc == c and dd == d for s in v] for c in "BFH"}
    print(f"\ndepth {d}")
    for c in "BFH":
        x = pooled[c]
        if x:
            per_round = ", ".join(f"{st.mean(data[(c, r, d)]):.3f}" for r in rounds if (c, r, d) in data)
            print(f"  {c}: {st.mean(x):.3f} +- {st.stdev(x):.3f} t/s (n={len(x)})   per invocation: {per_round}")
    for ref in "BH":
        if pooled["F"] and pooled[ref]:
            ratio = st.mean(pooled["F"]) / st.mean(pooled[ref]) - 1
            diffs = [st.mean(data[("F", r, d)]) - st.mean(data[(ref, r, d)]) for r in rounds
                     if ("F", r, d) in data and (ref, r, d) in data]
            pr = f", per-round F-{ref}: " + ", ".join(f"{x:+.3f}" for x in diffs) if diffs else ""
            print(f"  F vs {ref}: {100 * ratio:+.2f} %  Welch t = {welch(pooled['F'], pooled[ref]):.1f}{pr}")
