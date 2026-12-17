#!/usr/bin/env python3
"""Summarise tk_bench CSVs: time per matrix for n columns, T(n)/T(1), and the marginal cost per extra column.
usage: tksum.py tk.csv [tk2.csv]"""
import csv, sys, collections

def load(fn):
    rows = list(csv.DictReader(open(fn)))
    for r in rows:
        r.setdefault('mode', 'default')
    return rows

for fn in sys.argv[1:]:
    rows = load(fn)
    g = collections.OrderedDict()
    for r in rows:
        key = (r['mode'], r['type'], r['k_in'] + 'x' + r['m'], r['threads'], r['buft'])
        g.setdefault(key, {})[int(r['n'])] = float(r['med_ms'])
    print(f'== {fn}')
    ns = sorted({n for v in g.values() for n in v})
    print('mode,type,shape,threads,buft,T1_ms,GBps_at_1,' + ','.join(f'r{n}' for n in ns if n > 1) + ',ms_per_extra_col(2..4),ms_per_extra_col(8..16)')
    for key, v in g.items():
        t1 = v.get(1)
        if not t1:
            continue
        rr = [f'{v[n] / t1:.2f}' if n in v else '' for n in ns if n > 1]
        a = (v[4] - v[1]) / 3 if 4 in v else float('nan')
        b = (v[16] - v[8]) / 8 if 16 in v and 8 in v else float('nan')
        gb = next(float(r['gbps']) for r in rows if (r['mode'], r['type'], r['k_in'] + 'x' + r['m'], r['threads'], r['buft']) == key and r['n'] == '1')
        print(','.join(key) + f',{t1:.3f},{gb:.1f},' + ','.join(rr) + f',{a:.3f},{b:.3f}')
