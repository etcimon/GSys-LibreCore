import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''O=/tmp/payload-scan.bin; for E in /opt/testharness/runs/fw1cpu-openwrt*/output/fw_payload.elf; do test -f $E || continue; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objcopy -O binary --only-section=.payload $E $O 2>/dev/null || continue; printf '%s ' $E; sha256sum $O | cut -d" " -f1; done | head -80'''
p=r.run(cmd,capture=True,check=False,timeout=120);print(p.stdout);r.close()
