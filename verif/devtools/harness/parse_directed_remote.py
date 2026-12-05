import sys,json
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("cat /opt/testharness/runs/mc-squashfix3-directed-t1/output/mc-directed-results.json 2>/dev/null",check=False,capture=True,timeout=20)
 if p.returncode: print('rc',p.returncode,p.stderr[-300:]); raise SystemExit
 d=json.loads(p.stdout)
 print('modelSha256',d.get('modelSha256'))
 tests=d.get('tests')
 print('tests_type',type(tests).__name__)
 if isinstance(tests,dict):
  for name,v in tests.items(): print('TEST',name,{k:v.get(k) for k in ('status','cycles','progExit','modelErrors','verdict','timeout') if isinstance(v,dict)})
 elif isinstance(tests,list):
  for v in tests: print('TEST',v.get('name') or v.get('test'),{k:v.get(k) for k in ('status','cycles','progExit','modelErrors','verdict','timeout')})
finally:r.close()
