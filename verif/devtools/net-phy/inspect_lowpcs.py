import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 elf='/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf'
 tc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin'
 cmd=f'''echo SYM8DC0; {tc}/riscv-none-elf-nm -n {elf} 2>/dev/null | awk '$1<="0000000080008dd4"' | tail -8; echo SYM10E10; {tc}/riscv-none-elf-nm -n {elf} 2>/dev/null | awk '$1<="0000000080010e10"' | tail -8; echo SYM04F4; {tc}/riscv-none-elf-nm -n {elf} 2>/dev/null | awk '$1<="00000000800004f4"' | tail -8; echo DIS8D80; {tc}/riscv-none-elf-objdump -d {elf} --start-address=0x80008d80 --stop-address=0x80008e20 2>/dev/null | head -80; echo DIS10DC0; {tc}/riscv-none-elf-objdump -d {elf} --start-address=0x80010dc0 --stop-address=0x80010e50 2>/dev/null | head -80'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 print('ERR',p.stderr[-500:])
finally:r.close()
