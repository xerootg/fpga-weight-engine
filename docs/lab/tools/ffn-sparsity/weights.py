#!/usr/bin/env python3
# Weight-side helpers for the FFN sparsity lab (SPDX-License-Identifier: GPL-3.0-only).
#   weights.py bytes  MODEL                      -> per-layer byte counts of FFN vs other tensors (CSV on stdout)
#   weights.py wnorm  MODEL OUT                  -> ||W_down[:, i]|| per layer as f32 [n_layer x n_ff]
#   weights.py lowrank MODEL KIND R XDUMP OUT    -> rank-R predictor factors for gate and up
#        KIND wsvd: truncated SVD of W (data-free)
#        KIND pca : project x onto its top-R principal directions from a calibration dump (data-aware)
#        KIND csvd: SVD of W C^1/2 with C the x second-moment matrix (best rank-R under the data, in L2)
#   XDUMP may list several dump dirs separated by commas.
import os, sys, struct
import numpy as np
sys.path.insert(0, os.path.expanduser("~/llama.cpp/gguf-py"))
import gguf
from gguf.quants import dequantize

NL, NFF, D = 64, 17408, 5120


def tensors(path):
    r = gguf.GGUFReader(path)
    return {t.name: t for t in r.tensors}


def deq(t):
    return np.asarray(dequantize(t.data, t.tensor_type), dtype=np.float32).reshape(int(t.shape[1]), int(t.shape[0]))


def load_x(xdump, l, maxn=None):
    # xdump may be several dump dirs joined with ','
    x = np.concatenate([np.fromfile(f"{d}/x_{l}.f16", dtype=np.float16).astype(np.float32).reshape(-1, D) for d in xdump.split(",")])
    return x if maxn is None else x[:maxn]


def data_basis(X):
    # right singular vectors / values of X (n x D, n << D) via the n x n Gram matrix: no D x D eigensolve
    w, U = np.linalg.eigh(X @ X.T)
    keep = w > w.max() * 1e-8
    w, U = w[keep][::-1], U[:, keep][:, ::-1]
    s = np.sqrt(w)
    V = (X.T @ U) / s                                     # D x n', orthonormal columns
    return V.astype(np.float32), (s / np.sqrt(len(X))).astype(np.float32)


def rsvd(M, r, rng, oversample=32, iters=2):
    # randomized SVD of M (m x n), returns U (m x r), S (r), Vt (r x n)
    Q = M @ rng.standard_normal((M.shape[1], r + oversample)).astype(np.float32)
    for _ in range(iters):
        Q, _ = np.linalg.qr(Q)
        Q = M @ (M.T @ Q)
    Q, _ = np.linalg.qr(Q)
    Ub, S, Vt = np.linalg.svd(Q.T @ M, full_matrices=False)
    return (Q @ Ub)[:, :r], S[:r], Vt[:r]


def main():
    cmd, model = sys.argv[1], sys.argv[2]
    T = tensors(model)
    if cmd == "bytes":
        print("layer,ffn_bytes,other_bytes,ffn_down_bytes,types")
        for l in range(NL):
            ffn = other = down = 0; types = []
            for n, t in T.items():
                if not n.startswith(f"blk.{l}."): continue
                if n.split(".")[2] in ("ffn_gate", "ffn_up", "ffn_down"):
                    ffn += t.n_bytes; types.append(f"{n.split('.')[2]}={t.tensor_type.name}")
                    if "ffn_down" in n: down += t.n_bytes
                else: other += t.n_bytes
            print(f"{l},{ffn},{other},{down},{' '.join(types)}")
        rest = sum(t.n_bytes for n, t in T.items() if not n.startswith("blk."))
        print(f"# non-block bytes (embeddings, output head): {rest}")
        return
    if cmd == "wnorm":
        out = open(sys.argv[3], "wb")
        for l in range(NL):
            W = deq(T[f"blk.{l}.ffn_down.weight"])  # (D, NFF)
            np.linalg.norm(W, axis=0).astype(np.float32).tofile(out)
            print("wnorm", l, file=sys.stderr, flush=True)
        return
    if cmd == "lowrank":
        kind, R, xdump, outp = sys.argv[3], int(sys.argv[4]), sys.argv[5], sys.argv[6]
        rng = np.random.default_rng(0)
        out = open(outp, "wb")
        out.write(struct.pack("<4i", NL, R, D, NFF))
        for l in range(NL):
            X = load_x(xdump, l) if kind != "wsvd" else None
            if kind != "wsvd":
                V, sv = data_basis(X)                              # x ~ V (V^T x), sv = per-direction RMS
                P = V[:, :R]                                       # top-R principal directions (uncentred)
            for name in ("ffn_gate", "ffn_up"):
                W = deq(T[f"blk.{l}.{name}.weight"])              # (NFF, D)
                if kind == "wsvd":
                    U, S, Vt = rsvd(W, R, rng)
                    A, B = U * S, Vt
                elif kind == "pca":
                    A, B = W @ P, P.T
                elif kind == "csvd":
                    # minimise sum over calibration x of ||W x - A B x||^2: SVD of W C^1/2 inside the data span
                    M = (W @ V) * sv                               # NFF x n'
                    Um, Sm, Vmt = np.linalg.svd(M, full_matrices=False)
                    A = Um[:, :R] * Sm[:R]
                    B = (Vmt[:R] / sv) @ V.T                       # R x D
                out.write(np.ascontiguousarray(B, dtype=np.float32).tobytes())
                out.write(np.ascontiguousarray(A, dtype=np.float32).tobytes())
            print("lowrank", kind, l, file=sys.stderr, flush=True)
        return


if __name__ == "__main__":
    main()
