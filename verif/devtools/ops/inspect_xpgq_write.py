import json, os
base='/opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output'
d=json.load(open(base+'/mc-directed-results.json'))
for name,t in d.get('tests',{}).items():
 print(name,t.get('state'),t.get('cycles'),t.get('kind'),t.get('rc'))
 for v in t.get('verdict',[]):
  if 'mc_cache' in v or 'mc_hub' in v: print(v)
print('scan tail')
os.system("tail -4 /opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l3_stride_scan.log 2>/dev/null")
