import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re,collections
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
lo=29823655; hi=29823705
pat=re.compile(r'(298236[5-9][0-9]|2982370[0-5])')
lines=[]; tags=collections.Counter()
for line in open(path,errors='replace'):
 if pat.search(line):
  tag=line.split()[0] if line.split() else ''
  tags[tag]+=1
  lines.append(line.rstrip())
print('tagcounts',tags)
print('N',len(lines))
for x in lines[-500:]: print(x)
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=100)
 print(p.stdout[-24000:])
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
