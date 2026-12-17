#!/usr/bin/env python3
# Can down-sparsity work in ggml's stock layout? ffn_down rows run along n_ff in quant blocks (32 values per
# sub-block, 256 per super-block), so the CPU saves bytes only when a whole block of consecutive neurons is skipped.
# FFN neurons can be permuted freely (gate/up rows and down columns together), so test: energy of a kept at 50% /
# 35% when choosing whole blocks of B neurons, with (i) the stock order, (ii) neurons sorted by calibration mean |a|,
# (iii) greedy co-activation clustering (neurons grouped by correlation of |a| on calibration).
#   blocks.py CALIB_DUMP TEST_DUMP OUT.csv layers(comma)
# SPDX-License-Identifier: GPL-3.0-only
import sys
import numpy as np
from ranksweep import silu

NFF = 17408


def load_a(d, l):
    g = np.fromfile(f"{d}/g_{l}.f16", dtype=np.float16).astype(np.float32).reshape(-1, NFF)
    u = np.fromfile(f"{d}/u_{l}.f16", dtype=np.float16).astype(np.float32).reshape(-1, NFF)
    return (silu(g) * u)[16:]


def block_energy_kept(e, perm, B, keep):
    eb = e[:, perm].reshape(len(e), -1, B).sum(2)        # tokens x blocks
    nb = eb.shape[1]; K = int(round(keep * nb))
    top = -np.sort(-eb, axis=1)[:, :K].sum(1)
    return (top / e.sum(1)).mean()


def cluster_perm(Ac, B, rng):
    # order neurons so that each block of B holds neurons whose |a| rises and falls together on calibration:
    # project standardised |a| profiles onto a few principal directions and sort by the leading angle, then
    # within ties by magnitude. Cheap stand-in for a real clustering.
    P = np.abs(Ac); P = (P - P.mean(0)) / (P.std(0) + 1e-6)
    U, S, Vt = np.linalg.svd(P, full_matrices=False)
    c = Vt[:2].T                                          # NFF x 2 loadings
    ang = np.arctan2(c[:, 1], c[:, 0])
    return np.argsort(ang)


def main():
    cal, test, outp = sys.argv[1], sys.argv[2], sys.argv[3]
    layers = [int(x) for x in sys.argv[4].split(",")]
    rng = np.random.default_rng(0)
    out = open(outp, "w")
    out.write("layer,order,block,keep,energy_kept\n")
    for l in layers:
        Ac, At = load_a(cal, l), load_a(test, l)
        e = At ** 2
        orders = {"stock": np.arange(NFF), "hot_sorted": np.argsort(-np.abs(Ac).mean(0)), "coact": cluster_perm(Ac, 32, rng)}
        for keep in (0.5, 0.35):
            out.write(f"{l},neuron,1,{keep},{block_energy_kept(e, np.arange(NFF), 1, keep):.4f}\n")
            for name, perm in orders.items():
                for B in (32, 256):
                    out.write(f"{l},{name},{B},{keep},{block_energy_kept(e, perm, B, keep):.4f}\n")
        out.flush(); print("layer", l, flush=True)


if __name__ == "__main__":
    main()
