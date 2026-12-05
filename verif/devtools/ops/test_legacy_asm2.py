import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 src='/opt/testharness/runs/hyp8-net-netboot42-legacyfork-pgo-build/output/source'
 dst=src+'/verif/tests/custom/hyp8_net_legacy_loopback.S'
 r.run('mkdir -p '+src+'/verif/tests/custom',capture=True,check=False,timeout=10)
 r.push(Path('/mnt/e/cva6/verif/tests/custom/hyp8_net_legacy_loopback.S'),dst)
 gcc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc'
 p=r.run(f'{gcc} -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T {src}/verif/tests/custom/common/link_verilator.ld -o /tmp/hyp8_net_legacy_loopback2.elf {dst} >/tmp/legacyasm2.out 2>&1; echo rc=$?; cat /tmp/legacyasm2.out',capture=True,check=False,timeout=20)
 print(p.stdout[-2500:])
finally:r.close()
