#!/usr/bin/env python3
# Hardware question: can the FPGA use a fixed per-layer magnitude threshold (calibrated offline) instead of a
# per-token top-k sort? Compare, per layer, kept fraction (mean, spread across tokens) and energy kept for
# (i) top-k per token and (ii) an absolute threshold set at the calibration text's quantile, for a and for x.
#   thresh.py CALIB_DUMP TEST_DUMP OUT.csv
# SPDX-License-Identifier: GPL-3.0-only
import sys
import numpy as np
from ranksweep import silu

NFF, D = 17408, 5120


def ld(d, n, l, dim):
    return np.fromfile(f"{d}/{n}_{l}.f16", dtype=np.float16).astype(np.float32).reshape(-1, dim)[16:]


def main():
    cal, test, outp = sys.argv[1:4]
    out = open(outp, "w")
    out.write("layer,vec,keep,topk_energy,thr_kept_mean,thr_kept_p5,thr_kept_p95,thr_energy\n")
    for l in range(64):
        for vec in ("a", "x"):
            if vec == "a":
                C = silu(ld(cal, "g", l, NFF)) * ld(cal, "u", l, NFF); T = silu(ld(test, "g", l, NFF)) * ld(test, "u", l, NFF)
            else:
                C, T = ld(cal, "x", l, D), ld(test, "x", l, D)
            e = T ** 2; et = e.sum(1); at = np.abs(T)
            for keep in (0.5, 0.75) if vec == "x" else (0.35, 0.5):
                K = int(round(keep * T.shape[1]))
                top = -np.sort(-e, axis=1)[:, :K].sum(1) / et
                thr = np.quantile(np.abs(C), 1 - keep)
                m = at >= thr
                kf = m.mean(1)
                out.write(f"{l},{vec},{keep},{top.mean():.4f},{kf.mean():.4f},{np.quantile(kf, 0.05):.4f},"
                          f"{np.quantile(kf, 0.95):.4f},{((e * m).sum(1) / et).mean():.4f}\n")
        out.flush()


if __name__ == "__main__":
    main()
