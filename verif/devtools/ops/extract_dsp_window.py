import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log'
lo=29823630; hi=29823690
for line in open(path,errors='replace'):
 if '[dsp] t=' not in line: continue
 try:
  t=int(line.split('t=',1)[1].split(None,1)[0])
 except: continue
 if lo<=t<=hi: print(line.rstrip())
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=40)
 print(p.stdout[-12000:])
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
