import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("cat /opt/testharness/runs/hyp8-bootwitness-squashfix3-1cpu/output/witness.json; echo; cat /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/witness.json 2>/dev/null",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
