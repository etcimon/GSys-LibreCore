import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93';cmd=r'''
NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
$NM -n BASE/vmlinux 2>/dev/null|awk '$3~/^__initcall__kmod_/ {print $1,$3}'|sed -n '1,260p'
'''.replace('BASE',base);p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
