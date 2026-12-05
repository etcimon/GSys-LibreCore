import sys, base64
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
remote_code = r'''
import pathlib, os
base=pathlib.Path('/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output')
print('exists',base.exists())
if base.exists():
 for p in sorted(base.iterdir()):
  try: print(p.name,p.stat().st_size)
  except: pass
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('printf %s '+b64+' | base64 -d > /tmp/inspect_rvfi.py && python3 /tmp/inspect_rvfi.py',check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
