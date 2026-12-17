#!/usr/bin/env python3
"""Summaries of sim.csv: best drafter per prompt and selected configs."""
import csv, collections, sys
rows = list(csv.DictReader(open(sys.argv[1])))
for tm in ['measured', 'flat']:
    for rs in ['0', '64']:
        print(f'=== cost model {tm}, recurrent snapshots {rs}')
        byp = collections.defaultdict(list)
        for r in rows:
            if r['tmodel'] == tm and r['rs'] == rs:
                byp[r['prompt']].append(r)
        for p, rr in sorted(byp.items()):
            b = max(rr, key=lambda r: float(r['speedup']))
            print(f"{p:9s} best {b['drafter']:12s} n={b['n']:>2} m={b['m']:>2} speedup {b['speedup']} "
                  f"tok/pass {b['tok_per_pass']} acc {b['acc_rate']} drafted {b['drafted']} replays {b['replays']}")
sel = [('simple', '12', '48'), ('mapk', '12', '48'), ('mod_nmin48', '24', '64'), ('cache', '0', '8'), ('cache_fixed', '0', '8'),
       ('simple', '4', '16'), ('mapk', '4', '16'), ('mapk', '3', '8'), ('simple', '3', '8'), ('mapk', '2', '4'), ('mod_nmin1', '8', '64'), ('mod_nmin4', '8', '64')]
for tm in ['measured', 'flat']:
    for rs in ['0', '64']:
        print(f'=== selected, cost {tm}, rs {rs}: speedup per prompt (tok/pass)')
        prompts = sorted({r['prompt'] for r in rows})
        print(' ' * 20 + ' '.join(f'{p:>15s}' for p in prompts))
        for d, n, m in sel:
            vals = {r['prompt']: r for r in rows if r['tmodel'] == tm and r['rs'] == rs and r['drafter'] == d and r['n'] == n and r['m'] == m}
            print(f'{d:12s} {n:>2} {m:>3} ' + ' '.join(f"{float(vals[p]['speedup']):6.2f} ({float(vals[p]['tok_per_pass']):4.2f})" for p in prompts))
