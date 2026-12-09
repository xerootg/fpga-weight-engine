#!/usr/bin/env python3
"""Per-request speculative step statistics from a llama-server log run with LLAMA_TRACE=1 and -lv 4.

For every task: drafted steps, accepted/drafted, checkpoint restores (replays), plain steps, target passes,
tokens per target pass, measured eval time, and the time predicted from the bench T(K) curve, so the gap
(server overhead, checkpoint copies, draft cost) is visible.
"""
import re, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sim import T

acc_re = re.compile(r"^(\d+)\.(\d+)\.(\d+)\.(\d+) .*task (\d+) \| accepted +(\d+)/ *(\d+) draft tokens( \(restore checkpoint\))?")
eval_re = re.compile(r"task (\d+) \|\s+eval time =\s+([\d.]+) ms /\s+(\d+) tokens")
names = sys.argv[2].split(",") if len(sys.argv) > 2 else None


def ts(m):
    return int(m.group(1)) * 60 + int(m.group(2)) + int(m.group(3)) / 1e3 + int(m.group(4)) / 1e6


tasks = {}
order = []
for line in open(sys.argv[1], errors="replace"):
    m = acc_re.search(line)
    if m:
        t = int(m.group(5))
        if t not in tasks:
            tasks[t] = dict(steps=[], eval_ms=None, n=None); order.append(t)
        tasks[t]["steps"].append((int(m.group(6)), int(m.group(7)), bool(m.group(8)), ts(m)))
        continue
    m = eval_re.search(line)
    if m:
        t = int(m.group(1))
        if t not in tasks:
            tasks[t] = dict(steps=[], eval_ms=None, n=None); order.append(t)
        tasks[t]["eval_ms"] = float(m.group(2)); tasks[t]["n"] = int(m.group(3))

print("prompt,n,draft_steps,drafted,accepted,acc_rate,restores,plain_steps,passes,tok_per_pass,eval_ms,model_ms,gap_ms_per_pass")
for i, t in enumerate(order):
    d = tasks[t]
    if d["n"] is None:
        continue
    st = d["steps"]
    # restore steps are logged once with the restore flag; the replay that follows logs again as a normal step
    restores = sum(1 for s in st if s[2])
    verif = [s for s in st if not s[2]]
    drafted = sum(s[1] for s in st if s[2]) + sum(s[1] for s in verif)
    # a replay step re-sends the accepted tokens as its "draft"; count drafting only on non-replay steps
    model = 0.0
    emitted = 0
    prev_restore = False
    for a, k, rest, _ in st:
        model += T(k + 1)
        if rest:
            prev_restore = True
            continue
        emitted += a + 1
        prev_restore = False
    plain = max(0, d["n"] - emitted)
    model += plain * T(1)
    passes = len(st) + plain
    name = names[i] if names and i < len(names) else str(t)
    acc = sum(s[0] for s in verif)
    print(f"{name},{d['n']},{len(st)},{drafted},{acc},{acc / drafted if drafted else 0:.3f},{restores},{plain},{passes},"
          f"{d['n'] / passes:.3f},{d['eval_ms']:.0f},{model:.0f},{(d['eval_ms'] - model) / passes:.1f}")
