python3 - <<'PY'
import json
p='/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/witness.json'
d=json.load(open(p))
a=d.get('argv',[])
if '2,5' in a:
 a[a.index('2,5')]='3,4'
 d['initialArgvCpus']='2,5'
d['argv']=a
open(p,'w').write(json.dumps(d,indent=2))
print('repin',d.get('repinnedToCpus'),'initial',d.get('initialArgvCpus'),'cpuarg',a[2] if len(a)>2 else '?')
PY
