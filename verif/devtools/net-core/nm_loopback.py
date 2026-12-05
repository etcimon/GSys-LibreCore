import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm /opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/inputs/hyp8_net_virtio_loopback.elf 2>/dev/null | grep -E "bss|end|global" | head -20',capture=True,check=False,timeout=15);print(p.stdout);r.close()
