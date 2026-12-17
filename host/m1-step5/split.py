#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Per-token split of an fwe_ref run: total decode time, time in the hooked matmuls (thread 0's view: its chunk
loop plus its wait for the FPGA rows) and the rest of the token.
Usage: split.py <dir> <label>...   reads <dir>/<label>.log[.gz] (fwe_ref) and <dir>/<label>.trace.csv[.gz] (FWE_TRACE)"""
import csv, gzip, os, re, sys

d = sys.argv[1]
for lab in sys.argv[2:]:
    def text(path):
        return open(path) if os.path.exists(path) else gzip.open(path + ".gz", "rt")
    rows = list(csv.DictReader(text(os.path.join(d, lab + ".trace.csv"))))
    log = text(os.path.join(d, lab + ".log")).read()
    m = re.search(r"(\d+) single-token decodes ([0-9.]+) s", log)
    n_tok, secs = int(m.group(1)), float(m.group(2))
    per_tok_calls = len(rows) / n_tok
    tot = secs * 1000 / n_tok
    hooked = sum(int(r["cpu_ns"]) + int(r["wait_ns"]) for r in rows) / 1e6 / n_tok
    print(f"{lab:12s} {n_tok} tokens, {per_tok_calls:.0f} hooked calls/token: total {tot:7.2f} ms  "
          f"hooked {hooked:6.2f} ms  rest {tot - hooked:7.2f} ms")
