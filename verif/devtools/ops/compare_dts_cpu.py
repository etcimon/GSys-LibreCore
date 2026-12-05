import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="echo CANON;sed -n '40,82p' /opt/testharness/smt2pkg/corev_apu/bootrom/ariane-smt2.dts;echo DIAG;sed -n '16,42p' /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshzsstc12.dts";p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
