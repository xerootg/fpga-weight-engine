#!/usr/bin/env python3
"""Offline replay of n-gram drafters on greedy (temperature 0) token streams.

At temperature 0 the target's output is fixed, so a drafter's acceptance at every step is
fully determined: accepted = longest common prefix of its draft and the real continuation.
This lets us sweep drafter parameters without running the model, then price each step with
the measured cost of a K-token target pass T(K).

Usage: sim.py OUTDIR TAG  (reads OUTDIR/TAG.<prompt>.json and OUTDIR/prompt_tokens.<prompt>.json)
"""
import json, os, sys, glob, csv

# measured target pass time (ms) vs batch K at depth 1024, IQ4_XS, -ngl 18, 8 threads (pp_sweep.csv)
T_MEAS = {1: 238.8, 2: 343.7, 3: 468.3, 4: 591.3, 6: 872.4, 8: 960.7, 12: 993.9, 16: 1018.7, 24: 1829.7, 32: 1148.1}


def T(k, model="measured"):
    if model == "flat":          # hardware that reads the weights once for all K tokens
        return T_MEAS[1]
    if model.startswith("flat+"):  # same, plus a share of a pass per extra token (non-weight work scales with K)
        return T_MEAS[1] * (1 + float(model[5:].rstrip("%")) / 100 * (k - 1))
    ks = sorted(T_MEAS)
    if k in T_MEAS:
        return T_MEAS[k]
    if k > ks[-1]:
        return T_MEAS[ks[-1]] * k / ks[-1]
    lo = max(x for x in ks if x < k); hi = min(x for x in ks if x > k)
    return T_MEAS[lo] + (T_MEAS[hi] - T_MEAS[lo]) * (k - lo) / (hi - lo)


def lcp(a, b):
    n = 0
    for x, y in zip(a, b):
        if x != y:
            break
        n += 1
    return n


class Simple:
    """ngram-simple: most recent earlier occurrence of the last n tokens, draft the m that followed.

    adaptive=True models ngram-map-k (key only): the draft for a key is capped at the number of
    tokens accepted the last time that key drafted.
    """
    def __init__(self, n, m, adaptive=False):
        self.n, self.m, self.adaptive = n, m, adaptive
        self.cap = {}
        self.last_key = None
        self.pos = {}       # n-gram -> most recent start index j (j <= len(hist) - n - 1)
        self.upto = 0

    def draft(self, hist):
        n, m = self.n, self.m
        L = len(hist)
        if L <= n + 1:
            return []
        for j in range(self.upto, L - n):
            self.pos[tuple(hist[j:j + n])] = j
        self.upto = max(self.upto, L - n)
        key = tuple(hist[L - n:])
        j = self.pos.get(key)
        if not j:
            return []
        avail = L - (j + n)
        k = min(m, avail)
        if self.adaptive:
            k = min(k, self.cap.get(key, m))
            self.last_key = key
        elif k < n:
            return []
        return hist[j + n:j + n + k]

    def accept(self, a):
        if self.adaptive and self.last_key is not None:
            self.cap[self.last_key] = a
            self.last_key = None


class Mod:
    """ngram-mod: hash of the last n tokens -> next token, chained up to nmax; nothing if chain < nmin."""
    def __init__(self, n, nmin, nmax):
        self.n, self.nmin, self.nmax = n, nmin, nmax
        self.tab = {}
        self.upto = 0

    def draft(self, hist):
        n = self.n
        for i in range(self.upto, len(hist) - n):
            self.tab[tuple(hist[i:i + n])] = hist[i + n]
        self.upto = max(self.upto, len(hist) - n)
        ctx = list(hist[-n:])
        out = []
        for _ in range(self.nmax):
            t = self.tab.get(tuple(ctx[-n:]))
            if t is None:
                break
            out.append(t); ctx.append(t)
        return out if len(out) >= self.nmin else []

    def accept(self, a):
        pass


LAX_N = {1: 2, 2: 2, 3: 1, 4: 1}; LAX_P = {1: 66, 2: 50, 3: 50, 4: 50}


class Cache:
    """ngram-cache: 1..4-gram context counts, lax thresholds, chained up to 8 tokens.

    faithful=True reproduces the server's update: each draft call adds only n-grams that lie wholly
    inside the newly appended chunk, so generated text rarely enters the cache (chunks are short).
    faithful=False adds every n-gram of the whole history (what the design intends).
    static: optional {2-gram tuple: {token: count}} prior (the -lcs file).
    """
    def __init__(self, n_draft=8, faithful=True, static=None):
        self.n_draft, self.faithful, self.static = n_draft, faithful, static or {}
        self.ctx = {}
        self.size = 0

    def _add(self, toks, start):
        for k in range(1, 5):
            for i in range(max(start, k), len(toks)):
                part = self.ctx.setdefault(tuple(toks[i - k:i]), {})
                part[toks[i]] = part.get(toks[i], 0) + 1

    def draft(self, hist):
        if self.size < len(hist):
            if self.faithful:
                chunk = hist[self.size:]
                self._add(chunk, 0)
            else:
                self._add(hist, max(0, self.size - 4) if self.size else 0)
            self.size = len(hist)
        out = []
        while len(out) < self.n_draft:
            seq = hist + out
            st = self.static.get(tuple(seq[-2:]), {})
            tok = None
            for k in range(4, 0, -1):
                part = self.ctx.get(tuple(seq[-k:]))
                if not part:
                    continue
                best = None; bp = bs = 0; tot = 0
                for t, c in part.items():
                    cs = 100 * st[t] if t in st else 1
                    if c * cs > bp * bs:
                        best, bp, bs = t, c, cs
                    tot += c
                if tot < LAX_N[k] or 100 * bp < LAX_P[k] * tot:
                    continue
                tok = best
                break
            if tok is None and st:
                tot = sum(st.values()); t, c = max(st.items(), key=lambda x: x[1])
                if tot >= 2 and 100 * c >= 66 * tot:
                    tok = t
            if tok is None:
                break
            out.append(tok)
        return out

    def accept(self, a):
        pass


def run(prompt, gen, drafter, cap=None, rs=0, tmodel="measured", replay=True):
    """Replay one stream. Returns dict of step stats and modelled time.

    cap: max draft tokens sent to the target. rs: recurrent snapshots (partial rollback without replay).
    replay: on a partial accept beyond rs, the hybrid model restores a checkpoint and re-decodes the
    accepted tokens (one more pass of a+2 tokens that also yields the next token).
    """
    hist = list(prompt) + [gen[0]]
    i = 1                      # gen[:i] emitted; hist ends with the last sampled token
    steps = passes = 0; t_ms = 0.0; drafted = accepted = 0; replays = 0; draft_steps = 0
    while i < len(gen):
        d = drafter.draft(hist)
        if cap is not None:
            d = d[:cap]
        d = d[:len(gen) - i]
        a = lcp(d, gen[i:])
        drafter.accept(a)
        steps += 1; passes += 1
        t_ms += T(len(d) + 1, tmodel)
        drafted += len(d); accepted += a
        if d:
            draft_steps += 1
        adv = a + 1
        if d and a < len(d) and len(d) - a > rs and replay:
            # checkpoint restore + replay pass over sampled + accepted + correction
            replays += 1; passes += 1
            t_ms += T(a + 2, tmodel)
            adv = a + 2
        hist += gen[i:i + adv]
        i += adv
    n = len(gen)
    return dict(n=n, steps=steps, passes=passes, replays=replays, drafted=drafted, accepted=accepted,
                draft_steps=draft_steps, t_ms=t_ms, tok_s=1000.0 * n / t_ms if t_ms else 0,
                tok_per_pass=n / passes)


def load(outdir, tag):
    data = {}
    for p in sorted(glob.glob(f"{outdir}/{tag}.*.json")):
        name = p[len(f"{outdir}/{tag}."):-5]
        d = json.load(open(p))
        pt = json.load(open(f"{outdir}/prompt_tokens.{name}.json"))
        data[name] = (pt, d["tokens"])
    return data


def main():
    outdir, tag = sys.argv[1], sys.argv[2]
    data = load(outdir, tag)
    w = csv.writer(sys.stdout)
    w.writerow(["drafter", "n", "m", "cap", "rs", "tmodel", "prompt", "tokens", "passes", "replays",
                "drafted", "accepted", "acc_rate", "tok_per_pass", "model_tok_s", "speedup"])
    configs = []
    for n in (2, 3, 4, 6, 8, 12):
        for m in (4, 8, 16, 48):
            configs.append((f"simple", n, m, lambda n=n, m=m: Simple(n, m)))
            configs.append((f"mapk", n, m, lambda n=n, m=m: Simple(n, m, adaptive=True)))
    for n in (4, 8, 16, 24):
        for nmin in (1, 4, 16, 48):
            configs.append((f"mod_nmin{nmin}", n, 64, lambda n=n, nmin=nmin: Mod(n, nmin, 64)))
    configs.append(("cache", 0, 8, lambda: Cache()))
    configs.append(("cache_fixed", 0, 8, lambda: Cache(faithful=False)))
    for tmodel in ("measured", "flat"):
        for rs in (0, 64):
            for name, n, m, mk in configs:
                for pname, (pt, gen) in data.items():
                    base_ms = len(gen) * T(1, tmodel)
                    r = run(pt, gen, mk(), rs=rs, tmodel=tmodel)
                    w.writerow([name, n, m, "", rs, tmodel, pname, r["n"], r["passes"], r["replays"],
                                r["drafted"], r["accepted"],
                                f"{r['accepted'] / r['drafted']:.3f}" if r["drafted"] else "",
                                f"{r['tok_per_pass']:.3f}", f"{r['tok_s']:.3f}",
                                f"{base_ms / r['t_ms']:.3f}"])


if __name__ == "__main__":
    main()
