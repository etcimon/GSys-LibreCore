import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
base='/opt/testharness/runs/hyp8-net-netboot2-pgo-build/output'
src=base+'/source/verif/tests/custom/hyp8_net_virtio_loopback_asm.S'
r.push(Path('verif/tests/custom/hyp8_net_virtio_loopback_asm.S'),src)
cmd=f'''set -eu
SRC={base}/source
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
IN={base}/inputs
mkdir -p $IN /opt/testharness/runs/hyp8-net-loopback-smoke/output
$GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRC/verif/tests/custom/common/link_verilator.ld -o $IN/hyp8_net_virtio_loopback_asm.elf {src} 2>&1 | tee /tmp/netlb-build.log
$NM -n $IN/hyp8_net_virtio_loopback_asm.elf | grep ' tohost' || true
cd /opt/testharness/runs/hyp8-net-loopback-smoke/output
set +e
timeout 240 {base}/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $IN/hyp8_net_virtio_loopback_asm.elf > run.log 2>&1
rc=$?
echo rc=$rc
tail -45 run.log
'''
p=r.run(cmd,capture=True,check=False,timeout=270)
print(p.stdout);print(p.stderr)
r.close()
