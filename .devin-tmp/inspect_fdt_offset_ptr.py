import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='grep -R -n "fdt_offset_ptr" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib 2>/dev/null | head -10;grep -R -n "fdt_offset_ptr" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/include 2>/dev/null | head -10';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
