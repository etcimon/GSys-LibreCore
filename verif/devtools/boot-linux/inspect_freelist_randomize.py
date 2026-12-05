import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd='sed -n "1175,1205p" '+base+'/mm/slab_common.c;echo ---;grep -R -n -A28 -B4 "get_random_u32_below" '+base+'/drivers/char/random.c '+base+'/include/linux/random.h 2>/dev/null | head -80';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
