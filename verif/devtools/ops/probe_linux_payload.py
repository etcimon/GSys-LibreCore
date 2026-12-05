import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('ls -ld /opt/testharness/runs/*linux* 2>/dev/null | tail -30; find /opt/testharness/runs -maxdepth 3 -name payload.bin -size +10M 2>/dev/null | head -20',capture=True,check=False,timeout=20)
print(p.stdout);r.close()
