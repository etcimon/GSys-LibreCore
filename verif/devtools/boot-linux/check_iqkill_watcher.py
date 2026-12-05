import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
p=r.run("ps -p 3166125 -o pid,stat,etime,cmd 2>/dev/null; echo SNAP; head -3 /opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/iqkill-status.txt 2>/dev/null; echo SNAPLONG; head -3 /opt/testharness/runs/hyp8-bootwitness-iqkill-long1/output/iqkill-status.txt 2>/dev/null",check=False,capture=True,timeout=20)
print(p.stdout)
r.close()
