python3 - <<'PY'
import json,glob,os
for pat in ['/opt/testharness/runs/storamic-*/output/native-ckpt-w2.json','/opt/testharness/runs/storamic-*/output/native-ckpt-l2l3.json','/opt/testharness/runs/storamic-*/output/leaf-result.json']:
 fs=sorted(glob.glob(pat),key=os.path.getmtime,reverse=True)[:2]
 for f in fs:
  try:d=json.load(open(f))
  except Exception as e:continue
  print(f,'verdict',d.get('verdict'),'rc',d.get('rc'),'result',d.get('result'),'incomplete',d.get('incomplete'))
  cs=d.get('cases')
  if isinstance(cs,dict):
   print(' cases',len(cs), sorted((k, (v or {}).get('status') or (v or {}).get('result') or (v or {}).get('verdict')) for k,v in cs.items())[:20])
  ms=d.get('mutants')
  if isinstance(ms,dict): print(' mutants',len(ms),'bad',[k for k,v in ms.items() if isinstance(v,dict) and v.get('status') not in ('pass','ok')][:10])
PY
