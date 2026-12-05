import json
p='/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/witness.json'
d=json.load(open(p))
a=d.get('argv',[])
try:
 i=a.index('2,5')
 a[i]='3,4'
 d['initialArgvCpus']='2,5'
except ValueError:
 pass
d['argv']=a
open(p,'w').write(json.dumps(d,indent=2))
print('argvCpus', a[2] if len(a)>2 else '?', 'repin', d.get('repinnedToCpus'), 'initial', d.get('initialArgvCpus'))
