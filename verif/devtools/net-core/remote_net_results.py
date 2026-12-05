import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-integ-build; echo MANUAL; cat $R/output/manual-run.log 2>/dev/null | tail -30; echo RESULTS; cat $R/output/results.json 2>/dev/null | head -120; echo FILES; ls $R/output/lint-*.log 2>/dev/null',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
