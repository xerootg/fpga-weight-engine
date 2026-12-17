#!/usr/bin/env python3
"""Reproduce the measured ngram-cache result: per-sequence cache state carried over between requests.

The server runs the prompts in a row on one slot; ngram-cache's begin() does not reset its state, so each request
starts with the previous request's n-grams and indexes its own prompt only from the previous length onward.
Usage: cache_state.py OUTDIR TAG  (prompt order of the box run: A_new, B_edit, C_tests, D_prose)
"""
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sim import load, run, Cache

data = load(sys.argv[1], sys.argv[2])
c = None; prev = 0
for p in ["A_new", "B_edit", "C_tests", "D_prose"]:
    pt, gen = data[p]
    fresh = run(pt, gen, Cache())
    s = Cache()
    if c is not None:
        s.ctx = c.ctx; s.size = prev
    stale = run(pt, gen, s)
    c = s; prev = s.size
    print(f"{p:8s} fresh state: {fresh['tok_per_pass']:.2f} tok/pass ({fresh['accepted']}/{fresh['drafted']})   "
          f"carried-over state: {stale['tok_per_pass']:.2f} tok/pass ({stale['accepted']}/{stale['drafted']})")
