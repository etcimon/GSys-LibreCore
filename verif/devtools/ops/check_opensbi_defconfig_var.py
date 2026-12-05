import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('grep -n "PLATFORM_DEFCONFIG" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/Makefile /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/platform/generic/objects.mk 2>/dev/null | head -20',capture=True,check=False,timeout=10);print(p.stdout);r.close()
