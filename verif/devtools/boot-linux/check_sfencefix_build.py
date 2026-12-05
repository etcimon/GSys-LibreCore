import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="ls /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output 2>/dev/null; echo LOG; tail -20 /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/build-harness.log 2>/dev/null; echo ERR; grep -E '%Error|error:' /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/lint-scalar.log /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/lint-smt2.log 2>/dev/null | head -20; echo MODEL; ls -l /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/model/Variane_testharness 2>/dev/null; echo PS; ps -eo pid,etime,cmd | grep sfencefix | grep -v grep | tail -8"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-7000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
