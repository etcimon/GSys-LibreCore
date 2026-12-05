import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG = 'hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0'
SRC = '/opt/testharness/src/closure-mc-hitmaxl2esff-l2pfevict-l3d8q0'
BASE = '/opt/testharness/src/closure-mc-hitmaxl2es-l2pfevict-l3d8q0'
RUN = f'/opt/testharness/runs/{TAG}'

launch = f'''#!/usr/bin/env bash
set -euo pipefail
RUN_DIR={RUN}
SRC_DIR={SRC}
MODEL_DIR="$RUN_DIR/output/model"
mkdir -p "$MODEL_DIR"
exec >"$RUN_DIR/output/build_driver.log" 2>&1
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] start {TAG} build (confirmed hitmaxl2es + frontier-first burst ordering witness)"
cd "$SRC_DIR"
export CVA6_REPO_DIR="$SRC_DIR"
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR="$VLT_HOME"
export VERILATOR_ROOT="$VLT_HOME/runtime"
export SOFT_LADDER_VERLIB="$MODEL_DIR"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_BUILD_VLT_FLAVOUR=g6lc
export SOFT_LADDER_BUILD_THREADS=2
export SOFT_LADDER_BUILD_JOBS=4
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export HYP8_BUILD_TUNING=auto
export HYP8_BUILD_OPT=-O2
export HYP8_BUILD_OPT_SLOW=-O1
export HYP8_BUILD_MARCH=native
export HYP8_BUILD_CLOCK_SKIP=auto
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] BUILD COMPLETE sha=$(sha256sum "$MODEL_DIR/Variane_testharness" | awk '{{print $1}}')"
echo "BUILD_COMPLETE" > "$RUN_DIR/results.json"
'''

lint = f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output
exec >{RUN}/output/lint_driver.log 2>&1
cd {SRC}
export CVA6_REPO_DIR={SRC}
export VERILATOR_INSTALL_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_ROOT="$VERILATOR_INSTALL_DIR/runtime"
bash verif/regress/remote/hyp8/hyp8-lint-harness.sh hyp8
echo LINT_COMPLETE
'''

r = th.Remote(th.HOST)
r.start_master()
try:
    pre = r.run(f'(test -d {SRC} || cp -a {BASE} {SRC}) && mkdir -p {RUN}/output && echo COPY_OK', check=False, capture=True, timeout=180)
    print(pre.stdout)
    if pre.returncode != 0:
        raise SystemExit(f'copy/setup failed rc={pre.returncode}: {pre.stderr}')
    ff = Path('.devin-tmp/g6lc_l2_pf.frontier_system.sv')
    if not ff.is_file():
        raise SystemExit('missing .devin-tmp/g6lc_l2_pf.frontier_system.sv')
    for rel in [
        'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_pf.sv',
        'corev_apu/l2_cache/g6lc_l2_pf.sv',
    ]:
        r.push(ff, f'{SRC}/{rel}')
    llp = Path('.devin-tmp/launch_hitmaxl2esff.sh'); llp.write_text(launch)
    lip = Path('.devin-tmp/lint_hitmaxl2esff.sh'); lip.write_text(lint)
    r.push(llp, f'{RUN}/launch.sh')
    r.push(lip, f'{RUN}/lint.sh')
    st = r.run(f'chmod +x {RUN}/launch.sh {RUN}/lint.sh && echo PREPARED', check=False, capture=True, timeout=30)
    print(st.stdout, st.stderr)
finally:
    r.close()
print(f'PREPARED {TAG}; lint/build not started')
