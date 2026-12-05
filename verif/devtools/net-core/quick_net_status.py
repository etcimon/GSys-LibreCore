import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('for R in hyp8-net-current-pgo-build hyp8-net-coherent-pgo-build; do echo ===$R; O=/opt/testharness/runs/$R/output; for f in lint-scalar.log lint-smt2.log model/build.log; do test -f $O/$f && echo "$f $(stat -c%s $O/$f)"; done; grep -c "%Error" $O/lint-scalar.log $O/lint-smt2.log 2>/dev/null; pgrep -f "/opt/testharness/runs/$R" >/dev/null && echo RUNNING || echo NOT_RUNNING; done',capture=True,check=False,timeout=15);print(p.stdout);r.close()
