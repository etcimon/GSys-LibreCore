import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG = 'hyp8-witness-l3pf-r704fix'
SRC = '/opt/testharness/src/closure-mc-l3pf-r704fix'
BASE = '/opt/testharness/src/closure-mc-234d719fb'
RUN = f'/opt/testharness/runs/{TAG}'

files = [
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/frontend/g6lc_bp_loop.sv',
 'core/frontend/g6lc_bp_loop.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/wt_dcache_ctrl.sv',
 'core/cache_subsystem/wt_dcache_ctrl.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/ooo/g6lc_memdep.sv',
 'core/ooo/g6lc_memdep.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
]

launch = f'''#!/usr/bin/env bash
set -euo pipefail
RUN_DIR={RUN}
SRC_DIR={SRC}
MODEL_DIR="$RUN_DIR/output/model"
mkdir -p "$MODEL_DIR"
exec >"$RUN_DIR/output/build_driver.log" 2>&1
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] start {TAG} build (run704 fixes + conservative L3 stride PF)"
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
export SOFT_LADDER_BUILD_JOBS=6
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export HYP8_BUILD_TUNING=auto
export HYP8_BUILD_OPT=-O2
export HYP8_BUILD_OPT_SLOW=-O1
export HYP8_BUILD_MARCH=native
export HYP8_BUILD_CLOCK_SKIP=auto
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] BUILD COMPLETE sha=$(sha256sum "$MODEL_DIR/Variane_testharness" | awk '{{print $1}}')"
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] launching 50M-cycle OpenWrt/OpenSBI witness -> $RUN_DIR/output/run-hyp8.log"
exec "$MODEL_DIR/Variane_testharness" \
  +tohost_addr=0x80041730 \
  +max-cycles=50000000 \
  +time_out=50000000 \
  +rvfi_notrace +core_notrace +debug_disable \
  +stall_census +hang_dump=2000 +smt_stats +smt_cyc_progress=1000000 \
  /opt/testharness/runs/localmc-stage/output/fw_payload.elf \
  >"$RUN_DIR/output/run-hyp8.log" 2>&1
'''

local_launch = Path('.devin-tmp/launch_witness_l3pf.sh')
local_launch.write_text(launch)

r = th.Remote(th.HOST)
r.start_master()
try:
    pre = r.run(f'(test -d {SRC} || cp -a {BASE} {SRC}) && mkdir -p {RUN}/output && echo COPY_OK', check=False, capture=True, timeout=120)
    print(pre.stdout)
    if pre.returncode != 0:
        raise SystemExit(f'copy/setup failed rc={pre.returncode}: {pre.stderr}')
    for rel in files:
        src = Path(rel)
        if not src.is_file():
            raise SystemExit(f'missing local file {rel}')
        d = '/'.join(rel.split('/')[:-1])
        mk = r.run(f'mkdir -p {SRC}/{d}', check=False, capture=True, timeout=30)
        if mk.returncode != 0:
            raise SystemExit(f'mkdir failed for {d}: {mk.stderr}')
        r.push(src, f'{SRC}/{rel}')
    r.push(local_launch, f'{RUN}/launch.sh')
    st = r.run(f'chmod +x {RUN}/launch.sh && cd {RUN} && nohup ./launch.sh >/dev/null 2>&1 & echo LAUNCH_PID=$!', check=False, capture=True, timeout=30)
    print(st.stdout)
    if st.returncode != 0:
        raise SystemExit(f'launch failed rc={st.returncode}: {st.stderr}')
finally:
    r.close()
print(f'LAUNCHED {TAG}')
