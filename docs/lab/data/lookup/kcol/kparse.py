import csv,collections,sys
D=collections.defaultdict(list)
for r in csv.reader(open(sys.argv[1])):
    rep,cfg,depth=r[0],r[1],r[2]; r=r[3:]
    # n_prompt, n_gen, n_depth, test_time, avg_ns are the last 9..5 fields
    npr, ngen, nd, tt, avg = r[-8], r[-7], r[-6], r[-5], r[-4]
    D[(cfg,depth,int(npr))].append(int(avg)/1e6)
ks=sorted({k[2] for k in D})
for depth in ['1024','8192']:
  for cfg in ['stock','kcol','libonly']:
    vals=[D.get((cfg,depth,k)) for k in ks]
    if not any(vals): continue
    print(depth, f"{cfg:8s}", ' '.join(f"K{k}:{'/'.join(str(round(x)) for x in v) if v else '-'}" for k,v in zip(ks,vals)))
