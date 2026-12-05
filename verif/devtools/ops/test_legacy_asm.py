import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 src='/opt/testharness/runs/hyp8-net-netboot40-legacy-pgo-build/output/source'
 dst=src+'/verif/tests/custom/hyp8_net_legacy_loopback.S'
 r.push(Path('/mnt/e/cva6/verif/tests/custom/hyp8_net_legacy_loopback.S'),dst)
 gcc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc'
 cmd=f'''{gcc} -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T {src}/verif/tests/custom/common/link_verilator.ld -o /tmp/hyp8_net_legacy_loopback.elf {dst} >/tmp/legacyasm.out 2>&1; rc=$?; echo asm_rc=$rc; cat /tmp/legacyasm.out; echo BUILD41; grep -a '%Error' /opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/lint-scalar.log 2>/dev/null | head -10; tail -5 /opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/build-harness.log 2>/dev/null'''
 p=r.run(cmd,capture=True,check=False,timeout=20)
 print(p.stdout[-4000:])
finally:r.close()
