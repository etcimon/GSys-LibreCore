import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='for f in /opt/testharness/smt2pkg/lean/g6lc-hyp8-initzfast.dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initxsstc12.dts;do echo ===$f;grep -n bootargs $f;done';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
