import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="tail -1200 /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log | grep cycprog | sed 's/.*last_pc=//' | sort | uniq -c | sort -nr | head -30"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
