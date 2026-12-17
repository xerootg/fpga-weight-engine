#!/usr/bin/env python3
"""Longest-suffix-match drafting and match-length-gated draft lengths.

For every step of each greedy stream: find the longest suffix of the history (up to NMAX tokens)
that occurred earlier, take what followed its most recent occurrence, and record how many of
those tokens the target would accept. Then (1) tabulate acceptance against match length and
(2) evaluate policies "draft k(match length) tokens" under the measured and flat cost models.
"""
import sys, os, collections
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sim import load, T, lcp

NMAX = 32


class Suffix:
    def __init__(self, policy):
        self.policy = policy        # function(match_len) -> draft length (0 = no draft)
        self.pos = [dict() for _ in range(NMAX + 1)]
        self.upto = 0

    def candidates(self, hist):
        L = len(hist)
        for j in range(self.upto, L):
            for n in range(1, NMAX + 1):
                if j - n + 1 < 0:
                    break
                # n-gram ending at j (inclusive), continuation starts at j+1; only if j+1 < L
                if j + 1 < L:
                    self.pos[n][tuple(hist[j - n + 1:j + 1])] = j + 1
        self.upto = L
        for n in range(min(NMAX, L - 1), 0, -1):
            c = self.pos[n].get(tuple(hist[L - n:]))
            if c is not None and c < L:
                return n, c
        return 0, None

    def draft(self, hist):
        n, c = self.candidates(hist)
        if not n:
            return []
        k = self.policy(n)
        return hist[c:c + k]

    def accept(self, a):
        pass


def table(data):
    """acceptance vs match length, drafting 64 tokens every time a match exists (no cost model)."""
    stats = collections.defaultdict(lambda: [0, 0, 0])   # n -> [steps, sum accepted, steps with >=1 accepted]
    for name, (pt, gen) in data.items():
        s = Suffix(lambda n: 64)
        hist = list(pt) + [gen[0]]; i = 1
        while i < len(gen):
            n, c = s.candidates(hist)
            a = 0
            if n:
                d = hist[c:c + 64]
                a = lcp(d, gen[i:])
                b = min(n, 16) if n < 16 else 16
                stats[b][0] += 1; stats[b][1] += a; stats[b][2] += a > 0
            hist += gen[i:i + a + 1]; i += a + 1
    print("match_len(16=16+),steps,mean_accepted,P(first accepted)")
    for b in sorted(stats):
        st = stats[b]
        print(f"{b},{st[0]},{st[1] / st[0]:.2f},{st[2] / st[0]:.2f}")


def evaluate(data, policy, tmodel, rs=0):
    from sim import run
    out = {}
    for name, (pt, gen) in data.items():
        r = run(pt, gen, Suffix(policy), rs=rs, tmodel=tmodel)
        out[name] = len(gen) * T(1, tmodel) / r["t_ms"]
    return out


if __name__ == "__main__":
    data = load(sys.argv[1], sys.argv[2])
    table(data)
    pols = {
        "always64": lambda n: 64,
        "n>=12:48": lambda n: 48 if n >= 12 else 0,
        "n>=8:48": lambda n: 48 if n >= 8 else 0,
        "n>=6:32": lambda n: 32 if n >= 6 else 0,
        "n>=4:16": lambda n: 16 if n >= 4 else 0,
        "n>=2:4": lambda n: 4 if n >= 2 else 0,
        "ramp": lambda n: 0 if n < 4 else (2 if n < 8 else (8 if n < 12 else 48)),
        "ramp31": lambda n: 0 if n < 6 else 31 if n >= 10 else 3,
        "any:2": lambda n: 2,
        "any:8": lambda n: 8,
        "any:16": lambda n: 16,
        "any:4": lambda n: 4,
        "n>=2:16,else4": lambda n: 16 if n >= 2 else 4,
    }
    for tm in ("measured", "flat", "flat+8%"):
        print(f"--- cost model {tm}: speedup vs plain decode, per prompt")
        for name, p in pols.items():
            r = evaluate(data, p, tm)
            print(f"{name:10s} " + " ".join(f"{k}={v:.2f}" for k, v in r.items()))
