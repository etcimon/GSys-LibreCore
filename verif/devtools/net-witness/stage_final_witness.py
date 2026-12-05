"""Stage closure-mc-final from closure-mc-atrans + push 9a5ce6e87 delta, launch final witness build."""
import sys, time
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

SRC_OLD = '/opt/testharness/src/closure-mc-atrans'
SRC_NEW = '/opt/testharness/src/closure-mc-final'
TAG = 'hyp8-witness-final'
RUN = f'/opt/testharness/runs/{TAG}'

NESTED = 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core'
FILES = [
    ('cache_subsystem/g6lc_icache.sv', 'e342aae6de59984f75e0444cd8cdf77a'),
    ('ooo/g6lc_ooo_dispatch.sv', 'cb1187cecfe5302cef7414aea7303017'),
    ('include/g6lc64_hyp8_mc_config_pkg.sv', 'de6774a81909814751db49d5a6aee2c3'),
]

r = th.Remote(th.HOST); r.start_master()
try:
    # 1. clone closure remotely (fast local copy)
    st = r.run(f"test -d {SRC_NEW} && echo EXISTS || (cp -r {SRC_OLD} {SRC_NEW} && echo CLONED)", check=False, capture=True, timeout=600)
    print('clone:', (st.stdout or '').strip()[-200:], flush=True)
    # 2. push the three changed files to both nested and top-level copies
    for rel, want in FILES:
        local = Path(NESTED) / rel
        for base in (f'{SRC_NEW}/{NESTED}', f'{SRC_NEW}/core'):
            # check remote path exists
            st = r.run(f"test -f {base}/{rel} && echo Y || echo N", check=False, capture=True, timeout=15)
            if 'Y' not in (st.stdout or ''):
                continue
            r.push(local, f'{base}/{rel}')
            ok = False
            for attempt in range(4):
                st = r.run(f"md5sum {base}/{rel} | cut -c1-32", check=False, capture=True, timeout=20)
                got = [l.strip() for l in (st.stdout or '').splitlines() if len(l.strip()) == 32]
                if got and got[-1] == want:
                    ok = True; break
                time.sleep(1)
            print(f'push {base}/{rel}: {"MATCH" if ok else "MISMATCH"}', flush=True)
            if not ok:
                sys.exit(1)
    # 3. write launch.sh — default mc target (no arb1): validates the shipping netlist
    launch = f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output/model
exec >{RUN}/output/build_driver.log 2>&1
cd {SRC_NEW}
export CVA6_REPO_DIR={SRC_NEW}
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
    r.run(f"mkdir -p {RUN}", check=False, capture=True, timeout=10)
    lf = Path('.devin-tmp/launch_final.sh'); lf.write_text(launch)
    r.push(lf, f'{RUN}/launch.sh')
    r.run(f"chmod +x {RUN}/launch.sh", check=False, capture=True, timeout=10)
    # 4. verify read_ways_q present in the nested compiled copy before launching
    st = r.run(f"grep -c read_ways_q {SRC_NEW}/{NESTED}/cache_subsystem/g6lc_icache.sv 2>/dev/null; grep -c grpslow {SRC_NEW}/{NESTED}/ooo/g6lc_ooo_dispatch.sv 2>/dev/null; echo --", check=False, capture=True, timeout=15)
    print('verify:', (st.stdout or '').strip(), flush=True)
    # 5. launch detached
    st = r.run(f"cd {RUN} && setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo LAUNCHED", check=False, capture=True, timeout=15)
    print('launch:', (st.stdout or '').strip(), flush=True)
finally:
    r.close()
