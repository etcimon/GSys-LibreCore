import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='sed -n "120,215p" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils/libfdt/fdt.c;echo ---;grep -R -n "fdt_offset_ptr_" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils/libfdt/fdt_ro.c | head';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
