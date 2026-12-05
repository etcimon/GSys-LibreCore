import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-hpdautopf-lint'; SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'; RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run(f"rm -f {RUN}/output/rc {RUN}/output/driver.log {RUN}/output/lint.log; echo RESET",check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
 r.push(Path('/mnt/e/cva6/.devin-tmp/g6lc_hpdcache_subsystem_axi_arbiter.lintfix.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_subsystem_axi_arbiter.sv')
 st=r.run(f'cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo RELAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
