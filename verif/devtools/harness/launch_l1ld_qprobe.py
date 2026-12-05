import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
base='/opt/testharness/runs/mc-l1pmu-q-hitmaxl2es-t1'; run='/opt/testharness/runs/mc-l1ld-q-hitmaxl2es-t1'
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run(f'mkdir -p {run}/output {run}/scripts && cp -a {base}/data {run}/data && cp {base}/scripts/run_hyp8_mc_directed.py {run}/scripts/ && echo SETUP_OK',check=False,capture=True,timeout=120)
 print(st.stdout,st.stderr)
 for n in ['mc_l2_write_read.S','mc_l3_stride_scan.S']: r.push(Path('/mnt/e/cva6/verif/tests/custom/multicore')/n,f'{run}/data/multicore/{n}')
 txt=Path('/mnt/e/cva6/.devin-tmp/l1pmu_qprobe.sh').read_text().replace('mc-l1pmu-q-hitmaxl2es-t1','mc-l1ld-q-hitmaxl2es-t1')
 lp=Path('/mnt/e/cva6/.devin-tmp/l1ld_qprobe.sh'); lp.write_text(txt)
 r.push(lp,f'{run}/launch.sh')
 st=r.run(f'chmod +x {run}/launch.sh; cd {run}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo LAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
