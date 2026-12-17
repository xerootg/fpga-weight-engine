#!/usr/bin/env python3
"""Per-quant-type CPU matmul time from GGML_CPU_NODE_PROFILE dumps (graph<TAB>node<TAB>op<TAB>us).
usage: profsplit.py MODEL.gguf GGUF_PY_DIR prof_*.tsv  -> ms per pass by weight type, last graph of each file"""
import sys, re, collections
sys.path.insert(0, sys.argv[2])
import gguf
r = gguf.GGUFReader(sys.argv[1])
ttype = {}
for t in r.tensors:
    m = re.match(r"blk\.(\d+)\.(\w+)\.weight", t.name)
    if m: ttype[(m.group(2), int(m.group(1)))] = t.tensor_type.name
print("file,weight_type,ms_matmul_last_graph,n_nodes")
for f in sys.argv[3:]:
    rows = [l.rstrip("\n").split("\t") for l in open(f) if l.count("\t") == 3]
    last = max(int(x[0]) for x in rows)
    acc = collections.Counter(); n = collections.Counter(); other = 0.0
    for g, node, op, us in rows:
        if int(g) != last: continue
        if op != "MUL_MAT":
            other += float(us); continue
        m = re.match(r"(\w+?)-(\d+)", node)
        alias = {"ffn_out": "ffn_down", "z": "attn_gate", "linear_attn_out": "ssm_out", "Qcur_full": "attn_q",
                 "Vcur": "attn_v", "Kcur": "attn_k"}
        typ = ttype.get((alias.get(m.group(1), m.group(1)), int(m.group(2))), "unnamed") if m else "unnamed"
        acc[typ] += float(us); n[typ] += 1
    for k, v in acc.most_common():
        print(f"{f.split('/')[-1]},{k},{v/1000:.1f},{n[k]}")
    print(f"{f.split('/')[-1]},non-matmul,{other/1000:.1f},")
