import sys
sys.path.insert(0,'verif/regress/remote')
sys.path.insert(0,'.devin-tmp')
import testharness_proxy as th
from ssh_push import ssh_push_file
from pathlib import Path
TAG='mc-valid-hpdautopf-t1'
INT='hyp8-witness-hpdautopf-hitmaxl2es'
SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
RUN=f'/opt/testharness/runs/{TAG}'
TESTS='mc_store_load_new_line mc_shared_line_resident mc_shared_line_quiet mc_multi_writer_line mc_l3_evict_inclusion mc_cas_lock_handoff mc_amo_ld_order mc_two_inval_backpressure mc_zicclsm_ooo_overlap mini_wt_delay_ld'
launch=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output
cd {RUN}/output
export TH_OUT_DIR={RUN}/output
export TH_DATA_DIR={SRC}/verif/tests/custom
export HYP8_INT_TAG={INT}
export HYP8_MC_TESTS="{TESTS}"
export HYP8_MAX_CYCLES=2000000
export HYP8_PLUSARGS="+stall_census"
export HYP8_TEST_DEFINES="NHARTS=8"
python3 -u {RUN}/scripts/run_hyp8_mc_directed.py > {RUN}/output/driver.log 2>&1
echo $? > {RUN}/output/rc
'''
lp=Path('.devin-tmp/launch_hpdautopf_validation.sh')
lp.write_bytes(launch.encode().replace(b'\r\n',b'\n'))
r=th.Remote(th.HOST); r.start_master()
try:
    st=r.run(f'mkdir -p {RUN}/output {RUN}/scripts && cp {SRC}/verif/regress/remote/run_hyp8_mc_directed.py {RUN}/scripts/run_hyp8_mc_directed.py && echo PREPARED',check=False,capture=True,timeout=30)
    print(st.stdout.strip(),st.stderr[-100:] if st.stderr else '')
    ok,err=ssh_push_file(r,'.devin-tmp/launch_hpdautopf_validation.sh',f'{RUN}/launch.sh')
    print('push:','OK' if ok else 'FAIL '+err)
    st=r.run(f'chmod +x {RUN}/launch.sh; cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo VALIDATION_LAUNCHED',check=False,capture=True,timeout=15)
    print(st.stdout.strip())
finally:
    r.close()
