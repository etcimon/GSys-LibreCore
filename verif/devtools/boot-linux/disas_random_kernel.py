import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='''
V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
ls -l $OBJ $V 2>&1
$OBJ -d --start-address=0xffffffff802c0000 --stop-address=0xffffffff802c0300 "$V" 2>&1 | head -100
''';p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout[-10000:]);r.close()
