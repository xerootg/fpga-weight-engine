#!/usr/bin/env python3
# Low-rank predictor with a long calibration: x x^T accumulated by ffnsparse FS_COV over ~24k wikitext tokens.
# Predictor: g^ = (W_gate P)(P^T x), u^ = (W_up P)(P^T x), P = top-r eigenvectors of the calibration second moment.
# Test on the code-text dump. Optionally (csvd) the data-weighted rank-r fit of W C^1/2.
#   ranksweep2.py MODEL COVDIR TEST_DUMP OUT.csv layers(comma) [csvd_layers(comma)]
# SPDX-License-Identifier: GPL-3.0-only
import sys
import numpy as np
import weights as w
from ranksweep import silu, topk_mask

D = 5120


def main():
    model, covd, test, outp = sys.argv[1:5]
    layers = [int(x) for x in sys.argv[5].split(",")]
    csvd_layers = [int(x) for x in sys.argv[6].split(",")] if len(sys.argv) > 6 else []
    T = w.tensors(model)
    out = open(outp, "w")
    out.write("layer,fit,rank,g_relerr,u_relerr,recall50,energy50,recall25,energy25,x_var_captured\n")
    for l in layers:
        C = np.fromfile(f"{covd}/cov_{l}.f64", dtype=np.float64).reshape(D, D)
        C = np.tril(C) + np.tril(C, -1).T
        lam, V = np.linalg.eigh(C.astype(np.float32))
        lam, V = lam[::-1], V[:, ::-1]
        Xt = w.load_x(test, l)[16:]
        Wg = w.deq(T[f"blk.{l}.ffn_gate.weight"]); Wu = w.deq(T[f"blk.{l}.ffn_up.weight"])
        G, U = Xt @ Wg.T, Xt @ Wu.T
        A = silu(G) * U; aa = np.abs(A); e = A ** 2; et = e.sum(1)
        om = {0.5: topk_mask(aa, 0.5), 0.25: topk_mask(aa, 0.25)}
        Rmax = 2048
        WgP, WuP = Wg @ V[:, :Rmax], Wu @ V[:, :Rmax]
        Z = Xt @ V[:, :Rmax]
        xtot = (Xt ** 2).sum()
        fits = [("pca_wiki", WgP, WuP, Z)]
        if l in csvd_layers:
            # rank-r of W C^1/2 (C from calibration): A = W C^1/2 Vm_r, B = Vm_r^T C^-1/2
            sq = np.sqrt(np.maximum(lam, lam[0] * 1e-10)).astype(np.float32)
            for nm, W in (("g", Wg), ("u", Wu)):
                M = (W @ V) * sq
                ev, Vm = np.linalg.eigh(M.T @ M)
                Vm = Vm[:, ::-1][:, :Rmax]
                B = (Vm.T / sq) @ V.T            # Rmax x D
                A_ = M @ Vm                        # D-weighted factor: W C^1/2 Vm_r
                if nm == "g": Bg, Ag = B, A_
                else: Bu, Au = B, A_
            fits.append(("csvd_wiki", Ag, Au, None))
        for name, PA_g, PA_u, Zt in fits:
            for r in [64, 128, 256, 512, 1024, 2048]:
                if Zt is not None:
                    gh, uh = Zt[:, :r] @ PA_g[:, :r].T, Zt[:, :r] @ PA_u[:, :r].T
                    cap = (Zt[:, :r] ** 2).sum() / xtot
                else:
                    gh, uh = (Xt @ Bg[:r].T) @ Ag[:, :r].T, (Xt @ Bu[:r].T) @ Au[:, :r].T
                    cap = float("nan")
                s = np.abs(silu(gh) * uh)
                row = [l, name, r, np.linalg.norm(G - gh) / np.linalg.norm(G), np.linalg.norm(U - uh) / np.linalg.norm(U)]
                for k in (0.5, 0.25):
                    m = topk_mask(s, k)
                    row += [((m & om[k]).sum(1) / om[k].sum(1)).mean(), ((e * m).sum(1) / et).mean()]
                row.append(cap)
                out.write(",".join(str(round(float(v), 4)) if not isinstance(v, str) else v for v in row) + "\n"); out.flush()
                print(row, flush=True)


if __name__ == "__main__":
    main()
