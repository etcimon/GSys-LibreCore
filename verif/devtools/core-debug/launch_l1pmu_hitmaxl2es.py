import sys
from pathlib import Path
sys.path.insert(0, '/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
short='hitmaxl2es'; inttag='hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0'; oldrun='mc-directed-hitmaxl2es-t1'
tag=f'mc-l1pmu-{short}-t1'; run=f'/opt/testharness/runs/{tag}'; old=f'/opt/testharness/runs/{oldrun}'
plusargs='+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000'
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run(f'mkdir -p {run}/output {run}/scripts && (test -d {run}/data || cp -a {old}/data {run}/data) && cp {old}/scripts/run_hyp8_mc_directed.py {run}/scripts/ && echo SETUP_OK',check=False,capture=True,timeout=120)
 print(st.stdout,st.stderr)
 if st.returncode: raise SystemExit('setup failed')
 for name in ['mc_l2_write_read.S','mc_l3_stride_scan.S']:
  r.push(Path('/mnt/e/cva6/verif/tests/custom/multicore')/name,f'{run}/data/multicore/{name}')
 launcher=f'''#!/usr/bin/env bash
cd {run}
export TH_OUT_DIR={run}/output
export TH_DATA_DIR={run}/data
export HYP8_INT_TAG={inttag}
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 PMU_L1"
export HYP8_PLUSARGS="{plusargs}"
export HYP8_MAX_CYCLES=1200000
python3 -u {run}/scripts/run_hyp8_mc_directed.py > {run}/output/driver.log 2>&1
echo $? > {run}/output/rc
'''
 lp=Path('/mnt/e/cva6/.devin-tmp/l1pmu_hitmaxl2es_remote.sh'); lp.write_text(launcher)
 r.push(lp,f'{run}/launch.sh')
 st=r.run(f'chmod +x {run}/launch.sh && cd {run} && (nohup ./launch.sh >/dev/null 2>&1 &) && echo LAUNCHED',check=False,capture=True,timeout=20)
 print(st.stdout,st.stderr,'rc',st.returncode)
finally:
 r.close()
