import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo BUILD; ps -eo pid,etime,pcpu,args | grep verilator_bin | grep squashfix4 | grep -v grep | head -2; tail -5 /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output/model/build.log 2>/dev/null; echo RESULT; cat /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output/results.json 2>/dev/null | head -25; echo FLOW; grep cycprog /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace2/output/run-hyp8.log 2>/dev/null | tail -1; ls -lh /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace2/output/run-hyp8.log 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-200:])
finally:r.close()
