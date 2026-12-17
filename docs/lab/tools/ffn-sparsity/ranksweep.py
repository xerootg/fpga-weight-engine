#!/usr/bin/env python3
# Is the low-rank predictor's poor recall a rank problem, a calibration-data problem, or intrinsic?
# For a few layers: fit rank-r linear predictors of g = W_gate x and u = W_up x from calibration dumps, test on
# another text, sweep r. Also an in-sample bound (basis from the test text itself) and the full-span limit.
#   ranksweep.py MODEL CALIB_DUMPS(comma) TEST_DUMP OUT.csv layers(comma)
# SPDX-License-Identifier: GPL-3.0-only
import sys
import numpy as np
import weights as w

NFF, D = 17408, 5120


def silu(z):
    return z / (1 + np.exp(-z))


def topk_mask(score, k):
    K = int(round(k * score.shape[1]))
    idx = np.argpartition(-score, K - 1, axis=1)[:, :K]
    m = np.zeros(score.shape, bool)
    np.put_along_axis(m, idx, True, axis=1)
    return m


def fit(W, Xcal):
    # csvd: SVD of W C^1/2 inside the calibration span; returns (MV, Vm, V, sv) so that the rank-r estimate is
    # MV[:, :r] @ (Vm[:, :r].T @ ((V.T @ x) / sv))
    V, sv = w.data_basis(Xcal)
    M = (W @ V) * sv
    lam, Vm = np.linalg.eigh(M.T @ M)
    Vm = Vm[:, ::-1]
    return M @ Vm, Vm, V, sv


def predict(F, X, r):
    MV, Vm, V, sv = F
    z = (X @ V) / sv
    return (z @ Vm[:, :r]) @ MV[:, :r].T


def main():
    model, cal, test, outp, layers = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], [int(x) for x in sys.argv[5].split(",")]
    T = w.tensors(model)
    out = open(outp, "w")
    out.write("layer,fit,rank,g_relerr,u_relerr,recall50,energy50,recall25,energy25\n")
    for l in layers:
        Xc = w.load_x(cal, l)
        Xt = w.load_x(test, l)[16:]
        Wg = w.deq(T[f"blk.{l}.ffn_gate.weight"]); Wu = w.deq(T[f"blk.{l}.ffn_up.weight"])
        G, U = Xt @ Wg.T, Xt @ Wu.T
        A = silu(G) * U; aa = np.abs(A); e = A ** 2; et = e.sum(1)
        om50, om25 = topk_mask(aa, 0.5), topk_mask(aa, 0.25)
        for name, Xfit in (("calib", Xc), ("insample", Xt)):
            Fg, Fu = fit(Wg, Xfit), fit(Wu, Xfit)
            nmax = Fg[0].shape[1]
            for r in [16, 64, 128, 256, 512, 1024]:
                if r > nmax: r = nmax
                gh, uh = predict(Fg, Xt, r), predict(Fu, Xt, r)
                s = np.abs(silu(gh) * uh)
                row = [l, name, r, np.linalg.norm(G - gh) / np.linalg.norm(G), np.linalg.norm(U - uh) / np.linalg.norm(U)]
                for k, om in ((0.5, om50), (0.25, om25)):
                    m = topk_mask(s, k)
                    row += [((m & om).sum(1) / om.sum(1)).mean(), ((e * m).sum(1) / et).mean()]
                out.write(",".join(str(round(v, 4)) if isinstance(v, float) else str(v) for v in row) + "\n"); out.flush()
                print(row, flush=True)
                if r == nmax: break


if __name__ == "__main__":
    main()
