import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/smt2pkg/out/opensbi-fastmemcpy';cmd='grep -R -n "SERIAL\|TIMER\|IPI\|IRQCHIP\|GPIO\|RESET" '+base+'/lib/utils/Kconfig '+base+'/lib/utils/*/Kconfig 2>/dev/null | head -160;echo ---;ls '+base+'/platform/generic;echo ---;grep -R -n "KCONFIG\|kconfig" '+base+'/Makefile '+base+'/platform/generic/objects.mk 2>/dev/null | head -80';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout[-14000:]);r.close()
