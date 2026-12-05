import json, os
base='/home/etcim/cva6-remote-runs'
for d in sorted(os.listdir(base)):
    for fn in ['mc-directed-results.json','aggregate-results.json']:
        f=os.path.join(base,d,fn)
        if os.path.isfile(f):
            try:
                x=json.load(open(f))
                for n,t in x.get('tests',{}).items():
                    if 'smode' in n or 'ptprobe' in n or 'shootdown' in n:
                        print(d[:30], n, t.get('state'), t.get('cycles'))
            except Exception: pass
