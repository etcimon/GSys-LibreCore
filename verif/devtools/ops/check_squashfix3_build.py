import sys, base64
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
remote_code = r'''
import pathlib, os, json, time
base=pathlib.Path('/opt/testharness/runs/hyp8-integ-poshead-squashfix3/output')
print('base_exists',base.exists())
for f in ['results.json','lint-scalar.log','lint-smt2.log','lint-mc.log','model/build.log']:
 p=base/f
 if p.exists():
  print(f,'size',p.stat().st_size,'age',int(time.time()-p.stat().st_mtime))
  if f.endswith('.log'):
   lines=p.read_text(errors='replace').splitlines()
   print('tail:')
   for line in lines[-8:]: print(line[-240:])
  elif f.endswith('.json'):
   print(p.read_text(errors='replace')[:1000])
 else:
  print(f,'MISSING')
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('printf %s '+b64+' | base64 -d > /tmp/check_squashfix3.py && python3 /tmp/check_squashfix3.py',check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally:
 r.close()
