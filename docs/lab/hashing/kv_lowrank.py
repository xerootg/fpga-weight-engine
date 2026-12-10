#!/usr/bin/env python3
"""Smaller scoring index than 4-bit K: rank keys by a low-rank projection (Loki-style). Keys are centred
per KV head (the q.mean term is the same for every key, so ranking is unchanged), projected on the top-r
principal directions and stored as int8 (r bytes + 2 B scale per key-head). Same metrics as kv_lsh.py.
Also a 2-bit K copy (k2). GPL-3.0-only."""
import argparse, csv, os, sys
import numpy as np
ap = argparse.ArgumentParser()
ap.add_argument("dump"); ap.add_argument("--layers", required=True); ap.add_argument("--out", required=True)
ap.add_argument("--nq", type=int, default=16)
a = ap.parse_args()
NH, NKV, D, G = 24, 4, 256, 6
N = len(np.fromfile(os.path.join(a.dump, "tokens.i32"), dtype=np.int32))
def load(n, s): return np.fromfile(os.path.join(a.dump, n + ".f16"), np.float16).astype(np.float32).reshape(-1, *s)
rows = []
fracs = (0.01, 0.02, 0.05, 0.1)
for L in [int(x) for x in a.layers.split(",")]:
    K, V, Q = load(f"Kcur-{L}", (NKV, D)), load(f"Vcur-{L}", (NKV, D)), load(f"Qcur-{L}", (NH, D))
    nq = Q.shape[0]; qpos = N - nq + np.arange(nq)
    for kvh in range(NKV):
        Kh, Vh = np.ascontiguousarray(K[:, kvh]), np.ascontiguousarray(V[:, kvh])
        mu = Kh.mean(0); Kc = Kh - mu
        _, sv, Vt = np.linalg.svd(Kc[::4], full_matrices=False)
        ev = (sv ** 2).cumsum() / (sv ** 2).sum()
        idx = {}
        for r in (16, 32, 64):
            P = Kc @ Vt[:r].T
            sc = np.abs(P).max(1, keepdims=True) / 127 + 1e-12
            idx[f"pca{r}i8"] = (np.round(P / sc) * sc, Vt[:r])
        sc2 = np.abs(Kh).max(1, keepdims=True) / 1.5 + 1e-12
        K2 = np.clip(np.round(Kh / sc2 - 0.5) + 0.5, -1.5, 1.5) * sc2     # 4 levels
        for qi in range(nq - 1, nq - 1 - a.nq, -1):
            p = qpos[qi]; nk = p + 1
            acc = {}
            for g in range(G):
                q = Q[qi, kvh * G + g]
                s = Kh[:nk] @ q / 16.0
                w = np.exp(s - s.max()); w /= w.sum(); o = w @ Vh[:nk]; on = np.linalg.norm(o)
                cands = {name: P[:nk] @ (B @ q) for name, (P, B) in idx.items()}
                cands["k2"] = K2[:nk] @ q
                for name, ss in cands.items():
                    ss = ss.copy(); ss[:4] = np.inf; ss[-64:] = np.inf
                    order = np.argsort(-ss, kind="stable")
                    for f in fracs:
                        k = max(1, int(round(f * nk))); sel = order[:k]
                        ws = w[sel]; m = ws.sum()
                        acc.setdefault((name, f), []).append((sel, m, np.linalg.norm(ws @ Vh[sel] / m - o) / on))
            for (name, f), v in acc.items():
                um = np.zeros(nk, bool)
                for sel, _, _ in v: um[sel] = True
                rows.append(dict(layer=L, kvh=kvh, qpos=int(p), strat=name, frac=f, union_frac=float(um.mean()),
                                 mass=float(np.mean([x[1] for x in v])), relerr=float(np.mean([x[2] for x in v])),
                                 ev16=float(ev[15]), ev32=float(ev[31]), ev64=float(ev[63])))
    print("layer", L, "done", file=sys.stderr, flush=True)
with open(a.out, "w", newline="") as fo:
    wr = csv.DictWriter(fo, fieldnames=list(rows[0].keys())); wr.writeheader(); wr.writerows(rows)
