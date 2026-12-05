import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 elf='/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf'
 tc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin'
 cmd=f'''echo NM; {tc}/riscv-none-elf-nm -n {elf} 2>/dev/null | awk '$1~/^000000008001/' | head -40; echo SYMS_AROUND; {tc}/riscv-none-elf-nm -n {elf} 2>/dev/null | awk '$1~/^0000000080010/' | tail -30; echo DISASM; {tc}/riscv-none-elf-objdump -d {elf} --start-address=0x80012700 --stop-address=0x80013000 2>/dev/null | head -180'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 print('ERR',p.stderr[-500:])
finally:r.close()
