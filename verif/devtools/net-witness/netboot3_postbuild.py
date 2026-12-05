import sys,time
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
base='/opt/testharness/runs/hyp8-net-netboot3-pgo-build/output'
script='''#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot3-pgo-build/output
log=/opt/testharness/runs/netboot3-postbuild.log
echo START $(date -Is) >>$log
for i in $(seq 1 180); do
  test -x $base/model/Variane_testharness && break
  sleep 10
done
if ! test -x $base/model/Variane_testharness; then echo NO_MODEL >>$log; exit 1; fi
echo MODEL_READY $(date -Is) >>$log
SRC=/opt/testharness/runs/hyp8-net-netboot3-pgo-build/output/source
mkdir -p $SRC/verif/tests/custom/verif/tests/custom $SRC/verif/tests/custom/common $SRC/verif/tests/custom/verif/tests/custom/common 2>/dev/null || true
# input source tree layout used by the integration closure
mkdir -p $SRC/verif/tests/custom/common
cp /opt/testharness/runs/hyp8-net-netboot3-pgo-build/data/hyp8-net-closure-netboot3/verif/tests/custom/hyp8_net_virtio_loopback_asm.S $SRC/verif/tests/custom/hyp8_net_virtio_loopback_asm.S
cp /opt/testharness/runs/hyp8-net-netboot3-pgo-build/data/hyp8-net-closure-netboot3/verif/tests/custom/common/link_verilator.ld $SRC/verif/tests/custom/common/link_verilator.ld
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
IN=$base/inputs; mkdir -p $IN
$GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRC/verif/tests/custom/common/link_verilator.ld -o $IN/hyp8_net_virtio_loopback_asm.elf $SRC/verif/tests/custom/hyp8_net_virtio_loopback_asm.S >>$log 2>&1
mkdir -p /opt/testharness/runs/hyp8-net-netboot3-loopback/output
cd /opt/testharness/runs/hyp8-net-netboot3-loopback/output
timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $IN/hyp8_net_virtio_loopback_asm.elf >run.log 2>&1
rc=$?
echo LOOPBACK_RC=$rc $(date -Is) >>$log
grep -aE "SUCCESS|FAILED|TERMINATED" run.log | tail -3 >>$log
mkdir -p /opt/testharness/runs/hyp8-net-netboot3-linuxboot/output
cd /opt/testharness/runs/hyp8-net-netboot3-linuxboot/output
if ! test -f witness.pid || ! kill -0 $(cat witness.pid 2>/dev/null) 2>/dev/null; then
  nohup $base/model/Variane_testharness +tohost_addr=0 +debug_disable +max-cycles=2500000000 +time_out=2500000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats /opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf >run-hyp8.log 2>&1 & echo $! >witness.pid
  echo LINUX_PID=$(cat witness.pid) $(date -Is) >>$log
else echo LINUX_ALREADY $(cat witness.pid) >>$log; fi
echo DONE $(date -Is) >>$log
'''
open('/tmp/nb3post.tmp','w').write(script)
r.run('cat > /tmp/netboot3-postbuild.sh < /dev/null; true',capture=True,check=False,timeout=5)
# Use push for reliable file transfer.
from pathlib import Path
Path('.devin-tmp/netboot3-postbuild.sh').write_text(script)
r.push(Path('.devin-tmp/netboot3-postbuild.sh'),'/tmp/netboot3-postbuild.sh')
p=r.run('chmod +x /tmp/netboot3-postbuild.sh; pgrep -af netboot3-postbuild || true; nohup /tmp/netboot3-postbuild.sh >/tmp/netboot3-postbuild.nohup 2>&1 & echo POSTBUILD_PID=$!',capture=True,check=False,timeout=20)
print(p.stdout);r.close()
