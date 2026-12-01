import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='''
V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
for range in "0xffffffff802c043a 0xffffffff802c0c00 blake-head" "0xffffffff802c25ca 0xffffffff802c2a00 sha-head" "0xffffffff802bd9e2 0xffffffff802bdd92 chacha"; do
 set -- $range
 echo ===$3
 $OBJ -d --start-address=$1 --stop-address=$2 "$V" 2>/dev/null | awk '/^ffffffff/{print $3}' | sort | uniq -c | sort -nr | head -25
 echo ---sample
 $OBJ -d --start-address=$1 --stop-address=$2 "$V" 2>/dev/null | sed -n '8,90p'
done
''';p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout[-16000:]);r.close()
