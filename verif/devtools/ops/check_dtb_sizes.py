import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='ls -l /opt/testharness/smt2pkg/lean/*.dtb /opt/testharness/smt2pkg/*.dtb /opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/*.dtb 2>/dev/null | head -30';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
