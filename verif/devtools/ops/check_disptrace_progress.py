import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("echo PROCS; ps -eo pid,etime,pcpu,args | grep '[V]ariane_testharness' | head -10; echo TAIL; tail -30 /opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log 2>/dev/null; echo SIZE; ls -lh /opt/testharness/runs/hyp8-bootwitness-squashfix3-disptrace/output/run-hyp8.log",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
