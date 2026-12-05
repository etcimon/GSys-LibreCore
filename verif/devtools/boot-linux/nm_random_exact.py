import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux;NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm;$NM -n $V 2>/dev/null|grep -E " (get_random_u32|get_random_u64|__get_random_u32_below|_get_random_bytes|get_random_bytes|get_random_u32_insecure)" | head -30';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
