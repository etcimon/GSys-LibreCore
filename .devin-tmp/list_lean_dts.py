import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='ls /opt/testharness/smt2pkg/lean/*.dts 2>/dev/null | sed -n "1,100p";echo ---;grep -l sstc /opt/testharness/smt2pkg/lean/*.dts 2>/dev/null';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
