import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('ls -ld /opt/testharness/src/* 2>/dev/null | tail -50; echo RUNS; ls -ld /opt/testharness/runs/*runtime* 2>/dev/null | tail -20',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
