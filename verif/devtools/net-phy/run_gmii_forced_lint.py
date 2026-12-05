import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
base='/opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/source'
for local in [
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/build_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv',
]:
    r.push(Path(local), base+'/'+local)
cmd = r'''cd /opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/source
mkdir -p /opt/testharness/runs/hyp8-gmii-forced-lint
export CVA6_REPO_DIR=/opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/source
export VERILATOR_ROOT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/runtime
export VPATH=$VERILATOR_ROOT/include:$CVA6_REPO_DIR
V=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator
nohup nice -n 10 $V --lint-only --no-timing --assert -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style --top-module g6lc_soc_top -GNetPhyMode=1 -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >/opt/testharness/runs/hyp8-gmii-forced-lint/lint.log 2>&1 & echo GMII_LINT_PID=$!'''
p=r.run(cmd,capture=True,check=False,timeout=20)
print(p.stdout)
r.close()
