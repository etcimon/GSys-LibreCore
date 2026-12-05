import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
old='/opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1'
run='/opt/testharness/runs/mc-l1pmu-tiny-hitmaxl2es-t1'
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run(f'mkdir -p {run}/output {run}/scripts && cp -a {old}/data {run}/data && cp {old}/scripts/run_hyp8_mc_directed.py {run}/scripts/ && echo SETUP_OK',check=False,capture=True,timeout=120)
 print(st.stdout,st.stderr)
 launcher=f'''#!/usr/bin/env bash
cd {run}
export TH_OUT_DIR={run}/output
export TH_DATA_DIR={run}/data
export HYP8_INT_TAG=hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 PMU_L1 ITER=1 BUF_BYTES=32768"
export HYP8_PLUSARGS="+stall_census"
export HYP8_MAX_CYCLES=120000
python3 -u {run}/scripts/run_hyp8_mc_directed.py > {run}/output/driver.log 2>&1
echo $? > {run}/output/rc
'''
 lp=Path('/mnt/e/cva6/.devin-tmp/l1pmu_tinyprobe.sh'); lp.write_text(launcher)
 r.push(lp,f'{run}/launch.sh')
 st=r.run(f'chmod +x {run}/launch.sh; cd {run}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo LAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
