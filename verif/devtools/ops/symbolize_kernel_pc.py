import sys,bisect
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
pc=int(sys.argv[1],16) if len(sys.argv)>1 else 0xffffffff802c287e
r=th.Remote(th.HOST);r.start_master();cmd='''
V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
$NM -n "$V" 2>/dev/null | awk '$1~/^[0-9a-f]+$/ && strtonum("0x"$1)<=PC {s=$0} END{print s}'
'''.replace('PC',str(pc))
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
