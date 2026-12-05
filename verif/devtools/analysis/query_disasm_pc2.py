import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="TC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin; $TC/riscv-none-elf-objdump -D --start-address=0x2cdd80 --stop-address=0x2ce0a0 /opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin 2>&1 | sed -n '1,180p'"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr);r.close()
