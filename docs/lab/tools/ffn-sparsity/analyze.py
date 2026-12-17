#!/usr/bin/env python3
# Offline analysis of FFN activation dumps from ffnsparse (SPDX-License-Identifier: GPL-3.0-only).
#   analyze.py TRAIN_DUMP TEST_DUMP OUTPREFIX [MODEL|none] [lowrank files...]
# Writes OUTPREFIX_dist.csv (sparsity distribution per layer) and OUTPREFIX_pred.csv (predictor quality
# per layer and keep fraction), plus OUTPREFIX_downerr.csv (error through W_down for a few layers).
import os, sys, struct
import numpy as np

NL, NFF, D = 64, 17408, 5120
KEEPS = [0.1, 0.25, 0.5]


def load(d, name, l, dim):
    return np.fromfile(f"{d}/{name}_{l}.f16", dtype=np.float16).astype(np.float32).reshape(-1, dim)


def silu(z):
    return z / (1 + np.exp(-z))


def topk_mask(score, k):
    K = max(1, int(round(k * score.shape[1])))
    idx = np.argpartition(-score, K - 1, axis=1)[:, :K]
    m = np.zeros(score.shape, bool)
    np.put_along_axis(m, idx, True, axis=1)
    return m


def read_lowrank(path):
    f = open(path, "rb")
    nl, r, d, nff = struct.unpack("<4i", f.read(16))
    nb, na = r * d, nff * r
    per = 2 * (nb + na) * 4
    return f, r, per


def lowrank_layer(fr, l, X):
    f, r, per = fr
    f.seek(16 + l * per)
    nb, na = r * D, NFF * r
    Bg = np.frombuffer(f.read(nb * 4), np.float32).reshape(r, D); Ag = np.frombuffer(f.read(na * 4), np.float32).reshape(NFF, r)
    Bu = np.frombuffer(f.read(nb * 4), np.float32).reshape(r, D); Au = np.frombuffer(f.read(na * 4), np.float32).reshape(NFF, r)
    return (X @ Bg.T) @ Ag.T, (X @ Bu.T) @ Au.T


def simhash_pred(Xtr, Atr, Xte, bits, rng):
    H = rng.standard_normal((D, bits)).astype(np.float32)
    w = 1 << np.arange(bits)
    ktr = ((Xtr @ H) > 0).astype(np.int64) @ w
    kte = ((Xte @ H) > 0).astype(np.int64) @ w
    stat = np.abs(Atr).mean(0)
    table = {}
    for k in np.unique(ktr):
        table[k] = np.abs(Atr[ktr == k]).mean(0)
    hits = sum(k in table for k in kte)
    return np.stack([table.get(k, stat) for k in kte]), hits / len(kte)


def main():
    trd, ted, outp = sys.argv[1], sys.argv[2], sys.argv[3]
    model = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] != "none" else None
    lrs = {os.path.basename(p).split(".")[0]: read_lowrank(p) for p in sys.argv[5:]}
    skip = 16
    rng = np.random.default_rng(0)
    dist = open(outp + "_dist.csv", "w")
    dist.write("layer,f_below_0.01max,f_below_0.05max,f_below_0.1max,energy_top10,energy_top25,energy_top50,neg_frac,gate_pos_frac\n")
    pred = open(outp + "_pred.csv", "w")
    pred.write("layer,predictor,keep,recall,energy\n")
    T = None
    if model:
        sys.path.insert(0, os.path.expanduser("~/llama.cpp/gguf-py"))
        import gguf
        from gguf.quants import dequantize
        Tn = {t.name: t for t in gguf.GGUFReader(model).tensors}
        derr = open(outp + "_downerr.csv", "w")
        derr.write("layer,predictor,keep,relerr_a,relerr_out\n")
    for l in range(NL):
        Xtr = load(trd, "x", l, D); Atr = silu(load(trd, "g", l, NFF)) * load(trd, "u", l, NFF)
        Xte = load(ted, "x", l, D)[skip:]; Gf = load(ted, "g", l, NFF); Uf = load(ted, "u", l, NFF)
        Af = silu(Gf) * Uf
        Gte, Ute, Ate = Gf[skip:], Uf[skip:], Af[skip:]
        aa = np.abs(Ate); mx = aa.max(1, keepdims=True); e = Ate ** 2; etot = e.sum(1)
        srt = -np.sort(-e, axis=1); cs = np.cumsum(srt, 1) / etot[:, None]
        dist.write(f"{l}," + ",".join(f"{(aa < t * mx).mean():.4f}" for t in (0.01, 0.05, 0.1)) + "," +
                   ",".join(f"{cs[:, int(k * NFF) - 1].mean():.4f}" for k in (0.1, 0.25, 0.5)) +
                   f",{(Ate < 0).mean():.4f},{(Gte > 0).mean():.4f}\n")
        # predictor scores (higher = keep)
        P = {}
        P["static"] = np.broadcast_to(np.abs(Atr).mean(0), Ate.shape)
        P["prev"] = np.abs(Af[skip - 1:-1])
        P["prev4max"] = np.maximum.reduce([np.abs(Af[skip - s:len(Af) - s]) for s in (1, 2, 3, 4)])
        P["gate"] = np.abs(silu(Gte))
        P["up"] = np.abs(Ute)
        for name, fr in lrs.items():
            gh, uh = lowrank_layer(fr, l, Xte)
            P[name] = np.abs(silu(gh) * uh)
            P[name + "_g"] = np.abs(silu(gh))
        # nearest neighbour in x (cosine) over the calibration text: the ideal "hash lookup"
        xn = Xte / np.linalg.norm(Xte, axis=1, keepdims=True); tn = Xtr / np.linalg.norm(Xtr, axis=1, keepdims=True)
        nn = np.argsort(-(xn @ tn.T), axis=1)[:, :8]
        P["knn8"] = np.abs(Atr)[nn].mean(1)
        P["simhash12"], hit12 = simhash_pred(Xtr, Atr, Xte, 12, rng)
        P["random"] = rng.random(Ate.shape)
        for k in KEEPS:
            om = topk_mask(aa, k)
            K = om.sum(1)
            for name, s in P.items():
                m = topk_mask(np.asarray(s), k)
                rec = ((m & om).sum(1) / K).mean()
                en = ((e * m).sum(1) / etot).mean()
                pred.write(f"{l},{name},{k},{rec:.4f},{en:.4f}\n")
        if model and l in (0, 16, 32, 48, 63):
            Wd = np.asarray(dequantize(Tn[f"blk.{l}.ffn_down.weight"].data, Tn[f"blk.{l}.ffn_down.weight"].tensor_type), np.float32).reshape(D, NFF)
            sub = slice(0, None, max(1, len(Ate) // 64))         # ~64 tokens: reference BLAS on the box is slow
            Ate, aa = Ate[sub], aa[sub]
            y = Ate @ Wd.T; yn = np.linalg.norm(y, axis=1)
            wn = np.linalg.norm(Wd, axis=0)
            P2 = {"oracle": aa, "oraclew": aa * wn, "gate": P["gate"][sub], "up": P["up"][sub], "prev": P["prev"][sub], "static": P["static"][sub]}
            for name in lrs: P2[name] = P[name][sub]
            for k in KEEPS:
                for name, s in P2.items():
                    m = topk_mask(np.asarray(s), k)
                    r = Ate * ~m
                    derr.write(f"{l},{name},{k},{(np.linalg.norm(r, axis=1) / np.linalg.norm(Ate, axis=1)).mean():.4f},"
                               f"{(np.linalg.norm(r @ Wd.T, axis=1) / yn).mean():.4f}\n")
            derr.flush()
        dist.flush(); pred.flush()
        print("layer", l, "simhash12 hit", round(hit12, 3), file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
