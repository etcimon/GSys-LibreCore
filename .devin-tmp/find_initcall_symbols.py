import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm -n '+base+'/vmlinux 2>/dev/null|grep -E " (pps_init|ptp_init|edac_init|vga_arb_init|vgaarb_init|serio_init|input_init|pty_init|con_init|chr_dev_init|clocksource_done_booting|netlink_proto_init|dma_bus_init|dma_dev_init)$"';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
