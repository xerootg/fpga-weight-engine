#!/usr/bin/env python3
"""Follow-ups to kv_lsh.py on the same dump:
 (1) quantized-KV baseline: relative error of the head output when all keys are read but K and V are
     stored as q4_0 / q8_0 style blocks (32 values, absmax scale), versus f16;
 (2) stale selection: pick the key set with the query of d tokens earlier (d = 0, 1, 4, 16), always add
     the 64 most recent keys and 4 sinks, score the current query. If a selection made one token late is
     still good, the index scan can run off the critical path (e.g. on the FPGA, overlapped with the
     next token) instead of serially inside each layer.
Selection uses 4-bit K scoring (k4) and the oracle; budgets are per query head; mass/error per head,
rows read = union over the 6 query heads of one KV head. GPL-3.0-only."""
import argparse, csv, os, sys
import numpy as np
ap = argparse.ArgumentParser()
ap.add_argument("dump"); ap.add_argument("--layers", required=True); ap.add_argument("--out", required=True)
ap.add_argument("--nq", type=int, default=16)
a = ap.parse_args()
NH, NKV, D, G = 24, 4, 256, 6
N = len(np.fromfile(os.path.join(a.dump, "tokens.i32"), dtype=np.int32))
def load(n, s): return np.fromfile(os.path.join(a.dump, n + ".f16"), np.float16).astype(np.float32).reshape(-1, *s)
def qblk(x, bits):
    y = x.reshape(-1, 32); m = (1 << (bits - 1)) - 1
    sc = np.abs(y).max(1, keepdims=True) / m + 1e-12
    return (np.clip(np.round(y / sc), -m - 1, m) * sc).reshape(x.shape)
rows = []
fracs = (0.01, 0.02, 0.05, 0.1)
DMAX = 16
for L in [int(x) for x in a.layers.split(",")]:
    K, V, Q = load(f"Kcur-{L}", (NKV, D)), load(f"Vcur-{L}", (NKV, D)), load(f"Qcur-{L}", (NH, D))
    nq = Q.shape[0]; qpos = N - nq + np.arange(nq)
    # the stale query of the oldest position used is DMAX rows further back; a negative index would wrap silently
    if not 1 <= a.nq <= nq - DMAX:
        sys.exit(f"kv_stale: layer {L} has {nq} query rows; --nq must be 1..{nq - DMAX} "
                 f"(stale queries reach {DMAX} rows back)")
    for kvh in range(NKV):
        Kh, Vh = np.ascontiguousarray(K[:, kvh]), np.ascontiguousarray(V[:, kvh])
        sc = np.abs(Kh).max(1, keepdims=True) / 7 + 1e-12
        K4 = np.clip(np.round(Kh / sc), -7, 7) * sc
        Kq = {b: qblk(Kh, b) for b in (4, 8)}; Vq = {b: qblk(Vh, b) for b in (4, 8)}
        for qi in range(nq - 1, nq - 1 - a.nq, -1):
            p = qpos[qi]; nk = p + 1
            acc = {}
            for g in range(G):
                h = kvh * G + g; q = Q[qi, h]
                s = Kh[:nk] @ q / 16.0
                w = np.exp(s - s.max()); w /= w.sum(); o = w @ Vh[:nk]; on = np.linalg.norm(o)
                for b in (4, 8):
                    sb = Kq[b][:nk] @ q / 16.0; wb = np.exp(sb - sb.max()); wb /= wb.sum()
                    e = np.linalg.norm(wb @ Vq[b][:nk] - o) / on
                    acc.setdefault((f"kv_q{b}_full", 0, 1.0), []).append((1.0, 1.0, e))
                for d in (0, 1, 4, DMAX):
                    qs = Q[qi - d, h]; nks = nk - d
                    for strat in ("oracle", "k4"):
                        if strat == "oracle":
                            ss = Kh[:nks] @ qs
                        else:
                            ss = K4[:nks] @ qs
                        ss = np.r_[ss, np.full(d, np.inf)]   # keys newer than the stale query: always read
                        ss[:4] = np.inf; ss[-64:] = np.inf
                        order = np.argsort(-ss, kind="stable")
                        for f in fracs:
                            k = max(1, int(round(f * nk)))
                            sel = order[:k]
                            ws = w[sel]; m = ws.sum()
                            e = np.linalg.norm(ws @ Vh[sel] / m - o) / on
                            acc.setdefault((strat, d, f), []).append((sel, m, e))
            for (strat, d, f), v in acc.items():
                if strat.startswith("kv_q"):
                    u = 1.0
                else:
                    um = np.zeros(nk, bool)
                    for sel, _, _ in v: um[sel] = True
                    u = um.mean()
                rows.append(dict(layer=L, kvh=kvh, qpos=int(p), strat=strat, stale=d, frac=f, union_frac=float(u),
                                 mass=float(np.mean([x[1] for x in v])), relerr=float(np.mean([x[2] for x in v]))))
    print("layer", L, "done", file=sys.stderr, flush=True)
with open(a.out, "w", newline="") as fo:
    wr = csv.DictWriter(fo, fieldnames=list(rows[0].keys())); wr.writeheader(); wr.writerows(rows)
