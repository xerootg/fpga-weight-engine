#!/usr/bin/env python3
# Score free-generation outputs of ffnsparse FS_GEN runs against the dense continuation.
#   gen_score.py PREFIX   (reads PREFIX_gen.csv and PREFIX_gen_*.txt)
# For tool-call outputs: is each <tool_call> JSON valid and identical to the dense one. For everything:
# first divergence (from the CSV) and difflib similarity of the text.
# SPDX-License-Identifier: GPL-3.0-only
import csv, difflib, json, os, re, sys

pre = sys.argv[1]
dense = open(f"{pre}_gen_dense.txt").read()


def calls(t):
    # an opening tag without its closing tag (a generation cut off inside a call) or a stray closing tag is invalid
    out, start = [], None
    for m in re.finditer(r"<(/?)tool_call>", t):
        if not m.group(1):
            if start is not None:
                out.append("INVALID")
            start = m.end()
        elif start is None:
            out.append("INVALID")
        else:
            try:
                out.append(json.loads(t[start:m.start()]))
            except ValueError:
                out.append("INVALID")
            start = None
    if start is not None:
        out.append("INVALID")
    return out


def gen_file(cfg):
    # archived outputs (docs/lab/data/ffn-sparsity) spell the ':' of a config as '_'
    name = f"{pre}_gen_{cfg}.txt"
    return name if os.path.exists(name) else f"{pre}_gen_{cfg.replace(':', '_')}.txt"


dc = calls(dense)
print("config,first_divergence,gen_tokens,similarity,tool_calls,json_valid,tool_call_identical")
rows = [r for r in csv.reader(open(f"{pre}_gen.csv")) if r and not r[0].startswith("#") and r[0] != "config"]
for cfg, div, n, same in rows:
    t = open(gen_file(cfg)).read()
    c = calls(t)
    sim = difflib.SequenceMatcher(None, dense, t).ratio()
    valid = all(x != "INVALID" for x in c) if c else ""
    ident = (c == dc) if dc else ""
    print(f"{cfg},{div},{n},{sim:.3f},{len(c)},{valid},{ident}")
