import sys, base64
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

src_test = Path('.devin-tmp/mc_l1_repeat.S').read_bytes()
orig_test = Path('verif/tests/custom/multicore/mc_l2_write_read.S').read_bytes()

r=th.Remote(th.HOST); r.start_master()
try:
    # --- Run A: load-only repeat test ---
    base='/opt/testharness/runs/mc-l1ld-q-hitmaxl2es-t1'
    run='/opt/testharness/runs/mc-l1rep-hitmaxl2es-t1'
    st=r.run(f'mkdir -p {run}/output {run}/scripts && cp -a {base}/data {run}/data && cp {base}/scripts/run_hyp8_mc_directed.py {run}/scripts/ && echo SETUP_A_OK',check=False,capture=True,timeout=120)
    print('setupA:',st.stdout.strip(),st.stderr[-200:] if st.stderr else '')
    # push the load-only test as mc_l2_write_read.S (run-dir-local replacement)
    b64=base64.b64encode(src_test).decode()
    st=r.run(f'echo {b64} | base64 -d > {run}/data/multicore/mc_l2_write_read.S && wc -l {run}/data/multicore/mc_l2_write_read.S && head -3 {run}/data/multicore/mc_l2_write_read.S',check=False,capture=True,timeout=30)
    print('pushA:',st.stdout.strip()[:300])

    scriptA=f'''#!/usr/bin/env bash
cd {run}
export TH_OUT_DIR={run}/output
export TH_DATA_DIR={run}/data
export HYP8_INT_TAG=hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 PMU_L1 ITER=9 BUF_BYTES=8192"
export HYP8_PLUSARGS="+stall_census"
export HYP8_MAX_CYCLES=250000
python3 -u {run}/scripts/run_hyp8_mc_directed.py > {run}/output/driver.log 2>&1
echo $? > {run}/output/rc
'''
    b64s=base64.b64encode(scriptA.encode()).decode()
    st=r.run(f'echo {b64s} | base64 -d > {run}/launch.sh && chmod +x {run}/launch.sh && cd {run} && setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo LAUNCHED_A',check=False,capture=True,timeout=15)
    print('launchA:',st.stdout.strip(),st.stderr[-150:] if st.stderr else '')

    # --- Run B: original write+read test, small buffer ---
    run2='/opt/testharness/runs/mc-l1wr8k-hitmaxl2es-t1'
    st=r.run(f'mkdir -p {run2}/output {run2}/scripts && cp -a {base}/data {run2}/data && cp {base}/scripts/run_hyp8_mc_directed.py {run2}/scripts/ && echo SETUP_B_OK',check=False,capture=True,timeout=120)
    print('setupB:',st.stdout.strip())
    b64o=base64.b64encode(orig_test).decode()
    st=r.run(f'echo {b64o} | base64 -d > {run2}/data/multicore/mc_l2_write_read.S && head -3 {run2}/data/multicore/mc_l2_write_read.S',check=False,capture=True,timeout=30)
    print('pushB:',st.stdout.strip()[:150])

    scriptB=f'''#!/usr/bin/env bash
cd {run2}
export TH_OUT_DIR={run2}/output
export TH_DATA_DIR={run2}/data
export HYP8_INT_TAG=hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 PMU_L1 ITER=8 BUF_BYTES=8192"
export HYP8_PLUSARGS="+stall_census"
export HYP8_MAX_CYCLES=250000
python3 -u {run2}/scripts/run_hyp8_mc_directed.py > {run2}/output/driver.log 2>&1
echo $? > {run2}/output/rc
'''
    b64s2=base64.b64encode(scriptB.encode()).decode()
    st=r.run(f'echo {b64s2} | base64 -d > {run2}/launch.sh && chmod +x {run2}/launch.sh && cd {run2} && setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo LAUNCHED_B',check=False,capture=True,timeout=15)
    print('launchB:',st.stdout.strip(),st.stderr[-150:] if st.stderr else '')
finally:
    r.close()
