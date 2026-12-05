import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hpdautopf-hitmaxl2es'
SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
RUN=f'/opt/testharness/runs/{TAG}'
MEAS='/opt/testharness/runs/mc-l1ld-q-hpdautopf-t1'
r=th.Remote(th.HOST); r.start_master()
try:
    # Preserve the invalid-COH_OOO build/run for audit, then rebuild with COH_FILTERED.
    cfg=Path('.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf.sv')
    r.push(cfg,f'{SRC}/core/include/g6lc64_hyp8_mc_config_pkg.sv')
    cmd=f'''
set -u
if [ -d {RUN}/output/model ] && [ ! -d {RUN}/output/model-badcoh ]; then mv {RUN}/output/model {RUN}/output/model-badcoh; fi
mkdir -p {RUN}/output/model
if [ -f {RUN}/output/results.json ]; then mv -f {RUN}/output/results.json {RUN}/output/results-badcoh.json; fi
if [ -f {RUN}/results.json ]; then mv -f {RUN}/results.json {RUN}/results-badcoh.json; fi
if [ -d {MEAS} ] && [ ! -d /opt/testharness/runs/mc-l1ld-q-hpdautopf-badcoh ]; then mv {MEAS} /opt/testharness/runs/mc-l1ld-q-hpdautopf-badcoh; fi
grep -n 'CohPolicy' {SRC}/core/include/g6lc64_hyp8_mc_config_pkg.sv | head -2
echo COHFIX_PREPARED
'''
    st=r.run(cmd,check=False,capture=True,timeout=20)
    print(st.stdout,st.stderr)
    launch=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output/model
exec >{RUN}/output/build_driver.log 2>&1
cd {SRC}
export CVA6_REPO_DIR={SRC}
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR=$VLT_HOME
export VERILATOR_ROOT=$VLT_HOME/runtime
export SOFT_LADDER_VERLIB={RUN}/output/model
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_BUILD_VLT_FLAVOUR=g6lc
export SOFT_LADDER_BUILD_THREADS=4
export SOFT_LADDER_BUILD_JOBS=8
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export HYP8_BUILD_TUNING=auto
export HYP8_BUILD_OPT=-O2
export HYP8_BUILD_OPT_SLOW=-O1
export HYP8_BUILD_MARCH=native
export HYP8_BUILD_CLOCK_SKIP=auto
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8
echo BUILD_COMPLETE > {RUN}/results.json
'''
    lp=Path('.devin-tmp/launch_hpdautopf_cohfix_build.sh'); lp.write_text(launch)
    r.push(lp,f'{RUN}/launch-cohfix.sh')
    st=r.run(f'chmod +x {RUN}/launch-cohfix.sh; cd {RUN}; setsid ./launch-cohfix.sh </dev/null >/dev/null 2>&1 & echo COHFIX_BUILD_LAUNCHED; setsid /opt/testharness/runs/hpdautopf-pmu-watcher.sh </dev/null >/dev/null 2>&1 & echo PMU_WATCHER_RELAUNCHED',check=False,capture=True,timeout=10)
    print(st.stdout,st.stderr)
finally:r.close()
