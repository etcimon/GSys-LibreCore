import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0'; RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
 r.push(Path('/mnt/e/cva6/.devin-tmp/launch_hitmaxl2esl1.sh'),f'{RUN}/launch.sh')
 st=r.run(f'chmod +x {RUN}/launch.sh; cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo BUILD_LAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr,st.returncode)
finally:r.close()
