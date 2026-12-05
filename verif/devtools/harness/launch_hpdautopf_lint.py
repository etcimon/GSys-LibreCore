import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-hpdautopf-lint'; SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'; RUN=f'/opt/testharness/runs/{TAG}'
launcher=f'''#!/usr/bin/env bash
mkdir -p {RUN}/output
export TH_DATA_DIR={SRC}
export TH_OUT_DIR={RUN}/output
python3 -u {RUN}/scripts/run_hyp8_mc_lint.py > {RUN}/output/driver.log 2>&1
echo $? > {RUN}/output/rc
'''
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run(f'mkdir -p {RUN}/output {RUN}/scripts && test -d {SRC} && echo READY',check=False,capture=True,timeout=30)
 print(st.stdout,st.stderr)
 if st.returncode: raise SystemExit('closure missing')
 for lp,remote in [
  (Path('/mnt/e/cva6/.devin-tmp/g6lc_hpdcache_wrapper.autopf.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_wrapper.sv'),
  (Path('/mnt/e/cva6/.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv'),
  (Path('/mnt/e/cva6/.devin-tmp/run_hyp8_mc_lint.py'),f'{RUN}/scripts/run_hyp8_mc_lint.py')]:
  r.push(lp,remote)
 lp=Path('/mnt/e/cva6/.devin-tmp/hpdautopf_lint_remote.sh'); lp.write_text(launcher)
 r.push(lp,f'{RUN}/launch.sh')
 st=r.run(f'chmod +x {RUN}/launch.sh; cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo LINT_LAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
