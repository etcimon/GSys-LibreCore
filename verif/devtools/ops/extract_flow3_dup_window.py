import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''
import re
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
lo=29823305; hi=29823330
pat=re.compile(r'(298233[0-2][0-9]|29823330)')
wanted=('[ldst]','[ldport]','[ldfsm]','[lsqb','[smt-flow] wb','[disp] wbclr','[smt-flow] control')
for line in open(path,errors='replace'):
 if pat.search(line) and any(x in line for x in wanted): print(line.rstrip())
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote_py+'\nPY2',check=False,capture=True,timeout=100)
 print(p.stdout[-22000:])
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
