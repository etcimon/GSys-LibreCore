import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="for f in /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12.dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshzsstc12.dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initfastsstc12.dts; do echo FILE:$f; grep -a -n -E 'bootargs|rdinit|initcall_blacklist' $f 2>/dev/null | head -5; done";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
