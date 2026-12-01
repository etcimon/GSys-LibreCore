import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='ls /opt/testharness/smt2pkg/lean/*blsh* /opt/testharness/smt2pkg/lean/*initz* 2>/dev/null;for f in /opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh*.dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initz*.dts; do echo ===$f;grep -n -A6 -B2 "timer\|sstc" $f 2>/dev/null|head -20;done';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
