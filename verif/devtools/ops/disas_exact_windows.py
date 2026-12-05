import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''set -e
python3 - <<'RP'
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf').read_bytes()
payload=0x27000; vbase=0xffffffff80000000
for tag,va,n in [('scan',0xffffffff808000e0,0x100),('parameq',0xffffffff8002e8e0,0x120),('strlen',0xffffffff80657ea0,0xa0)]:
 off=payload+(va-vbase)
 Path('/tmp/'+tag+'.bin').write_bytes(b[off:off+n])
 print(tag,hex(va),hex(off),n)
RP
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
for x in scan parameq strlen; do
 case $x in scan) VA=0xffffffff808000e0;; parameq) VA=0xffffffff8002e8e0;; strlen) VA=0xffffffff80657ea0;; esac
 echo ===$x; $OBJ -D -b binary -m riscv:rv64 --adjust-vma=$VA /tmp/$x.bin 2>/dev/null | sed -n '7,120p'
done
'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
