import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
import base64
remote_code = r'''
import re,pathlib,os
base=pathlib.Path('/opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output')
for name in ['mc_l2_write_read','mc_l3_stride_scan']:
 p=base/(name+'.log')
 print('TEST',name,'exists',p.exists())
 if not p.exists(): continue
 t=p.read_text(errors='replace')
 c=[int(m.group(1)) for m in re.finditer(r'\[cycprog\].*cyc=(\d+)',t)]
 print('maxcyc',max(c) if c else 0,'done',bool(re.search(r'SUCCESS|FAILED',t)))
 for line in t.splitlines():
  if '[mc_cache]' in line or '[mc_hub]' in line or 'SUCCESS' in line or 'FAILED' in line:
   print(line[-700:])
print('runner',os.path.exists('/opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/runner.done'))
'''
b64=base64.b64encode(remote_code.encode()).decode()
r=th.Remote(th.HOST); r.start_master()
p=r.run('printf %s '+b64+' | base64 -d >/tmp/check_xpgqr.py && python3 /tmp/check_xpgqr.py',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr)
r.close()
