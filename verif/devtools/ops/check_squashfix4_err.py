import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("find /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output -maxdepth 2 -type f 2>/dev/null | head; echo ERR; cat /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output/*.log 2>/dev/null | tail -80; echo RES; cat /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output/results.json 2>/dev/null",check=False,capture=True,timeout=30)
 print(p.stdout); print(p.stderr[-300:] if p.stderr else '')
finally:r.close()
