#!/usr/bin/env python3
"""GQA: one shared key set per KV head instead of a union of 6 per-head top-k sets. Scores are the
low-rank r=32 int8 index (as kv_lowrank.py) or exact; shared ranking = max over the 6 heads of the
per-head log-softmax score (s - logsumexp(s)), i.e. "the key is important to at least one head".
Compared at equal rows read. GPL-3.0-only."""
import argparse, csv, os, sys
import numpy as np
ap = argparse.ArgumentParser()
ap.add_argument("dump"); ap.add_argument("--layers", required=True); ap.add_argument("--out", required=True)
ap.add_argument("--nq", type=int, default=16)
a = ap.parse_args()
NH, NKV, D, G = 24, 4, 256, 6
N = len(np.fromfile(os.path.join(a.dump, "tokens.i32"), dtype=np.int32))
def load(n, s): return np.fromfile(os.path.join(a.dump, n + ".f16"), np.float16).astype(np.float32).reshape(-1, *s)
def lse(x): m = x.max(); return m + np.log(np.exp(x - m).sum())
rows = []
for L in [int(x) for x in a.layers.split(",")]:
    K, V, Q = load(f"Kcur-{L}", (NKV, D)), load(f"Vcur-{L}", (NKV, D)), load(f"Qcur-{L}", (NH, D))
    nq = Q.shape[0]; qpos = N - nq + np.arange(nq)
    for kvh in range(NKV):
        Kh, Vh = np.ascontiguousarray(K[:, kvh]), np.ascontiguousarray(V[:, kvh])
        mu = Kh.mean(0); Kc = Kh - mu
        _, _, Vt = np.linalg.svd(Kc[::4], full_matrices=False)
        B = Vt[:32]; P = Kc @ B.T; sc = np.abs(P).max(1, keepdims=True) / 127; P = np.round(P / sc) * sc
        for qi in range(nq - 1, nq - 1 - a.nq, -1):
            p = qpos[qi]; nk = p + 1
            W, O, Sl, Se = [], [], [], []
            for g in range(G):
                q = Q[qi, kvh * G + g]
                s = Kh[:nk] @ q / 16.0; w = np.exp(s - s.max()); w /= w.sum()
                W.append(w); O.append(w @ Vh[:nk])
                sl = P[:nk] @ (B @ q) / 16.0          # low-rank estimate of the logit (up to a per-head constant)
                Sl.append(sl); Se.append(s)
            for f in (0.01, 0.02, 0.05, 0.1):
                k = max(1, int(round(f * nk)))
                for src, S in (("lowrank", Sl), ("exact", Se)):
                    # per-head union
                    um = np.zeros(nk, bool)
                    for sg in S:
                        x = sg.copy(); x[:4] = np.inf; x[-64:] = np.inf
                        um[np.argpartition(-x, k)[:k]] = True
                    ku = int(um.sum())
                    # shared ranking with the same number of rows
                    sh = np.max([sg - lse(sg) for sg in S], axis=0); sh[:4] = np.inf; sh[-64:] = np.inf
                    sm = np.zeros(nk, bool); sm[np.argpartition(-sh, ku)[:ku]] = True
                    for name, m in ((f"{src}_union", um), (f"{src}_shared", sm)):
                        mass = np.mean([W[g][m].sum() for g in range(G)])
                        err = np.mean([np.linalg.norm((W[g] * m) @ Vh[:nk] / W[g][m].sum() - O[g]) / np.linalg.norm(O[g]) for g in range(G)])
                        rows.append(dict(layer=L, kvh=kvh, qpos=int(p), strat=name, frac=f, rows=ku / nk, mass=mass, relerr=err))
    print("layer", L, file=sys.stderr, flush=True)
with open(a.out, "w", newline="") as fo:
    wr = csv.DictWriter(fo, fieldnames=list(rows[0].keys())); wr.writeheader(); wr.writerows(rows)
