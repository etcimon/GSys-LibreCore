import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('tail -80 /opt/testharness/runs/hyp8-net-loopback-smoke/output/run.log 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
