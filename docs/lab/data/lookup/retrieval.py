#!/usr/bin/env python3
"""Retrieval drafting (REST-style): draft from an external code corpus when the context has no match.

Corpus: int32 token stream (tok_corpus.py output, -1 separates files). For each step, the drafter first looks
for the longest suffix match (>= HMIN tokens) in the context; if none, it looks up the last n tokens
(n = NS, longest first) in the corpus and drafts what followed the most frequent... (here: the most recent)
occurrence. Reports tokens per pass and speedup under the cost models of sim.py.

Usage: retrieval.py OUTDIR TAG CORPUS.i32 [max_corpus_tokens]
"""
import sys, os, array, collections
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sim import load, run, T
from suffix import Suffix

NS = (8, 6, 4, 3)


class CorpusIndex:
    def __init__(self, toks):
        self.toks = toks
        self.idx = {n: {} for n in NS}
        self.cnt = {n: collections.Counter() for n in NS}
        for n in NS:
            d = self.idx[n]; c = self.cnt[n]
            for i in range(len(toks) - n):
                key = tuple(toks[i:i + n])
                if -1 in key:
                    continue
                d[key] = i + n
                c[key] += 1

    def lookup(self, hist, min_count):
        for n in NS:
            key = tuple(hist[-n:])
            j = self.idx[n].get(key)
            if j is not None and self.cnt[n][key] >= min_count:
                return n, j
        return 0, None


class Retrieval:
    def __init__(self, corpus, hmin, k_hist, k_corp, min_count=1):
        self.s = Suffix(lambda n: k_hist if n >= hmin else 0)
        self.c, self.k_corp, self.min_count = corpus, k_corp, min_count
        self.src = None

    def draft(self, hist):
        d = self.s.draft(hist)
        if d:
            self.src = "hist"
            return d
        n, j = self.c.lookup(hist, self.min_count)
        if not n or self.k_corp == 0:
            self.src = None
            return []
        out = []
        for t in self.c.toks[j:j + self.k_corp]:
            if t == -1:
                break
            out.append(t)
        self.src = "corpus"
        return out

    def accept(self, a):
        pass


if __name__ == "__main__":
    outdir, tag, path = sys.argv[1], sys.argv[2], sys.argv[3]
    maxn = int(sys.argv[4]) if len(sys.argv) > 4 else 10 ** 9
    a = array.array("i"); a.frombytes(open(path, "rb").read())
    toks = a.tolist()[:maxn]
    print(f"corpus tokens {len(toks)}")
    ci = CorpusIndex(toks)
    data = load(outdir, tag)
    configs = [("hist only n>=6:32", 6, 32, 0, 1)]
    for kc in (2, 4, 8):
        for mc in (1, 2, 4):
            configs.append((f"hist n>=6:32 + corpus k{kc} min{mc}", 6, 32, kc, mc))
    for tm in ("measured", "flat", "flat+8%"):
        print(f"--- cost model {tm}")
        for name, hmin, kh, kc, mc in configs:
            res = []
            for p, (pt, gen) in data.items():
                r = run(pt, gen, Retrieval(ci, hmin, kh, kc, mc), tmodel=tm)
                res.append(f"{p}={len(gen) * T(1, tm) / r['t_ms']:.2f}({r['tok_per_pass']:.2f})")
            print(f"{name:34s} " + " ".join(res))
