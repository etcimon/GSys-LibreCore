import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
base='/opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/source'
files=[
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/build_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_async_fifo.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_gmii_tx.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_gmii_rx.sv',
 'verif/regress/remote/hyp8/Flist.hyp8_sim',
]
for local in files:
    r.push(Path(local), base+'/'+local)
cmd = r'''cd /opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/source
mkdir -p /opt/testharness/runs/hyp8-gmii-soc-lint
export CVA6_REPO_DIR=/opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/source
export VERILATOR_ROOT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/runtime
export VPATH=$VERILATOR_ROOT/include:$CVA6_REPO_DIR
V=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator
COMMON="--lint-only --no-timing --assert -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt"
nohup bash -lc "cd $PWD; export CVA6_REPO_DIR=$CVA6_REPO_DIR VERILATOR_ROOT=$VERILATOR_ROOT VPATH=$VPATH; $V $COMMON --top-module g6lc_testharness > /opt/testharness/runs/hyp8-gmii-soc-lint/lint-testharness.log 2>&1; echo TH_RC=\$? > /opt/testharness/runs/hyp8-gmii-soc-lint/status.txt; $V $COMMON --top-module g6lc_soc_top > /opt/testharness/runs/hyp8-gmii-soc-lint/lint-soc.log 2>&1; echo SOC_RC=\$? >> /opt/testharness/runs/hyp8-gmii-soc-lint/status.txt" >/opt/testharness/runs/hyp8-gmii-soc-lint/nohup.log 2>&1 & echo LINT_BATCH_PID=$!'''
p=r.run(cmd,capture=True,check=False,timeout=25)
print(p.stdout)
r.close()
