import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd='''cd /tmp && /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump -D -b binary -m riscv:rv64 --adjust-vma=0x80200000 payload.bin --start-address=0x804c0600 --stop-address=0x804c2a00 2>/dev/null | head -260'''
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
