import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 p=r.run("ls /opt/testharness/runs/mc-iqkill-stipactive-t1/output 2>/dev/null; tail -25 /opt/testharness/runs/mc-iqkill-stipactive-t1/output/mc_stip_active.log 2>/dev/null; echo PS; ps -eo pid,etime,cmd | grep mc-iqkill-stipactive | grep -v grep",check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
