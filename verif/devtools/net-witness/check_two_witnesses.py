import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r"""python3 - <<'PY2'
import re,os
for tag in ['hyp8-bootwitness-squashfix3-flowtrace3','hyp8-bootwitness-squashfix4-1cpu']:
 path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print(tag,'exists',os.path.exists(path),'size',os.path.getsize(path) if os.path.exists(path) else -1)
 if os.path.exists(path):
  b=open(path,'rb').read()[-200000:]
  ms=re.findall(rb'cyc=(\d+)',b)
  print(' lastcyc',ms[-1].decode() if ms else 'none','tail',repr(b[-160:]))
print('processes:')
os.system("ps -eo pid,etime,cmd | grep -E 'flowtrace3|squashfix4-1cpu' | grep -v grep | head -8")
PY2"""
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
