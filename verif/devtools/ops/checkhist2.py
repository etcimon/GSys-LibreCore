import json, os
base='/home/etcim/cva6-remote-runs'
want=['mc_all_harts_present','mc_hart1_alive','mc_smt2_boot_release','mc_hart1_store_visible']
for d in sorted(os.listdir(base)):
    for fn in ['mc-directed-results.json','aggregate-results.json']:
        f=os.path.join(base,d,fn)
        if os.path.isfile(f):
            try:
                x=json.load(open(f))
                for n,t in x.get('tests',{}).items():
                    if n in want and t.get('state')=='pass':
                        print(d[:32], n, t.get('state'), t.get('cycles'))
            except Exception: pass
