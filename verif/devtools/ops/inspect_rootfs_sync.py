import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="grep -R -n "wait_for_initramfs" /opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/init 2>/dev/null | head -20";p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
