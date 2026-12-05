import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''E=/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi1mup/output/fw_payload.elf; ls -l $E; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-readelf -S $E 2>/dev/null | grep -E 'payload|rodata|\.text|\.data' | head -20; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-readelf -s $E 2>/dev/null | grep -i payload | head -20'''
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
