import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='ls -lh /opt/testharness/runs/fw1cpu-openwrt-minscan/output/fw_payload.elf /opt/testharness/runs/fw1cpu-openwrt-leaninit/output/fw_payload.elf;size /opt/testharness/runs/fw1cpu-openwrt-minscan/output/fw_payload.elf /opt/testharness/runs/fw1cpu-openwrt-leaninit/output/fw_payload.elf 2>/dev/null;echo ---;cat /opt/testharness/smt2pkg/out-openwrt-minscan/opensbi-build/platform/generic/kconfig/.config 2>/dev/null | head -80';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout[-8000:]);r.close()
