import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd='grep -R -n "get_random_u32_below" '+base+'/mm '+base+'/kernel '+base+'/drivers '+base+'/net '+base+'/fs '+base+'/init 2>/dev/null | head -100';p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
