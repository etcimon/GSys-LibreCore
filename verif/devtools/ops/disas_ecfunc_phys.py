import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd='''cd /tmp && rm -f payload.bin payload.dis && /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objcopy -O binary --only-section=.payload /opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf payload.bin 2>/dev/null || /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objcopy -O binary /opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf payload.bin; ls -l payload.bin; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump -D -b binary -m riscv:rv64 --adjust-vma=0x80200000 payload.bin --start-address=0x80a0eb80 --stop-address=0x80a0ee00 2>/dev/null | head -100'''
 p=r.run(cmd,check=False,capture=True,timeout=25); print(p.stdout); print('ERR',p.stderr[-300:])
finally:r.close()
