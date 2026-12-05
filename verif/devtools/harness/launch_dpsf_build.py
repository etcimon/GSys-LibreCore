import sys
sys.path.insert(0,'verif/regress/remote')
sys.path.insert(0,'.devin-tmp')
import testharness_proxy as th
from ssh_push import ssh_push_file
from pathlib import Path

TAG='hyp8-witness-hitmaxl2es-dpsf'
SRC='/opt/testharness/src/closure-mc-hitmaxl2es-dpsf'
RUN=f'/opt/testharness/runs/{TAG}'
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
Path('.devin-tmp/launch_dpsf_build.sh').write_text(launch)
r=th.Remote(th.HOST); r.start_master()
try:
    st=r.run(f"mkdir -p {RUN}/output/model && echo PREPARED",check=False,capture=True,timeout=60)
    print(st.stdout.strip())
    ok,err=ssh_push_file(r,'.devin-tmp/launch_dpsf_build.sh',f'{RUN}/launch.sh')
    print('launch.sh push:','OK' if ok else 'FAIL '+err)
    st=r.run(f'chmod +x {RUN}/launch.sh; cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo BUILD_LAUNCHED',check=False,capture=True,timeout=15)
    print(st.stdout.strip(),st.stderr[-120:] if st.stderr else '')
finally:
    r.close()
