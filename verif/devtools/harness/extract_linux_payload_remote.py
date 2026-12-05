import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''set -e; D=/opt/testharness/runs/linux-payload-l1s2; mkdir -p $D; E=/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi1mup/output/fw_payload.elf; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objcopy -O binary --only-section=.payload $E $D/payload.bin; sha256sum $D/payload.bin; ls -lh $D/payload.bin'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);print(p.stderr);r.close()
