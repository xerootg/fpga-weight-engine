#!/usr/bin/env python3
"""Write llama-quantize --tensor-type-file lists that reproduce a GGUF's per-tensor types ("same"), and the same
with every IQ3/IQ2 tensor as Q3_K ("mapped"). IQ2_XS needs an imatrix, so "same" uses IQ2_S for it.
usage: gen_types.py MODEL.gguf OUTDIR   (needs llama.cpp's gguf-py on PYTHONPATH)"""
import sys
from gguf import GGUFReader
r = GGUFReader(sys.argv[1]); out = sys.argv[2]
mp = {"IQ3_S": "Q3_K", "IQ3_XXS": "Q3_K", "IQ2_S": "Q3_K", "IQ2_XS": "Q3_K"}
with open(f"{out}/types_same.txt", "w") as a, open(f"{out}/types_mapped.txt", "w") as b:
    for t in r.tensors:
        ty = t.tensor_type.name
        if ty in ("F32", "F16", "BF16"):
            continue
        pat = "^" + t.name.replace(".", "\\.") + "$"
        a.write(f"{pat}={('IQ2_S' if ty == 'IQ2_XS' else ty).lower()}\n")
        b.write(f"{pat}={mp.get(ty, ty).lower()}\n")
