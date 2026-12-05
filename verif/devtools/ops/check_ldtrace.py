import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('ls -l /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log 2>/dev/null; tail -c 3000 /opt/testharness/runs/hyp8-bootwitness-squashfix3-ldtrace/output/run-hyp8.log 2>/dev/null | grep -E "smt-progress|Wall|Aborting" | tail -4; ps aux | grep -E "run-hyp8|verilator" | grep -v grep | head -5',check=False,capture=True,timeout=30)
 print(p.stdout)
finally:r.close()
