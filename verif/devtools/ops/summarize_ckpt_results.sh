python3 - <<'PY'
import json,glob,os
for pat in ['/opt/testharness/runs/storamic-*/output/native-ckpt-w2.json','/opt/testharness/runs/storamic-*/output/native-ckpt-l2l3.json','/opt/testharness/runs/storamic-*/output/leaf-result.json']:
 fs=sorted(glob.glob(pat),key=os.path.getmtime,reverse=True)[:3]
 for f in fs:
  try:d=json.load(open(f))
  except Exception as e:print(f,e);continue
  print('\n',f)
  if isinstance(d,dict):
   print('keys',list(d)[:12])
   for k in ['result','status','rc','verdict','stage','stages','passed','failed','incomplete']:
    if k in d:print(k,d[k])
   if 'cases' in d:
    cs=d['cases'];print('cases',len(cs));
    for c in cs[:20]:print(' ',c if isinstance(c,str) else {k:c.get(k) for k in ['name','result','status','rc','expectation','code','reason'] if k in c})
   if 'results' in d:
    rs=d['results'];print('results type',type(rs).__name__)
    if isinstance(rs,dict):
     for k,v in list(rs.items())[:20]:print(' ',k,v if not isinstance(v,dict) else {x:v.get(x) for x in ['status','rc','result','code']})
PY
