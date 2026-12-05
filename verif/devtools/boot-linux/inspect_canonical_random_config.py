import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="zcat /proc/config.gz 2>/dev/null | grep -E 'SLAB_FREELIST|CRYPTO_JITTER|RANDOMIZE_BASE|HZ=|ARCH_RANDOM' | head -20; echo KCFG; grep -E 'CONFIG_SLAB_FREELIST|CONFIG_CRYPTO_JITTER|CONFIG_ARCH_RANDOM|CONFIG_HZ=' /opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/.config 2>/dev/null";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
