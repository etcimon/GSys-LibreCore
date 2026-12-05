import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo BEFORE; ps -p 2798108 -o pid,etime,args 2>/dev/null; echo CYC; tail -3 /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/run-hyp8.log 2>/dev/null; echo KILL; kill 2798108 2>/dev/null; sleep 1; ps -p 2798108 -o pid,etime,args 2>/dev/null || echo stopped; echo SQUASH; tail -4 /opt/testharness/runs/hyp8-bootwitness-squashfix3-1cpu/output/run-hyp8.log 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
