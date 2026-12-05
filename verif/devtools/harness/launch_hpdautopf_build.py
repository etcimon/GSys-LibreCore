import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hpdautopf-hitmaxl2es'
SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
    # Corrected witness uses a fresh run directory; the inert hpdpf4 output is left untouched.
    st=r.run(f"mkdir -p {RUN}/output/model && echo PREPARED",check=False,capture=True,timeout=60)
    print(st.stdout,st.stderr)
    if st.returncode: raise SystemExit('prep failed')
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
export SOFT_LADDER_BUILD_JOBS=4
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
    lp=Path('/mnt/e/cva6/.devin-tmp/launch_hpdautopf_build.sh'); lp.write_text(launch)
    r.push(lp,f'{RUN}/launch.sh')
    st=r.run(f'chmod +x {RUN}/launch.sh; cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo BUILD_LAUNCHED',check=False,capture=True,timeout=15)
    print(st.stdout,st.stderr)
finally:r.close()
