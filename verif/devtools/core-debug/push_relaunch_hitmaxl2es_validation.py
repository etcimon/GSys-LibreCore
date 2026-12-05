import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='mc-valid-hitmaxl2es-t1'; RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
 r.push(Path('verif/regress/remote/run_hyp8_mc_directed.py'),f'{RUN}/scripts/run_hyp8_mc_directed.py')
 st=r.run(f'cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo RELAUNCHED; sleep 2; echo DRIVER; cat {RUN}/output/driver.log 2>/dev/null | head -8',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
