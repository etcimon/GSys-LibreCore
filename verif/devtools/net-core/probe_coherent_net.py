import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-coherent-pgo-build/output; ls -l $R/lint-scalar.log $R/results.json 2>/dev/null; grep -n "%Error" $R/lint-scalar.log 2>/dev/null | head -12; tail -8 $R/lint-scalar.log 2>/dev/null',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
