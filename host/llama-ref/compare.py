#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Compare two fwe_ref output sets bit for bit.

usage: compare.py REF_DIR TEST_DIR [prompt ...]
For each prompt, REF_DIR/<prompt>.tsv and TEST_DIR/<prompt>.tsv are compared step by step (token, hash of all
logits, top-k logits as hex floats), and the .last.f32 files byte for byte when both exist (they are not kept in
git; then last_logits_equal=n/a and the per-step hashes decide). Prints one line per prompt with the first
divergence, if any; exits 1 if anything differs.
"""
import os
import sys


def steps(path):
    rows = []
    for line in open(path):
        if line.startswith("#") or line.startswith("step\t"):
            continue
        s, tok, h, top = line.rstrip("\n").split("\t")
        rows.append((int(s), int(tok), h, top))
    return rows


def main():
    ref, test = sys.argv[1], sys.argv[2]
    names = sys.argv[3:] or sorted(f[:-4] for f in os.listdir(ref) if f.endswith(".tsv"))
    bad = 0
    for n in names:
        a, b = steps(f"{ref}/{n}.tsv"), steps(f"{test}/{n}.tsv")
        first = None
        for (sa, ta, ha, pa), (_, tb, hb, pb) in zip(a, b):
            if (ta, ha, pa) != (tb, hb, pb):
                what = "token" if ta != tb else ("logits" if ha != hb else "topk")
                first = f"step {sa}: {what} (ref token {ta} hash {ha}, test token {tb} hash {hb})"
                break
        if first is None and len(a) != len(b):
            first = f"length {len(a)} vs {len(b)}"
        la, lb = f"{ref}/{n}.last.f32", f"{test}/{n}.last.f32"
        same_last = open(la, "rb").read() == open(lb, "rb").read() if os.path.exists(la) and os.path.exists(lb) else "n/a"
        ok = first is None and same_last is not False
        bad += not ok
        tokens_same = sum(1 for x, y in zip(a, b) if x[1] == y[1])
        print(f"{n}: {'IDENTICAL' if ok else 'DIFFERENT'} steps={len(a)}/{len(b)} tokens_equal={tokens_same} "
              f"last_logits_equal={same_last}" + (f" first_divergence: {first}" if first else ""))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
