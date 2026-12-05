import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-netboot2-pgo-build/output; ls -l $R/lint-scalar.log $R/lint-smt2.log $R/results.json $R/model/build.log 2>/dev/null; echo ERR; grep -n "%Error" $R/lint-scalar.log 2>/dev/null | head -15; echo TAIL; tail -8 $R/lint-scalar.log 2>/dev/null; tail -5 $R/model/build.log 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
