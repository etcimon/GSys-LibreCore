import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd='grep -n -A55 -B8 "init_freelist_randomization" '+base+'/mm/slub.c | head -100;echo ---;grep -n -A45 -B5 "cache_random_seq_create" '+base+'/mm/slub.c | head -100;echo ---;grep -n -A35 -B5 "freelist_random" '+base+'/mm/slub.c | head -80';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout[-12000:]);r.close()
