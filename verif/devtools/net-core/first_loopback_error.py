import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''L=/opt/testharness/runs/hyp8-net-loopback-smoke/output/run.log; grep -n 'R Response Errored' $L | head -3; n=$(grep -n 'R Response Errored' $L | head -1 | cut -d: -f1); [ -n "$n" ] && sed -n "$((n-15)),$((n+5))p" $L; echo NM; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm -n /opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/inputs/hyp8_net_virtio_loopback.elf 2>/dev/null | grep -E 'rx_desc|rx_avail|rx_used|tx_desc|tx_avail|tx_used|rxbuf|txframe|tohost|main' | head -20'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
