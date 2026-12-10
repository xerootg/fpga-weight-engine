#!/usr/bin/env python3
# Score free-generation outputs of ffnsparse FS_GEN runs against the dense continuation.
#   gen_score.py PREFIX   (reads PREFIX_gen.csv and PREFIX_gen_*.txt)
# For tool-call outputs: is each <tool_call> JSON valid and identical to the dense one. For everything:
# first divergence (from the CSV) and difflib similarity of the text.
# SPDX-License-Identifier: GPL-3.0-only
import csv, difflib, json, os, sys

pre = sys.argv[1]
dense = open(f"{pre}_gen_dense.txt").read()


OPEN, CLOSE = "<tool_call>", "</tool_call>"
INVALID = object()


def _not_json(name):
    raise ValueError(f"{name} is not JSON")


DEC = json.JSONDecoder(parse_constant=_not_json)


def _skip_ws(t, i):
    while i < len(t) and t[i] in " \t\r\n":
        i += 1
    return i


def calls(t):
    # Each payload is decoded before its closing tag is looked for, so tags inside JSON strings are not delimiters.
    # Invalid: a payload that is not strict JSON (NaN and infinities are rejected), one not followed by its closing
    # tag (a generation cut off inside a call), and a closing tag without an opening one.
    out, pos = [], 0
    while True:
        o, c = t.find(OPEN, pos), t.find(CLOSE, pos)
        if o < 0 and c < 0:
            return out
        if c >= 0 and (o < 0 or c < o):
            out.append(INVALID)
            pos = c + len(CLOSE)
            continue
        start = o + len(OPEN)
        try:
            obj, end = DEC.raw_decode(t, _skip_ws(t, start))
            end = _skip_ws(t, end)
            if t.startswith(CLOSE, end):
                out.append(obj)
                pos = end + len(CLOSE)
                continue
        except ValueError:
            pass
        out.append(INVALID)
        # resume at the next tag; a closing tag that comes first belongs to this call
        o, c = t.find(OPEN, start), t.find(CLOSE, start)
        if c >= 0 and (o < 0 or c < o):
            pos = c + len(CLOSE)
        elif o >= 0:
            pos = o
        else:
            return out


def canon(c):
    # JSON text with sorted keys: 1, 1.0 and true compare equal as Python objects but are different arguments
    return [None if x is INVALID else json.dumps(x, sort_keys=True) for x in c]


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
    valid = all(x is not INVALID for x in c) if c else ""
    ident = (canon(c) == canon(dc)) if dc else ""
    print(f"{cfg},{div},{n},{sim:.3f},{len(c)},{valid},{ident}")
