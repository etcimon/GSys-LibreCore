import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log'
print('size',os.path.getsize(path))
keys=['pc=ffffffff80800142','pc=ffffffff80800112','pc=ffffffff8080010a','pc=ffffffff808000f6']
counts={k:0 for k in keys}; samples={k:[] for k in keys}
# high-level dsp lines have their own time field t=
for line in open(path,errors='replace'):
 if '[dsp] t=' in line:
  for k in keys:
   if k in line:
    counts[k]+=1
    if len(samples[k])<10: samples[k].append(line.rstrip())
print(counts)
for k in keys:
 print('KEY',k)
 for x in samples[k]: print(x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=50)
 print(p.stdout[-8000:])
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
