#!/usr/bin/env python3
"""Can the output projection (lm_head, 248,320 x 5,120, 874 MB as Q5_K, 6.5% of decode bytes) be read
partially? Real final hidden states (result_norm from dumpqk) against the dequantized lm_head.

Index: k-means clusters of vocab rows (IVF). Per query, rank clusters by centroid . h, read clusters in that
order until a row budget is reached, compute exact logits inside. Also a provable variant: cluster upper
bound c.h + r_max*||h|| (Cauchy-Schwarz), stop when the k-th best exact logit beats every unread bound.
Plus SimHash (b-bit sign codes of rows, Hamming rank). Metrics: top-1 hit, top-20 recall, softmax mass.
GPL-3.0-only.
"""
import argparse, csv, sys, time
import numpy as np

ap = argparse.ArgumentParser()
ap.add_argument("lmhead")       # .npy f16 [V, D]
ap.add_argument("hidden")       # result_norm.f16
ap.add_argument("--clusters", type=int, default=2048)
ap.add_argument("--iters", type=int, default=8)
ap.add_argument("--out", required=True)
a = ap.parse_args()

W = np.load(a.lmhead).astype(np.float32)
V, D = W.shape
H = np.fromfile(a.hidden, dtype=np.float16).astype(np.float32).reshape(-1, D)
print("vocab", V, "queries", H.shape[0], file=sys.stderr)
Z = H @ W.T                                    # exact logits [nq, V]
top1 = Z.argmax(1)
top20 = np.argsort(-Z, 1)[:, :20]
P = np.exp(Z - Z.max(1, keepdims=True)); P /= P.sum(1, keepdims=True)

# k-means (inner-product assignment on raw rows), initialised from a random subset
rng = np.random.default_rng(0)
C = W[rng.choice(V, a.clusters, replace=False)].copy()
t0 = time.time()
for it in range(a.iters):
    # assign by L2: argmin ||w - c||^2 = argmax (w.c - |c|^2/2)
    best = np.empty(V, np.int64)
    cn = 0.5 * (C * C).sum(1)
    for i in range(0, V, 16384):
        best[i:i+16384] = (W[i:i+16384] @ C.T - cn).argmax(1)
    cnt = np.bincount(best, minlength=a.clusters)
    S = np.zeros_like(C)
    np.add.at(S, best, W)
    nz = cnt > 0
    C[nz] = S[nz] / cnt[nz, None]
    print(f"kmeans iter {it} {time.time()-t0:.0f}s empty={int((~nz).sum())} max={cnt.max()}", file=sys.stderr)
rad = np.zeros(a.clusters, np.float32)
d = np.linalg.norm(W - C[best], axis=1)
np.maximum.at(rad, best, d)
members = [np.where(best == c)[0] for c in range(a.clusters)]
sizes = np.array([len(m) for m in members])

rows = []
budgets = [0.01, 0.02, 0.05, 0.1, 0.2, 0.3]
for qi in range(H.shape[0]):
    h = H[qi]
    cs = C @ h
    order = np.argsort(-cs)
    cum = np.cumsum(sizes[order])
    for f in budgets:
        nc = int(np.searchsorted(cum, f * V)) + 1
        sel = np.concatenate([members[c] for c in order[:nc]])
        sset = np.zeros(V, bool); sset[sel] = True
        rows.append(dict(q=qi, method="ivf", budget=f, rows_read=float(sset.mean()), top1=int(sset[top1[qi]]),
                         top20=float(sset[top20[qi]].mean()), mass=float(P[qi, sset].sum())))
    # provable top-20 via Cauchy-Schwarz bounds
    hn = np.linalg.norm(h)
    ub = cs + rad * hn
    uorder = np.argsort(-ub)
    best20 = np.full(20, -np.inf); read = 0
    for j, c in enumerate(uorder):
        if ub[c] <= best20.min():
            break
        z = Z[qi, members[c]]
        read += len(members[c])
        best20 = np.sort(np.r_[best20, z])[-20:]
    rows.append(dict(q=qi, method="ivf_exact_top20", budget=1.0, rows_read=read / V, top1=1, top20=1.0, mass=float("nan")))

for b in (64, 256):
    R = rng.standard_normal((D, b)).astype(np.float32)
    code = (W @ R) > 0
    for qi in range(H.shape[0]):
        qc = (H[qi] @ R) > 0
        agree = (code == qc).sum(1)
        order = np.argsort(-agree, kind="stable")
        for f in budgets:
            sset = np.zeros(V, bool); sset[order[: int(f * V)]] = True
            rows.append(dict(q=qi, method=f"simhash{b}", budget=f, rows_read=f, top1=int(sset[top1[qi]]),
                             top20=float(sset[top20[qi]].mean()), mass=float(P[qi, sset].sum())))

with open(a.out, "w", newline="") as fo:
    w = csv.DictWriter(fo, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
print("cluster size min/median/max", sizes.min(), np.median(sizes), sizes.max(),
      "radius/mean-row-norm", float(rad.mean() / np.linalg.norm(W, axis=1).mean()), file=sys.stderr)
