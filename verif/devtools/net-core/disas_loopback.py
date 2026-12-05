import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump -d /opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/inputs/hyp8_net_virtio_loopback.elf 2>/dev/null | sed -n "20,115p"'
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
