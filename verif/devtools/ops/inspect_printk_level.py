import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd='grep -R -n -A5 -B5 "suppress_message_printing\|console_loglevel" '+base+'/kernel/printk/printk.c | head -100';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
