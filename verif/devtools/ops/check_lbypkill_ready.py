import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='test -x /opt/testharness/runs/hyp8-integ-poshead-lbypkill/output/model/Variane_testharness && echo READY || echo WAIT; ls -l /opt/testharness/runs/hyp8-integ-poshead-lbypkill/output/model/Variane_testharness 2>/dev/null; sha256sum /opt/testharness/runs/hyp8-integ-poshead-lbypkill/output/model/Variane_testharness 2>/dev/null; tail -20 /opt/testharness/runs/hyp8-integ-poshead-lbypkill/output/model/build.log 2>/dev/null'
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-5000:])
finally:r.close()
