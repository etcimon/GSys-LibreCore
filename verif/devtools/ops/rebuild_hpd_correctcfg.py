import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hpdautopf-hitmaxl2es'; SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'; RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST);r.start_master()
try:
 r.push(Path('.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv')
 cmd=f'''set -u
grep -n 'CohPolicy' {SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv | head -2
if [ -d {RUN}/output/model ] && [ ! -d {RUN}/output/model-badcoh2 ]; then mv {RUN}/output/model {RUN}/output/model-badcoh2; fi
mkdir -p {RUN}/output/model
rm -f {RUN}/output/results.json {RUN}/results.json
R=/opt/testharness/runs/mc-l1ld-q-hpdautopf-t1
if [ -d "$R/output" ] && [ ! -d "$R/output-badcoh2" ]; then mv "$R/output" "$R/output-badcoh2"; fi
mkdir -p "$R/output"
cd {RUN}
setsid ./launch-cohfix.sh </dev/null >/dev/null 2>&1 &
echo CORRECTCFG_BUILD_LAUNCHED
setsid /opt/testharness/runs/hpdautopf-pmu-watcher.sh </dev/null >/dev/null 2>&1 &
echo PMU_WATCHER_RELAUNCHED
'''
 st=r.run(cmd,check=False,capture=True,timeout=10)
 print(st.stdout,st.stderr)
finally:r.close()
