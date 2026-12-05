import sys,shlex,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 ssh_cmd='ssh '+' '.join(shlex.quote(o) for o in r.base_opts())
 subprocess.run([*th.RSYNC_BIN,'-az','-e',ssh_cmd,'verif/tests/custom/multicore/mc_sfence_addr_shootdown.S',f'{r.host}:/tmp/mc_sfence_addr_shootdown.S'],check=True)
 p=r.run('/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -DNHARTS=8 -DNPART=1 -c /tmp/mc_sfence_addr_shootdown.S -o /tmp/mc_sfence_addr_shootdown.o && echo COMPILE_OK || echo COMPILE_FAIL',check=False,capture=True,timeout=30)
 print(p.stdout,p.stderr[-1000:])
finally:r.close()
