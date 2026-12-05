import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''ls -l /opt/testharness/runs/mc-lbypkill-zacas-t1/output 2>&1; cat /opt/testharness/runs/mc-lbypkill-zacas-t1/output/*.log 2>/dev/null | tail -80; cat /opt/testharness/runs/mc-lbypkill-zacas-t1/output/results.json 2>/dev/null; echo ERR; cat /opt/testharness/runs/mc-lbypkill-zacas-t1/error.log 2>/dev/null | tail -80; cat /opt/testharness/runs/mc-lbypkill-zacas-t1/output/runner.log 2>/dev/null | tail -80'''
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-8000:])
finally:r.close()
