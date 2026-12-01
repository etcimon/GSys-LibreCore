import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='''
for d in fw1cpu-openwrt-blsh fw1cpu-openwrt-leaninit fw1cpu-openwrt-minscan;do
 echo ===$d
 ls -l /opt/testharness/runs/$d/output/fw_payload.elf 2>/dev/null
 strings /opt/testharness/runs/$d/output/fw_payload.elf 2>/dev/null | grep -o 'console=[^ ]*[^ ]*initcall_blacklist[^ ]*[^ ]*' | head -2
 strings /opt/testharness/runs/$d/output/fw_payload.elf 2>/dev/null | grep -o 'console=[^ ]*pty\.legacy_count=0[^ ]*' | head -2
 strings /opt/testharness/runs/$d/output/fw_payload.elf 2>/dev/null | grep -o 'rdinit=[^ ]*' | head -2
 strings /opt/testharness/runs/$d/output/fw_payload.elf 2>/dev/null | grep -o 'init=/bin/sh' | head -2
 sha256sum /opt/testharness/runs/$d/output/fw_payload.elf 2>/dev/null
done
''';p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
