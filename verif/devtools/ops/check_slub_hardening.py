import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd='grep -n -A18 -B8 "freelist_ptr\|SLAB_FREELIST_HARDENED" '+base+'/mm/slub.c | head -130';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
