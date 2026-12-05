import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote('ovh_calltorch')
work='/opt/testharness/runs/pma16-soc-mode4-lint-src'
log='/opt/testharness/runs/pma16-soc-mode4-lint.log'
try:
    r.push(Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv'), work+'/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv')
    script=f'''set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
cd {work}
export CVA6_REPO_DIR={work}
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:{work}
echo mode4-lint-refresh-start $(date -Is) >{log}
$VLT/bin/verilator --lint-only --no-timing --assert \
  -GNetDataWidth=64 -GNetPhyMode=4 \
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
  --top-module g6lc_soc_top \
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>{log} 2>&1
rc=$?
err=$(grep -c '%Error' {log} 2>/dev/null || echo 0)
echo rc=$rc errors=$err $(date -Is) >>{log}
echo mode4_refresh_rc=$rc errors=$err
exit $rc
'''
    cp=r.run(script,check=False,capture=True,timeout=120)
    print(cp.stdout)
    print('rc',cp.returncode)
finally:
    r.close()
