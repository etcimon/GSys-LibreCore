import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/smt2pkg/out/opensbi-fastmemcpy';cmd='ls '+base+'/platform/generic/configs;echo ---;cat '+base+'/platform/generic/configs/defconfig 2>/dev/null;echo ---AUTOCFG---;cat /opt/testharness/smt2pkg/out-openwrt-leaninit/kconfig/.config 2>/dev/null | head -100;find /opt/testharness/smt2pkg/out-openwrt-leaninit -path "*kconfig/.config" -print 2>/dev/null | head';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout[-10000:]);r.close()
