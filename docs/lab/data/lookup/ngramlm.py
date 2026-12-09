#!/usr/bin/env python3
"""Static n-gram language model drafter (count-based, backoff), the "-lcs static cache" idea taken further.

Built from an external corpus (and optionally the context), it drafts the most frequent continuation of the
longest known suffix (n = NMAX..2) and keeps chaining while the top continuation has at least P_MIN of the
counts and at least C_MIN observations. Measures how far a corpus prior gets on prompts that do not copy.

Usage: ngramlm.py OUTDIR TAG CORPUS.i32
"""
import sys, os, array, collections
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sim import load, run, T
from suffix import Suffix

NMAX = 5


def build(toks):
    tab = [None] + [collections.defaultdict(collections.Counter) for _ in range(NMAX)]
    for n in range(1, NMAX + 1):
        t = tab[n]
        for i in range(len(toks) - n):
            key = tuple(toks[i:i + n])
            nxt = toks[i + n]
            if nxt == -1 or -1 in key:
                continue
            t[key][nxt] += 1
    return tab


class NgramLM:
    def __init__(self, tab, k, p_min, c_min, hist_gate=None):
        self.tab, self.k, self.p_min, self.c_min = tab, k, p_min, c_min
        self.hist = Suffix(lambda n: 48 if n >= 6 else 0) if hist_gate else None

    def draft(self, hist):
        if self.hist:
            d = self.hist.draft(hist)
            if d:
                return d
        out = []
        seq = list(hist[-NMAX:])
        while len(out) < self.k:
            tok = None
            for n in range(NMAX, 1, -1):
                c = self.tab[n].get(tuple(seq[-n:]))
                if not c:
                    continue
                t, cnt = c.most_common(1)[0]
                tot = sum(c.values())
                if tot >= self.c_min and cnt >= self.p_min * tot:
                    tok = t
                break                      # use the longest known context only
            if tok is None:
                break
            out.append(tok); seq.append(tok)
        return out

    def accept(self, a):
        pass


if __name__ == "__main__":
    outdir, tag, path = sys.argv[1], sys.argv[2], sys.argv[3]
    a = array.array("i"); a.frombytes(open(path, "rb").read())
    tab = build(a.tolist())
    data = load(outdir, tag)
    for tm in ("measured", "flat", "flat+8%"):
        print(f"--- cost model {tm}")
        for k in (2, 4, 8):
            for p_min, c_min in ((0.5, 2), (0.8, 4), (0.9, 8)):
                res = []
                for p, (pt, gen) in data.items():
                    r = run(pt, gen, NgramLM(tab, k, p_min, c_min, hist_gate=True), tmodel=tm, rs=64)
                    res.append(f"{p}={len(gen) * T(1, tm) / r['t_ms']:.2f}({r['tok_per_pass']:.2f},{r['accepted'] / max(1, r['drafted']):.2f})")
                print(f"k{k} p{p_min} c{c_min}: " + " ".join(res))
