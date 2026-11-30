import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote=r'''
import re
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log'
lines=open(path,errors='replace')
for lo,hi in [(808430,808455),(1786920,1786940),(11080560,11080580)]:
 print('WINDOW',lo,hi)
 for line in lines:
  m=re.search(r'\[ld-trace\] c=(\d+)',line)
  if m and lo<=int(m.group(1))<=hi and ('LU-REQ' in line or 'LU-RSP' in line or 'LU-WB' in line or 'LU-TAG' in line): print(line.rstrip())
 print('ENDWINDOW')
'''
 p=r.run('python3 - <<\'PY2\'\n'+remote+'\nPY2',check=False,capture=True,timeout=90)
 print(p.stdout[-16000:])
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
