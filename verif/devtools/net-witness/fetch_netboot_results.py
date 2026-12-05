import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-netboot-pgo-build/output; grep -E "\"status\"|\"rc\"|modelSha256|%Error" $R/results.json 2>/dev/null | head -35; echo HARNESS; tail -40 $R/build-harness.log 2>/dev/null; echo PROC; pgrep -af hyp8-net-netboot-pgo-build | head -5',capture=True,check=False,timeout=15);print(p.stdout);r.close()
