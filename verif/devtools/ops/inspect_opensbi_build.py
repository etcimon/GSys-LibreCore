import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='ls /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils 2>/dev/null;echo ---;grep -R -n "fdt_.*drivers\|FDT_.*DRIVERS\|fdt_.*_drv" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/platform/generic 2>/dev/null | head -80;echo ---;find /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils -maxdepth 2 -type f -name "*.c" 2>/dev/null | head -80';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout[-10000:]);r.close()
