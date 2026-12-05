import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-loopback-build; ps aux | grep run_hyp8_integration | grep -v grep || echo no-runner; ls -l --time-style=+%H:%M:%S $R/output/lint-scalar.log $R/output/results.json 2>/dev/null; date +%H:%M:%S; wc -l $R/output/lint-scalar.log 2>/dev/null',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
