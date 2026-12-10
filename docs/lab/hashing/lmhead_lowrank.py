#!/usr/bin/env python3
"""lm_head two-stage: score every vocab row with a rank-r int8 projection (r bytes per row), then read the full
rows of the top-M non-special candidates plus the special rows and compute exact logits. Metrics: top-1 hit,
top-20 recall, softmax mass of the candidate set. Basis = top-r eigenvectors of W^T W (in-sample, the matrix
itself; no data needed).
GPL-3.0-only."""
import sys, csv
import numpy as np
W = np.load(sys.argv[1]).astype(np.float32); H = np.fromfile(sys.argv[2], np.float16).astype(np.float32).reshape(-1, W.shape[1])
out = sys.argv[3]
V, D = W.shape
Z = H @ W.T
# Special tokens (ids >= 248044: <|endoftext|>, <|im_end|>, ...) are always read (276 rows, 0.1%) and are
# excluded from the targets: on this prompt <|im_end|> is the raw argmax at every position, which would make
# top-1 trivially easy for any index that keeps it.
SPECIAL = 248044
Zt = Z.copy(); Zt[:, SPECIAL:] = -np.inf
top1 = Zt.argmax(1); top20 = np.argsort(-Zt, 1)[:, :20]
P = np.exp(Zt - Zt.max(1, keepdims=True)); P /= P.sum(1, keepdims=True)   # over non-special rows
G = W.T @ W
ev, U = np.linalg.eigh(G); U = U[:, ::-1]; ev = ev[::-1]
print("energy in top 64/128/256/512 directions:", [float(ev[:r].sum() / ev.sum()) for r in (64, 128, 256, 512)], file=sys.stderr)
rows = []
bases = {}
for r in (64, 128, 256, 512):
    bases[("WtW", r)] = U[:, :r]
# data-aware basis: principal directions of the hidden states, fitted on the first half of the queries only;
# metrics for this basis use the second half (out of sample)
Hc = H[: len(H) // 2]
_, _, Vh = np.linalg.svd(Hc - Hc.mean(0), full_matrices=False)
for r in (32, 64, 128):
    bases[("Hpca", r)] = Vh[:r].T
for (kind, r), B in bases.items():
    test = np.arange(len(H) // 2, len(H)) if kind == "Hpca" else np.arange(len(H))
    Wr = W @ B
    sc = np.abs(Wr).max(1, keepdims=True) / 127; Wr = np.round(Wr / sc) * sc
    # the special rows are always read on top of the budget, so only the non-special rows are ranked
    S = (H[test] @ B) @ Wr[:SPECIAL].T
    order = np.argsort(-S, 1)
    for M in (0.001, 0.005, 0.01, 0.02, 0.05):
        m = int(M * V)                               # non-special candidate rows
        cand = order[:, :m]
        t1 = np.mean([top1[i] in set(cand[j]) for j, i in enumerate(test)])
        t20 = np.mean([len(set(top20[i]) & set(cand[j])) / 20 for j, i in enumerate(test)])
        mass = np.mean([P[i, cand[j]].sum() for j, i in enumerate(test)])
        idx_frac = (r + 2) / 3520                    # int8 index vs a Q5_K row (3,520 B)
        rows.append(dict(basis=kind, rank=r, cand_frac=M, top1=t1, top20=t20, mass=mass, index_frac=idx_frac,
                         total_frac=idx_frac + (m + V - SPECIAL) / V))
        print(rows[-1], file=sys.stderr)
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
