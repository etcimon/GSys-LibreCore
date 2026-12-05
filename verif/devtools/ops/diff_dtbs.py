import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''A=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/g6lc-hyp8-smt2.dtb; B=/opt/testharness/runs/hyp8-net-firmware-1port-check/output/inputs/g6lc-hyp8-smt2.dtb; dtc -I dtb -O dts -o /tmp/a.dts $A 2>/dev/null; dtc -I dtb -O dts -o /tmp/b.dts $B 2>/dev/null; diff -u /tmp/a.dts /tmp/b.dts | head -100; echo hashes; sha256sum $A $B'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
