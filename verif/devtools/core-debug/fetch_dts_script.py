import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('cat /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py 2>/dev/null || echo MISSING; command -v dtc || echo NO_DTC',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
