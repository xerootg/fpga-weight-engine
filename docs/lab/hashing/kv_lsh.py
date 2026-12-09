#!/usr/bin/env python3
"""Sparse-KV selection study on real Q/K/V dumps (dumpqk output).

For each full-attention layer and query position in the dumped tail, compute exact causal attention,
then score selection strategies by the fraction of keys fetched:
  oracle   : true top-k by attention probability (lower bound)
  window   : 4 sink tokens + most recent keys
  simhash  : b-bit sign codes of random projections, Hamming rank (keys centred or raw)
  pcasign  : sign codes on the top-b principal directions of the (centred) keys
  k4       : exact-order scoring against a 4-bit per-row quantized copy of K
  sparq32  : partial dot product over the 32 largest-|q| dimensions (SparQ-style)
All non-oracle strategies always keep the 4 sink tokens and the 64 most recent keys.
Selection is made per query head, and the bytes fetched are the union over the 6 query heads
that share one KV head (GQA), because the KV head's rows are what memory reads.
Metrics: attention-mass recall and relative L2 error of the head output.
GPL-3.0-only.
"""
import argparse, csv, os, sys
import numpy as np

ap = argparse.ArgumentParser()
ap.add_argument("dump")
ap.add_argument("--layers", default="3,7,11,15,19,23,27,31,35,39,43,47,51,55,59,63")
ap.add_argument("--nq", type=int, default=64, help="query positions used (from the end)")
ap.add_argument("--qstride", type=int, default=4)
ap.add_argument("--fracs", default="0.005,0.01,0.02,0.05,0.1,0.2")
ap.add_argument("--bits", default="32,64,128")
ap.add_argument("--out", required=True)
a = ap.parse_args()

NH, NKV, D = 24, 4, 256
G = NH // NKV
rng = np.random.default_rng(1)
fracs = [float(x) for x in a.fracs.split(",")]
bits_list = [int(x) for x in a.bits.split(",")]
tok = np.fromfile(os.path.join(a.dump, "tokens.i32"), dtype=np.int32)
N = len(tok)

def load(name, per_tok):
    x = np.fromfile(os.path.join(a.dump, name + ".f16"), dtype=np.float16)
    return x.reshape(-1, *per_tok).astype(np.float32)

rows = []
proj = {b: rng.standard_normal((D, b)).astype(np.float32) for b in bits_list}

def union_frac(sel_per_qhead, nkeys):
    # sel_per_qhead: list of G boolean masks
    u = np.zeros(nkeys, bool)
    for s in sel_per_qhead:
        u[s] = True
    return u.mean()

for L in [int(x) for x in a.layers.split(",")]:
    K = load(f"Kcur-{L}", (NKV, D))
    V = load(f"Vcur-{L}", (NKV, D))
    Q = load(f"Qcur-{L}", (NH, D))
    assert K.shape[0] == N and V.shape[0] == N, (K.shape, V.shape, N)
    nq_all = Q.shape[0]
    qpos = N - nq_all + np.arange(nq_all)
    pick = np.arange(nq_all - 1, -1, -a.qstride)[: a.nq]
    for kvh in range(NKV):
        Kh, Vh = np.ascontiguousarray(K[:, kvh]), np.ascontiguousarray(V[:, kvh])
        mu = Kh.mean(0)
        Kc = Kh - mu
        # PCA basis on centred keys
        _, _, Vt = np.linalg.svd(Kc[:: max(1, N // 8192)], full_matrices=False)
        codes = {}
        for b in bits_list:
            codes[("simhash_c", b)] = (Kc @ proj[b]) > 0
            codes[("simhash_raw", b)] = (Kh @ proj[b]) > 0
            if b <= D:
                codes[("pcasign", b)] = (Kc @ Vt[:b].T) > 0
        # 4-bit symmetric per-row quantized keys (scoring copy, 128 B + scale per key-head instead of 512 B)
        sc = np.abs(Kh).max(1, keepdims=True) / 7 + 1e-12
        K4 = np.clip(np.round(Kh / sc), -7, 7) * sc
        for qi in pick:
            p = qpos[qi]
            nk = p + 1
            res = {}
            sels = {}  # strategy -> frac -> list of G masks
            for g in range(G):
                h = kvh * G + g
                q = Q[qi, h]
                s = (Kh[:nk] @ q) / np.sqrt(D)
                w = np.exp(s - s.max()); w /= w.sum()
                o = w @ Vh[:nk]
                on = np.linalg.norm(o) + 1e-12
                order_true = np.argsort(-w)
                cand = {"oracle": order_true}
                # window: sinks first then recent
                cand["window"] = np.r_[np.arange(4), np.arange(nk - 1, 3, -1)]
                for nm, sk in (("k4", K4[:nk] @ q),
                               ("sparq32", Kh[:nk][:, np.argsort(-np.abs(q))[:32]] @ q[np.argsort(-np.abs(q))[:32]])):
                    sk = sk.copy(); sk[:4] += 1e6; sk[-64:] += 1e6
                    cand[nm] = np.argsort(-sk, kind="stable")
                for (name, b), C in codes.items():
                    if name == "pcasign":
                        qc = (q @ Vt[:b].T) > 0
                    elif name == "simhash_c":
                        qc = (q @ proj[b]) > 0
                    else:
                        qc = (q @ proj[b]) > 0
                    agree = (C[:nk] == qc).sum(1).astype(np.float32)
                    agree[:4] += 1e6          # always keep sinks
                    agree[-64:] += 1e6        # and the 64 most recent keys
                    cand[f"{name}{b}"] = np.argsort(-agree, kind="stable")
                for strat, order in cand.items():
                    # selections are prefixes of one ordering: accumulate the partial output segment by segment
                    acc = np.zeros(D, np.float32); msum = 0.0; prev = 0
                    for f in fracs:
                        k = max(1, int(round(f * nk)))
                        idx = order[prev:k]
                        if len(idx):
                            wi = w[idx]
                            acc += wi @ Vh[idx]; msum += float(wi.sum())
                        prev = k
                        err = np.linalg.norm(acc / msum - o) / on
                        r = res.setdefault((strat, f), [0.0, 0.0])
                        r[0] += msum / G; r[1] += err / G
                        sels.setdefault((strat, f), []).append(order[:k])
            for (strat, f), (mass, err) in res.items():
                rows.append(dict(layer=L, kvh=kvh, qpos=int(p), nkeys=int(nk), strat=strat, frac=f,
                                 union_frac=float(union_frac(sels[(strat, f)], nk)), mass=float(mass), relerr=float(err)))
    print(f"layer {L} done", file=sys.stderr, flush=True)

with open(a.out, "w", newline="") as fo:
    wr = csv.DictWriter(fo, fieldnames=list(rows[0].keys()))
    wr.writeheader(); wr.writerows(rows)
