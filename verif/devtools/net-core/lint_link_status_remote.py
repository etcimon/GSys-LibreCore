import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote('ovh_calltorch')
work='/opt/testharness/runs/pma16-soc-mode4-lint-src'
files=[
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep64.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_mmio.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port64.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch.sv',
'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch64.sv',
]
try:
 for f in files:
  r.push(Path('/mnt/e/cva6')/f, work+'/'+f)
 script='''set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
cd /opt/testharness/runs/pma16-soc-mode4-lint-src
export CVA6_REPO_DIR=/opt/testharness/runs/pma16-soc-mode4-lint-src
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:/opt/testharness/runs/pma16-soc-mode4-lint-src
for mode in 3 4; do
 log=/opt/testharness/runs/link-status-soc-mode${mode}-lint.log
 echo lint-start $(date -Is) >$log
 $VLT/bin/verilator --lint-only --no-timing --assert -GNetDataWidth=64 -GNetPhyMode=$mode \
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
  --top-module g6lc_soc_top \
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>$log 2>&1
 rc=$?; err=$(grep -c '%Error' $log 2>/dev/null || echo 0); echo mode${mode}_rc=$rc errors=$err
done
'''
 cp=r.run(script,check=False,capture=True,timeout=150)
 print(cp.stdout); print('rc',cp.returncode)
finally: r.close()
