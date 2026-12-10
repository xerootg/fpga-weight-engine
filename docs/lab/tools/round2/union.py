#!/usr/bin/env python3
"""P3: does per-token input sparsity survive a K-token verify pass?

A K-token verify pass (speculative decoding) reads each weight column once for all K tokens, so it must read the
UNION of the K tokens' kept sets. From the ffn-sparsity dumps (dense, teacher-forced activations: x = FFN input,
g/u = gate/up outputs, a = silu(g)*u = ffn_down input) this computes, per layer:
  union_frac(K)  : |union of per-token top-keep sets over K consecutive tokens| / n
  e_tok          : mean per-token energy kept by its own top-keep set (the K=1 quality proxy)
  e_shared(K)    : mean per-token energy kept when the K tokens must share ONE set of the same budget
                   (keep*n columns chosen by summed normalised energy over the window)
usage: union.py DUMPDIR OUT.csv [layers]
"""
import sys, numpy as np
d, out = sys.argv[1], sys.argv[2]
layers = [int(x) for x in sys.argv[3].split(',')] if len(sys.argv) > 3 else list(range(0, 64, 3))
KS = [1, 2, 4, 8, 16]
CFG = [('x', 0.8), ('x', 0.6), ('a', 0.6), ('a', 0.4), ('a', 0.25)]

def load(name, n):
    v = np.fromfile(f'{d}/{name}.f16', dtype=np.float16).astype(np.float32)
    return v.reshape(-1, n)

rows = []
for il in layers:
    x = load(f'x_{il}', 5120)
    g = load(f'g_{il}', 17408); u = load(f'u_{il}', 17408)
    a = g / (1 + np.exp(-g)) * u
    del g, u
    T = x.shape[0] - x.shape[0] % 16
    for vn, keep in CFG:
        v = (x if vn == 'x' else a)[:T]
        n = v.shape[1]; k = int(round(keep * n))
        e = v * v; e /= e.sum(1, keepdims=True)
        top = np.argpartition(-e, k - 1, axis=1)[:, :k]
        mask = np.zeros_like(e, dtype=bool); np.put_along_axis(mask, top, True, axis=1)
        e_tok = (e * mask).sum(1).mean()
        for K in KS:
            m = mask.reshape(T // K, K, n)
            uni = m.any(1).mean()
            ew = e.reshape(T // K, K, n)
            s = ew.sum(1)                                 # window score
            sel = np.argpartition(-s, k - 1, axis=1)[:, :k]
            sm = np.zeros_like(s, dtype=bool); np.put_along_axis(sm, sel, True, axis=1)
            e_sh = (ew * sm[:, None, :]).sum(2).mean()
            rows.append((il, vn, keep, K, uni, e_tok, e_sh))
    print(il, flush=True)
with open(out, 'w') as f:
    f.write('layer,vec,keep,K,union_frac,e_tok,e_shared\n')
    for r in rows: f.write('%d,%s,%.2f,%d,%.4f,%.4f,%.4f\n' % r)
