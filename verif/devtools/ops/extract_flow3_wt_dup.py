import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
pat=re.compile(r'298233(1[4-9]|2[0-2])')
for line in open(path,errors='replace'):
 if ('wt_lookup' in line or '[ldst]' in line or '[ldport]' in line) and pat.search(line): print(line.rstrip())
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=90)
 print(p.stdout[-12000:])
finally:r.close()
