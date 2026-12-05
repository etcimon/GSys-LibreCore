import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 path='/opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output/run-hyp8.log'
 # Extract compact event subsets once, then cat them.
 script=f'''
set -e
awk '/\[lsqb-evt\]/ && ($0 ~ /tid=6([^0-9]|$)|head_tid=6([^0-9]|$)|cancel-mark/)' {path} > /tmp/lsqb_tid6.txt || true
awk '/\[lsqb-evt\]/' {path} | tail -160 > /tmp/lsqb_evttail.txt || true
awk '/\[lsqb\]/ && ($0 ~ /ins_tid=6([^0-9]|$)|out\[v=1 fu=2 tid=6|m0\[v=1 fu=1 tid=25/)' {path} | head -260 > /tmp/lsqb_keylines.txt || true
echo COUNTS; wc -l /tmp/lsqb_tid6.txt /tmp/lsqb_evttail.txt /tmp/lsqb_keylines.txt
echo TID6; cat /tmp/lsqb_tid6.txt
echo KEY; cat /tmp/lsqb_keylines.txt
echo EVTTAIL; cat /tmp/lsqb_evttail.txt
'''
 p=r.run(script,check=False,capture=True,timeout=180)
 print(p.stdout[-50000:])
 if p.stderr: print('ERR',p.stderr[-1000:])
finally:r.close()
