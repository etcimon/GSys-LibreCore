import sys
from pathlib import Path
sys.path.insert(0, '/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th

cases = [
    ('hitmax', 'hyp8-witness-hitmax-l2pfevict-l3d8q0', 'mc-directed-hitmax-t1'),
    ('hitmaxl2es', 'hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0', 'mc-directed-hitmaxl2es-t1'),
]
files = [
 'verif/tests/custom/multicore/mc_l2_write_read.S',
 'verif/tests/custom/multicore/mc_l3_stride_scan.S',
]
plusargs = '+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000'
r = th.Remote(th.HOST)
r.start_master()
try:
    for short, inttag, oldrun in cases:
        tag = f'mc-l1pmu-{short}-t1'
        run = f'/opt/testharness/runs/{tag}'
        old = f'/opt/testharness/runs/{oldrun}'
        cmd = (f'mkdir -p {run}/output {run}/scripts && '
               f'(test -d {run}/data || cp -a {old}/data {run}/data) && '
               f'cp {old}/scripts/run_hyp8_mc_directed.py {run}/scripts/ && echo SETUP_OK')
        st = r.run(cmd, check=False, capture=True, timeout=120)
        print(short, st.stdout, st.stderr)
        if st.returncode != 0:
            raise SystemExit(f'setup failed {tag}')
        for rel in files:
            lp = Path('/mnt/e/cva6') / rel
            r.push(lp, f'{run}/data/multicore/{lp.name}')
        launcher = f'''#!/usr/bin/env bash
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
        lp = Path(f'/mnt/e/cva6/.devin-tmp/l1pmu_{short}_remote.sh')
        lp.write_text(launcher)
        r.push(lp, f'{run}/launch.sh')
        st = r.run(f'chmod +x {run}/launch.sh && cd {run} && nohup ./launch.sh >/dev/null 2>&1 & echo LAUNCHED_{short}', check=False, capture=True, timeout=30)
        print(st.stdout, st.stderr)
        if st.returncode != 0:
            raise SystemExit(f'launch failed {tag}')
finally:
    r.close()
print('LAUNCHED l1 pmu measurements')
