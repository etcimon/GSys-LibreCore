import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-loopback-build/output; echo ERR; grep "%Error" $R/lint-scalar.log 2>/dev/null | head -12; echo TAIL; tail -20 $R/lint-scalar.log 2>/dev/null; echo RESULT; grep -E "\"status\"|\"rc\"|%Error" $R/results.json 2>/dev/null | head -15',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
