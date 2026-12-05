import sys,time
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-hpdautopf-lint'; SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'; RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run("pkill -f 'hyp8-hpdautopf-lint/scripts/run_hyp8_mc_lint.py' 2>/dev/null; pkill -f 'hyp8-hpdautopf-lint.*verilator' 2>/dev/null; rm -f /opt/testharness/runs/hyp8-hpdautopf-lint/output/rc /opt/testharness/runs/hyp8-hpdautopf-lint/output/driver.log /opt/testharness/runs/hyp8-hpdautopf-lint/output/lint.log; echo RESET",check=False,capture=True,timeout=20)
 print(st.stdout,st.stderr)
 for lp,remote in [
  (Path('/mnt/e/cva6/.devin-tmp/g6lc_hpdcache_wrapper.autopf.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_wrapper.sv'),
  (Path('/mnt/e/cva6/.devin-tmp/hwpf_stride_wrapper.autopf.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv')]:
  r.push(lp,remote)
 st=r.run(f'cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo RELAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
