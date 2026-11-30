import sys,json
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('cat /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/results.json',check=False,capture=True,timeout=20)
 print('rc',p.returncode,'len',len(p.stdout),'err',p.stderr[-200:])
 if p.stdout:
  d=json.loads(p.stdout)
  print('keys',sorted(d.keys()))
  print('ninputs',len(d.get('inputs',{})))
  print('\n'.join(sorted(d.get('inputs',{}))[:100]))
finally:r.close()
