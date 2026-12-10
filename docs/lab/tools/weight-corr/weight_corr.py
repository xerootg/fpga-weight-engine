#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Neighbour correlation and entropy of quantized weights: does delta coding pay for a future FPGA format?

For each tensor role, a few tensors of one quant type (early, middle and late layers) are sampled: ROWS consecutive
rows (output neurons) x the full K. Reported per role:
  rho_row  Pearson correlation of dequantized neighbours along a row (k, k+1: contiguous in memory)
  rho_col  the same along a column (rows r, r+1 at the same k)
  H_raw    empirical entropy of the stored per-weight code (IQ4_XS: 4-bit codebook index; Q5_K: 5-bit q), bits/weight
  H_drow   entropy of code[k] - code[k-1] along a row; H_dcol: code[r+1][k] - code[r][k]
  H_crow   conditional entropy H(code[k] | code[k-1]): the floor for any predictor that sees the previous weight
           (delta coding is one such predictor); H_ccol the same along a column
For a Gaussian source the delta costs 0.5 * log2(2 * (1 - rho)) bits more than the raw value, so delta coding helps
only for rho > 0.5.

The codes are decoded from the block layout here and checked against gguf-py's dequantize (bit-exact), so the
entropies are of the codes the file actually stores.

Usage: weight_corr.py MODEL.gguf GGUF_PY_DIR [ROWS] > table.md
"""
import collections
import re
import sys

import numpy as np

model, gguf_py = sys.argv[1], sys.argv[2]
ROWS = int(sys.argv[3]) if len(sys.argv) > 3 else 256
sys.path.insert(0, gguf_py)
from gguf import GGUFReader, GGMLQuantizationType  # noqa: E402
from gguf.quants import dequantize  # noqa: E402

QK = 256
KVALUES_IQ4NL = np.array([-127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113], np.float32)


def codes_iq4_xs(raw):
    """raw: (rows, nblk*136) uint8 -> (codes (rows, K) int, values (rows, K) float32)."""
    rows = raw.shape[0]
    b = raw.reshape(rows, -1, 136)
    d = b[:, :, 0:2].copy().view(np.float16).astype(np.float32)[:, :, 0]
    sh = b[:, :, 2:4].copy().view(np.uint16)[:, :, 0].astype(np.int32)
    sl = b[:, :, 4:8].astype(np.int32)
    qs = b[:, :, 8:136].reshape(rows, -1, 8, 16)
    idx = np.concatenate([qs & 15, qs >> 4], axis=3).astype(np.int32)          # (rows, nblk, 8, 32)
    ib = np.arange(8)
    lo = (sl[:, :, ib // 2] >> (4 * (ib % 2))) & 15
    hi = (sh[:, :, None] >> (2 * ib)) & 3
    ls = (lo | (hi << 4)) - 32                                                  # (rows, nblk, 8)
    vals = d[:, :, None, None] * ls[:, :, :, None].astype(np.float32) * KVALUES_IQ4NL[idx]
    return idx.reshape(rows, -1), vals.reshape(rows, -1)


def scale_min_k4(sc):
    """sc: (..., 12) -> scales (..., 8), mins (..., 8) as in ggml get_scale_min_k4."""
    s = np.empty(sc.shape[:-1] + (8,), np.int32)
    m = np.empty_like(s)
    for j in range(8):
        if j < 4:
            s[..., j] = sc[..., j] & 63
            m[..., j] = sc[..., j + 4] & 63
        else:
            s[..., j] = (sc[..., j + 4] & 0xF) | ((sc[..., j - 4] >> 6) << 4)
            m[..., j] = (sc[..., j + 4] >> 4) | ((sc[..., j] >> 6) << 4)
    return s, m


def codes_q5_k(raw):
    rows = raw.shape[0]
    b = raw.reshape(rows, -1, 176)
    d = b[:, :, 0:2].copy().view(np.float16).astype(np.float32)[:, :, 0]
    dmin = b[:, :, 2:4].copy().view(np.float16).astype(np.float32)[:, :, 0]
    s, m = scale_min_k4(b[:, :, 4:16].astype(np.int32))
    qh = b[:, :, 16:48].astype(np.int32)
    ql = b[:, :, 48:176].reshape(rows, -1, 4, 32).astype(np.int32)
    q = np.empty((rows, b.shape[1], 8, 32), np.int32)
    for c in range(4):                       # 64-weight chunk c: sub-blocks 2c (low nibbles) and 2c+1 (high)
        q[:, :, 2 * c] = (ql[:, :, c] & 15) + 16 * ((qh >> (2 * c)) & 1)
        q[:, :, 2 * c + 1] = (ql[:, :, c] >> 4) + 16 * ((qh >> (2 * c + 1)) & 1)
    vals = (d[:, :, None, None] * s[:, :, :, None] * q - dmin[:, :, None, None] * m[:, :, :, None]).astype(np.float32)
    return q.reshape(rows, -1), vals.reshape(rows, -1)


DECODERS = {"IQ4_XS": codes_iq4_xs, "Q5_K": codes_q5_k}


def entropy(x):
    _, c = np.unique(x, return_counts=True)
    p = c / c.sum()
    return float(-(p * np.log2(p)).sum())


def cond_entropy(x, prev):
    """H(x | prev) = H(prev, x) - H(prev)."""
    span = int(max(x.max(), prev.max())) + 1
    return entropy(prev.astype(np.int64) * span + x) - entropy(prev)


def corr(a, b):
    return float(np.corrcoef(a.ravel().astype(np.float64), b.ravel().astype(np.float64))[0, 1])


r = GGUFReader(model)
by_name = {t.name: t for t in r.tensors}
n_layer = 1 + max(int(m.group(1)) for n in by_name if (m := re.match(r"blk\.(\d+)\.", n)))

PLAN = [  # role, quant type
    ("ffn_gate", "IQ4_XS"), ("ffn_up", "IQ4_XS"), ("ffn_down", "IQ4_XS"),
    ("attn_qkv", "IQ4_XS"), ("attn_gate", "IQ4_XS"), ("attn_q", "IQ4_XS"), ("attn_output", "IQ4_XS"),
    ("ssm_out", "IQ4_XS"), ("attn_k", "Q5_K"), ("attn_v", "Q5_K"), ("output", "Q5_K"),
]

print(f"Model `{model.split('/')[-1]}`, {ROWS} consecutive rows x full K per tensor, rows taken from the middle of each "
      "tensor. Codes checked bit-exact against gguf-py dequantize.\n")
print("| role | type | tensors (layers) | K | rho_row | rho_col | H_raw | H_drow | H_dcol | H_crow | H_ccol |")
print("|---|---|---|---|---|---|---|---|---|---|---|")
for role, qtype in PLAN:
    if role == "output":
        names = [n for n in ("output.weight",) if n in by_name and by_name[n].tensor_type.name == qtype]
    else:
        cands = [f"blk.{i}.{role}.weight" for i in range(n_layer)]
        cands = [n for n in cands if n in by_name and by_name[n].tensor_type.name == qtype]
        names = sorted({cands[0], cands[len(cands) // 2], cands[-1]}, key=lambda n: int(n.split(".")[1])) if cands else []
    if not names:
        continue
    acc = collections.defaultdict(list)
    K = None
    for n in names:
        t = by_name[n]
        assert t.tensor_type.name == qtype, (n, t.tensor_type.name)
        data = t.data                                   # (rows, row_bytes) uint8 memmap
        r0 = max(0, data.shape[0] // 2 - ROWS // 2)
        raw = np.ascontiguousarray(data[r0:r0 + ROWS])
        code, val = DECODERS[qtype](raw)
        ref = dequantize(raw, GGMLQuantizationType[qtype]).reshape(val.shape)
        assert np.array_equal(ref.astype(np.float32), val), f"{n}: decoder disagrees with gguf-py"
        K = val.shape[1]
        acc["rho_row"].append(corr(val[:, :-1], val[:, 1:]))
        acc["rho_col"].append(corr(val[:-1], val[1:]))
        acc["H_raw"].append(entropy(code))
        acc["H_drow"].append(entropy(np.diff(code, axis=1)))
        acc["H_dcol"].append(entropy(np.diff(code, axis=0)))
        acc["H_crow"].append(cond_entropy(code[:, 1:], code[:, :-1]))
        acc["H_ccol"].append(cond_entropy(code[1:], code[:-1]))
        print(f"  {n}: rows {r0}..{r0 + ROWS - 1}, " + ", ".join(f"{k} {v[-1]:.3f}" for k, v in acc.items()),
              file=sys.stderr, flush=True)
    layers = ",".join(n.split(".")[1] for n in names) if role != "output" else "-"
    cols = " | ".join(f"{np.mean(acc[k]):+.3f}" if k.startswith("rho") else f"{np.mean(acc[k]):.2f}"
                      for k in ("rho_row", "rho_col", "H_raw", "H_drow", "H_dcol", "H_crow", "H_ccol"))
    print(f"| {role} | {qtype} | {len(names)} ({layers}) | {K} | {cols} |", flush=True)
