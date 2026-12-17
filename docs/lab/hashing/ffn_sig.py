#!/usr/bin/env python3
"""Hashed activation signatures as FFN-row predictors (small study, 256 tokens x 3 layers).
x = FFN input (attn_post_norm), h = SwiGLU output (17,408 neurons). Energy proxy per neuron: h_i^2
(column norms of ffn_down ignored). Train on the first 192 tokens, test on the last 64.
Predictors for the top-k neuron set of a test token:
  static : neurons ranked by mean h^2 over train tokens (one fixed hot set)
  nn-simhash-b : active set of the train token whose b-bit SimHash of x is nearest (Hamming)
  nn-exact : active set of the train token with the highest cosine(x) (what an ideal SimHash would find)
  nn-best : the train token whose active set captures the most energy, chosen per test token with hindsight;
            the ceiling for any memo that reuses one earlier token's active set, whatever its key
Metric: energy of the test token's h captured by the predicted set of size k.
GPL-3.0-only."""
import sys, os, csv
import numpy as np
d = sys.argv[1]; out = sys.argv[2]
rng = np.random.default_rng(0)
rows = []
for L in (11, 31, 51):
    X = np.fromfile(f"{d}/attn_post_norm-{L}.f16", np.float16).astype(np.float32).reshape(-1, 5120)
    H = np.fromfile(f"{d}/ffn_swiglu-{L}.f16", np.float16).astype(np.float32).reshape(-1, 17408)
    E = H * H
    tr, te = slice(0, 192), slice(192, 256)
    static = np.argsort(-E[tr].mean(0))
    Xn = X / np.linalg.norm(X, axis=1, keepdims=True)
    for frac in (0.05, 0.1, 0.2, 0.3, 0.5):
        k = int(frac * 17408)
        o = dict(layer=L, frac=frac)
        # oracle (own top-k) energy
        srt = -np.sort(-E[te], axis=1)
        o["oracle"] = float((srt[:, :k].sum(1) / E[te].sum(1)).mean())
        o["static"] = float((E[te][:, static[:k]].sum(1) / E[te].sum(1)).mean())
        sim = Xn[te] @ Xn[tr].T
        nn = sim.argmax(1)
        acc = []
        for i, j in enumerate(nn):
            sel = np.argsort(-E[tr][j])[:k]
            e = E[192 + i]; acc.append(e[sel].sum() / e.sum())
        o["nn_exact"] = float(np.mean(acc))
        M = np.zeros((192, 17408), np.float32)
        M[np.arange(192)[:, None], np.argsort(-E[tr], axis=1)[:, :k]] = 1
        o["nn_best"] = float(((E[te] @ M.T) / E[te].sum(1, keepdims=True)).max(1).mean())
        for b in (16, 64, 256):
            R = rng.standard_normal((5120, b)).astype(np.float32)
            C = (X @ R) > 0
            ham = (C[te][:, None, :] != C[tr][None, :, :]).sum(2)
            nn = ham.argmin(1); acc = []
            for i, j in enumerate(nn):
                sel = np.argsort(-E[tr][j])[:k]
                e = E[192 + i]; acc.append(e[sel].sum() / e.sum())
            o[f"nn_simhash{b}"] = float(np.mean(acc))
        o["mean_nn_cos"] = float(sim.max(1).mean())
        rows.append(o)
        print(o, file=sys.stderr)
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
