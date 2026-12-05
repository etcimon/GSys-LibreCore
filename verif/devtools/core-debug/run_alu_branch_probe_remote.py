import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='mc-alu-branch-probe-hitmaxl2es-t1'
INT='hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0'
RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST);r.start_master()
try:
 r.run(f'mkdir -p {RUN}/output',check=False,capture=True,timeout=10)
 r.push(Path('.devin-tmp/mc_alu_branch_probe.S'),f'{RUN}/mc_alu_branch_probe.S')
 script=f'''
set -e
cd {RUN}/output
RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
$RISCV/bin/riscv-none-elf-gcc -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -DNHARTS=8 -T /opt/testharness/runs/mc-valid-hitmaxl2es-t4/data/common/link_verilator.ld -o mc_alu_branch_probe.elf {RUN}/mc_alu_branch_probe.S > gcc.log 2>&1
TOHOST=$($RISCV/bin/riscv-none-elf-nm -n mc_alu_branch_probe.elf | awk '/ tohost$/{{print "0x"$1; exit}}')
echo tohost=$TOHOST
setsid /opt/testharness/runs/{INT}/output/model/Variane_testharness +tohost_addr=$TOHOST +debug_disable +max-cycles=200000 +core_notrace +rvfi_notrace mc_alu_branch_probe.elf > sim.log 2>&1 < /dev/null &
echo ALU_BRANCH_PROBE_LAUNCHED
'''
 st=r.run(script,check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
