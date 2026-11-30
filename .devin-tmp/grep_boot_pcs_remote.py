import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r"""python3 - <<'PY2'
import re
path='/opt/testharness/runs/hyp8-bootwitness-squashfix4-1cpu/output/run-hyp8.log'
keys=['80800142','ffffffff80800142','smt-probe']
counts={k:0 for k in keys}; samples={k:[] for k in keys}
for line in open(path,errors='replace'):
 for k in keys:
  if k in line:
   counts[k]+=1
   if len(samples[k])<8: samples[k].append(line.rstrip())
print(counts)
for k in keys: print(k,samples[k])
print('tail probe-ish')
lines=open(path,errors='replace').readlines()
for l in lines[-500:]:
 if 'probe' in l or 'pc=' in l: print(l.rstrip())
PY2"""
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-6000:])
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
