#!/usr/bin/env python3
# Causal "activation-space reuse" predictor: express this token's FFN input x_t as a ridge least-squares
# combination of the previous k tokens' inputs, then predict g_t and u_t with the same coefficients applied to
# the cached g, u of those tokens (g = W_gate x is linear, so if x_t lies in the span of recent x's, so does g_t).
# No weight reads; costs k x n_ff cached activations per layer.
#   pastls.py DUMP OUT.csv layers(comma) [k list]
# SPDX-License-Identifier: GPL-3.0-only
import sys
import numpy as np
from ranksweep import silu, topk_mask

D, NFF = 5120, 17408


def load(d, n, l, dim):
    return np.fromfile(f"{d}/{n}_{l}.f16", dtype=np.float16).astype(np.float32).reshape(-1, dim)


def main():
    dump, outp = sys.argv[1], sys.argv[2]
    layers = [int(x) for x in sys.argv[3].split(",")]
    ks = [int(x) for x in sys.argv[4].split(",")] if len(sys.argv) > 4 else [16, 64, 256]
    out = open(outp, "w")
    out.write("layer,k,x_resid,g_relerr,u_relerr,recall50,energy50,recall25,energy25,static_recall50\n")
    for l in layers:
        X, G, U = load(dump, "x", l, D), load(dump, "g", l, NFF), load(dump, "u", l, NFF)
        A = silu(G) * U
        for k in ks:
            t0 = max(16, 8)
            rows = []
            for t in range(t0, len(X)):
                lo = max(1, t - k)                      # skip position 0 (attention-sink outlier token)
                Xb = X[lo:t]
                Gm = Xb @ Xb.T
                lam = 1e-3 * np.trace(Gm) / len(Gm)
                c = np.linalg.solve(Gm + lam * np.eye(len(Gm), dtype=np.float32), Xb @ X[t])
                xr = np.linalg.norm(X[t] - c @ Xb) / np.linalg.norm(X[t])
                gh, uh = c @ G[lo:t], c @ U[lo:t]
                rows.append((t, xr, gh, uh))
            T = np.array([r[0] for r in rows])
            GH = np.stack([r[2] for r in rows]); UH = np.stack([r[3] for r in rows])
            At = A[T]; aa = np.abs(At); e = At ** 2; et = e.sum(1)
            s = np.abs(silu(GH) * UH)
            st = np.broadcast_to(np.abs(A[1:t0]).mean(0), aa.shape)  # static baseline from the first tokens
            res = [l, k, np.mean([r[1] for r in rows]),
                   np.linalg.norm(G[T] - GH) / np.linalg.norm(G[T]), np.linalg.norm(U[T] - UH) / np.linalg.norm(U[T])]
            for kk in (0.5, 0.25):
                om, m = topk_mask(aa, kk), topk_mask(s, kk)
                res += [((m & om).sum(1) / om.sum(1)).mean(), ((e * m).sum(1) / et).mean()]
            om, m = topk_mask(aa, 0.5), topk_mask(np.asarray(st), 0.5)
            res.append(((m & om).sum(1) / om.sum(1)).mean())
            out.write(",".join(f"{v:.4f}" if isinstance(v, float) else str(v) for v in res) + "\n"); out.flush()
            print(res, flush=True)


if __name__ == "__main__":
    main()
