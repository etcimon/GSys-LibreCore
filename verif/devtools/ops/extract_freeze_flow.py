import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 path='/opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output/run-hyp8.log'
 script=f'''
awk '/\[smt-flow\]/ {{
  if (($0 ~ / id=6 / || $0 ~ / id=9 / || $0 ~ / id=11 / || $0 ~ / id=25 /) && $0 ~ /(alloc|wb|retire|control)/) print;
  else if ($0 ~ /\[smt-flow\] control/) print;
}}' {path} | tail -500 > /tmp/freeze_flow.txt
awk '/\[smt-flow\]/ && $0 ~ /amocas| time=5582/ {{print}}' {path} | tail -100 > /tmp/freeze_amocas.txt
echo FLOW; cat /tmp/freeze_flow.txt
echo AMOCAS; cat /tmp/freeze_amocas.txt
'''
 p=r.run(script,check=False,capture=True,timeout=180)
 print(p.stdout[-50000:])
 if p.stderr: print('ERR',p.stderr[-1000:])
finally:r.close()
