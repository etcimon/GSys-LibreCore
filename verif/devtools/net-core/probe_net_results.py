import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''for R in /opt/testharness/runs/hyp8-net-current-pgo-build/output /opt/testharness/runs/hyp8-net-coherent-pgo-build/output; do echo ===$R; test -f $R/results.json && grep -E '"status"|"rc"|modelSha256|%Error' $R/results.json | head -25 || echo NO_RESULTS; ls -l $R/model/Variane_testharness 2>/dev/null; done'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
