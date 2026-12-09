#!/usr/bin/env python3
# Score free-generation outputs of ffnsparse FS_GEN runs against the dense continuation.
#   gen_score.py PREFIX   (reads PREFIX_gen.csv and PREFIX_gen_*.txt)
# For tool-call outputs: is each <tool_call> JSON valid and identical to the dense one. For everything:
# first divergence (from the CSV) and difflib similarity of the text.
# SPDX-License-Identifier: GPL-3.0-only
import csv, difflib, json, re, sys

pre = sys.argv[1]
dense = open(f"{pre}_gen_dense.txt").read()


def calls(t):
    out = []
    for m in re.findall(r"<tool_call>\s*(.*?)\s*</tool_call>", t, re.S):
        try:
            out.append(json.loads(m))
        except Exception:
            out.append("INVALID")
    return out


dc = calls(dense)
print("config,first_divergence,gen_tokens,similarity,tool_calls,json_valid,tool_call_identical")
rows = [r for r in csv.reader(open(f"{pre}_gen.csv")) if r and not r[0].startswith("#") and r[0] != "config"]
for cfg, div, n, same in rows:
    t = open(f"{pre}_gen_{cfg}.txt").read()
    c = calls(t)
    sim = difflib.SequenceMatcher(None, dense, t).ratio()
    valid = all(x != "INVALID" for x in c) if c else ""
    ident = (c == dc) if dc else ""
    print(f"{cfg},{div},{n},{sim:.3f},{len(c)},{valid},{ident}")
